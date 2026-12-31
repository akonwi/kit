package server

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"github.com/akonwi/kit/internal/providerlogin"
	"log/slog"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/akonwi/droids"
	"github.com/akonwi/droids/alarm"
	kitannotation "github.com/akonwi/kit/internal/annotation"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/attachment"
	"github.com/akonwi/kit/internal/auth"
	"github.com/akonwi/kit/internal/devices"
	"github.com/akonwi/kit/internal/githubpr"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/mcpconfig"
	"github.com/akonwi/kit/internal/mcpruntime"
	"github.com/akonwi/kit/internal/pairing"
	"github.com/akonwi/kit/internal/peer"
	"github.com/akonwi/kit/internal/promptcommands"
	"github.com/akonwi/kit/internal/saveattachment"
	"github.com/akonwi/kit/internal/serveraccess"
	"github.com/akonwi/kit/internal/serveridentity"
	"github.com/akonwi/kit/internal/serverlisten"
	kitsession "github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/sessiontool"
	"github.com/akonwi/kit/internal/settings"
	"github.com/akonwi/kit/internal/skills"
	"github.com/akonwi/kit/internal/storage"
	"github.com/akonwi/kit/internal/subagent"
	"github.com/akonwi/kit/internal/systemprompt"
	"github.com/akonwi/kit/internal/terminal"
	"github.com/akonwi/kit/internal/version"
	"github.com/akonwi/kit/internal/workingdiff"
	"github.com/akonwi/kit/internal/workspace"
	"github.com/gofrs/flock"
)

const (
	instanceHeader = httpapi.InstanceHeader
	protocolHeader = httpapi.ProtocolHeader
	// handlerDrainTimeout bounds the wait for handlers that outlive
	// http.Server.Shutdown after their contexts are cancelled. Handlers
	// normally return promptly once cancelled; keep this short so daemon
	// teardown stays within a client's stop budget.
	handlerDrainTimeout = 2 * time.Second
)

// ErrAlreadyRunning indicates that another daemon holds the lifetime lock.
var ErrAlreadyRunning = errors.New("local daemon is already running")

// RunOptions configures the internal local daemon process.
type RunOptions struct {
	Paths             apphome.Paths
	Logger            *slog.Logger
	Providers         droids.Providers
	CredentialSources map[string]localdiscovery.CredentialSource
	SystemPrompt      string
	// Listen overrides the server.listen setting for this process. Empty uses
	// the setting, or loopback on an ephemeral port when it is unset.
	Listen string
	// Foreground marks a server run in the foreground under its own
	// supervisor, which clients must not restart.
	Foreground bool
	// LoginFlows replaces the provider login flows, which otherwise use the
	// providers' real endpoints.
	LoginFlows *providerlogin.Flows
	// RefreshModelCatalog refreshes the providers' model catalog in the
	// background when the daemon starts and daily while it runs. Startup never
	// waits for it, and a failure keeps the current catalog.
	RefreshModelCatalog bool
	// EnvironmentWarning, when set, says why the server couldn't read its
	// user's login-shell environment. Health reports it.
	EnvironmentWarning string
	// KitVersion, when set, is the version the server reports in place of
	// this build's, so a test can run servers that stand for other builds.
	KitVersion string
}

// environmentWarning makes a warning one printable line no longer than
// health reports.
func environmentWarning(warning string) string {
	warning = strings.ToValidUTF8(warning, "")
	warning = strings.Map(func(r rune) rune {
		if !unicode.IsPrint(r) {
			return ' '
		}
		return r
	}, warning)
	warning = strings.Join(strings.Fields(warning), " ")
	for len(warning) > httpapi.MaxEnvironmentWarningBytes {
		_, size := utf8.DecodeLastRuneInString(warning)
		warning = warning[:len(warning)-size]
	}
	return warning
}

