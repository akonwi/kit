package session

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"reflect"
	"strings"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/mcp"
	"github.com/akonwi/kit/internal/attachment"
	"github.com/akonwi/kit/internal/codemode"
	"github.com/akonwi/kit/internal/codingtools"
	"github.com/akonwi/kit/internal/inspectimage"
	"github.com/akonwi/kit/internal/mcpconfig"
	"github.com/akonwi/kit/internal/peer"
	"github.com/akonwi/kit/internal/promptcommands"
	"github.com/akonwi/kit/internal/saveattachment"
	"github.com/akonwi/kit/internal/sessiontool"
	"github.com/akonwi/kit/internal/showimage"
	"github.com/akonwi/kit/internal/skills"
	"github.com/akonwi/kit/internal/subagent"
	"github.com/akonwi/kit/internal/systemprompt"
	"github.com/akonwi/kit/internal/workspace"
)

// MCPServerInfo is the credential-free MCP configuration retained for status presentation.
type MCPServerInfo struct {
	Name, Description, Source, Path string
	Transport                       string
	Disabled, ManagedOAuth          bool
	OAuthSaved                      func(context.Context) (bool, error)
}

// RuntimeBundle is one atomic prompt and tool configuration for a session
// runtime. Prompt provenance remains server-owned and is not conversation data.
type RuntimeBundle struct {
	Prompt         systemprompt.Result
	Tools          []droids.AnyTool
	PromptCommands *promptcommands.Registry
	Subagents      subagent.LoadResult
	// Skills is the offering behind the bundle's activate_skill tool. The
	// runtime that applies the bundle tells it which client tools are
	// connected, so skills that need them are listed and activated only
	// then. Copies of the bundle share it.
	Skills      *skills.Offering
	MCPServers  []MCPServerInfo
	MCPWarnings []string
	// ProjectUnavailable reports that the session cwd was not an existing
	// directory when the bundle was built, so project skills, context, prompt
	// commands, agents, and MCP configuration were omitted.
	ProjectUnavailable bool
	// MCP is the session's configured MCP namespaces, or nil when none are
	// configured. The owning session runtime closes it; subagents of that session
	// borrow its tools and must not close it.
	MCP *mcp.Manager
	// MCPRun is the codemode tool over MCP's namespaces when code mode is on,
	// and otherwise nil. It is in Tools too, and subagents borrow it with
	// the namespace tools.
	MCPRun droids.AnyTool
}

// RuntimeBundleBuilder resolves the prompt and tools applicable to a session
// runtime. Build may be called concurrently for different sessions. One call
// must return a mutually consistent immutable snapshot. The cwd provider is
// session-scoped and may change independently after the bundle is built.
type RuntimeBundleBuilder interface {
	Build(context.Context, SessionRecord, codingtools.CWDProvider) (RuntimeBundle, error)
}

func cloneRuntimeBundle(bundle RuntimeBundle) RuntimeBundle {
	bundle.Prompt.Sources = append([]systemprompt.Source(nil), bundle.Prompt.Sources...)
	bundle.Prompt.Diagnostics = append([]systemprompt.Diagnostic(nil), bundle.Prompt.Diagnostics...)
	bundle.Tools = append([]droids.AnyTool(nil), bundle.Tools...)
	bundle.MCPServers = append([]MCPServerInfo(nil), bundle.MCPServers...)
	bundle.MCPWarnings = append([]string(nil), bundle.MCPWarnings...)
	// MCP is deliberately shared rather than copied. It owns processes and
	// connections, so duplicating the reference would double-close it.
	catalog, err := subagent.NewCatalog(bundle.Subagents.Catalog.Definitions()...)
	if err == nil {
		bundle.Subagents.Catalog = catalog
	}
	bundle.Subagents.Diagnostics = append([]subagent.Diagnostic(nil), bundle.Subagents.Diagnostics...)
	return bundle
}