// Run serves the authenticated local daemon until cancellation or shutdown.
func Run(ctx context.Context, options RunOptions) error {
	paths := options.Paths
	if err := paths.Ensure(); err != nil {
		return err
	}
	logger := options.Logger
	if logger == nil {
		logger = slog.New(slog.NewTextHandler(os.Stderr, nil))
	}

	lifetimeLock := flock.New(paths.ServerLock)
	locked, err := lifetimeLock.TryLock()
	if err != nil {
		return fmt.Errorf("lock local daemon lifetime: %w", err)
	}
	if !locked {
		return ErrAlreadyRunning
	}

	var (
		pullRequests   *githubpr.Cache
		store          *storage.Store
		sessionManager *kitsession.Manager
		alarms         *alarm.Scheduler
		subagents      *subagent.Supervisor
		listener       net.Listener
		instanceID     string
		published      bool
	)
	defer func() {
		if listener != nil {
			_ = listener.Close()
		}
		if alarms != nil {
			shutdownContext, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			if err := alarms.Close(shutdownContext); err != nil {
				logger.Error("stop alarm scheduler", "error", err)
			}
			cancel()
		}
		if subagents != nil {
			shutdownContext, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			if err := subagents.Shutdown(shutdownContext); err != nil {
				logger.Error("stop subagent runtimes", "error", err)
			}
			cancel()
		}
		if sessionManager != nil {
			shutdownContext, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			if err := sessionManager.Shutdown(shutdownContext); err != nil {
				logger.Error("stop session runtimes", "error", err)
			}
			cancel()
		}
		if pullRequests != nil {
			pullRequests.Close()
		}
		if store != nil {
			if err := store.Close(); err != nil {
				logger.Error("close database", "error", err)
			}
		}
		if published {
			if err := localdiscovery.Withdraw(paths, instanceID); err != nil {
				logger.Warn("withdraw daemon publication", "error", err)
			}
		}
		if err := lifetimeLock.Unlock(); err != nil {
			logger.Error("unlock local daemon lifetime", "error", err)
		}
	}()

	// Holding the lifetime lock proves no live daemon owns these files. Remove a
	// dead process's publication before writing a new token and registry.
	if err := localdiscovery.Clear(paths); err != nil {
		return err
	}

	store, err = storage.Open(ctx, paths.Database)
	if err != nil {
		return err
	}
	attachmentStore, err := attachment.NewFilesystem(paths.Attachments)
	if err != nil {
		return err
	}
	videoStore, err := attachment.NewVideoFilesystem(filepath.Join(paths.Home, "videos"))
	if err != nil {
		return err
	}

	providers := options.Providers
	customProviders := providers != nil
	credentialSources := cloneCredentialSources(options.CredentialSources)
	if providers == nil {
		providers, credentialSources, err = providersFromEnvironment(ctx, paths, func(_ context.Context, model droids.Model, err error) {
			logger.Error("provider stream failed", "provider", model.Provider, "model", model.ID, "error", err)
		}, func(_ context.Context, providerID string, err error) {
			logger.Warn("provider model listing failed; keeping its current models", "provider", providerID, "error", err)
		})
		if err != nil {
			return err
		}
	}
	refreshModelsNow := func() {}
	if options.RefreshModelCatalog {
		// Deferred after the teardown above, so it runs first: shutdown
		// cancels a refresh in flight before the session manager stops.
		stopCatalogRefresh, refreshNow := startModelCatalogRefresh(ctx, providers, defaultModelCatalogRefresh, logger)
		defer stopCatalogRefresh()
		refreshModelsNow = refreshNow
	}
	systemPrompt := options.SystemPrompt
	if systemPrompt == "" {
		systemPrompt = systemprompt.DefaultCore
	}
	providerAvailability := func(ctx context.Context) []string {
		if customProviders {
			return configuredProviderIDs(providers)
		}
		return availableProviderIDs(ctx, paths, credentialSources)
	}
	skillLoader, err := skills.NewFilesystemLoader(paths)
	if err != nil {
		return fmt.Errorf("create skill loader: %w", err)
	}
	promptCommandLoader, err := promptcommands.NewFilesystemLoader(paths)
	if err != nil {
		return fmt.Errorf("create prompt command loader: %w", err)
	}
	subagentLoader, err := subagent.NewFilesystemLoader(paths)
	if err != nil {
		return fmt.Errorf("create subagent loader: %w", err)
	}
	settingsStore, err := settings.NewStore(paths.Settings)
	if err != nil {
		return fmt.Errorf("create settings store: %w", err)
	}
	// Claude Code command discovery follows the setting at each discovery, so a
	// change applies when a runtime next loads or reloads.
	promptCommandLoader.ReadClaudeCommands = func() bool {
		current, _, loadErr := settingsStore.Load()
		if loadErr != nil {
			logger.Warn("load Claude Code configuration setting", "error", loadErr)
			return true
		}
		return current.ReadClaudeConfigs
	}
	modelContextWindow := func(selector string) int {
		current, _, loadErr := settingsStore.Load()
		if loadErr != nil {
			logger.Warn("load model overrides", "error", loadErr)
			return 0
		}
		return current.ModelOverrides[selector].ContextWindow
	}
	compactionModel := func() string {
		current, _, loadErr := settingsStore.Load()
		if loadErr != nil {
			logger.Warn("load compaction model", "error", loadErr)
			return ""
		}
		return current.CompactionModel
	}
	childBundleBuilder, err := kitsession.NewRuntimeBundleBuilder(kitsession.RuntimeBundleOptions{
		Core: systemPrompt, SkillLoader: skillLoader, PromptCommandLoader: promptCommandLoader,
		Context: &systemprompt.ContextBuilderOptions{Paths: paths},
	})
	if err != nil {
		return fmt.Errorf("create child runtime bundle builder: %w", err)
	}
	childFactory, err := kitsession.NewChildRuntimeFactory(providers, childBundleBuilder, filepath.Join(paths.Droids, "subagents"), modelContextWindow, kitsession.WithChildCompactionModel(compactionModel))
	if err != nil {
		return fmt.Errorf("create child runtime factory: %w", err)
	}
	subagents, err = subagent.NewSupervisor(store, childFactory, subagent.DefaultLimits(), nil)
	if err != nil {
		return fmt.Errorf("create subagent supervisor: %w", err)
	}
	subagentTools := &subagent.ToolService{
		Supervisor: subagents, Requests: store, Owners: store, Definitions: subagentLoader,
		ResolveConfiguration: func(ctx context.Context, selector, thinking string) (string, string, error) {
			model, err := resolveSubagentModel(providers, selector, providerAvailability(ctx))
			if err != nil {
				return "", "", err
			}
			effectiveThinking, err := kitsession.ResolveCompatibleThinkingLevel(model, thinking)
			if err != nil {
				return "", "", err
			}
			return model.Provider + "/" + model.ID, effectiveThinking, nil
		},
	}
	peerTools := &peer.ToolService{}
	sessionTools := &sessiontool.ToolService{}
	mcpLoader, err := mcpconfig.NewLoader(paths)
	if err != nil {
		return fmt.Errorf("create MCP configuration loader: %w", err)
	}
	// Server processes are bound to the daemon lifetime, so shutdown terminates
	// every process group even when a graceful close does not complete.
	mcpLauncher, err := mcpruntime.NewLauncher(ctx, mcpruntime.WithMCPAuthStore(auth.NewStore(paths.MCPAuth)))
	if err != nil {
		return fmt.Errorf("create MCP launcher: %w", err)
	}
	workspaceService := workspace.NewService()
	bundleBuilder, err := kitsession.NewRuntimeBundleBuilder(kitsession.RuntimeBundleOptions{
		Core: systemPrompt, SkillLoader: skillLoader, PromptCommandLoader: promptCommandLoader,
		SubagentLoader: subagentLoader, SubagentToolFactory: subagentTools, PeerToolFactory: peerTools, SessionToolFactory: sessionTools,
		AttachmentStore: attachmentStore,
		VideoStore:      videoStore, VideoFiles: workspaceService,
		PresentImageEnabled: func(kitsession.SessionRecord) bool { return true },
		InspectImageEnabled: inspectImageEnabled(providers),
		AttachmentProtected: []string{paths.Home},
		Context:             &systemprompt.ContextBuilderOptions{Paths: paths},
		MCPLoader:           mcpLoader,
		MCPLauncher:         mcpLauncher,
		// Code mode follows the setting each time a runtime loads or reloads
		// its MCP namespaces.
		MCPCodeMode: func() bool {
			current, warnings, loadErr := settingsStore.Load()
			if loadErr != nil {
				logger.Warn("load MCP code mode setting", "error", loadErr)
				return true
			}
			for _, warning := range warnings {
				if warning.Field == "mcp" || warning.Field == "mcp.codeMode" {
					logger.Warn("ignoring invalid MCP code mode setting", "error", warning)
				}
			}
			return current.MCPCodeMode
		},
	})
	if err != nil {
		return fmt.Errorf("create runtime bundle builder: %w", err)
	}
	diffService, err := workingdiff.NewService(workspaceService)
	if err != nil {
		return fmt.Errorf("configure working-tree diff service: %w", err)
	}
	annotationService, err := kitannotation.NewService(store, annotationWorkspaceReader{service: workspaceService}, annotationDiffReader{service: diffService})
	if err != nil {
		return fmt.Errorf("configure annotation service: %w", err)
	}
	pullRequests = githubpr.NewCache(ctx)
	// Publish the manager to the dispatcher only after its startup wiring is ready.
	alarmsReady := make(chan struct{})
	alarms, err = alarm.Open(ctx, alarm.Options{Path: filepath.Join(paths.Droids, "alarms.sqlite"), Logger: logger,
		WithDroid: func(deliveryCtx context.Context, id droids.ConversationID, deliver func(*droids.Droid) error) error {
			select {
			case <-deliveryCtx.Done():
				return deliveryCtx.Err()
			case <-alarmsReady:
				return sessionManager.WithAlarmDroid(deliveryCtx, id, deliver)
			}
		},
	})
	if err != nil {
		return fmt.Errorf("open alarm scheduler: %w", err)
	}
	sessionManager, err = kitsession.NewManager(
		store, providers, bundleBuilder,
		kitsession.WithDroidStoreDirectory(paths.Droids),
		kitsession.WithAlarmTools(alarms.Tools()),
		kitsession.WithTaskLogDirectory(paths.Tasks),
		kitsession.WithAttachmentStore(attachmentStore),
		kitsession.WithVideoStore(videoStore),
		kitsession.WithAnnotationService(annotationService),
		kitsession.WithModelContextWindow(modelContextWindow),
		kitsession.WithCompactionModel(compactionModel),
		kitsession.WithMCPResourceReactions(func() bool {
			current, warnings, err := settingsStore.Load()
			if err != nil {
				logger.Warn("load MCP resource reactions setting", "error", err)
				return false
			}
			for _, warning := range warnings {
				if warning.Field == "mcp" || warning.Field == "mcp.resourceReactions" {
					logger.Warn("ignoring invalid MCP resource reactions setting", "error", warning)
					return false
				}
			}
			return current.MCPResourceReactions
		}),
		kitsession.WithPluginHostFactory(pluginHostFactory(paths, pullRequests, logger)),
		kitsession.WithPluginSubagentCatalogRegistry(subagentTools),
		kitsession.WithAutomaticNaming(),
	)
	if err != nil {
		return fmt.Errorf("create session manager: %w", err)
	}
	// Tasks a previous server left running are interrupted before any
	// session loads and could start one.
	if err := sessionManager.RecoverBackgroundTasks(ctx); err != nil {
		return fmt.Errorf("recover background tasks: %w", err)
	}
	childFactory.PluginInterceptors = sessionManager.PluginInterceptors
	childFactory.MCPTools = sessionManager.MCPTools
	childFactory.ClientTools = sessionManager.ClientToolFeed
	childFactory.SaveAttachment = func(ownerSessionID string, cwd func() string) (droids.AnyTool, error) {
		return saveattachment.New(saveattachment.Options{
			SessionID: ownerSessionID, CWD: cwd, Store: attachmentStore, Protected: []string{paths.Home},
		})
	}
	childFactory.InboxRequests = store
	childFactory.SiblingTools = &subagent.SiblingToolService{
		Repository: store, Supervisor: subagents,
		ResolveRecipient: subagentTools.ResolveConfiguredRecipient,
		PostToParent:     sessionManager.PostToSubagentParent,
	}
	annotationService.SetObserver(sessionManager)
	peerTools.Service = sessionManager
	defaults := sessionDefaults{providers: providers, availableProviders: providerAvailability, logger: logger, settings: func() (settings.Settings, error) {
		current, _, loadErr := settingsStore.Load()
		return current, loadErr
	}}
	fileIndexes := newSessionFileIndexCache()
	// Deleting through the session service also drops the session's
	// workspace, diff, file-index, and annotation state. A model deletes
	// only childless sessions, so a child created during its deletion keeps
	// its parent.
	sessionDeleter := runtimeSessionService{manager: sessionManager, fileIndexes: fileIndexes, workspaces: workspaceService, diffs: diffService, annotations: annotationService}
	modelSessions := modelSessionService{manager: sessionManager, defaults: defaults, deleteSession: sessionDeleter.DeleteLeaf}
	sessionTools.Service = modelSessions
	sessionTools.Deletion = modelSessions
	if err := subagents.SetEventSink(sessionManager); err != nil {
		return fmt.Errorf("connect subagent event sink: %w", err)
	}
	if err := sessionManager.SetSubagentOwnerDeletion(subagents); err != nil {
		return fmt.Errorf("connect subagent owner deletion: %w", err)
	}
	if _, err := subagents.Start(ctx); err != nil {
		return fmt.Errorf("recover and start subagent supervisor: %w", err)
	}
	if err := sessionManager.StartSubagentMailbox(); err != nil {
		return fmt.Errorf("start subagent mailbox delivery: %w", err)
	}
	address, err := listenAddress(options.Listen, settingsStore, logger)
	if err != nil {
		return err
	}
	listener, err = address.Listen()
	if err != nil {
		return fmt.Errorf("listen on %s: %w", address, err)
	}
	baseURL, err := address.LoopbackURL(listener.Addr())
	if err != nil {
		return err
	}
	if address.Exposed() {
		logger.Warn("daemon listens beyond loopback", "address", address.String())
	}

	identity, err := loadServerIdentity(paths)
	if err != nil {
		return err
	}
	token, err := newToken()
	if err != nil {
		return err
	}
	instanceID, err = newInstanceID()
	if err != nil {
		return err
	}
	startedAt := time.Now().UTC()
	kitVersion := options.KitVersion
	if kitVersion == "" {
		kitVersion = version.Version
	}
	registry := localdiscovery.Registry{
		RegistryVersion:   version.LocalRegistryVersion,
		ProtocolVersion:   version.SessionProtocolVersion,
		KitVersion:        kitVersion,
		Commit:            version.Commit,
		PID:               os.Getpid(),
		InstanceID:        instanceID,
		URL:               baseURL,
		StartedAt:         startedAt,
		CredentialSources: credentialSources,
		Foreground:        options.Foreground,
	}

	if err := localdiscovery.Publish(paths, token, registry); err != nil {
		return err
	}
	published = true

	deviceService, err := devices.NewService(ctx, store, devices.Options{Logger: logger})
	if err != nil {
		return err
	}
	pairingRegistry := pairing.NewRegistry(nil)
	allowed := loadAccessSettings(settingsStore, logger)
	purgeContext, stopPurge := context.WithCancel(ctx)
	purgeDone := make(chan struct{})
	go func() {
		defer close(purgeDone)
		deviceService.RunPurge(purgeContext, devicePurgeInterval)
	}()
	defer func() {
		stopPurge()
		<-purgeDone
	}()

	credentialStore := auth.NewStore(paths.Auth)
	loginFlows := authLoginFlows(credentialStore)
	if options.LoginFlows != nil {
		loginFlows = *options.LoginFlows
	}
	resetProviderModels := func(providerID string) { droids.ResetProviderModels(providers, providerID) }
	loginFlows = refreshModelsAfterLogin(loginFlows, resetProviderModels, refreshModelsNow)
	logins := providerlogin.NewRegistry(loginFlows, nil)
	defer logins.Close()

	stop := make(chan struct{}, 1)
	streamShutdown, endStreams := context.WithCancel(context.Background())
	defer endStreams()
	terminals := terminal.NewManager(0)
	defer terminals.CloseAll(context.Background())
	handler := newHandler(localHandlerOptions{
		providerAccess: &providerAccess{logins: logins, store: credentialStore, sources: credentialSources, configured: providerAvailability, resetModels: resetProviderModels},
		settingsAccess: &settingsAccess{store: settingsStore, models: providers, defaults: defaults},
		streamShutdown: streamShutdown,
		access:         allowed.policy(),
		registry:       registry,
		identity:       identity,
		token:          token,
		devices:        deviceService,
		pairing:        pairingRegistry,
		servedURLs:     pairing.ServedURLs(allowed.hosts, allowed.origins, baseURL),
		store:          store,
		logger:         logger,
		sessions: runtimeSessionService{
			manager: sessionManager, defaults: defaults, availableProviders: providerAvailability, modelContextWindow: modelContextWindow, fileIndexes: fileIndexes,
			workspaces: workspaceService, diffs: diffService, annotations: annotationService, annotationCursorKey: []byte(token), subagents: subagents, subagentTools: subagentTools, attachments: attachmentStore,
			logger: logger,
		},
		attachments: runtimeAttachmentService{manager: sessionManager, store: attachmentStore},
		terminals:   terminals,
		videos:      runtimeAttachmentService{manager: sessionManager, store: videoStore},
		providers:   providerAvailability,
		activity:    sessionManager.ActivityCount, stopIfIdle: sessionManager.StopIfIdle,
		environmentWarning: environmentWarning(options.EnvironmentWarning),
		requestStop: func() {
			select {
			case stop <- struct{}{}:
			default:
			}
		},
	})
	// Handlers run under requestContext and are tracked so teardown can cancel
	// and wait for any that outlive Shutdown's deadline.
	requestContext, cancelRequests := context.WithCancel(context.Background())
	defer cancelRequests()
	requests := newRequestTracker()
	server := &http.Server{
		Handler:           requests.Wrap(handler),
		BaseContext:       func(net.Listener) context.Context { return requestContext },
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    32 << 10,
	}
	// Shutdown waits for active requests, and attached clients hold event
	// streams open indefinitely. End those streams as soon as shutdown begins.
	server.RegisterOnShutdown(endStreams)
	// Pending logins hold their followers' requests open; fail them so
	// those requests finish, and their flows end, before Shutdown's deadline.
	server.RegisterOnShutdown(logins.Close)

	// server.Close does not wait for running handlers. Cancel them and give
	// them a bounded grace period before the deferred teardown closes the
	// store and releases the lifetime lock.
	drainRequests := func() {
		cancelRequests()
		drainContext, cancelDrain := context.WithTimeout(context.Background(), handlerDrainTimeout)
		defer cancelDrain()
		if err := requests.Close(drainContext); err != nil {
			logger.Error("HTTP handlers still running after shutdown", "error", err)
		}
	}

	close(alarmsReady)
	serveResult := make(chan error, 1)
	go func() {
		err := server.Serve(listener)
		if errors.Is(err, http.ErrServerClosed) {
			err = nil
		}
		serveResult <- err
	}()
	logger.Info("local daemon ready", "url", baseURL, "instance", instanceID)
	if err := announcePairing(logger, deviceService, pairingRegistry, address.Exposed() || len(allowed.hosts) > 0, allowed, baseURL); err != nil {
		logger.Warn("issue startup pairing link", "error", err)
	}

	var runErr error
	select {
	case <-ctx.Done():
		runErr = context.Cause(ctx)
		if errors.Is(runErr, context.Canceled) {
			runErr = nil
		}
	case <-stop:
	case err := <-serveResult:
		_ = server.Close()
		drainRequests()
		return err
	}

	shutdownContext, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := server.Shutdown(shutdownContext); err != nil {
		_ = server.Close()
		if runErr == nil {
			runErr = fmt.Errorf("shut down local daemon: %w", err)
		}
	}
	drainRequests()
	select {
	case err := <-serveResult:
		if runErr == nil {
			runErr = err
		}
	default:
	}
	return runErr
}

type localHandlerOptions struct {
	// access decides which Host and Origin headers name this daemon.
	access   serveraccess.Policy
	registry localdiscovery.Registry
	identity serverIdentity
	token    string
	// devices and pairing serve device tokens; nil accepts only token.
	devices *devices.Service
	pairing *pairing.Registry
	// servedURLs are the origins pairing links can use, loopback last.
	servedURLs  []string
	store       *storage.Store
	sessions    sessionService
	attachments attachmentService
	terminals   *terminal.Manager
	videos      runtimeAttachmentService
	providers   func(context.Context) []string
	// providerAccess serves provider credentials and logins; nil omits them.
	providerAccess *providerAccess
	// settingsAccess serves the server's settings; nil omits them.
	settingsAccess *settingsAccess
	requestStop    func()
	// activity counts the sessions a restart would stop, and stopIfIdle
	// stops admitting work when there are none (see session.Manager). Nil
	// omits the count and treats the server as idle.
	activity   func(context.Context) (kitsession.ActivityCount, error)
	stopIfIdle func(context.Context) (kitsession.ActivityCount, error)
	// environmentWarning is reported in health.
	environmentWarning string
	// streamShutdown ends open event streams when it is done.
	streamShutdown context.Context
	// logger receives causes of failed requests; nil disables reporting.
	logger *slog.Logger
}