// RuntimeBundleOptions configures Kit's standard session bundle builder.
type RuntimeBundleOptions struct {
	Core                string
	Context             *systemprompt.ContextBuilderOptions
	Registry            *skills.Registry
	SkillLoader         skills.Loader
	PromptCommandLoader promptcommands.Loader
	SubagentLoader      subagent.Loader
	SubagentToolFactory subagent.ParentToolFactory
	PeerToolFactory     peer.ToolFactory
	SessionToolFactory  sessiontool.ToolFactory
	VideoStore          attachment.Store
	VideoFiles          *workspace.Service
	AttachmentStore     attachment.Store
	PresentImageEnabled func(SessionRecord) bool
	InspectImageEnabled func(SessionRecord) bool
	// AttachmentProtected lists the directories save_attachment refuses to
	// write within, such as the Kit home. It applies with AttachmentStore.
	AttachmentProtected []string
	// MCPLoader and MCPLauncher must be configured together and only for
	// session-owning builders. A child builder omits them and borrows its owner's
	// namespaces instead of starting duplicate server processes.
	MCPLoader   MCPConfigLoader
	MCPLauncher MCPLauncher
	// MCPCodeMode reports the mcp.codeMode setting when a bundle is built.
	// When it is on and the session has MCP namespaces, the bundle offers
	// the codemode tool. Nil means off.
	MCPCodeMode func() bool
}

// MCPConfigLoader resolves the MCP servers applicable to one session cwd.
type MCPConfigLoader interface {
	Load(context.Context, string) (mcpconfig.Result, error)
}

// MCPLauncher projects validated servers into agent-core namespaces.
type MCPLauncher interface {
	Servers(string, []mcpconfig.Server) ([]mcp.Server, error)
	OAuthSaved(context.Context, string, string) (bool, error)
}

type defaultRuntimeBundleBuilder struct {
	composer            *systemprompt.Composer
	context             *systemprompt.ContextBuilder
	registry            *skills.Registry
	skillLoader         skills.Loader
	promptCommandLoader promptcommands.Loader
	subagentLoader      subagent.Loader
	subagentToolFactory subagent.ParentToolFactory
	peerToolFactory     peer.ToolFactory
	sessionToolFactory  sessiontool.ToolFactory
	videoStore          attachment.Store
	videoFiles          *workspace.Service
	attachmentStore     attachment.Store
	presentImageEnabled func(SessionRecord) bool
	inspectImageEnabled func(SessionRecord) bool
	attachmentProtected []string
	mcpLoader           MCPConfigLoader
	mcpLauncher         MCPLauncher
	mcpCodeMode         func() bool
}

// NewRuntimeBundleBuilder constructs Kit's standard atomic prompt/tool builder.
// Each Build obtains one registry snapshot, then derives both its catalog and
// activation tool from that same snapshot.
func NewRuntimeBundleBuilder(options RuntimeBundleOptions) (RuntimeBundleBuilder, error) {
	if (options.Registry == nil) == (options.SkillLoader == nil) {
		return nil, errors.New("session requires exactly one fixed skill registry or skill loader")
	}
	if (options.SubagentLoader == nil) != (options.SubagentToolFactory == nil) {
		return nil, errors.New("session subagent loader and tool factory must be configured together")
	}
	if options.AttachmentStore == nil && (options.PresentImageEnabled != nil || options.InspectImageEnabled != nil) ||
		options.AttachmentStore != nil && (options.PresentImageEnabled == nil || options.InspectImageEnabled == nil) {
		return nil, errors.New("session attachment store and image capability gates must be configured together")
	}
	if (options.MCPLoader == nil) != (options.MCPLauncher == nil) {
		return nil, errors.New("session MCP loader and launcher must be configured together")
	}
	composer, err := systemprompt.New(options.Core)
	if err != nil {
		return nil, err
	}
	builder := &defaultRuntimeBundleBuilder{
		composer: composer, registry: options.Registry, skillLoader: options.SkillLoader,
		promptCommandLoader: options.PromptCommandLoader,
		subagentLoader:      options.SubagentLoader, subagentToolFactory: options.SubagentToolFactory,
		peerToolFactory:    options.PeerToolFactory,
		sessionToolFactory: options.SessionToolFactory,
		attachmentStore:    options.AttachmentStore,
		videoStore:         options.VideoStore, videoFiles: options.VideoFiles,
		presentImageEnabled: options.PresentImageEnabled,
		inspectImageEnabled: options.InspectImageEnabled,
		attachmentProtected: append([]string(nil), options.AttachmentProtected...),
		mcpLoader:           options.MCPLoader,
		mcpLauncher:         options.MCPLauncher,
		mcpCodeMode:         options.MCPCodeMode,
	}
	if options.Context != nil {
		builder.context, err = systemprompt.NewContextBuilder(composer, *options.Context)
		if err != nil {
			return nil, err
		}
	}
	return builder, nil
}