// stopIfIdleTimeout bounds how long a shutdown-if-idle request counts the
// server's activity.
const stopIfIdleTimeout = 5 * time.Second

// serverActivity counts the sessions a restart would stop, or returns nil
// when it can't.
func serverActivity(ctx context.Context, activity func(context.Context) (kitsession.ActivityCount, error)) *httpapi.ServerActivity {
	if activity == nil {
		return nil
	}
	count, err := activity(ctx)
	if err != nil {
		return nil
	}
	return &httpapi.ServerActivity{Working: count.Working, Waiting: count.Waiting}
}

func newHandler(options localHandlerOptions) http.Handler {
	mux := http.NewServeMux()
	lifecycleOptions := httpapi.ServeOptions{WriteError: func(w http.ResponseWriter, err error) {
		apiError, ok := err.(*httpapi.APIError)
		if !ok {
			apiError = httpapi.NewAPIError(http.StatusInternalServerError, httpapi.ErrorInternal, "internal error", nil)
		}
		httpapi.WriteError(w, apiError)
	}}
	httpapi.Handle(mux, lifecycleOptions, httpapi.GetHealth, func(requestContext context.Context, _ httpapi.ServerPath, _ httpapi.NoBody) (httpapi.Health, error) {
		ctx, cancel := context.WithTimeout(requestContext, 2*time.Second)
		defer cancel()
		return httpapi.Health{
			InstanceID: options.registry.InstanceID, PID: options.registry.PID,
			KitVersion: options.registry.KitVersion, ProtocolVersion: options.registry.ProtocolVersion,
			DatabaseReady: options.store.Ready(ctx) == nil, Providers: options.providers(ctx),
			ServerID: options.identity.serverID, MachineID: options.identity.machineID, Home: options.identity.home,
			Activity: serverActivity(ctx, options.activity), EnvironmentWarning: options.environmentWarning,
		}, nil
	})
	httpapi.Handle(mux, lifecycleOptions, httpapi.Shutdown, func(context.Context, httpapi.ServerPath, httpapi.NoBody) (httpapi.ShutdownResult, error) {
		options.requestStop()
		return httpapi.ShutdownResult{Stopping: true}, nil
	})
	httpapi.Handle(mux, lifecycleOptions, httpapi.ShutdownIfIdle, func(ctx context.Context, _ httpapi.ServerPath, _ httpapi.NoBody) (httpapi.ShutdownResult, error) {
		if options.stopIfIdle != nil {
			ctx, cancel := context.WithTimeout(ctx, stopIfIdleTimeout)
			defer cancel()
			count, err := options.stopIfIdle(ctx)
			if errors.Is(err, kitsession.ErrClosed) {
				// The server is already stopping.
				return httpapi.ShutdownResult{Stopping: true}, nil
			}
			if err != nil {
				return httpapi.ShutdownResult{}, httpapi.NewAPIError(http.StatusInternalServerError, httpapi.ErrorInternal, "internal error", nil)
			}
			if !count.Idle() {
				return httpapi.ShutdownResult{}, httpapi.NewAPIError(http.StatusConflict, httpapi.ErrorConflict, "sessions are working or waiting on their user", httpapi.ServerActivity{Working: count.Working, Waiting: count.Waiting})
			}
		}
		options.requestStop()
		return httpapi.ShutdownResult{Stopping: true}, nil
	})
	if options.sessions != nil {
		registerSessionRoutesWithStreamShutdown(mux, options.sessions, options.streamShutdown)
	}
	if options.attachments != nil {
		registerAttachmentRoutes(mux, options.attachments)
	}
	if options.terminals != nil {
		registerTerminalRoutes(mux, options.terminals)
	}
	if options.videos.store != nil {
		registerVideoRoutes(mux, options.videos)
	}
	if options.pairing == nil {
		options.pairing = pairing.NewRegistry(nil)
	}
	credentials := newAccess(options.token, options.devices, options.pairing)
	credentials.servedURLs = options.servedURLs
	if options.devices != nil {
		registerDeviceRoutes(mux, credentials, options.logger)
	}
	if options.settingsAccess != nil {
		registerSettingsRoutes(mux, *options.settingsAccess, options.logger)
	}
	if options.providerAccess != nil {
		registerProviderRoutes(mux, *options.providerAccess, options.logger)
	}

	return http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if !options.access.HostAllowed(request.Host) {
			limitUnauthenticatedRead(writer)
			httpapi.WriteError(writer, httpapi.NewAPIError(http.StatusMisdirectedRequest, httpapi.ErrorInvalidHost, "invalid host", nil))
			return
		}
		if !options.access.OriginAllowed(request.Header.Get("Origin"), request.Host) {
			limitUnauthenticatedRead(writer)
			httpapi.WriteError(writer, httpapi.NewAPIError(http.StatusForbidden, httpapi.ErrorForbidden, "forbidden", nil))
			return
		}
		request = withRequestAddress(request)
		authenticated, release, ok := credentials.authenticate(writer, request)
		if !ok {
			return
		}
		defer release()
		request = authenticated
		// Health without an instance header is how an explicitly addressed
		// client learns the running instance, and a new device redeems a
		// pairing code before it knows any; every other request is bound to
		// the running instance.
		learningInstance := httpapi.GetHealth.OptionalInstance && request.Method == httpapi.GetHealth.Method &&
			request.URL.Path == httpapi.GetHealth.Path && len(request.Header.Values(instanceHeader)) == 0
		if !learningInstance && !credentials.skipsCredential(request) && subtle.ConstantTimeCompare(
			[]byte(request.Header.Get(instanceHeader)),
			[]byte(options.registry.InstanceID),
		) != 1 {
			httpapi.WriteError(writer, httpapi.NewAPIError(http.StatusConflict, httpapi.ErrorInstanceMismatch, "daemon instance mismatch", nil))
			return
		}
		if sessionProtocolPath(request.URL.Path) &&
			request.Header.Get(protocolHeader) != strconv.Itoa(version.SessionProtocolVersion) {
			httpapi.WriteError(writer, httpapi.NewAPIError(http.StatusUpgradeRequired, httpapi.ErrorProtocolMismatch, "session protocol mismatch", nil))
			return
		}
		mux.ServeHTTP(withRequestErrorReporting(writer, request, options.logger), request)
	})
}

// sessionProtocolPath reports whether path is served under the session
// protocol, so a request for it must name the protocol version exactly.
func sessionProtocolPath(path string) bool {
	return strings.HasPrefix(path, "/v1/sessions") || strings.HasPrefix(path, "/v1/models") ||
		path == httpapi.StreamSessionCatalogEvents.Path || path == httpapi.StreamServerEvents.Path || path == httpapi.LookupSessionDeletions.Path ||
		path == httpapi.QueryBackgroundTasks.Path
}

// inspectImageEnabled offers inspect_image to sessions whose model accepts
// images in tool results, where the tool returns the image it inspects.
func inspectImageEnabled(providers droids.Providers) func(kitsession.SessionRecord) bool {
	return func(record kitsession.SessionRecord) bool {
		model, err := providers.Resolve(record.ModelProvider + "/" + record.ModelID)
		return err == nil && model.ImagePolicy().Accepts(droids.ImagePlacementToolResult)
	}
}

// promptCacheRetention reads the prompt cache retention setting for each
// request, so a change applies to the next request. An unreadable settings
// file selects the default.
func promptCacheRetention(paths apphome.Paths) func() droids.PromptCacheRetention {
	store, err := settings.NewStore(paths.Settings)
	return func() droids.PromptCacheRetention {
		if err != nil {
			return droids.PromptCacheShort
		}
		current, _, loadErr := store.Load()
		if loadErr == nil && current.PromptCacheRetention == settings.PromptCacheLong {
			return droids.PromptCacheLong
		}
		return droids.PromptCacheShort
	}
}