func (b *defaultRuntimeBundleBuilder) Build(ctx context.Context, record SessionRecord, currentCWD codingtools.CWDProvider) (RuntimeBundle, error) {
	if currentCWD == nil {
		cwd := filepath.Clean(record.CWD)
		currentCWD = func() string { return cwd }
	}
	registry := b.registry
	var discoveryDiagnostics []systemprompt.Diagnostic
	// A session outlives its working directory: when the cwd is unavailable,
	// only project discovery is skipped and the session stays usable.
	cwdProblem := directoryProblem(record.CWD)
	projectUnavailable := cwdProblem != ""
	if projectUnavailable {
		discoveryDiagnostics = append(discoveryDiagnostics, systemprompt.Diagnostic{
			Severity: systemprompt.DiagnosticWarning, Code: "session.cwd_unavailable",
			Message: "The session's working directory " + cwdProblem + ", so project skills, context, prompt commands, agents, and MCP servers were not loaded",
			Source:  systemprompt.Source{ID: "session-cwd", Path: filepath.Clean(record.CWD)},
		})
	}
	if b.skillLoader != nil {
		loaded, err := b.skillLoader.Load(ctx, record.CWD)
		if err != nil {
			return RuntimeBundle{}, err
		}
		registry = loaded.Registry
		discoveryDiagnostics = append(discoveryDiagnostics, loaded.Diagnostics...)
	}
	catalog, err := registry.CatalogSection()
	if err != nil {
		return RuntimeBundle{}, err
	}
	catalog.Diagnostics = append(catalog.Diagnostics, discoveryDiagnostics...)
	sections := []systemprompt.Section{catalog}
	if record.ParentSessionID != "" {
		sections = append(sections, systemprompt.StaticSection("session-lineage", systemprompt.SectionFeature,
			"This session's parent session ID is "+record.ParentSessionID+". This session has independent state."))
	}
	var subagents subagent.LoadResult
	if record.Persistent && b.subagentLoader != nil {
		subagents, err = b.subagentLoader.Load(ctx, record.CWD)
		if err != nil {
			return RuntimeBundle{}, err
		}
		subagentCatalog, catalogErr := subagents.Catalog.CatalogSection()
		if catalogErr != nil {
			return RuntimeBundle{}, catalogErr
		}
		sections = append(sections, subagentCatalog)
	}
	request := systemprompt.Request{SessionID: record.ID, CWD: record.CWD}
	var result systemprompt.Result
	if b.context == nil {
		result, err = b.composer.BuildWith(ctx, request, sections...)
	} else {
		result, err = b.context.BuildWith(ctx, request, sections...)
	}
	if err != nil {
		return RuntimeBundle{}, err
	}
	if strings.TrimSpace(result.Prompt) == "" {
		return RuntimeBundle{}, errors.New("session prompt builder returned an empty prompt")
	}
	commands, err := promptcommands.NewRegistry()
	if err != nil {
		return RuntimeBundle{}, err
	}
	if b.promptCommandLoader != nil {
		commands, err = b.promptCommandLoader.Load(ctx, record.CWD)
		if err != nil {
			return RuntimeBundle{}, err
		}
	}
	tools := codingtools.NewSession(record.ID, currentCWD)
	if b.attachmentStore != nil && b.presentImageEnabled(record) {
		tool, toolErr := showimage.New(showimage.Options{SessionID: record.ID, CWD: showimage.CWDProvider(currentCWD), Store: b.attachmentStore})
		if toolErr != nil {
			return RuntimeBundle{}, toolErr
		}
		tools = append(tools, tool)
	}
	if b.videoStore != nil && b.videoFiles != nil {
		tool, toolErr := showVideoTool(record.ID, currentCWD, b.videoStore, b.videoFiles)
		if toolErr != nil {
			return RuntimeBundle{}, toolErr
		}
		tools = append(tools, tool)
	}
	if b.attachmentStore != nil && b.inspectImageEnabled(record) {
		tool, toolErr := inspectimage.New(inspectimage.Options{SessionID: record.ID, CWD: inspectimage.CWDProvider(currentCWD), Store: b.attachmentStore})
		if toolErr != nil {
			return RuntimeBundle{}, toolErr
		}
		tools = append(tools, tool)
	}
	if b.attachmentStore != nil {
		tool, toolErr := saveattachment.New(saveattachment.Options{
			SessionID: record.ID, CWD: saveattachment.CWDProvider(currentCWD),
			Store: b.attachmentStore, Protected: b.attachmentProtected,
		})
		if toolErr != nil {
			return RuntimeBundle{}, toolErr
		}
		tools = append(tools, tool)
	}
	offering := registry.NewOffering()
	tools = append(tools, offering.ActivateTool())
	if record.Persistent && b.subagentLoader != nil {
		tool, toolErr := b.subagentToolFactory.Tool(record.ID, subagents.Catalog)
		if toolErr != nil {
			return RuntimeBundle{}, toolErr
		}
		tools = append(tools, tool)
	}
	if record.Persistent {
		if b.peerToolFactory != nil {
			tool, toolErr := b.peerToolFactory.Tool(record.ID)
			if toolErr != nil {
				return RuntimeBundle{}, toolErr
			}
			tools = append(tools, tool)
		}
		if b.sessionToolFactory != nil && record.ParentSessionID == "" {
			sessionTools, toolErr := b.sessionToolFactory.Tools(record.ID)
			if toolErr != nil {
				return RuntimeBundle{}, toolErr
			}
			tools = append(tools, sessionTools...)
		}
	}
	manager, mcpServers, mcpWarnings, diagnostics, err := b.buildMCP(ctx, record.CWD)
	if err != nil {
		return RuntimeBundle{}, err
	}
	var mcpRun droids.AnyTool
	if manager != nil {
		tools = append(tools, manager.Tools()...)
		if b.mcpCodeMode != nil && b.mcpCodeMode() {
			if candidate := codemode.New(manager, codemode.DefaultLimits()); candidate != nil {
				if toolNamed(tools, candidate.Name()) {
					diagnostics = append(diagnostics, systemprompt.Diagnostic{
						Severity: systemprompt.DiagnosticWarning,
						Code:     "mcp.codemode_name_conflict",
						Message:  fmt.Sprintf("An MCP server tool is named %q, so code mode is not offered", candidate.Name()),
					})
				} else {
					mcpRun = candidate
					tools = append(tools, mcpRun)
				}
			}
		}
	}
	return RuntimeBundle{
		Prompt: systemprompt.Result{
			Prompt:      result.Prompt,
			Sources:     append([]systemprompt.Source(nil), result.Sources...),
			Diagnostics: append(append([]systemprompt.Diagnostic(nil), result.Diagnostics...), diagnostics...),
		},
		Tools: tools, PromptCommands: commands, Subagents: subagents, Skills: offering, MCP: manager, MCPRun: mcpRun,
		MCPServers: mcpServers, MCPWarnings: mcpWarnings, ProjectUnavailable: projectUnavailable,
	}, nil
}