// providerUserAgent identifies Kit to the OpenCode and SubQ gateways.
const providerUserAgent = "kit/1.0"

func providersFromEnvironment(ctx context.Context, paths apphome.Paths, reportProviderError droids.ProviderErrorReporter, reportListingFailure func(context.Context, string, error)) (droids.Providers, map[string]localdiscovery.CredentialSource, error) {
	store := auth.NewStore(paths.Auth)
	openAIKey, openAIKeySource, openAISource := providerAPIKey(store, auth.OpenAIProviderID, os.Getenv("OPENAI_API_KEY"))
	anthropicSource := localdiscovery.CredentialSourceStore
	anthropicConfig := droids.Anthropic{CredentialStore: store, BaseURL: os.Getenv("ANTHROPIC_BASE_URL")}
	if token := os.Getenv("ANTHROPIC_OAUTH_TOKEN"); token != "" {
		anthropicSource = localdiscovery.CredentialSourceEnvironment
		anthropicConfig = droids.Anthropic{Credentials: droids.AnthropicCredentials{AccessToken: token}, BaseURL: os.Getenv("ANTHROPIC_BASE_URL")}
	} else if key := os.Getenv("ANTHROPIC_API_KEY"); key != "" {
		anthropicSource = localdiscovery.CredentialSourceEnvironment
		anthropicConfig = droids.Anthropic{APIKey: key, BaseURL: os.Getenv("ANTHROPIC_BASE_URL")}
	}
	anthropicConfig.PromptCacheRetention = promptCacheRetention(paths)
	openCodeKey, openCodeKeySource, openCodeSource := providerAPIKey(store, auth.OpenCodeProviderID, os.Getenv("OPENCODE_API_KEY"))
	openCodeGoKey, openCodeGoKeySource, openCodeGoSource := providerAPIKey(store, auth.OpenCodeGoProviderID, os.Getenv("OPENCODE_API_KEY"))
	configs := []droids.ProviderConfig{
		droids.OpenAI{APIKey: openAIKey, APIKeySource: openAIKeySource, BaseURL: os.Getenv("OPENAI_BASE_URL"), PromptCacheRetention: promptCacheRetention(paths)},
		anthropicConfig,
		droids.OpenCodeGo{APIKey: openCodeGoKey, APIKeySource: openCodeGoKeySource, UserAgent: providerUserAgent, ErrorReporter: reportProviderError},
	}
	codexModelCache := droids.FileModelCatalogCache{Path: paths.OpenAICodexModelCache}
	accessToken := os.Getenv("OPENAI_CODEX_ACCESS_TOKEN")
	refreshToken := os.Getenv("OPENAI_CODEX_REFRESH_TOKEN")
	codexSource := localdiscovery.CredentialSourceStore
	if accessToken != "" || refreshToken != "" {
		codexSource = localdiscovery.CredentialSourceEnvironment
		credentials := droids.OpenAICodexCredentials{
			AccessToken:  accessToken,
			RefreshToken: refreshToken,
			IDToken:      os.Getenv("OPENAI_CODEX_ID_TOKEN"),
			AccountID:    os.Getenv("OPENAI_CODEX_ACCOUNT_ID"),
		}
		if raw := os.Getenv("OPENAI_CODEX_FEDRAMP"); raw != "" {
			fedRAMP, err := strconv.ParseBool(raw)
			if err != nil {
				return nil, nil, fmt.Errorf("parse OPENAI_CODEX_FEDRAMP: %w", err)
			}
			credentials.FedRAMP = fedRAMP
		}
		if raw := os.Getenv("OPENAI_CODEX_EXPIRES_AT"); raw != "" {
			expiresAt, err := strconv.ParseInt(raw, 10, 64)
			if err != nil {
				return nil, nil, fmt.Errorf("parse OPENAI_CODEX_EXPIRES_AT as Unix milliseconds: %w", err)
			}
			credentials.ExpiresAt = time.UnixMilli(expiresAt)
		}
		configs = append(configs, droids.OpenAICodex{Credentials: credentials, Originator: "kit", ModelCache: codexModelCache})
	} else {
		configs = append(configs, droids.OpenAICodex{CredentialStore: store, Originator: "kit", ModelCache: codexModelCache})
	}
	// Register Zen after the existing providers so adding it does not reroute
	// ambiguous bare model selectors used by subagents.
	configs = append(configs, droids.OpenCode{APIKey: openCodeKey, APIKeySource: openCodeKeySource, UserAgent: providerUserAgent, ErrorReporter: reportProviderError})
	googleKey, googleKeySource, googleSource := providerAPIKey(store, auth.GoogleProviderID, googleAPIKeyFromEnvironment())
	configs = append(configs, droids.Google{APIKey: googleKey, APIKeySource: googleKeySource, ErrorReporter: reportProviderError})
	subqKey, subqKeySource, subqSource := providerAPIKey(store, auth.SubQProviderID, os.Getenv("SUBQ_API_KEY"))
	configs = append(configs, droids.SubQ{APIKey: subqKey, APIKeySource: subqKeySource, UserAgent: providerUserAgent, ErrorReporter: reportProviderError})
	providers, err := droids.NewProvidersWithOptions(ctx, droids.RegistryOptions{
		ModelCatalogCache:   droids.FileModelCatalogCache{Path: paths.ModelCatalogCache},
		ModelListingFailure: reportListingFailure,
	}, configs...)
	if err != nil {
		return nil, nil, fmt.Errorf("configure droids providers: %w", err)
	}
	return providers, map[string]localdiscovery.CredentialSource{
		auth.OpenAIProviderID:      openAISource,
		auth.AnthropicProviderID:   anthropicSource,
		auth.OpenCodeProviderID:    openCodeSource,
		auth.OpenCodeGoProviderID:  openCodeGoSource,
		auth.GoogleProviderID:      googleSource,
		auth.SubQProviderID:        subqSource,
		auth.OpenAICodexProviderID: codexSource,
	}, nil
}

// googleAPIKeyFromEnvironment returns the Gemini API key the environment sets,
// preferring GEMINI_API_KEY to GOOGLE_API_KEY as Google's SDKs do.
func googleAPIKeyFromEnvironment() string {
	if key := os.Getenv("GEMINI_API_KEY"); key != "" {
		return key
	}
	return os.Getenv("GOOGLE_API_KEY")
}

func providerAPIKey(store *auth.Store, providerID, environmentValue string) (string, droids.APIKeySource, localdiscovery.CredentialSource) {
	if environmentValue != "" {
		return environmentValue, nil, localdiscovery.CredentialSourceEnvironment
	}
	return "", func(ctx context.Context) (string, error) {
		record, err := store.LoadAPIKey(ctx, providerID)
		if err != nil {
			return "", err
		}
		return record.APIKey, nil
	}, localdiscovery.CredentialSourceStore
}

func configuredProviderIDs(providers droids.Providers) []string {
	set := map[string]bool{}
	for _, model := range providers.Models() {
		if model.Provider != "" {
			set[model.Provider] = true
		}
	}
	return sortedProviderIDs(set)
}

func availableProviderIDs(ctx context.Context, paths apphome.Paths, sources map[string]localdiscovery.CredentialSource) []string {
	set := map[string]bool{}
	store := auth.NewStore(paths.Auth)
	if sources[auth.OpenAIProviderID] == localdiscovery.CredentialSourceEnvironment {
		set[auth.OpenAIProviderID] = os.Getenv("OPENAI_API_KEY") != ""
	} else {
		record, err := store.LoadAPIKey(ctx, auth.OpenAIProviderID)
		set[auth.OpenAIProviderID] = err == nil && record.APIKey != ""
	}
	if sources[auth.OpenCodeProviderID] == localdiscovery.CredentialSourceEnvironment {
		set[auth.OpenCodeProviderID] = os.Getenv("OPENCODE_API_KEY") != ""
	} else {
		record, err := store.LoadAPIKey(ctx, auth.OpenCodeProviderID)
		set[auth.OpenCodeProviderID] = err == nil && record.APIKey != ""
	}
	if sources[auth.OpenCodeGoProviderID] == localdiscovery.CredentialSourceEnvironment {
		set[auth.OpenCodeGoProviderID] = os.Getenv("OPENCODE_API_KEY") != ""
	} else {
		record, err := store.LoadAPIKey(ctx, auth.OpenCodeGoProviderID)
		set[auth.OpenCodeGoProviderID] = err == nil && record.APIKey != ""
	}
	if sources[auth.SubQProviderID] == localdiscovery.CredentialSourceEnvironment {
		set[auth.SubQProviderID] = os.Getenv("SUBQ_API_KEY") != ""
	} else {
		record, err := store.LoadAPIKey(ctx, auth.SubQProviderID)
		set[auth.SubQProviderID] = err == nil && record.APIKey != ""
	}
	if sources[auth.GoogleProviderID] == localdiscovery.CredentialSourceEnvironment {
		set[auth.GoogleProviderID] = googleAPIKeyFromEnvironment() != ""
	} else {
		record, err := store.LoadAPIKey(ctx, auth.GoogleProviderID)
		set[auth.GoogleProviderID] = err == nil && record.APIKey != ""
	}
	if sources[auth.AnthropicProviderID] == localdiscovery.CredentialSourceEnvironment {
		set[auth.AnthropicProviderID] = os.Getenv("ANTHROPIC_API_KEY") != "" || os.Getenv("ANTHROPIC_OAUTH_TOKEN") != ""
	} else {
		record, err := store.LoadAnthropicCredentials(ctx)
		set[auth.AnthropicProviderID] = err == nil && (record.Credentials.APIKey != "" || record.Credentials.AccessToken != "" || record.Credentials.RefreshToken != "")
	}
	if sources[auth.OpenAICodexProviderID] == localdiscovery.CredentialSourceEnvironment {
		set[auth.OpenAICodexProviderID] = true
	} else if record, err := store.LoadOpenAICodexCredentials(ctx); err == nil && record.Revision != "" {
		set[auth.OpenAICodexProviderID] = true
	}
	return sortedProviderIDs(set)
}