// existingDirectory reports whether path currently names a directory.
func existingDirectory(path string) bool {
	return directoryProblem(path) == ""
}

// directoryProblem describes why path is not a usable directory, or returns
// empty when it is one.
func directoryProblem(path string) string {
	info, err := os.Stat(path)
	switch {
	case err == nil && info.IsDir():
		return ""
	case err == nil:
		return "is not a directory"
	case errors.Is(err, fs.ErrNotExist):
		return "does not exist"
	case errors.Is(err, fs.ErrPermission):
		return "is not accessible"
	default:
		return "could not be inspected (" + err.Error() + ")"
	}
}

// buildMCP resolves configured MCP servers for one session cwd. Configuration
// problems are reported as prompt diagnostics rather than failing the session,
// so one malformed file cannot make a session unusable.
func (b *defaultRuntimeBundleBuilder) buildMCP(ctx context.Context, cwd string) (*mcp.Manager, []MCPServerInfo, []string, []systemprompt.Diagnostic, error) {
	if b.mcpLoader == nil || b.mcpLauncher == nil {
		return nil, nil, nil, nil, nil
	}
	resolved, err := b.mcpLoader.Load(ctx, cwd)
	if err != nil {
		return nil, nil, nil, nil, fmt.Errorf("load MCP configuration: %w", err)
	}
	servers := make([]MCPServerInfo, 0, len(resolved.Servers))
	for _, server := range resolved.Servers {
		managedOAuth := server.Auth != nil && server.Auth.Kind == mcpconfig.AuthOAuth
		var saved func(context.Context) (bool, error)
		if managedOAuth {
			name, endpoint := server.Name, server.URL
			saved = func(statusCtx context.Context) (bool, error) {
				return b.mcpLauncher.OAuthSaved(statusCtx, name, endpoint)
			}
		}
		servers = append(servers, MCPServerInfo{Name: server.Name, Description: server.Description,
			Source: string(server.Source), Path: server.Path, Transport: string(server.Transport), Disabled: server.Disabled,
			ManagedOAuth: managedOAuth, OAuthSaved: saved})
	}
	diagnostics := make([]systemprompt.Diagnostic, 0, len(resolved.Diagnostics))
	warnings := make([]string, 0, len(resolved.Diagnostics))
	for _, diagnostic := range resolved.Diagnostics {
		warnings = append(warnings, safeMCPDiagnostic(diagnostic))
		diagnostics = append(diagnostics, mcpDiagnostic(diagnostic.Error(), diagnostic.Path))
	}
	enabled := resolved.Enabled()
	if len(enabled) == 0 {
		return nil, servers, warnings, diagnostics, nil
	}
	launched, err := b.mcpLauncher.Servers(cwd, enabled)
	if err != nil {
		return nil, servers, append(warnings, "MCP server setup failed."), append(diagnostics, mcpDiagnostic(err.Error(), "")), nil
	}
	manager, err := mcp.NewManager(launched...)
	if err != nil {
		return nil, servers, append(warnings, "MCP server setup failed."), append(diagnostics, mcpDiagnostic(err.Error(), "")), nil
	}
	return manager, servers, warnings, diagnostics, nil
}