func sortedProviderIDs(set map[string]bool) []string {
	result := make([]string, 0, len(set))
	for provider, available := range set {
		if available {
			result = append(result, provider)
		}
	}
	sort.Strings(result)
	return result
}

func cloneCredentialSources(input map[string]localdiscovery.CredentialSource) map[string]localdiscovery.CredentialSource {
	if len(input) == 0 {
		return nil
	}
	cloned := make(map[string]localdiscovery.CredentialSource, len(input))
	for providerID, source := range input {
		cloned[providerID] = source
	}
	return cloned
}

func writeJSON(writer http.ResponseWriter, status int, value any) {
	writer.Header().Set("Content-Type", "application/json")
	writer.Header().Set("Cache-Control", "no-store")
	writer.WriteHeader(status)
	_ = json.NewEncoder(writer).Encode(value)
}

// listenAddress selects the explicit override, then the server.listen
// setting, then the default loopback address. An invalid override fails
// startup; an invalid setting falls back to the default with a warning.
func listenAddress(override string, store *settings.Store, logger *slog.Logger) (serverlisten.Address, error) {
	if override != "" {
		address, err := serverlisten.Parse(override)
		if err != nil {
			return serverlisten.Address{}, err
		}
		return address, nil
	}
	current, warnings, err := store.Load()
	if err != nil {
		logger.Warn("settings unavailable; listening on the default address", "error", err)
		return serverlisten.MustParse(serverlisten.Default), nil
	}
	for _, warning := range warnings {
		if warning.Field == "server" || warning.Field == "server.listen" {
			logger.Warn("ignoring invalid listen setting", "error", warning)
		}
	}
	if current.ServerListen == "" {
		return serverlisten.MustParse(serverlisten.Default), nil
	}
	return serverlisten.MustParse(current.ServerListen), nil
}

// accessPolicy reads the allowed hosts and origins from settings. Settings
// that cannot be read leave only loopback hosts and same-host origins.
// accessSettings are the hosts and origins the daemon accepts beyond loopback.
type accessSettings struct {
	hosts, origins []string
}

func (a accessSettings) policy() serveraccess.Policy {
	return serveraccess.NewPolicy(a.hosts, a.origins)
}

func loadAccessSettings(store *settings.Store, logger *slog.Logger) accessSettings {
	current, warnings, err := store.Load()
	if err != nil {
		logger.Warn("settings unavailable; accepting only loopback hosts", "error", err)
		return accessSettings{}
	}
	for _, warning := range warnings {
		if warning.Field == "server.allowedHosts" || warning.Field == "server.allowedOrigins" {
			logger.Warn("ignoring invalid access setting", "error", warning)
		}
	}
	return accessSettings{hosts: current.ServerAllowedHosts, origins: current.ServerAllowedOrigins}
}

// announcePairing logs a pairing link for every served URL when the daemon
// serves beyond loopback and no device is paired, so a deployment whose only
// visible output is its log can pair its first device.
func announcePairing(logger *slog.Logger, deviceService *devices.Service, registry *pairing.Registry, serving bool, allowed accessSettings, baseURL string) error {
	if !serving || deviceService.Active() > 0 {
		return nil
	}
	code, expires, err := registry.Issue(pairing.StartupLifetime)
	if err != nil {
		return err
	}
	for _, served := range pairing.ServedURLs(allowed.hosts, allowed.origins, baseURL) {
		logger.Info("pair a device with this link", "link", pairing.Link(served, code), "expires", expires.Format(time.RFC3339))
	}
	return nil
}

// serverIdentity is the stable identity reported through health.
type serverIdentity struct {
	serverID, machineID, home string
}

func loadServerIdentity(paths apphome.Paths) (serverIdentity, error) {
	serverID, err := serveridentity.ServerID(paths)
	if err != nil {
		return serverIdentity{}, fmt.Errorf("load server id: %w", err)
	}
	machineID, err := serveridentity.MachineID(paths)
	if err != nil {
		return serverIdentity{}, fmt.Errorf("load machine id: %w", err)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return serverIdentity{}, fmt.Errorf("resolve server user home: %w", err)
	}
	return serverIdentity{serverID: serverID, machineID: machineID, home: filepath.Clean(home)}, nil
}

func newToken() (string, error) {
	bytes := make([]byte, 32)
	if _, err := rand.Read(bytes); err != nil {
		return "", fmt.Errorf("generate daemon token: %w", err)
	}
	return hex.EncodeToString(bytes), nil
}

func newInstanceID() (string, error) {
	bytes := make([]byte, 16)
	if _, err := rand.Read(bytes); err != nil {
		return "", fmt.Errorf("generate daemon instance id: %w", err)
	}
	return hex.EncodeToString(bytes), nil
}