// mcpSectionID attributes MCP diagnostics, which no composed prompt section
// carries, to the MCP feature.
const mcpSectionID = "kit.mcp"

// mcpDiagnostic reports an MCP configuration or setup problem. MCP
// diagnostics join the prompt's after composition, so each needs a complete
// source here: the configuration file when path names one, otherwise the MCP
// feature itself.
func mcpDiagnostic(message, path string) systemprompt.Diagnostic {
	message = strings.TrimSpace(boundedReloadWarning(message))
	if message == "" {
		message = "MCP configuration is invalid"
	}
	source := systemprompt.Source{SectionID: mcpSectionID, ID: mcpSectionID, Kind: systemprompt.SectionFeature}
	if path != "" && filepath.IsAbs(path) {
		digest := sha256.Sum256([]byte(path))
		source.ID = "mcp-config:" + hex.EncodeToString(digest[:])
		source.Path = path
	}
	return systemprompt.Diagnostic{
		Severity: systemprompt.DiagnosticWarning, Code: "mcp.configuration", Message: message, Source: source,
	}
}

func safeMCPDiagnostic(diagnostic mcpconfig.Diagnostic) string {
	location := diagnostic.Path
	if location == "" {
		location = string(diagnostic.Source)
	}
	if diagnostic.Server != "" && diagnostic.Field != "" {
		return fmt.Sprintf("%s: server %q has invalid %s configuration", location, diagnostic.Server, diagnostic.Field)
	}
	if diagnostic.Server != "" {
		return fmt.Sprintf("%s: server %q has invalid configuration", location, diagnostic.Server)
	}
	return location + ": invalid MCP configuration"
}

// SubagentDefinitions returns the immutable definition snapshot applied to a
// session runtime. It lazily loads an absent runtime without rebuilding one.
func (m *Manager) SubagentDefinitions(ctx context.Context, sessionID string) (subagent.LoadResult, error) {
	if err := m.beginOperation(); err != nil {
		return subagent.LoadResult{}, err
	}
	defer m.ops.Done()
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return subagent.LoadResult{}, err
	}
	loaded.mu.Lock()
	defer loaded.mu.Unlock()
	return loaded.pluginContributions.snapshot(), nil
}

// PromptMetadata is the provenance and non-fatal diagnostics for the prompt
// currently applied to one loaded runtime.
type PromptMetadata struct {
	Sources     []systemprompt.Source
	Diagnostics []systemprompt.Diagnostic
}

// PromptMetadata returns a copy of the prompt metadata applied to a session's
// authoritative runtime. It lazily loads an absent runtime but never rebuilds
// an already loaded one.
func (m *Manager) PromptMetadata(ctx context.Context, sessionID string) (PromptMetadata, error) {
	if err := m.beginOperation(); err != nil {
		return PromptMetadata{}, err
	}
	defer m.ops.Done()
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return PromptMetadata{}, err
	}
	loaded.mu.Lock()
	defer loaded.mu.Unlock()
	return promptMetadata(loaded), nil
}

func nilRuntimeBundleBuilder(builder RuntimeBundleBuilder) bool {
	if builder == nil {
		return true
	}
	value := reflect.ValueOf(builder)
	switch value.Kind() {
	case reflect.Chan, reflect.Func, reflect.Interface, reflect.Map, reflect.Pointer, reflect.Slice:
		return value.IsNil()
	default:
		return false
	}
}

// toolNamed reports whether tools already contains one named name.
func toolNamed(tools []droids.AnyTool, name string) bool {
	for _, tool := range tools {
		if tool.Name() == name {
			return true
		}
	}
	return false
}
