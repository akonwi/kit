// Package session owns Kit's session registry and live droid harnesses.
package session

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/sqlitestore"
	kitannotation "github.com/akonwi/kit/internal/annotation"
	"github.com/akonwi/kit/internal/attachment"
	"github.com/akonwi/kit/internal/bgtask"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/mcpruntime"
	"github.com/akonwi/kit/internal/modelimage"
	"github.com/akonwi/kit/internal/scratchpad"
	"github.com/akonwi/kit/internal/subagent"
)

const (
	maxPromptTextBytes           = 128 << 10
	maxPromptAttachments         = 8
	maxPromptAttachmentBytes     = 20 << 20
	maxPromptTextAttachmentBytes = 1 << 20
	maxFollowUps                 = 64
	maxFollowUpTextBytes         = 1024
)

var (
	ErrBusy                        = errors.New("session already has an active parent run")
	ErrReloadBusy                  = errors.New("session cannot be reloaded while work is active")
	ErrConfigureBusy               = errors.New("session cannot be configured while work is active")
	ErrCompactionFailed            = errors.New("context compaction failed")
	ErrDeleteBusy                  = errors.New("session cannot be deleted while work is active")
	ErrClosed                      = errors.New("session manager is closed")
	ErrInvalidInput                = errors.New("invalid session input")
	ErrRunNotAbortable             = errors.New("run is not abortable")
	ErrBashBusy                    = errors.New("bash execution is busy")
	ErrBashNotAbortable            = errors.New("bash execution is not abortable")
	ErrDroidStoreMissing           = errors.New("initialized session droid store is missing")
	ErrNotTemporary                = errors.New("session is not temporary")
	ErrTemporary                   = errors.New("temporary session requires disposal")
	ErrSessionHasChildren          = errors.New("session has child sessions")
	ErrTranscriptCursorUnavailable = errors.New("transcript cursor is unavailable")
)

// ErrModelUnavailable reports a saved session model identity the provider
// catalog no longer serves. When no placeholder can be built for it, it is
// reported alongside ErrInvalidInput.
var ErrModelUnavailable = errors.New("session model is unavailable")

// CreateInput contains metadata for a new persisted or temporary session.
type CreateInput struct {
	ID              string
	CWD             string
	Name            string
	Model           string
	ThinkingLevel   string
	Temporary       bool
	ParentSessionID string
}

// ForkInput identifies the linked child created from a persistent session.
type ForkInput struct {
	Name string
	// Prompt, when present, is admitted as the child's first turn as part of
	// the fork. It may carry text and source attachments but not annotations.
	Prompt *PromptInput
}

// ForkResult is the published child and its exact semantic fork point.
type ForkResult struct {
	Session SessionRecord
	Point   droids.ForkPoint
	// FirstTurnErr reports why a requested first prompt did not start. The
	// fork itself succeeded.
	FirstTurnErr error
}

// RunReservation identifies a durably admitted droid turn.
type RunReservation struct {
	SessionID string
	TurnID    string
	RunID     string
}

// ProviderErrorKind is Kit's protocol-facing provider failure class.
type ProviderErrorKind string

const (
	ProviderErrorAuthentication ProviderErrorKind = "authentication"
	ProviderErrorEntitlement    ProviderErrorKind = "entitlement"
	ProviderErrorUsageLimit     ProviderErrorKind = "usage_limit"
	ProviderErrorRateLimit      ProviderErrorKind = "rate_limit"
	ProviderErrorTransport      ProviderErrorKind = "transport"
	ProviderErrorProtocol       ProviderErrorKind = "protocol"
)

// mcpCloseDeadline bounds graceful MCP shutdown during runtime teardown. A
// remote server that never answers the shutdown handshake must not stall the
// session; supervised server processes still end with the runtime lifetime.
const mcpCloseDeadline = 5 * time.Second

// CompactionFailureReason is Kit's protocol-facing classification of a failed
// context compaction. It carries no provider text or conversation content.
type CompactionFailureReason string

const (
	CompactionFailureSummaryTruncated CompactionFailureReason = "summary_truncated"
	CompactionFailureSummaryInvalid   CompactionFailureReason = "summary_invalid"
	CompactionFailurePolicyStop       CompactionFailureReason = "policy_stop"
	CompactionFailureProviderError    CompactionFailureReason = "provider_error"
	CompactionFailureNotAdaptable     CompactionFailureReason = "not_adaptable"
	CompactionFailureCanceled         CompactionFailureReason = "canceled"
	CompactionFailureConflict         CompactionFailureReason = "conflict"
	CompactionFailureInternal         CompactionFailureReason = "internal_error"
)

// Valid reports whether reason is declared.
func (reason CompactionFailureReason) Valid() bool {
	switch reason {
	case CompactionFailureSummaryTruncated, CompactionFailureSummaryInvalid, CompactionFailurePolicyStop,
		CompactionFailureProviderError, CompactionFailureNotAdaptable, CompactionFailureCanceled,
		CompactionFailureConflict, CompactionFailureInternal:
		return true
	}
	return false
}

// projectCompactionFailure maps a droids reason onto Kit's vocabulary. A
// reason Kit does not declare is an internal failure.
func projectCompactionFailure(reason droids.CompactionFailureReason) CompactionFailureReason {
	if projected := CompactionFailureReason(reason); projected.Valid() {
		return projected
	}
	return CompactionFailureInternal
}

// compactionFailureReason classifies err, returned by a droid compaction.
func compactionFailureReason(err error) CompactionFailureReason {
	reason, _ := droids.CompactionFailureOf(err)
	return projectCompactionFailure(reason)
}

// turnCompactionFailure is the reason a turn failed for compaction, if it
// did. A failure recorded before reasons existed has none.
func turnCompactionFailure(failure *droids.DroidError) CompactionFailureReason {
	if failure == nil || failure.Kind != droids.DroidErrorCompaction || !failure.CompactionFailure.Valid() {
		return ""
	}
	return projectCompactionFailure(failure.CompactionFailure)
}

// PromptResult is the terminal projection of one droid turn.
type PromptResult struct {
	SessionID    string
	TurnID       string
	RunID        string
	Text         string
	StopReason   string
	ErrorKind    ProviderErrorKind
	ErrorMessage string
	// CompactionFailure is set on a turn that failed because its context
	// could not be compacted.
	CompactionFailure CompactionFailureReason
	Status            RunStatus
}

// When locks must nest, acquire them in this order: runtime transitionMu,
// admissionMu, runtime mu, workspace mutationMu, event-log mu, bashMu, then
// Manager.mu. The deletion log's mu is a leaf taken after any of them.
// Registry lookups should otherwise release Manager.mu before touching a runtime.
type Manager struct {
	store                 Repository
	bashHistoryRepository BashHistoryRepository
	scratchpads           scratchpad.Repository
	providers             droids.Providers
	bundleBuilder         RuntimeBundleBuilder
	pluginFactory         PluginHostFactory
	pluginSubagents       PluginSubagentCatalogRegistry
	pluginContext         context.Context
	cancelPlugins         context.CancelFunc
	modelContextWindow    func(string) int
	compactionModel       func() string
	alarmTools            []droids.AnyTool
	mcpResourceReactions  func() bool
	autoName              bool
	attachments           attachment.Store
	videos                attachment.Store
	annotations           *kitannotation.Service
	mailbox               subagent.Repository
	// boundaryDeliveries counts the peer messages being delivered to or from
	// each session, and the task outcomes being delivered to it, which can't
	// be deleted meanwhile.
	boundaryDeliveries    map[string]int
	subagentOwnerDeletion interface {
		BeginOwnerDeletion(string) error
		EndOwnerDeletion(string)
		ForgetOwnerConversations([]subagent.ConversationID) error
	}
	droidDirectory  string
	temporaryDroids bool
	bashContext     context.Context
	cancelBash      context.CancelCauseFunc
	mailboxContext  context.Context
	cancelMailbox   context.CancelFunc

	// deletions announces removed persisted sessions to server-scoped
	// subscribers (ADR 0089). Its lock is a leaf.
	deletions *deletionLog

	mu                sync.Mutex
	catalog           *catalogLog // guarded by mu
	scratchpadMu      sync.RWMutex
	metadataGates     map[string]*sync.Mutex
	sessionOperations map[string]int
	runtimes          map[string]*runtime
	loading           map[string]*runtimeLoad
	deleting          map[string]bool
	creating          map[string]*sessionCreation
	temporary         map[string]SessionRecord
	disposals         map[string]*temporaryDisposal
	disposedTemporary map[string]struct{}
	disposedOrder     []string
	closed            bool
	shutdownDone      chan struct{}
	shutdownErr       error
	runs              sync.WaitGroup
	loads             sync.WaitGroup
	ops               sync.WaitGroup
	admissions        sync.WaitGroup
	cleanups          sync.WaitGroup
	mailboxWorkers    map[string]*mailboxReactionWorker
	mailboxSlots      chan struct{}
	mailboxStarted    bool
	// reactionWakers holds the sessions whose pending reactions a worker is
	// making sure a turn reads.
	reactionWakers map[string]*mailboxReactionWorker

	// stopping refuses new work once StopIfIdle found the server idle.
	stopping bool
	// workEpoch changes whenever an admission begins or ends, a turn
	// starts, or a transition begins, so StopIfIdle can tell that work
	// started while it counted.
	workEpoch uint64
	// admitting counts the admissions in progress.
	admitting int
	// transitioning counts the configurations, compactions, and reloads in
	// progress by session.
	transitioning map[string]int

	// resourceUpdates counts MCP resource updates being recorded; none
	// starts once resourceUpdatesClosed is set during shutdown.
	resourceUpdatesMu     sync.Mutex
	resourceUpdatesClosed bool
	resourceUpdates       sync.WaitGroup
	resourceUpdatesActive int
	// follows tracks the goroutines that follow turns droids start from their
	// queues; followClosed stops new ones once shutdown has closed the droids.
	followMu     sync.Mutex
	followClosed bool
	follows      sync.WaitGroup

	// bashMu guards the bash maps below. A runtime's mu or event-log mu may be
	// held while taking it (a snapshot takes the event log, then bashMu), but
	// neither may be taken while holding it. Bash events are therefore
	// appended after bashMu is released, under the runtime's mu.
	bashMu           sync.Mutex
	bashActive       map[string]*activeBashExecution
	bashHistory      map[string]map[string]BashExecution
	bashNextSequence map[string]int64
	bashSlots        chan struct{}
	bashRuns         sync.WaitGroup

	// tasks persists background tasks (ADR 0091); nil when the store has
	// none, and background tasks are then unavailable.
	tasks             bgtask.Repository
	taskLogDirectory  string
	temporaryTaskLogs bool
	taskContext       context.Context
	cancelTaskRuns    context.CancelCauseFunc
	// taskMu guards the task maps below. It is a leaf: nothing else is
	// acquired while holding it.
	taskMu sync.Mutex
	// runningTasks holds the tasks whose processes run, by task ID.
	runningTasks map[string]*runningTask
	// taskSessionsClosed holds the sessions whose deletion cancels their
	// tasks, which start no more.
	taskSessionsClosed map[string]bool
	// taskStarts counts the starts in progress of each session, and
	// taskStartsIdle holds a channel that closes when a session's count
	// reaches zero, for a deletion waiting on it.
	taskStarts     map[string]int
	taskStartsIdle map[string]chan struct{}
	// taskSettleErr records the tasks whose terminal state couldn't be
	// stored; shutdown reports it.
	taskSettleErr error
	taskRuns      sync.WaitGroup
}

type mailboxReactionWorker struct {
	dirty bool
}

type runtimeLoad struct {
	pluginName *string // Latest rename accepted while this runtime is loading.
	done       chan struct{}
	runtime    *runtime
	err        error
}

type sessionCreation struct {
	temporary bool
	done      chan struct{}
}

type temporaryDisposal struct {
	done chan struct{}
	err  error
}

type runtime struct {
	// sessionID identifies the session the runtime serves.
	sessionID    string
	closeMu      sync.Mutex
	closeStarted bool
	closeDone    chan struct{}
	closeErr     error
	cleanupOwner *sync.WaitGroup

	pluginToolState     pluginToolState
	pluginContributions pluginContributionState
	// clientTools shares client-hosted plugin tools with subagents.
	clientTools clientToolFeed
	// pluginImages stores the images plugin tools return.
	pluginImages               pluginImageStore
	interception               *pluginInterceptorBridge
	turnEvents                 *pluginTurnEventBridge
	plugins                    PluginHost
	closePluginSubagentCatalog func()
	pluginNotifications        pluginNotificationHub
	// viewReveals relays reveals to the session's view clients (ADR 0068).
	viewReveals viewRevealHub
	// pluginStatus feeds the session's status to its plugin host; nil
	// without one.
	pluginStatus              *pluginStatusFeed
	pullRequestInformerCancel context.CancelFunc
	pullRequestInformerSource PullRequestStatusSubscription
	pullRequestInformerDone   chan struct{}
	droid                     *droids.Droid
	model                     droids.Model
	store                     droids.Store
	closeStore                func() error
	bundle                    RuntimeBundle
	workspace                 *workspaceScope
	events                    *eventLog
	eventCursor               droids.EventSequence
	eventChanged              chan struct{}

	subagentEventMu       sync.Mutex
	subagentEventPending  *NewEvent
	subagentEventDraining bool

	// Lock order is transitionMu, admissionMu, then mu, workspace.mutationMu,
	// and the event-log mutex. Manager.mu is never held while acquiring them.
	// admissionMu remains held for a complete parent turn. mu protects the current droid and
	// immutable bundle snapshot together with run bookkeeping. transitionMu is
	// shared only by operations that keep the current droid in place and may
	// overlap: explicit compaction and forks.
	transitionMu      sync.RWMutex
	admissionMu       admissionLock
	mu                sync.Mutex
	activeRun         string
	resourceReactions resourceReactionState
	// reactionsPending reports that the droid may hold reactions no turn
	// has read yet; a wake worker clears it once none is pending. It is
	// written under mu and read without it, so hooks that run while other
	// operations try for mu don't contend for it.
	reactionsPending atomic.Bool
	// published is set, under Manager.mu, once the runtime serves its
	// session.
	published atomic.Bool
	// pullRequestReaction is the latest actionable pull-request boundary,
	// written under mu, that a wake worker starts a turn for while it is
	// pending and still holds. It isn't kept across a restart.
	pullRequestReaction *pendingPullRequestReaction
	// taskOutcomesPending reports that the session may have settled
	// background tasks whose outcomes its droid doesn't hold yet. It is set
	// when a task settles or the runtime loads with such tasks, and a wake
	// worker clears it once it has delivered them.
	taskOutcomesPending   atomic.Bool
	autoNameRunning       bool
	autoNameAgain         bool
	autoNameSettled       bool
	runs                  map[string]*liveRun
	recovery              *droids.ExecutionSnapshot
	configurationWarnings []string
	// followUps projects the droid's queue for clients. It changes, under
	// mu, whenever Kit changes the queue or follows a turn the queue started.
	followUps    FollowUpQueue
	queueBlocked bool
	// queuedFollowUps are the composer forms of the droid's queued prompts, in
	// order, kept until a prompt is withdrawn, promoted, or its turn is followed.
	queuedFollowUps []queuedFollowUpEntry
	// queueTurns hands Kit the turns the droid starts.
	queueTurns *queueTurnFeed
	// announcedCompactions are the latest compactions outside a turn that
	// succeeded and were announced to attached clients.
	announcedCompactions []string
	interactions         *sessionInteractions
}

// admissionLock is the mutex whose holder may start a session's turn, or
// follow a turn the droid's queue started. Unlock must not be called while
// holding Manager.mu.
type admissionLock struct {
	mu sync.Mutex
}

func (l *admissionLock) Lock()         { l.mu.Lock() }
func (l *admissionLock) TryLock() bool { return l.mu.TryLock() }
func (l *admissionLock) Unlock()       { l.mu.Unlock() }

func (r *runtime) signalEventChangedLocked() {
	close(r.eventChanged)
	r.eventChanged = make(chan struct{})
}

// PromptInput is one ordered prompt with optional durable attachments.
type PromptInput struct {
	DeclineInteractionID string
	promptCommand        *promptCommandInvocation
	Text                 string
	AttachmentIDs        []string
	AnnotationIDs        []uint64
}

// promptCommandInvocation records the prompt command whose expansion is a
// prompt's Text. It is immutable once constructed.
type promptCommandInvocation struct {
	name      string
	arguments string
	source    string
}

// text is the invocation as the user would type it: "/<name> <arguments>".
func (invocation *promptCommandInvocation) text() string {
	text := "/" + invocation.name
	if arguments := strings.TrimSpace(invocation.arguments); arguments != "" {
		text += " " + arguments
	}
	return text
}

// expandPromptCommand expands one command from a runtime's immutable snapshot.
// The caller holds loaded.mu.
func expandPromptCommand(loaded *runtime, name, args string) (PromptInput, error) {
	if loaded.bundle.PromptCommands == nil {
		return PromptInput{}, fmt.Errorf("prompt command %q: %w", name, ErrNotFound)
	}
	command, ok := loaded.bundle.PromptCommands.Lookup(name)
	if !ok {
		return PromptInput{}, fmt.Errorf("prompt command %q: %w", name, ErrNotFound)
	}
	expanded, err := command.Expand(args)
	if err != nil {
		return PromptInput{}, fmt.Errorf("%w: expand prompt command %q: %v", ErrInvalidInput, name, err)
	}
	return PromptInput{Text: expanded, promptCommand: &promptCommandInvocation{name: command.Name, arguments: args, source: string(command.Source)}}, nil
}

// FollowUpQueue is the renderer-safe state of one session's deferred prompts.
type FollowUpQueue struct {
	Count         int
	Previews      []string
	AnnotationIDs []uint64
	// AdmissionFailure explains why the first queued prompt could not start.
	AdmissionFailure string
}

// PromptSubmission reports whether a prompt started immediately or was queued.
type PromptSubmission struct {
	Steered     bool
	Reservation RunReservation
	Queued      bool
	Queue       FollowUpQueue
}

// FollowUpRestore contains every atomically drained follow-up in queue order.
type FollowUpRestore struct {
	Messages []PromptInput
	Queue    FollowUpQueue
}

// FollowUpPromotion reports how many queued messages became steering.
type FollowUpPromotion struct {
	Promoted int
	Queue    FollowUpQueue
}

type liveRun struct {
	record         RunProjection
	result         PromptResult
	done           chan struct{}
	completeStream bool
	autonomous     bool
}

type ManagerOption func(*managerOptions) error
type managerOptions struct {
	pluginFactory        PluginHostFactory
	pluginSubagents      PluginSubagentCatalogRegistry
	droidDirectory       string
	attachments          attachment.Store
	videos               attachment.Store
	annotations          *kitannotation.Service
	modelContextWindow   func(string) int
	compactionModel      func() string
	alarmTools           []droids.AnyTool
	mcpResourceReactions func() bool
	autoName             bool
	taskLogDirectory     string
}

// WithMCPResourceReactions supplies the server's current resource reaction
// setting. Without a resolver, resource reactions are enabled.
func WithMCPResourceReactions(enabled func() bool) ManagerOption {
	return func(options *managerOptions) error {
		options.mcpResourceReactions = enabled
		return nil
	}
}

// WithAutomaticNaming names an unnamed session from a private in-memory fork
// after two successful user turns. Explicit names are left unchanged.
func WithAutomaticNaming() ManagerOption {
	return func(options *managerOptions) error {
		options.autoName = true
		return nil
	}
}

// WithPluginSubagentCatalogRegistry connects live applied definitions to the
// existing parent subagent tool.
func WithPluginSubagentCatalogRegistry(registry PluginSubagentCatalogRegistry) ManagerOption {
	return func(options *managerOptions) error {
		if registry == nil {
			return fmt.Errorf("plugin subagent catalog registry is required")
		}
		options.pluginSubagents = registry
		return nil
	}
}

// WithModelContextWindow supplies a context-window override for an exact model selector.
func WithModelContextWindow(resolve func(string) int) ManagerOption {
	return func(options *managerOptions) error {
		if resolve == nil {
			return fmt.Errorf("model context window resolver is required")
		}
		options.modelContextWindow = resolve
		return nil
	}
}

// WithCompactionModel supplies the optional exact model selector used to summarize compacted context.
// An empty selector preserves the active session model.
func WithCompactionModel(resolve func() string) ManagerOption {
	return func(options *managerOptions) error {
		if resolve == nil {
			return fmt.Errorf("compaction model resolver is required")
		}
		options.compactionModel = resolve
		return nil
	}
}

// WithAnnotationService supplies server-owned draft annotation resolution.
func WithAnnotationService(service *kitannotation.Service) ManagerOption {
	return func(options *managerOptions) error {
		if service == nil {
			return fmt.Errorf("annotation service is required")
		}
		options.annotations = service
		return nil
	}
}

func WithAttachmentStore(store attachment.Store) ManagerOption {
	return func(options *managerOptions) error {
		if store == nil {
			return fmt.Errorf("attachment store is required")
		}
		options.attachments = store
		return nil
	}
}

// WithVideoStore adds a separate store for display-only video attachments.
func WithVideoStore(store attachment.Store) ManagerOption {
	return func(options *managerOptions) error {
		if _, ok := store.(attachment.SessionForker); !ok {
			return fmt.Errorf("video store must support session forks")
		}
		options.videos = store
		return nil
	}
}

func WithDroidStoreDirectory(directory string) ManagerOption {
	return func(options *managerOptions) error {
		if strings.TrimSpace(directory) == "" {
			return fmt.Errorf("droid store directory is required")
		}
		absolute, err := filepath.Abs(directory)
		if err != nil {
			return fmt.Errorf("resolve droid store directory: %w", err)
		}
		options.droidDirectory = absolute
		return nil
	}
}

// WithTaskLogDirectory keeps background task logs in directory, one private
// subdirectory per session.
func WithTaskLogDirectory(directory string) ManagerOption {
	return func(options *managerOptions) error {
		if directory == "" {
			return fmt.Errorf("task log directory is required")
		}
		absolute, err := filepath.Abs(directory)
		if err != nil {
			return fmt.Errorf("resolve task log directory: %w", err)
		}
		options.taskLogDirectory = absolute
		return nil
	}
}

func NewManager(store Repository, providers droids.Providers, bundleBuilder RuntimeBundleBuilder, opts ...ManagerOption) (*Manager, error) {
	if store == nil {
		return nil, fmt.Errorf("session store is required")
	}
	if providers == nil {
		return nil, fmt.Errorf("droids providers are required")
	}
	if nilRuntimeBundleBuilder(bundleBuilder) {
		return nil, fmt.Errorf("runtime bundle builder is required")
	}
	options := managerOptions{}
	for _, apply := range opts {
		if apply != nil {
			if err := apply(&options); err != nil {
				return nil, err
			}
		}
	}
	temporary := false
	if options.droidDirectory == "" {
		if locator, ok := store.(interface{ DroidStoreDirectory() string }); ok {
			options.droidDirectory = locator.DroidStoreDirectory()
		}
	}
	if options.droidDirectory == "" {
		var err error
		options.droidDirectory, err = os.MkdirTemp("", "kit-droids-")
		if err != nil {
			return nil, fmt.Errorf("create temporary droid store directory: %w", err)
		}
		temporary = true
	}
	if err := os.MkdirAll(options.droidDirectory, 0o700); err != nil {
		return nil, fmt.Errorf("create droid store directory: %w", err)
	}
	bashContext, cancelBash := context.WithCancelCause(context.Background())
	taskContext, cancelTaskRuns := context.WithCancelCause(context.Background())
	mailboxContext, cancelMailbox := context.WithCancel(context.Background())
	pluginContext, cancelPlugins := context.WithCancel(context.Background())
	manager := &Manager{
		store: store, providers: providers, bundleBuilder: bundleBuilder, modelContextWindow: options.modelContextWindow, compactionModel: options.compactionModel, attachments: options.attachments, videos: options.videos, annotations: options.annotations, autoName: options.autoName,
		droidDirectory: options.droidDirectory, temporaryDroids: temporary,
		pluginFactory: options.pluginFactory, pluginSubagents: options.pluginSubagents, pluginContext: pluginContext, cancelPlugins: cancelPlugins,
		bashContext: bashContext, cancelBash: cancelBash,
		mailboxContext: mailboxContext, cancelMailbox: cancelMailbox, mcpResourceReactions: options.mcpResourceReactions, alarmTools: options.alarmTools,
		runtimes: make(map[string]*runtime), loading: make(map[string]*runtimeLoad), deleting: make(map[string]bool), creating: make(map[string]*sessionCreation), temporary: make(map[string]SessionRecord), disposals: make(map[string]*temporaryDisposal), disposedTemporary: make(map[string]struct{}),
		shutdownDone: make(chan struct{}), deletions: newDeletionLog(), mailboxWorkers: make(map[string]*mailboxReactionWorker), mailboxSlots: make(chan struct{}, maxConcurrentReactions),
		boundaryDeliveries: make(map[string]int), reactionWakers: make(map[string]*mailboxReactionWorker),
		bashActive: make(map[string]*activeBashExecution), bashHistory: make(map[string]map[string]BashExecution),
		bashNextSequence: make(map[string]int64),
		bashSlots:        make(chan struct{}, maxConcurrentDirectBash),
		taskContext:      taskContext, cancelTaskRuns: cancelTaskRuns,
		runningTasks: make(map[string]*runningTask), taskSessionsClosed: make(map[string]bool),
		taskStarts: make(map[string]int), taskStartsIdle: make(map[string]chan struct{}),
	}
	if tasks, ok := store.(bgtask.Repository); ok {
		manager.tasks = tasks
		manager.taskLogDirectory = options.taskLogDirectory
		if manager.taskLogDirectory == "" {
			directory, err := os.MkdirTemp("", "kit-tasks-")
			if err != nil {
				return nil, fmt.Errorf("create temporary task log directory: %w", err)
			}
			manager.taskLogDirectory, manager.temporaryTaskLogs = directory, true
		}
		if err := os.MkdirAll(filepath.Dir(manager.taskLogDirectory), 0o700); err != nil {
			return nil, fmt.Errorf("create task log directory: %w", err)
		}
		if err := privateDirectory(manager.taskLogDirectory); err != nil {
			return nil, err
		}
	}
	if history, ok := store.(BashHistoryRepository); ok {
		manager.bashHistoryRepository = history
	}
	if mailbox, ok := store.(subagent.Repository); ok {
		manager.mailbox = mailbox
	}
	if scratchpads, ok := store.(scratchpad.Repository); ok {
		manager.scratchpads = scratchpads
	}
	return manager, nil
}

// StartSubagentMailbox begins startup reconciliation and periodic delivery of
// durable child completions after daemon component wiring is complete.
func (m *Manager) StartSubagentMailbox() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return ErrClosed
	}
	if m.mailbox == nil {
		return nil
	}
	if m.mailboxStarted {
		return nil
	}
	m.mailboxStarted = true
	m.ops.Add(1)
	go m.scanPendingSubagentMailbox()
	return nil
}

// SetSubagentOwnerDeletion connects session deletion to the daemon-wide child supervisor.
// It must be called during composition before sessions accept work.
func (m *Manager) SetSubagentOwnerDeletion(deletion interface {
	BeginOwnerDeletion(string) error
	EndOwnerDeletion(string)
	ForgetOwnerConversations([]subagent.ConversationID) error
}) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed || len(m.runtimes) != 0 || len(m.loading) != 0 {
		return ErrBusy
	}
	m.subagentOwnerDeletion = deletion
	return nil
}

func (m *Manager) Create(ctx context.Context, input CreateInput) (SessionRecord, error) {
	if err := m.beginOperation(); err != nil {
		return SessionRecord{}, err
	}
	defer m.ops.Done()
	if !filepath.IsAbs(input.CWD) || !validWorkspacePath(input.CWD) {
		return SessionRecord{}, fmt.Errorf("%w: session cwd must be a safe bounded absolute path", ErrInvalidInput)
	}
	cwd := filepath.Clean(input.CWD)
	name := strings.TrimSpace(input.Name)
	if !validSessionName(name) {
		return SessionRecord{}, fmt.Errorf("%w: session name must be renderer-safe UTF-8 and at most 256 bytes", ErrInvalidInput)
	}
	info, err := os.Stat(cwd)
	if err != nil || !info.IsDir() {
		return SessionRecord{}, fmt.Errorf("%w: session cwd must be an existing directory", ErrInvalidInput)
	}
	model, ok := m.providers.Model(input.Model)
	if !ok {
		return SessionRecord{}, fmt.Errorf("%w: unknown model %q", ErrInvalidInput, input.Model)
	}
	var requestedThinking *string
	if input.ThinkingLevel != "" {
		requestedThinking = &input.ThinkingLevel
	}
	effectiveThinking, _, err := resolveConfigurationThinking(model, "", requestedThinking)
	if err != nil {
		return SessionRecord{}, fmt.Errorf("%w: %v", ErrInvalidInput, err)
	}
	input.ThinkingLevel = effectiveThinking
	id := input.ID
	clientSelectedID := id != ""
	if clientSelectedID {
		if !identifier.Valid(id, "session_") {
			return SessionRecord{}, fmt.Errorf("%w: invalid session id", ErrInvalidInput)
		}
	} else {
		var err error
		id, err = identifier.New("session_")
		if err != nil {
			return SessionRecord{}, err
		}
	}
	creation := &sessionCreation{temporary: input.Temporary, done: make(chan struct{})}
	m.mu.Lock()
	if m.creating[id] != nil {
		m.mu.Unlock()
		return SessionRecord{}, fmt.Errorf("%w: session id is already being created", ErrInvalidInput)
	}
	if _, disposed := m.disposedTemporary[id]; disposed {
		m.mu.Unlock()
		return SessionRecord{}, fmt.Errorf("%w: temporary session id was already disposed", ErrInvalidInput)
	}
	if m.deleting[id] {
		m.mu.Unlock()
		return SessionRecord{}, ErrDeleteBusy
	}
	if _, temporaryExists := m.temporary[id]; temporaryExists && !input.Temporary {
		m.mu.Unlock()
		return SessionRecord{}, fmt.Errorf("%w: session id is assigned to a temporary session", ErrInvalidInput)
	}
	m.creating[id] = creation
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		if m.creating[id] == creation {
			delete(m.creating, id)
		}
		close(creation.done)
		m.mu.Unlock()
	}()
	scratchpadOwnerID := id
	if input.Temporary {
		scratchpadOwnerID = ""
	}
	requested := NewSession{
		ID: id, CWD: cwd, Name: name, Persistent: !input.Temporary, ParentSessionID: input.ParentSessionID,
		ScratchpadOwnerID: scratchpadOwnerID,
		ModelProvider:     model.Provider, ModelID: model.ID, ThinkingLevel: input.ThinkingLevel,
	}
	if input.Temporary {
		if persisted, loadErr := m.store.GetSession(ctx, id); loadErr == nil && persisted.ID != "" {
			return SessionRecord{}, fmt.Errorf("%w: session id is already assigned to a persisted session", ErrInvalidInput)
		} else if loadErr != nil && !errors.Is(loadErr, ErrNotFound) {
			return SessionRecord{}, loadErr
		}
		now := time.Now().UTC()
		record := SessionRecord{
			ID: id, CWD: cwd, Name: requested.Name, Persistent: false,
			ModelProvider: model.Provider, ModelID: model.ID, ThinkingLevel: input.ThinkingLevel,
			ConfigurationRevision: 1, CreatedAt: now, UpdatedAt: now,
		}
		m.mu.Lock()
		defer m.mu.Unlock()
		if m.closed {
			return SessionRecord{}, ErrClosed
		}
		if m.deleting[id] {
			return SessionRecord{}, ErrDeleteBusy
		}
		if _, disposed := m.disposedTemporary[id]; disposed {
			return SessionRecord{}, fmt.Errorf("%w: temporary session id was already disposed", ErrInvalidInput)
		}
		if existing, ok := m.temporary[id]; ok {
			if sessionMatchesCreate(existing, requested) {
				return existing, nil
			}
			return SessionRecord{}, fmt.Errorf("%w: session id is already assigned to a different request", ErrInvalidInput)
		}
		if m.deleting[id] || m.loading[id] != nil || m.runtimes[id] != nil {
			return SessionRecord{}, fmt.Errorf("%w: session id is already active", ErrInvalidInput)
		}
		m.temporary[id] = record
		return record, nil
	}
	record, err := m.store.CreateSession(ctx, requested)
	if err == nil {
		m.publishCatalog(CatalogChange{Kind: CatalogSessionCreated, ID: id})
		return record, nil
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		// Cancellation may have interrupted the readback after the insert
		// committed. Invalidate conservatively rather than miss that row.
		m.publishCatalog(CatalogChange{Kind: CatalogResync})
	}
	if !clientSelectedID {
		return record, err
	}
	existing, loadErr := m.store.GetSession(ctx, id)
	if loadErr == nil {
		if sessionMatchesCreate(existing, requested) {
			return existing, nil
		}
		return SessionRecord{}, fmt.Errorf("%w: session id is already assigned to a different request", ErrInvalidInput)
	}
	return SessionRecord{}, err
}

// Fork publishes a linked persistent child copied from the source's latest
// settled boundary under a server-generated ID. A running source keeps running;
// its active turn, queued follow-ups, and bash executions stay with it. When input.Prompt is present, the prompt is admitted
// as the child's first turn and never on the source. Invalid prompt input
// publishes no child. If the first turn cannot start after publication, the
// fork still succeeds and reports the failure in ForkResult.FirstTurnErr, like
// a failed prompt submission in any session.
func (m *Manager) Fork(ctx context.Context, sourceSessionID string, input ForkInput) (ForkResult, error) {
	if input.Prompt == nil {
		return m.fork(ctx, sourceSessionID, input)
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if len(input.Prompt.AnnotationIDs) > 0 {
		return ForkResult{}, fmt.Errorf("%w: fork prompts cannot include annotations", ErrInvalidInput)
	}
	prompt := PromptInput{Text: input.Prompt.Text, AttachmentIDs: append([]string(nil), input.Prompt.AttachmentIDs...)}
	if err := validatePromptInput(prompt); err != nil {
		return ForkResult{}, err
	}
	if err := m.validateForkPrompt(ctx, sourceSessionID, prompt); err != nil {
		return ForkResult{}, err
	}
	result, err := m.fork(ctx, sourceSessionID, input)
	if err != nil {
		return ForkResult{}, err
	}
	// The child is published and may already be visible to other clients, so
	// a first turn that cannot start is a prompt failure in the child, not a
	// fork failure.
	if _, err := m.StartPromptInput(ctx, result.Session.ID, prompt); err != nil {
		result.FirstTurnErr = err
	}
	return result, nil
}

// validateForkPrompt resolves a fork prompt against the source, whose model
// and attachments the child inherits, so invalid input publishes no child.
func (m *Manager) validateForkPrompt(ctx context.Context, sourceSessionID string, prompt PromptInput) error {
	if len(prompt.AttachmentIDs) == 0 {
		return nil
	}
	source, err := m.runtime(ctx, sourceSessionID)
	if err != nil {
		return err
	}
	source.mu.Lock()
	model := source.model
	source.mu.Unlock()
	_, err = m.resolvePromptContent(ctx, sourceSessionID, model, prompt, nil, "")
	return err
}

// fork publishes a linked persistent child under a server-generated ID.
func (m *Manager) fork(ctx context.Context, sourceSessionID string, input ForkInput) (ForkResult, error) {
	if err := m.beginOperation(); err != nil {
		return ForkResult{}, err
	}
	defer m.ops.Done()

	source, err := m.runtime(ctx, sourceSessionID)
	if err != nil {
		return ForkResult{}, err
	}
	sourceMetadata, err := m.sessionRecord(ctx, sourceSessionID)
	if err != nil {
		return ForkResult{}, err
	}
	if !sourceMetadata.Persistent {
		return ForkResult{}, fmt.Errorf("%w: temporary sessions cannot be forked", ErrInvalidInput)
	}

	childID, err := identifier.New("session_")
	if err != nil {
		return ForkResult{}, err
	}
	name := strings.TrimSpace(input.Name)
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return ForkResult{}, ErrClosed
	}
	if m.creating[childID] != nil || m.deleting[childID] || m.loading[childID] != nil || m.runtimes[childID] != nil {
		m.mu.Unlock()
		return ForkResult{}, fmt.Errorf("%w: child session id is already in use", ErrInvalidInput)
	}
	creation := &sessionCreation{done: make(chan struct{})}
	m.creating[childID] = creation
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		if m.creating[childID] == creation {
			delete(m.creating, childID)
		}
		close(creation.done)
		m.mu.Unlock()
	}()
	if _, lookupErr := m.store.GetSession(ctx, childID); lookupErr == nil {
		return ForkResult{}, fmt.Errorf("%w: child session id is already in use", ErrInvalidInput)
	} else if !errors.Is(lookupErr, ErrNotFound) {
		return ForkResult{}, lookupErr
	}

	path := filepath.Join(m.droidDirectory, childID+".db")
	if _, statErr := os.Stat(path); statErr == nil {
		return ForkResult{}, fmt.Errorf("%w: child droid store already exists", ErrInvalidInput)
	} else if !errors.Is(statErr, os.ErrNotExist) {
		return ForkResult{}, statErr
	}
	destination, err := sqlitestore.Open(ctx, sqlitestore.Options{Path: path})
	if err != nil {
		return ForkResult{}, fmt.Errorf("open child droid store: %w", err)
	}
	published := false
	var forkedStores []attachment.Store
	defer func() {
		_ = destination.Close()
		if !published {
			for _, store := range forkedStores {
				_ = store.RemoveSession(context.Background(), childID)
			}
		}
		if !published {
			_ = os.Remove(path)
			_ = os.Remove(path + "-wal")
			_ = os.Remove(path + "-shm")
		}
	}()

	// The shared transition lock keeps the source droid in place, including
	// during explicit compaction. Fork does not take the admission lock, which a
	// running turn holds: the droid forks from its latest settled boundary while
	// the turn or compaction continues.
	source.transitionMu.RLock()
	defer source.transitionMu.RUnlock()
	record, err := m.sessionRecord(ctx, sourceSessionID)
	if err != nil {
		return ForkResult{}, err
	}
	if name == "" {
		name = forkSessionName(record.Name)
	}
	if !validSessionName(name) {
		return ForkResult{}, fmt.Errorf("%w: fork name must be renderer-safe UTF-8 and at most 256 bytes", ErrInvalidInput)
	}
	forked, err := source.droid.Fork(ctx, droids.ConversationID(childID), droids.ForkOptions{Store: destination})
	if err != nil {
		return ForkResult{}, err
	}
	if forked.Droid == nil {
		return ForkResult{}, fmt.Errorf("fork child droid is unavailable")
	}
	if err := forked.Droid.Close(); err != nil {
		return ForkResult{}, fmt.Errorf("close fork child: %w", err)
	}
	if err := destination.Close(); err != nil {
		return ForkResult{}, fmt.Errorf("close child droid store: %w", err)
	}
	for _, store := range []attachment.Store{m.attachments, m.videos} {
		if store == nil {
			continue
		}
		forker, ok := store.(attachment.SessionForker)
		if !ok {
			return ForkResult{}, fmt.Errorf("fork attachments: attachment store does not support session forks")
		}
		forkedStores = append(forkedStores, store)
		if err := forker.ForkSession(ctx, sourceSessionID, childID); err != nil {
			return ForkResult{}, fmt.Errorf("fork attachments: %w", err)
		}
	}

	initializedAt := time.Now().UTC()
	child, err := m.store.CreateSession(ctx, NewSession{
		ID: childID, CWD: record.CWD, Name: name, Persistent: true,
		ParentSessionID: sourceSessionID, ScratchpadOwnerID: record.ScratchpadOwnerID,
		ModelProvider: record.ModelProvider,
		ModelID:       record.ModelID, ThinkingLevel: record.ThinkingLevel,
		DroidInitializedAt: &initializedAt,
	})
	if err != nil {
		reconciled, lookupErr := m.store.GetSession(context.Background(), childID)
		if lookupErr != nil || reconciled.ParentSessionID != sourceSessionID || reconciled.ScratchpadOwnerID != record.ScratchpadOwnerID || reconciled.DroidInitializedAt == nil {
			return ForkResult{}, err
		}
		child = reconciled
	}
	child.ParentSessionName = record.Name
	published = true
	m.publishCatalog(CatalogChange{Kind: CatalogSessionCreated, ID: child.ID})
	// The fork is published; a best-effort notification must not fail it.
	informDroidOfFork(ctx, sourceSessionID, source, childID)
	return ForkResult{Session: child, Point: forked.Point}, nil
}

// Callers hold the parent's transition lock, at least shared, to keep its droid stable.
// Inform is safe during an active run; do not wait for its admission lock.
func informDroidOfFork(ctx context.Context, parentSessionID string, parent *runtime, childID string) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
	defer cancel()
	message := droids.BoundaryMessage{
		ID: "session-fork:" + childID, Kind: "session_forked", Source: "session-manager",
		Content: []droids.InputContent{droids.TextInput{Text: "This session was forked into session " + childID + ". The fork has independent state."}},
	}
	redelivered := boundaryReceived(ctx, parent.droid, message)
	if err := parent.droid.Inform(ctx, message); err != nil {
		slog.WarnContext(ctx, "Could not notify parent of session fork", "child_session_id", childID, "error", err)
		return
	}
	if redelivered {
		return
	}
	// The announcement needs the parent's mu, so a snapshot or a turn's stream
	// reset cannot fall between the recording and the announcement, but a
	// fork must not wait for work that holds mu, such as compaction. The
	// goroutine ends once it has published under mu.
	createdAt := time.Now()
	go func() {
		parent.mu.Lock()
		defer parent.mu.Unlock()
		publishBoundary(parent.events, parentSessionID, message, createdAt)
	}()
}

func forkSessionName(parent string) string {
	name := "fork"
	if strings.TrimSpace(parent) != "" {
		name = "fork: " + strings.TrimSpace(parent)
	}
	for len(name) > 256 {
		_, size := utf8.DecodeLastRuneInString(name)
		name = name[:len(name)-size]
	}
	return name
}

func validSessionName(name string) bool {
	if len(name) > 256 || !utf8.ValidString(name) || strings.IndexByte(name, 0) >= 0 {
		return false
	}
	for _, character := range name {
		if unicode.IsControl(character) || unicode.Is(unicode.Cf, character) {
			return false
		}
	}
	return true
}

func sessionMatchesCreate(record SessionRecord, input NewSession) bool {
	// Name is intentionally omitted: it is mutable after creation, while a delayed
	// replay of the original create request must still resolve to this session.
	return record.ID == input.ID && record.CWD == input.CWD &&
		record.Persistent == input.Persistent && record.ParentSessionID == input.ParentSessionID &&
		record.ScratchpadOwnerID == input.ScratchpadOwnerID &&
		record.ModelProvider == input.ModelProvider && record.ModelID == input.ModelID &&
		record.ThinkingLevel == input.ThinkingLevel && record.ArchivedAt == nil
}

// BeginSessionOperation tracks an external session operation such as publishing
// or opening an attachment. Concurrent operations are allowed; deletion is
// rejected while any operation is active. The returned release function must be
// called exactly once.
func (m *Manager) BeginSessionOperation(ctx context.Context, sessionID string) (func(), error) {
	_, release, err := m.BeginSessionOperationRecord(ctx, sessionID)
	return release, err
}

// BeginSessionOperationRecord starts a tracked session operation and returns
// the authoritative metadata loaded while deletion admission is closed.
func (m *Manager) BeginSessionOperationRecord(ctx context.Context, sessionID string) (SessionRecord, func(), error) {
	if err := m.beginOperation(); err != nil {
		return SessionRecord{}, nil, err
	}
	if ctx == nil {
		ctx = context.Background()
	}
	m.mu.Lock()
	if m.deleting[sessionID] {
		m.mu.Unlock()
		m.ops.Done()
		return SessionRecord{}, nil, ErrDeleteBusy
	}
	if m.sessionOperations == nil {
		m.sessionOperations = make(map[string]int)
	}
	m.sessionOperations[sessionID]++
	m.mu.Unlock()
	record, err := m.Get(ctx, sessionID)
	if err != nil {
		m.endSessionOperation(sessionID)
		m.ops.Done()
		return SessionRecord{}, nil, err
	}
	var once sync.Once
	release := func() {
		once.Do(func() {
			m.endSessionOperation(sessionID)
			m.ops.Done()
		})
	}
	return record, release, nil
}

func (m *Manager) endSessionOperation(sessionID string) {
	m.mu.Lock()
	m.sessionOperations[sessionID]--
	if m.sessionOperations[sessionID] == 0 {
		delete(m.sessionOperations, sessionID)
	}
	m.mu.Unlock()
}

func (m *Manager) sessionMetadataGate(sessionID string) *sync.Mutex {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.metadataGates == nil {
		m.metadataGates = make(map[string]*sync.Mutex)
	}
	gate := m.metadataGates[sessionID]
	if gate == nil {
		gate = &sync.Mutex{}
		m.metadataGates[sessionID] = gate
	}
	return gate
}

func (m *Manager) lockSessionMetadata(sessionID string) func() {
	gate := m.sessionMetadataGate(sessionID)
	gate.Lock()
	return gate.Unlock
}

// Rename replaces one session's display name.
func (m *Manager) Rename(ctx context.Context, sessionID, name string) (SessionRecord, error) {
	if err := m.beginOperation(); err != nil {
		return SessionRecord{}, err
	}
	defer m.ops.Done()
	name = strings.TrimSpace(name)
	if name == "" || !validSessionName(name) {
		return SessionRecord{}, fmt.Errorf("%w: session name must be non-empty renderer-safe UTF-8 and at most 256 bytes", ErrInvalidInput)
	}
	unlockMetadata := m.lockSessionMetadata(sessionID)
	defer unlockMetadata()
	m.mu.Lock()
	if m.deleting[sessionID] {
		m.mu.Unlock()
		return SessionRecord{}, ErrDeleteBusy
	}
	_, temporary := m.temporary[sessionID]
	m.mu.Unlock()
	if temporary {
		m.mu.Lock()
		if m.deleting[sessionID] {
			m.mu.Unlock()
			return SessionRecord{}, ErrDeleteBusy
		}
		record, ok := m.temporary[sessionID]
		if !ok {
			m.mu.Unlock()
			return SessionRecord{}, fmt.Errorf("session %q: %w", sessionID, ErrNotFound)
		}
		record.Name = name
		updatedAt := time.Now().UTC()
		if !updatedAt.After(record.UpdatedAt) {
			updatedAt = record.UpdatedAt.Add(time.Nanosecond)
		}
		record.UpdatedAt = updatedAt
		m.temporary[sessionID] = record
		loaded := m.runtimes[sessionID]
		if loaded == nil {
			if pending := m.loading[sessionID]; pending != nil {
				latest := name
				pending.pluginName = &latest
			}
		}
		m.mu.Unlock()
		m.publishSessionRenamed(loaded, record)
		return record, nil
	}
	renamed, err := m.store.RenameSession(ctx, sessionID, name)
	if err != nil {
		return SessionRecord{}, err
	}
	m.publishCatalogRename(ctx, sessionID)
	m.mu.Lock()
	loaded := m.runtimes[sessionID]
	if loaded == nil {
		if pending := m.loading[sessionID]; pending != nil {
			latest := name
			pending.pluginName = &latest
		}
	}
	deleting := m.deleting[sessionID]
	m.mu.Unlock()
	if !deleting {
		m.publishSessionRenamed(loaded, renamed)
	}
	return renamed, nil
}

func (m *Manager) publishSessionRenamed(loaded *runtime, record SessionRecord) {
	if loaded == nil {
		return
	}
	if loaded.plugins != nil {
		loaded.plugins.Rename(record.Name)
	}
	if err := loaded.events.append([]NewEvent{{
		SessionID: record.ID, Kind: EventSessionRenamed, SessionName: record.Name,
	}}); err != nil {
		loaded.events.invalidate()
	}
}

// Delete permanently removes a persisted session and its session-owned stores.
func (m *Manager) Delete(ctx context.Context, sessionID string) error {
	return m.delete(ctx, sessionID, false, DeleteOptions{})
}

// DeleteWithOptions permanently deletes a session, as Delete does, with
// options. A session running background tasks is deleted only when options
// confirm cancelling them; otherwise the deletion reports ErrTasksRunning.
func (m *Manager) DeleteWithOptions(ctx context.Context, sessionID string, options DeleteOptions) error {
	return m.delete(ctx, sessionID, false, options)
}

// DeleteLeaf permanently deletes a session, as Delete does, only while no
// session names it as its parent. It reports ErrSessionHasChildren otherwise,
// including for a child created while the deletion runs. The approval a
// model's deletion asks for confirms cancelling the session's background
// tasks.
func (m *Manager) DeleteLeaf(ctx context.Context, sessionID string) error {
	return m.delete(ctx, sessionID, true, DeleteOptions{CancelTasks: true})
}

// leafSessionDeleter is a Repository that can delete a session only while it
// has no children, atomically.
type leafSessionDeleter interface {
	DeleteLeafSession(context.Context, string) (bool, error)
}

func (m *Manager) delete(ctx context.Context, sessionID string, leaf bool, options DeleteOptions) error {
	if err := m.beginOperation(); err != nil {
		return err
	}
	defer m.ops.Done()
	if ctx == nil {
		ctx = context.Background()
	}
	if !identifier.Valid(sessionID, "session_") {
		return fmt.Errorf("%w: invalid session id", ErrInvalidInput)
	}
	m.mu.Lock()
	if m.deleting[sessionID] || m.creating[sessionID] != nil || m.loading[sessionID] != nil || m.sessionOperations[sessionID] > 0 {
		m.mu.Unlock()
		return ErrDeleteBusy
	}
	if m.boundaryDeliveries[sessionID] > 0 {
		m.mu.Unlock()
		return ErrDeleteBusy
	}
	_, temporary := m.temporary[sessionID]
	if temporary {
		m.mu.Unlock()
		return fmt.Errorf("%w: %s", ErrTemporary, sessionID)
	}
	m.deleting[sessionID] = true
	loaded := m.runtimes[sessionID]
	m.mu.Unlock()
	defer func() {
		m.mu.Lock()
		delete(m.deleting, sessionID)
		m.mu.Unlock()
	}()
	// Drain short session metadata mutations; external attachment operations are
	// tracked separately and cause deletion to return ErrDeleteBusy above.
	unlockMetadata := m.lockSessionMetadata(sessionID)
	unlockMetadata()

	ownerDeletionStarted := false
	if m.subagentOwnerDeletion != nil {
		if err := m.subagentOwnerDeletion.BeginOwnerDeletion(sessionID); err != nil {
			return ErrDeleteBusy
		}
		ownerDeletionStarted = true
		defer m.subagentOwnerDeletion.EndOwnerDeletion(sessionID)
	}

	childConversations, unfinished, err := m.ownedSubagentConversations(ctx, sessionID)
	if err != nil {
		return err
	}
	if unfinished {
		return ErrDeleteBusy
	}

	if loaded != nil {
		if !loaded.transitionMu.TryLock() {
			return ErrDeleteBusy
		}
		defer loaded.transitionMu.Unlock()
		if !loaded.admissionMu.TryLock() {
			return ErrDeleteBusy
		}
		defer loaded.admissionMu.Unlock()
		loaded.mu.Lock()
		defer loaded.mu.Unlock()
		loaded.workspace.mutationMu.Lock()
		defer loaded.workspace.mutationMu.Unlock()
		active := loaded.activeRun != "" || len(loaded.queuedFollowUps) > 0
		if active {
			return ErrDeleteBusy
		}
	}
	m.bashMu.Lock()
	if m.bashActive[sessionID] != nil {
		m.bashMu.Unlock()
		return ErrDeleteBusy
	}
	m.bashMu.Unlock()
	// No task starts once the session is closed to them, so the tasks
	// running now are all it has. It takes tasks again if it isn't deleted
	// after all; once it is, nothing can start one for it.
	defer m.reopenSessionTasks(sessionID)
	if err := m.closeSessionTaskStarts(ctx, sessionID); err != nil {
		return err
	}
	if len(m.runningSessionTasks(sessionID)) > 0 {
		if !options.CancelTasks {
			return ErrTasksRunning
		}
		if err := m.cancelSessionTasks(ctx, sessionID); err != nil {
			return err
		}
	}

	var cleanupErr error
	if loaded != nil {
		// Wait for the droid SQLite connection to close before unlinking its files.
		cleanupErr = errors.Join(cleanupErr, loaded.close(context.Background()))
		m.mu.Lock()
		if m.runtimes[sessionID] == loaded {
			delete(m.runtimes, sessionID)
		}
		m.mu.Unlock()
	}
	if cleanupErr != nil {
		return cleanupErr
	}

	checkCatalogChildren := !leaf && m.catalogWatching()
	m.bashMu.Lock()
	m.scratchpadMu.Lock()
	var removed bool
	var deleteErr error
	catalogResync := !leaf
	if leaf {
		removed, deleteErr = deleteLeafSession(ctx, m.store, sessionID)
	} else if leafStore, ok := m.store.(leafSessionDeleter); checkCatalogChildren && ok {
		// Use the atomic childless delete as a fast path. A preflight list
		// would miss a child inserted before the delete commits.
		removed, deleteErr = leafStore.DeleteLeafSession(ctx, sessionID)
		if errors.Is(deleteErr, ErrSessionHasChildren) {
			removed, deleteErr = m.store.DeleteSession(ctx, sessionID)
		} else {
			catalogResync = false
		}
	} else {
		removed, deleteErr = m.store.DeleteSession(ctx, sessionID)
	}
	m.scratchpadMu.Unlock()
	if deleteErr != nil {
		m.bashMu.Unlock()
		return deleteErr
	}
	delete(m.bashHistory, sessionID)
	delete(m.bashNextSequence, sessionID)
	m.bashMu.Unlock()
	// The row is gone from here on, whatever its cleanup does, so clients
	// hear of the deletion once: from the call whose transaction removed it.
	if removed {
		m.deletions.publish(sessionID)
		change := CatalogChange{Kind: CatalogSessionDeleted, ID: sessionID}
		if catalogResync {
			// Removing a parent can also detach children.
			m.publishCatalog(change, CatalogChange{Kind: CatalogResync})
		} else {
			m.publishCatalog(change)
		}
	}

	cleanupErr = removeSQLiteStoreFiles(m.droidDirectory, sessionID, "session_")
	childrenReady := true
	if ownerDeletionStarted {
		conversationIDs := make([]subagent.ConversationID, 0, len(childConversations))
		for _, conversation := range childConversations {
			conversationIDs = append(conversationIDs, conversation.ID)
		}
		if err := m.subagentOwnerDeletion.ForgetOwnerConversations(conversationIDs); err != nil {
			childrenReady = false
			cleanupErr = errors.Join(cleanupErr, err)
		}
	}
	artifactIDs, err := m.store.ListSessionDeletionArtifacts(context.Background(), sessionID)
	cleanupErr = errors.Join(cleanupErr, err)
	seenArtifacts := make(map[string]struct{}, len(artifactIDs))
	for _, id := range artifactIDs {
		if _, exists := seenArtifacts[id]; exists {
			continue
		}
		seenArtifacts[id] = struct{}{}
		if !childrenReady {
			continue
		}
		cleanupErr = errors.Join(cleanupErr, removeSQLiteStoreFiles(filepath.Join(m.droidDirectory, "subagents"), id, "subagent_"))
	}
	if m.attachments != nil {
		cleanupErr = errors.Join(cleanupErr, m.attachments.RemoveSession(context.Background(), sessionID))
	}
	if m.videos != nil {
		cleanupErr = errors.Join(cleanupErr, m.videos.RemoveSession(context.Background(), sessionID))
	}
	cleanupErr = errors.Join(cleanupErr, m.removeSessionTaskLogs(sessionID))
	if cleanupErr == nil {
		cleanupErr = m.store.CompleteSessionDeletion(context.Background(), sessionID)
	}
	return cleanupErr
}

func removeSQLiteStoreFiles(directory, id, prefix string) error {
	if directory == "" || !identifier.Valid(id, prefix) {
		return fmt.Errorf("invalid SQLite store identity %q", id)
	}
	path := filepath.Join(directory, id+".db")
	var result error
	for _, candidate := range []string{path, path + "-wal", path + "-shm"} {
		if err := os.Remove(candidate); err != nil && !errors.Is(err, os.ErrNotExist) {
			result = errors.Join(result, fmt.Errorf("remove session store file %q: %w", candidate, err))
		}
	}
	return result
}

// DisposeTemporary revokes a temporary session, cancels its active work, and
// removes all process-local state. Cleanup continues if the caller stops
// waiting, while concurrent callers observe the same disposal result.
func (m *Manager) DisposeTemporary(ctx context.Context, sessionID string) error {
	if err := m.beginOperation(); err != nil {
		return err
	}
	defer m.ops.Done()
	if ctx == nil {
		ctx = context.Background()
	}
	if !identifier.Valid(sessionID, "session_") {
		return fmt.Errorf("%w: invalid session id", ErrInvalidInput)
	}

	m.mu.Lock()
	if pending := m.disposals[sessionID]; pending != nil {
		m.mu.Unlock()
		return waitTemporaryDisposal(ctx, pending)
	}
	if _, disposed := m.disposedTemporary[sessionID]; disposed {
		m.mu.Unlock()
		return nil
	}
	_, temporary := m.temporary[sessionID]
	creation := m.creating[sessionID]
	if !temporary && creation == nil {
		m.mu.Unlock()
		_, err := m.store.GetSession(ctx, sessionID)
		if err == nil {
			return fmt.Errorf("%w: %s", ErrNotTemporary, sessionID)
		}
		return err
	}
	if creation != nil && !creation.temporary {
		m.mu.Unlock()
		return fmt.Errorf("%w: %s", ErrNotTemporary, sessionID)
	}
	if m.closed {
		m.mu.Unlock()
		return ErrClosed
	}
	pending := &temporaryDisposal{done: make(chan struct{})}
	m.disposals[sessionID] = pending
	m.deleting[sessionID] = true
	m.rememberDisposedTemporary(sessionID)
	m.cleanups.Add(1)
	m.mu.Unlock()

	var creationDone <-chan struct{}
	if creation != nil {
		creationDone = creation.done
	}
	go m.finishTemporaryDisposal(sessionID, creationDone, pending)
	return waitTemporaryDisposal(ctx, pending)
}

func waitTemporaryDisposal(ctx context.Context, pending *temporaryDisposal) error {
	select {
	case <-pending.done:
		return pending.err
	case <-ctx.Done():
		return ctx.Err()
	}
}

const maxDisposedTemporaryTombstones = 1024

func (m *Manager) rememberDisposedTemporary(sessionID string) {
	if _, exists := m.disposedTemporary[sessionID]; exists {
		return
	}
	m.disposedTemporary[sessionID] = struct{}{}
	m.disposedOrder = append(m.disposedOrder, sessionID)
	if len(m.disposedOrder) > maxDisposedTemporaryTombstones {
		oldest := m.disposedOrder[0]
		m.disposedOrder = m.disposedOrder[1:]
		delete(m.disposedTemporary, oldest)
	}
}

func (m *Manager) finishTemporaryDisposal(
	sessionID string,
	creationDone <-chan struct{},
	pending *temporaryDisposal,
) {
	defer m.cleanups.Done()
	if creationDone != nil {
		<-creationDone
	}
	m.mu.Lock()
	loaded := m.runtimes[sessionID]
	loading := m.loading[sessionID]
	m.mu.Unlock()
	if loading != nil {
		<-loading.done
		if loaded == nil {
			loaded = loading.runtime
		}
	}

	var cleanupErr error
	var runDone <-chan struct{}
	if loaded != nil {
		loaded.mu.Lock()
		if run := loaded.runs[loaded.activeRun]; run != nil {
			runDone = run.done
		}
		if runDone != nil {
			if err := loaded.droid.Abort(context.Background()); err != nil && !errors.Is(err, droids.ErrNoActiveExecution) {
				cleanupErr = errors.Join(cleanupErr, err)
			}
		}
		loaded.mu.Unlock()
	}

	var bashDone <-chan struct{}
	m.bashMu.Lock()
	if active := m.bashActive[sessionID]; active != nil {
		active.cancel(errBashTemporaryDisposed)
		bashDone = active.done
	}
	m.bashMu.Unlock()
	if runDone != nil {
		<-runDone
	}
	if bashDone != nil {
		<-bashDone
	}

	if loaded != nil {
		loaded.transitionMu.Lock()
		loaded.mu.Lock()
		m.unpinFollowUpsLocked(loaded, sessionID)
		loaded.workspace.mutationMu.Lock()
		cleanupErr = errors.Join(cleanupErr, loaded.close(context.Background()))
	}
	m.bashMu.Lock()
	delete(m.bashHistory, sessionID)
	delete(m.bashNextSequence, sessionID)
	delete(m.bashActive, sessionID)
	m.bashMu.Unlock()
	m.mu.Lock()
	if m.runtimes[sessionID] == loaded {
		delete(m.runtimes, sessionID)
	}
	delete(m.temporary, sessionID)
	delete(m.deleting, sessionID)
	delete(m.disposals, sessionID)
	pending.err = cleanupErr
	close(pending.done)
	m.mu.Unlock()
	if loaded != nil {
		loaded.workspace.mutationMu.Unlock()
		loaded.mu.Unlock()
		loaded.transitionMu.Unlock()
	}
}

// Get returns current metadata for one persisted or temporary session.
func (m *Manager) Get(ctx context.Context, sessionID string) (SessionRecord, error) {
	if err := m.beginOperation(); err != nil {
		return SessionRecord{}, err
	}
	defer m.ops.Done()
	if !identifier.Valid(sessionID, "session_") {
		return SessionRecord{}, fmt.Errorf("%w: invalid session id", ErrInvalidInput)
	}
	m.mu.Lock()
	deleting := m.deleting[sessionID]
	m.mu.Unlock()
	if deleting {
		return SessionRecord{}, ErrDeleteBusy
	}
	record, err := m.sessionRecord(ctx, sessionID)
	if err != nil {
		return SessionRecord{}, err
	}
	if record.ArchivedAt != nil {
		return SessionRecord{}, fmt.Errorf("session %q: %w", sessionID, ErrNotFound)
	}
	return record, nil
}

func (m *Manager) List(ctx context.Context, cwd string) ([]SessionRecord, error) {
	if err := m.beginOperation(); err != nil {
		return nil, err
	}
	defer m.ops.Done()
	if cwd != "" {
		if !filepath.IsAbs(cwd) {
			return nil, fmt.Errorf("%w: session list cwd must be absolute", ErrInvalidInput)
		}
		cwd = filepath.Clean(cwd)
	}
	records, err := m.store.ListSessions(ctx, cwd)
	if err != nil {
		return nil, err
	}
	names := make(map[string]string, len(records))
	for _, record := range records {
		names[record.ID] = record.Name
	}
	for index := range records {
		parentID := records[index].ParentSessionID
		if parentID == "" {
			continue
		}
		if name, ok := names[parentID]; ok {
			records[index].ParentSessionName = name
			continue
		}
		_ = m.populateCatalogParentName(ctx, &records[index])
	}
	return records, nil
}

func (m *Manager) touchSessionActivity(ctx context.Context, sessionID string, activityAt time.Time) error {
	activityAt = activityAt.UTC()
	m.mu.Lock()
	if m.deleting[sessionID] {
		m.mu.Unlock()
		return ErrDeleteBusy
	}
	if record, temporary := m.temporary[sessionID]; temporary {
		if activityAt.After(record.UpdatedAt) {
			record.UpdatedAt = activityAt
			m.temporary[sessionID] = record
		}
		m.mu.Unlock()
		return nil
	}
	m.mu.Unlock()
	if err := m.store.TouchSession(ctx, sessionID, activityAt); err != nil {
		return err
	}
	// UpdatedAt is a catalog sort key. Only activity boundaries touch it;
	// streamed token events don't go through this path.
	m.publishCatalog(CatalogChange{Kind: CatalogSessionUpdated, ID: sessionID})
	return nil
}

// SubmitPrompt preserves the text-only caller contract.
func (m *Manager) SubmitPrompt(ctx context.Context, sessionID, prompt string) (PromptSubmission, error) {
	return m.SubmitPromptInput(ctx, sessionID, PromptInput{Text: prompt})
}

// validateQueueRuntime rejects callers that waited while their runtime was revoked.
func (m *Manager) validateQueueRuntime(sessionID string, loaded *runtime) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return ErrClosed
	}
	if m.deleting[sessionID] || m.runtimes[sessionID] != loaded {
		return ErrDeleteBusy
	}
	return nil
}

func validatePromptInput(input PromptInput) error {
	if strings.TrimSpace(input.Text) == "" && len(input.AttachmentIDs) == 0 && len(input.AnnotationIDs) == 0 {
		return fmt.Errorf("%w: prompt must include text, an attachment, or an annotation", ErrInvalidInput)
	}
	if input.Text != "" {
		if err := validatePromptText(input.Text); err != nil {
			return err
		}
	}
	if len(input.AttachmentIDs) > maxPromptAttachments {
		return fmt.Errorf("%w: prompt has too many attachments", ErrInvalidInput)
	}
	seen := make(map[string]struct{}, len(input.AttachmentIDs))
	for _, id := range input.AttachmentIDs {
		if !identifier.Valid(id, attachment.IDPrefix) {
			return fmt.Errorf("%w: invalid attachment id", ErrInvalidInput)
		}
		if _, duplicate := seen[id]; duplicate {
			return fmt.Errorf("%w: duplicate attachment id", ErrInvalidInput)
		}
		seen[id] = struct{}{}
	}
	if len(input.AnnotationIDs) > 64 {
		return fmt.Errorf("%w: prompt has too many annotations", ErrInvalidInput)
	}
	seenAnnotations := make(map[uint64]struct{}, len(input.AnnotationIDs))
	for _, id := range input.AnnotationIDs {
		if id == 0 {
			return fmt.Errorf("%w: invalid annotation id", ErrInvalidInput)
		}
		if _, duplicate := seenAnnotations[id]; duplicate {
			return fmt.Errorf("%w: duplicate annotation id", ErrInvalidInput)
		}
		seenAnnotations[id] = struct{}{}
	}
	return nil
}

func (m *Manager) prepareAnnotations(ctx context.Context, loaded *runtime, sessionID string, input PromptInput) (*kitannotation.PreparedSubmission, error) {
	if len(input.AnnotationIDs) == 0 {
		return nil, nil
	}
	if m.annotations == nil {
		return nil, fmt.Errorf("%w: annotations are unavailable", ErrInvalidInput)
	}
	if err := m.annotations.RecoverSubmissions(ctx, sessionID, loaded.droid.HasAnnotationSubmission); err != nil {
		return nil, err
	}
	return m.annotations.PrepareSubmission(ctx, sessionID, loaded.workspace.CWD(), input.AnnotationIDs)
}

func (m *Manager) resolvePromptContent(ctx context.Context, sessionID string, model droids.Model, input PromptInput, annotations []kitannotation.Record, annotationSubmissionID string) ([]droids.InputContent, error) {
	content := make([]droids.InputContent, 0, len(input.AttachmentIDs)+2)
	if invocation := input.promptCommand; invocation != nil {
		content = append(content, droids.PromptCommandInput{Name: invocation.name, Arguments: invocation.arguments, Source: invocation.source, Text: input.Text})
	} else if strings.TrimSpace(input.Text) != "" {
		content = append(content, droids.TextInput{Text: input.Text})
	}
	if len(annotations) > 0 {
		projection, err := kitannotation.ModelProjection(annotations)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", ErrInvalidInput, err)
		}
		snapshots := make([]droids.SubmittedAnnotation, 0, len(annotations))
		for _, record := range annotations {
			snapshot := droids.SubmittedAnnotation{
				ID: record.ID, Kind: string(record.Anchor.Kind),
				Preview: record.Preview.Text, Truncated: record.Preview.Truncated, Body: record.Body,
			}
			if anchor := record.Anchor.WorkspaceFile; anchor != nil {
				snapshot.WorkspaceID, snapshot.Path, snapshot.FileRevision = anchor.WorkspaceID, anchor.Path, anchor.FileRevision
				snapshot.StartLine, snapshot.EndLine = anchor.StartLine, anchor.EndLine
			} else if anchor := record.Anchor.HostFile; anchor != nil {
				snapshot.Path, snapshot.FileRevision = anchor.Path, anchor.FileRevision
				snapshot.StartLine, snapshot.EndLine = anchor.StartLine, anchor.EndLine
			} else if anchor := record.Anchor.WorkingTreeDiff; anchor != nil {
				snapshot.TargetID, snapshot.TargetRevision = anchor.TargetID, anchor.TargetRevision
				snapshot.Path, snapshot.FileRevision, snapshot.Side = anchor.Path, anchor.FileRevision, anchor.Side
				snapshot.StartLine, snapshot.EndLine = anchor.StartLine, anchor.EndLine
				if target := record.DiffTarget; target != nil {
					snapshot.TargetWorkspaceID, snapshot.TargetKind = target.WorkspaceID, target.Kind
					snapshot.TargetBaseKind, snapshot.TargetBaseOID = target.Base.Kind, target.Base.OID
					snapshot.TargetHeadKind, snapshot.TargetHeadOID = target.Head.Kind, target.Head.OID
				}
			}
			snapshots = append(snapshots, snapshot)
		}
		content = append(content, droids.AnnotationInput{SubmissionID: annotationSubmissionID, Text: projection, Annotations: snapshots})
	}
	if len(input.AttachmentIDs) == 0 {
		return content, nil
	}
	if m.attachments == nil && m.videos == nil {
		return nil, fmt.Errorf("%w: attachments are unavailable", ErrInvalidInput)
	}
	var totalBytes, textBytes int64
	var displayOnly int
	for _, id := range input.AttachmentIDs {
		if m.videos != nil {
			video, err := m.videos.Stat(ctx, sessionID, id)
			if err == nil {
				displayOnly++
				content = append(content, droids.DisplayAttachmentInput{AttachmentID: video.ID, Filename: video.Filename, MediaType: video.MediaType})
				continue
			}
			if !errors.Is(err, attachment.ErrNotFound) {
				return nil, err
			}
		}
		if m.attachments == nil {
			return nil, fmt.Errorf("%w: attachment %q is unavailable", ErrInvalidInput, id)
		}
		record, reader, err := m.attachments.Open(ctx, sessionID, id)
		if err != nil {
			if errors.Is(err, attachment.ErrNotFound) || errors.Is(err, attachment.ErrInvalidInput) {
				return nil, fmt.Errorf("%w: attachment %q is unavailable", ErrInvalidInput, id)
			}
			return nil, fmt.Errorf("resolve attachment %q: %w", id, err)
		}
		totalBytes += record.Size
		if record.MediaType == "text/plain" {
			textBytes += record.Size
		} else if !model.ImagePolicy().Accepts(droids.ImagePlacementUser) {
			_ = reader.Close()
			return nil, fmt.Errorf("%w: model %q does not accept image attachments", ErrInvalidInput, model.ID)
		} else if reason := exceedsModelImageLimits(record); reason != "" {
			_ = reader.Close()
			return nil, fmt.Errorf("%w: attachment %q cannot be sent to model %q: %s", ErrInvalidInput, record.Filename, model.ID, reason)
		}
		if totalBytes > maxPromptAttachmentBytes || textBytes > maxPromptTextAttachmentBytes {
			_ = reader.Close()
			return nil, fmt.Errorf("%w: prompt attachment size limit exceeded", ErrInvalidInput)
		}
		data, readErr := io.ReadAll(io.LimitReader(reader, record.Size+1))
		closeErr := reader.Close()
		if readErr != nil {
			return nil, fmt.Errorf("read attachment %q: %w", id, readErr)
		}
		if closeErr != nil {
			return nil, fmt.Errorf("close attachment %q: %w", id, closeErr)
		}
		if record.MediaType == "text/plain" {
			content = append(content, droids.TextInput{
				Text:         fmt.Sprintf("\n\n--- attachment: %q ---\n%s\n--- end attachment ---", record.Filename, data),
				AttachmentID: record.ID, Filename: record.Filename, MediaType: record.MediaType,
			})
		} else {
			if err := model.CheckUserImage(data); err != nil {
				var rejected *droids.ImageInputError
				if !errors.As(err, &rejected) {
					return nil, fmt.Errorf("check attachment %q: %w", id, err)
				}
				return nil, fmt.Errorf("%w: attachment %q cannot be sent to model %q: %s", ErrInvalidInput, record.Filename, model.ID, rejected.Reason)
			}
			file := droids.NewFileInputData(record.Filename, record.MediaType, data)
			file.AttachmentID = record.ID
			content = append(content, file)
		}
	}
	if displayOnly > 0 && len(content) == displayOnly {
		return nil, fmt.Errorf("%w: add a message to send a video", ErrInvalidInput)
	}
	return content, nil
}

// exceedsModelImageLimits says why a stored image is larger than an image a
// conversation may hold, or returns "". An image show_image stored for
// display may be.
func exceedsModelImageLimits(record attachment.Record) string {
	if record.Size > modelimage.MaxBytes {
		return fmt.Sprintf("the image exceeds the %d MiB image size limit", modelimage.MaxBytes>>20)
	}
	if record.Width > modelimage.MaxWidth || record.Height > modelimage.MaxHeight || int64(record.Width)*int64(record.Height) > modelimage.MaxPixels {
		return fmt.Sprintf("the image's %d×%d px exceed the %d px, %d MP image limit", record.Width, record.Height, modelimage.MaxWidth, modelimage.MaxPixels/1_000_000)
	}
	return ""
}

func validatePromptText(prompt string) error {
	if strings.TrimSpace(prompt) == "" || len(prompt) > maxPromptTextBytes || !utf8.ValidString(prompt) || strings.IndexByte(prompt, 0) >= 0 {
		return fmt.Errorf("%w: prompt must be non-empty valid UTF-8 without NUL and at most 128 KiB", ErrInvalidInput)
	}
	return nil
}

func projectFollowUpQueue(messages []PromptInput) FollowUpQueue {
	queue := FollowUpQueue{Count: len(messages), Previews: make([]string, 0, len(messages))}
	seenAnnotations := make(map[uint64]bool)
	for _, message := range messages {
		for _, id := range message.AnnotationIDs {
			if !seenAnnotations[id] {
				queue.AnnotationIDs = append(queue.AnnotationIDs, id)
				seenAnnotations[id] = true
			}
		}
		preview := rendererSafeText(message.Text)
		if message.promptCommand != nil {
			preview = rendererSafeText(message.promptCommand.text())
		}
		switch {
		case preview != "":
		case len(message.AttachmentIDs) > 0:
			preview = "Attachment"
		case len(message.AnnotationIDs) > 0:
			preview = "Annotation"
		default:
			// The text has nothing visible, such as only zero-width characters.
			preview = "Message"
		}
		runes := []rune(preview)
		if len(runes) > 160 {
			preview = string(runes[:159]) + "…"
		}
		queue.Previews = append(queue.Previews, preview)
	}
	return queue
}

// StartPrompt preserves the text-only caller contract.
func (m *Manager) StartPrompt(ctx context.Context, sessionID, prompt string) (RunReservation, error) {
	return m.StartPromptInput(ctx, sessionID, PromptInput{Text: prompt})
}

// StartPromptInput admits one structured droid turn and returns its canonical identity.
func (m *Manager) StartPromptInput(ctx context.Context, sessionID string, prompt PromptInput) (RunReservation, error) {
	return m.startPrompt(ctx, sessionID, prompt, "", "")
}

// StartPromptCommand expands and admits one command from the runtime's immutable snapshot.
func (m *Manager) StartPromptCommand(ctx context.Context, sessionID, name, args string) (RunReservation, error) {
	if err := validatePromptCommand(name, args); err != nil {
		return RunReservation{}, err
	}
	return m.startPrompt(ctx, sessionID, PromptInput{}, name, args)
}

// SubmitPromptCommand expands one discovered command, then admits its expanded
// text through the ordinary prompt-submission path. Active turns therefore
// receive the command as a deterministic queued follow-up.
func (m *Manager) SubmitPromptCommand(ctx context.Context, sessionID, name, args string) (PromptSubmission, error) {
	if err := validatePromptCommand(name, args); err != nil {
		return PromptSubmission{}, err
	}
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return PromptSubmission{}, err
	}
	loaded.mu.Lock()
	input, err := expandPromptCommand(loaded, name, args)
	loaded.mu.Unlock()
	if err != nil {
		return PromptSubmission{}, err
	}
	return m.SubmitPromptInput(ctx, sessionID, input)
}

func validatePromptCommand(name, args string) error {
	if strings.TrimSpace(name) != name || name == "" || len(name) > 128 || len(args) > maxPromptTextBytes || !utf8.ValidString(args) || strings.IndexByte(args, 0) >= 0 {
		return fmt.Errorf("%w: prompt command name or arguments are invalid", ErrInvalidInput)
	}
	return nil
}

func (m *Manager) startPrompt(ctx context.Context, sessionID string, input PromptInput, commandName, commandArgs string) (RunReservation, error) {
	if err := m.beginAdmission(); err != nil {
		return RunReservation{}, err
	}
	defer m.endAdmission()
	if ctx == nil {
		ctx = context.Background()
	}
	if commandName == "" {
		if err := validatePromptInput(input); err != nil {
			return RunReservation{}, err
		}
	}
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return RunReservation{}, err
	}
	if !loaded.admissionMu.TryLock() {
		return RunReservation{}, ErrBusy
	}
	loaded.mu.Lock()
	release := func() {
		loaded.mu.Unlock()
		loaded.admissionMu.Unlock()
	}
	if m.sessionDeleting(sessionID) {
		release()
		return RunReservation{}, ErrDeleteBusy
	}
	if len(loaded.queuedFollowUps) > 0 {
		failure := loaded.followUps.AdmissionFailure
		release()
		if failure != "" {
			return RunReservation{}, fmt.Errorf("%w: the first queued follow-up could not start (%s); restore the queue before starting a new prompt", ErrBusy, failure)
		}
		return RunReservation{}, fmt.Errorf("%w: restore pending follow-ups before starting a new prompt", ErrBusy)
	}
	if commandName != "" {
		expanded, err := expandPromptCommand(loaded, commandName, commandArgs)
		if err != nil {
			release()
			return RunReservation{}, err
		}
		input = expanded
	}
	snapshot, err := loaded.droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
	if err != nil {
		release()
		return RunReservation{}, err
	}
	if snapshot.Active != nil {
		release()
		return RunReservation{}, ErrBusy
	}
	prepared, err := m.prepareAnnotations(ctx, loaded, sessionID, input)
	if err != nil {
		release()
		return RunReservation{}, err
	}
	var annotationRecords []kitannotation.Record
	if prepared != nil {
		annotationRecords = prepared.Records
	}
	annotationSubmissionID := ""
	if prepared != nil {
		annotationSubmissionID, err = identifier.New("annotation_submission_")
		if err != nil {
			prepared.Abort()
			release()
			return RunReservation{}, err
		}
	}
	content, err := m.resolvePromptContent(ctx, sessionID, loaded.model, input, annotationRecords, annotationSubmissionID)
	if err != nil {
		if prepared != nil {
			prepared.Abort()
		}
		release()
		return RunReservation{}, err
	}
	subscription, err := loaded.droid.Subscribe(context.Background(), droids.SubscribeOptions{
		After: loaded.eventCursor, IncludeTransient: true, Buffer: 256,
	})
	if err != nil {
		if prepared != nil {
			prepared.Abort()
		}
		release()
		return RunReservation{}, err
	}
	if err := m.touchSessionActivity(ctx, sessionID, time.Now().UTC()); err != nil {
		subscription.Close()
		if prepared != nil {
			prepared.Abort()
		}
		release()
		return RunReservation{}, err
	}
	pendingMailbox, err := m.informPendingSubagentMailbox(ctx, sessionID, loaded.droid, loaded.events)
	if err != nil {
		subscription.Close()
		if prepared != nil {
			prepared.Abort()
		}
		release()
		return RunReservation{}, err
	}
	if prepared != nil {
		if err := prepared.Reserve(ctx, annotationSubmissionID); err != nil {
			subscription.Close()
			prepared.Abort()
			release()
			return RunReservation{}, err
		}
	}
	handle, err := loaded.droid.Prompt(ctx, droids.Input{Content: content}, droids.PromptOptions{DeclineInteraction: droids.InteractionID(input.DeclineInteractionID)})
	if err != nil {
		subscription.Close()
		if prepared != nil {
			prepared.Abort()
		}
		release()
		if errors.Is(err, droids.ErrBusy) {
			return RunReservation{}, ErrBusy
		}
		return RunReservation{}, err
	}
	acceptedAnnotationMessageID := ""
	if prepared != nil {
		messageID, identityErr := loaded.droid.AnnotationSubmissionMessageID(context.Background(), annotationSubmissionID)
		_ = prepared.Commit()
		defer prepared.Release()
		if identityErr != nil {
			subscription.Close()
			abortAbandonedPluginTurn(loaded, string(handle.TurnID()))
			release()
			return RunReservation{}, identityErr
		}
		acceptedAnnotationMessageID = string(messageID)
	}
	turnID := string(handle.TurnID())
	mailboxErr := m.acknowledgeConsumedSubagentMailbox(ctx, loaded.droid, turnID, pendingMailbox)
	initialEvents := []NewEvent{
		{SessionID: sessionID, TurnID: turnID, RunID: turnID, Kind: EventRunStarted, Status: RunStatusRunning},
		{SessionID: sessionID, TurnID: turnID, RunID: turnID, Kind: EventUserMessage, Text: boundedLiveText(livePromptText(input))},
	}
	if len(input.AnnotationIDs) > 0 {
		initialEvents = append(initialEvents, NewEvent{
			SessionID: sessionID, Kind: EventAnnotationSubmitted,
			AnnotationIDs: append([]uint64(nil), input.AnnotationIDs...), AcceptedMessageID: acceptedAnnotationMessageID,
		})
	}
	reservation, err := m.launchAdmittedRunLocked(loaded, sessionID, handle, subscription, false, initialEvents)
	if err == nil && mailboxErr != nil {
		m.wakeSubagentMailbox(sessionID)
	}
	return reservation, err
}

func (m *Manager) launchAdmittedRunLocked(loaded *runtime, sessionID string, handle droids.ExecutionHandle, subscription droids.Subscription, autonomous bool, initialEvents []NewEvent) (RunReservation, error) {
	release := func() {
		loaded.mu.Unlock()
		loaded.admissionMu.Unlock()
	}
	turnID := string(handle.TurnID())
	// Callers hold loaded.mu, and runtime locks may be held while taking
	// Manager.mu. Once StopIfIdle stops the server no turn starts.
	m.mu.Lock()
	if m.stopping || m.closed {
		m.mu.Unlock()
		subscription.Close()
		abortAbandonedPluginTurn(loaded, turnID)
		release()
		return RunReservation{}, ErrClosed
	}
	m.workEpoch++
	m.mu.Unlock()
	if err := loaded.events.reset(); err != nil {
		subscription.Close()
		abortAbandonedPluginTurn(loaded, turnID)
		release()
		return RunReservation{}, err
	}
	run := &liveRun{record: RunProjection{
		ID: turnID, SessionID: sessionID, TurnID: turnID, Status: RunStatusRunning,
	}, done: make(chan struct{}), completeStream: true, autonomous: autonomous}
	if err := loaded.events.append(initialEvents); err != nil {
		subscription.Close()
		abortAbandonedPluginTurn(loaded, turnID)
		release()
		return RunReservation{}, err
	}
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		subscription.Close()
		abortAbandonedPluginTurn(loaded, turnID)
		release()
		return RunReservation{}, ErrClosed
	}
	m.runs.Add(1)
	m.mu.Unlock()
	// Only install live bookkeeping once no launch step can fail.
	pruneRuns(loaded.runs, 128)
	loaded.activeRun = turnID
	loaded.runs[turnID] = run
	loaded.mu.Unlock()
	go m.executePrompt(loaded, run, handle, subscription, sessionID)
	return RunReservation{SessionID: sessionID, TurnID: turnID, RunID: turnID}, nil
}

func abortAbandonedPluginTurn(loaded *runtime, _ string) {
	_ = loaded.droid.Abort(context.Background())
}

func (m *Manager) RunPrompt(ctx context.Context, sessionID, prompt string) (PromptResult, error) {
	return m.RunPromptInput(ctx, sessionID, PromptInput{Text: prompt})
}

func (m *Manager) RunPromptInput(ctx context.Context, sessionID string, prompt PromptInput) (PromptResult, error) {
	reservation, err := m.StartPromptInput(ctx, sessionID, prompt)
	if err != nil {
		return PromptResult{}, err
	}
	return m.waitRun(ctx, sessionID, reservation.RunID)
}

func (m *Manager) GetRun(ctx context.Context, sessionID, runID string) (RunProjection, error) {
	if err := m.beginOperation(); err != nil {
		return RunProjection{}, err
	}
	defer m.ops.Done()
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return RunProjection{}, err
	}
	loaded.mu.Lock()
	run := loaded.runs[runID]
	if run != nil {
		record := run.record
		loaded.mu.Unlock()
		return record, nil
	}
	turn, err := loaded.droid.Turn(ctx, droids.TurnID(runID))
	if errors.Is(err, droids.ErrTurnNotFound) {
		// A turn the droid's queue started runs before Kit follows it.
		_, executionErr := loaded.droid.Execution(ctx, droids.TurnID(runID))
		loaded.mu.Unlock()
		if executionErr == nil {
			return RunProjection{ID: runID, SessionID: sessionID, TurnID: runID, Status: RunStatusRunning}, nil
		}
		return RunProjection{}, fmt.Errorf("run %q: %w", runID, ErrNotFound)
	}
	loaded.mu.Unlock()
	if err != nil {
		return RunProjection{}, err
	}
	record := RunProjection{
		ID: runID, SessionID: sessionID, TurnID: runID,
		Status: projectExecutionStatus(turn.Status),
	}
	if turn.Error != nil {
		record.Error = turn.Error.Message
	}
	if record.Status == RunStatusFailed {
		record.CompactionFailure = turnCompactionFailure(turn.Error)
	}
	if record.Status != RunStatusCompleted && record.Error == "" {
		record.Error = "droid execution " + string(turn.Status)
	}
	return record, nil
}

func (m *Manager) waitRun(ctx context.Context, sessionID, runID string) (PromptResult, error) {
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return PromptResult{}, err
	}
	loaded.mu.Lock()
	run := loaded.runs[runID]
	loaded.mu.Unlock()
	if run == nil {
		return PromptResult{}, fmt.Errorf("run %q: %w", runID, ErrNotFound)
	}
	select {
	case <-run.done:
		loaded.mu.Lock()
		result := run.result
		loaded.mu.Unlock()
		return result, nil
	case <-ctx.Done():
		return PromptResult{}, ctx.Err()
	}
}

func (m *Manager) executePrompt(loaded *runtime, run *liveRun, handle droids.ExecutionHandle, subscription droids.Subscription, sessionID string) {
	defer m.runs.Done()
	turnID := run.record.TurnID
	drainDone := make(chan error, 1)
	go func() { drainDone <- m.drainRunEvents(subscription, loaded, sessionID, turnID, turnID) }()
	outcome, waitErr := handle.Wait(context.Background())
	terminalState, continuationErr := continueDroidToTerminal(loaded.droid, handle.TurnID(), outcome.Status)
	waitErr = errors.Join(waitErr, continuationErr)
	if terminalState.Execution != nil {
		outcome.Status = terminalState.Execution.Status
		if outcome.Error == nil {
			outcome.Error = terminalState.Execution.Error
		}
	}
	subscription.Close()
	drainErr := <-drainDone
	if drainErr != nil {
		loaded.events.invalidate()
	}
	result := promptResultFromOutcome(sessionID, turnID, outcome, errors.Join(waitErr, drainErr))

	loaded.transitionMu.Lock()
	loaded.mu.Lock()
	if err := loaded.events.append([]NewEvent{{
		SessionID: sessionID, TurnID: turnID, RunID: turnID,
		Kind: EventRunFinished, Status: result.Status, ErrorKind: result.ErrorKind,
		ErrorMessage: result.ErrorMessage, CompactionFailure: result.CompactionFailure,
	}}); err != nil {
		loaded.events.invalidate()
	}
	run.record.Status = result.Status
	run.record.Error = result.ErrorMessage
	run.record.CompactionFailure = result.CompactionFailure
	run.result = result
	m.finishResourceReactionLocked(loaded, sessionID, turnID)
	if loaded.activeRun == turnID {
		loaded.activeRun = ""
		loaded.signalEventChangedLocked()
	}
	loaded.mu.Unlock()
	if loaded.turnEvents != nil {
		loaded.turnEvents.waitCompleted(turnID)
	}
	loaded.admissionMu.Unlock()
	// Leave queued inputs available for the ordinary restore/edit flow. A policy
	// stop ends this turn; it does not install a persistent session lock.
	policyStop := false
	if outcome.FinalMessage != nil {
		if assistant, ok := outcome.FinalMessage.Message.(droids.AssistantMessage); ok {
			policyStop = assistant.IsPolicyStop()
		}
	}
	m.afterTurnFollowUps(loaded, sessionID)
	if !policyStop {
		m.scheduleAutoName(sessionID)
	}
	// A completed prompt is observable only after its transition lock is
	// released. Callers commonly configure the session after RunPrompt returns;
	// signaling completion while this lock is still held makes that sequence
	// spuriously report ErrConfigureBusy.
	loaded.transitionMu.Unlock()
	close(run.done)
	// A reaction that arrived after the turn's last model call, or
	// while it was ending, is read by a turn of its own.
	m.wakeReactionsIfPending(loaded, sessionID)
}

func promptResultFromOutcome(sessionID, turnID string, outcome droids.Outcome, waitErr error) PromptResult {
	result := PromptResult{SessionID: sessionID, TurnID: turnID, RunID: turnID, Status: projectExecutionStatus(outcome.Status)}
	if outcome.FinalMessage != nil {
		if assistant, ok := outcome.FinalMessage.Message.(droids.AssistantMessage); ok {
			result.Text = assistant.Text()
			result.StopReason = string(assistant.StopReason)
			result.ErrorKind = projectDroidErrorKind(assistant.ErrorKind)
			result.ErrorMessage = assistant.ErrorExplanation()
		}
	}
	if outcome.Error != nil && result.ErrorMessage == "" {
		result.ErrorMessage = outcome.Error.Message
	}
	if result.Status == RunStatusFailed {
		result.CompactionFailure = turnCompactionFailure(outcome.Error)
	}
	if result.Status != RunStatusCompleted && result.ErrorMessage == "" {
		if waitErr != nil {
			result.ErrorMessage = waitErr.Error()
		} else {
			result.ErrorMessage = "droid execution " + string(outcome.Status)
		}
	}
	return result
}

// continueDroidToTerminal resumes turn turnID until it settles. It waits for
// that turn only: the droid may start a queued turn once it settles.
func continueDroidToTerminal(droid *droids.Droid, turnID droids.TurnID, status droids.ExecutionStatus) (droids.QuiescentState, error) {
	state := droids.QuiescentState{TurnID: turnID, Execution: &droids.ExecutionSnapshot{TurnID: turnID, Status: status}}
	var continuationErr error
	for status == droids.ExecutionPaused || status == droids.ExecutionInterrupted || status == droids.ExecutionWaiting {
		if err := droid.Resume(context.Background()); err != nil {
			continuationErr = errors.Join(continuationErr, err)
			if errors.Is(err, droids.ErrUnsafeContinuation) {
				if abortErr := droid.Abort(context.Background()); abortErr != nil {
					return state, errors.Join(continuationErr, abortErr)
				}
			} else if errors.Is(err, droids.ErrClosed) {
				return state, continuationErr
			} else {
				time.Sleep(100 * time.Millisecond)
				continue
			}
		}
		handle, err := droid.Execution(context.Background(), turnID)
		if err != nil {
			return state, errors.Join(continuationErr, err)
		}
		outcome, err := handle.Wait(context.Background())
		if err != nil {
			return state, errors.Join(continuationErr, err)
		}
		state.Execution = &droids.ExecutionSnapshot{TurnID: turnID, QueuedPromptID: outcome.QueuedPromptID, Status: outcome.Status, Error: outcome.Error}
		status = outcome.Status
	}
	return state, continuationErr
}

func projectExecutionStatus(status droids.ExecutionStatus) RunStatus {
	switch status {
	case droids.ExecutionCompleted:
		return RunStatusCompleted
	case droids.ExecutionFailed:
		return RunStatusFailed
	case droids.ExecutionAborted:
		return RunStatusAborted
	default:
		return RunStatusInterrupted
	}
}

func (m *Manager) drainRunEvents(subscription droids.Subscription, loaded *runtime, sessionID, turnID, runID string) error {
	// Once the droid starts another turn from its queue, the cursor stays
	// before that turn's events, so the subscription that follows the turn
	// replays them. Only a turn after this one counts: events recorded while
	// the droid was idle, such as boundaries, carry the previous turn's ID.
	settled, foreign := false, false
	// Plugin dialogs this turn holds, whose events carry no turn.
	pluginDialogs := map[droids.InteractionID]bool{}
	for envelope := range subscription.Events() {
		loaded.mu.Lock()
		var appendErr error
		if envelope.TurnID == droids.TurnID(turnID) {
			events := projectDroidEvent(sessionID, turnID, runID, envelope.Event)
			switch typed := envelope.Event.(type) {
			case droids.InteractionRequested:
				if interactionPlugin(typed.Interaction.Metadata) != nil {
					pluginDialogs[typed.Interaction.ID] = true
				}
			case droids.InteractionSettled:
				loaded.interactions.remember(string(typed.ID))
				if pluginDialogs[typed.ID] {
					delete(pluginDialogs, typed.ID)
					for index := range events {
						events[index].TurnID, events[index].RunID = "", ""
					}
				}
			}
			appendErr = loaded.events.append(events)
			if lifecycle, ok := envelope.Event.(droids.LifecycleEvent); ok && lifecycle.Kind == "turn.settled" {
				settled = true
			}
		} else if settled && envelope.TurnID != "" {
			foreign = true
		}
		if !foreign && envelope.Durable && envelope.Sequence > loaded.eventCursor {
			loaded.eventCursor = envelope.Sequence
			loaded.signalEventChangedLocked()
		}
		loaded.mu.Unlock()
		if appendErr != nil {
			return appendErr
		}
	}
	if err := subscription.Err(); err != nil && !errors.Is(err, context.Canceled) {
		return err
	}
	return nil
}

func (m *Manager) Abort(ctx context.Context, sessionID, runID string) error {
	if err := m.beginOperation(); err != nil {
		return err
	}
	defer m.ops.Done()
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return err
	}
	loaded.mu.Lock()
	defer loaded.mu.Unlock()
	matches := loaded.activeRun == runID
	if !matches {
		return fmt.Errorf("%w: run %q is not current", ErrRunNotAbortable, runID)
	}
	if err := loaded.droid.Abort(ctx); err != nil && !errors.Is(err, droids.ErrNoActiveExecution) {
		return err
	}
	return nil
}

func (m *Manager) Shutdown(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	m.mu.Lock()
	if !m.closed {
		m.closed = true
		if m.catalog != nil {
			close(m.catalog.changed)
			m.catalog = nil
		}
		runtimes := make([]*runtime, 0, len(m.runtimes))
		for sessionID, loaded := range m.runtimes {
			if m.disposals[sessionID] == nil {
				runtimes = append(runtimes, loaded)
			}
		}
		m.runtimes = nil
		m.cancelBash(errBashShutdown)
		m.cancelTaskRuns(errTaskShutdown)
		m.cancelMailbox()
		m.cancelPlugins()
		go m.finishShutdown(runtimes)
	}
	done := m.shutdownDone
	m.mu.Unlock()
	select {
	case <-done:
		m.mu.Lock()
		err := m.shutdownErr
		m.mu.Unlock()
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (m *Manager) finishShutdown(runtimes []*runtime) {
	var shutdownErr error
	for _, loaded := range runtimes {
		loaded.mu.Lock()
		shutdownErr = errors.Join(shutdownErr, loaded.close(context.Background()))
		loaded.mu.Unlock()
	}
	// Closed droids start no more turns, so no follower starts after this.
	m.followMu.Lock()
	m.followClosed = true
	m.followMu.Unlock()
	m.follows.Wait()
	m.admissions.Wait()
	m.loads.Wait()
	m.runs.Wait()
	m.bashRuns.Wait()
	// Tasks start inside an admission, so none starts after this; each one
	// stores its interrupted status before the store closes.
	m.taskRuns.Wait()
	m.taskMu.Lock()
	shutdownErr = errors.Join(shutdownErr, m.taskSettleErr)
	m.taskMu.Unlock()
	m.ops.Wait()
	m.stopResourceUpdates()
	m.cleanups.Wait()
	// Every deletion has committed or failed, so none is lost to a
	// subscriber that reads to the end.
	m.deletions.close()
	// Queued prompts stay in their droids; their annotations are pinned again
	// when a session reloads.
	for _, loaded := range runtimes {
		loaded.mu.Lock()
		m.unpinFollowUpsLocked(loaded, loaded.sessionID)
		loaded.mu.Unlock()
	}
	if m.temporaryDroids {
		shutdownErr = errors.Join(shutdownErr, os.RemoveAll(m.droidDirectory))
	}
	if m.temporaryTaskLogs {
		shutdownErr = errors.Join(shutdownErr, os.RemoveAll(m.taskLogDirectory))
	}
	m.mu.Lock()
	m.shutdownErr = shutdownErr
	close(m.shutdownDone)
	m.mu.Unlock()
}

func (m *Manager) Close() { _ = m.Shutdown(context.Background()) }

func (m *Manager) runtime(ctx context.Context, sessionID string) (*runtime, error) {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return nil, ErrClosed
	}
	if m.deleting[sessionID] {
		m.mu.Unlock()
		return nil, ErrDeleteBusy
	}
	if loaded := m.runtimes[sessionID]; loaded != nil {
		m.mu.Unlock()
		return loaded, nil
	}
	if pending := m.loading[sessionID]; pending != nil {
		m.mu.Unlock()
		select {
		case <-pending.done:
			return pending.runtime, pending.err
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	pending := &runtimeLoad{done: make(chan struct{})}
	m.loading[sessionID] = pending
	m.loads.Add(1)
	m.mu.Unlock()

	loaded, err := m.loadRuntime(ctx, sessionID)
	m.mu.Lock()
	delete(m.loading, sessionID)
	startRecovery := false
	if m.closed || m.deleting[sessionID] {
		if loaded != nil {
			_ = loaded.close(context.Background())
		}
		if m.closed {
			loaded, err = nil, ErrClosed
		} else {
			loaded, err = nil, ErrDeleteBusy
		}
	} else if err == nil {
		m.runtimes[sessionID] = loaded
		loaded.published.Store(true)
		if pending.pluginName != nil && loaded.plugins != nil {
			loaded.plugins.Rename(*pending.pluginName)
		}
		startRecovery = loaded.recovery != nil
		if startRecovery {
			loaded.admissionMu.Lock()
			m.runs.Add(1)
		}
	}
	pending.runtime, pending.err = loaded, err
	close(pending.done)
	m.mu.Unlock()
	if err == nil && loaded.plugins != nil {
		loaded.plugins.Start()
	}
	if err == nil {
		m.scheduleAutoName(sessionID)
		// Peer messages left pending across a restart are read now, or once
		// the resumed turn or restored queue ends.
		m.notePendingReactions(loaded, sessionID)
		// Outcomes of tasks that settled while no runtime was loaded, or
		// before a restart, are delivered now.
		m.noteUndeliveredTaskOutcomes(loaded, sessionID)
	}
	if startRecovery {
		go m.resumeRuntimeWithLimits(loaded, sessionID)
	} else if err == nil {
		// A queue restored without a turn to resume starts now, as a resumed
		// turn's queue starts once it settles.
		m.startRestoredQueue(loaded, sessionID)
	}
	m.loads.Done()
	return loaded, err
}

func (m *Manager) loadRuntime(ctx context.Context, sessionID string) (*runtime, error) {
	record, err := m.sessionRecord(ctx, sessionID)
	if err != nil {
		return nil, err
	}
	if record.ArchivedAt != nil {
		return nil, fmt.Errorf("session %q: %w", sessionID, ErrNotFound)
	}
	beforeNormalizing := record
	record, warnings, err := m.normalizeSessionThinking(ctx, record)
	if err != nil {
		if !m.sessionModelUnresolvable(beforeNormalizing) {
			return nil, err
		}
		// The model is gone, but the session is not: open it under its saved
		// identity so its history stays readable and it can switch models.
		record = beforeNormalizing
		model, modelErr := unavailableSessionModel(record)
		if modelErr != nil {
			return nil, modelErr
		}
		loaded, openErr := m.newDroidFor(ctx, record, &model)
		if openErr != nil {
			return nil, openErr
		}
		loaded.configurationWarnings = []string{boundedReloadWarning(fmt.Sprintf(
			"Model %s/%s is no longer available. Choose another model to continue.",
			record.ModelProvider, record.ModelID,
		))}
		if warning := m.compactionModelWarning(); warning != "" {
			loaded.configurationWarnings = append(loaded.configurationWarnings, warning)
		}
		return loaded, nil
	}
	loaded, err := m.newDroid(ctx, record)
	if err != nil {
		return nil, err
	}
	loaded.configurationWarnings = append([]string(nil), warnings...)
	if warning := m.compactionModelWarning(); warning != "" {
		loaded.configurationWarnings = append(loaded.configurationWarnings, warning)
	}
	return loaded, nil
}

// compactionModelWarning reports a configured compaction model the catalog no
// longer serves. Compaction then uses the session's model.
func (m *Manager) compactionModelWarning() string {
	if m.compactionModel == nil {
		return ""
	}
	selector := m.compactionModel()
	if selector == "" {
		return ""
	}
	if _, err := m.resolveExactModel(selector); err != nil {
		return boundedReloadWarning(fmt.Sprintf("Compaction model %s is no longer available; using the session's model.", selector))
	}
	return ""
}

// sessionModelUnresolvable reports whether the provider catalog no longer
// serves the model a session saved.
func (m *Manager) sessionModelUnresolvable(record SessionRecord) bool {
	_, err := m.providers.Resolve(record.ModelProvider + "/" + record.ModelID)
	return err != nil
}

func (m *Manager) sessionRecord(ctx context.Context, sessionID string) (SessionRecord, error) {
	m.mu.Lock()
	record, temporary := m.temporary[sessionID]
	m.mu.Unlock()
	if temporary {
		return record, nil
	}
	record, err := m.store.GetSession(ctx, sessionID)
	if err != nil {
		return SessionRecord{}, err
	}
	if record.ParentSessionID != "" {
		if parent, lookupErr := m.store.GetSession(ctx, record.ParentSessionID); lookupErr == nil {
			record.ParentSessionName = parent.Name
		}
	}
	return record, nil
}

func (m *Manager) newDroid(ctx context.Context, record SessionRecord) (*runtime, error) {
	return m.newDroidFor(ctx, record, nil)
}

// newDroidFor opens a session runtime. A nil placeholder resolves the
// session's saved model; a placeholder stands in for a model the catalog no
// longer serves, so the session opens and only a turn fails.
func (m *Manager) newDroidFor(ctx context.Context, record SessionRecord, placeholder *droids.Model) (*runtime, error) {
	if !identifier.Valid(record.ID, "session_") {
		return nil, fmt.Errorf("session %q has an invalid droid identity", record.ID)
	}
	workspace := newWorkspaceScope(record.CWD)
	bundle, err := m.bundleBuilder.Build(ctx, record, workspace.CWD)
	if err != nil {
		return nil, fmt.Errorf("build runtime bundle for session %q: %w", record.ID, err)
	}
	var loaded *runtime
	interactions := newSessionInteractions(record.ID, func(event NewEvent) {
		if loaded == nil {
			return
		}
		if err := loaded.events.append([]NewEvent{event}); err != nil {
			loaded.events.invalidate()
		}
	})
	attachInteractions(&bundle, record.ID, interactions)
	m.attachResourceUpdates(&bundle, record.ID)
	bundle.Tools = m.bindBackgroundTasks(record, workspace, append(bundle.Tools, m.boundSessionTools(record, workspace)...))
	var store droids.Store
	closeStore := func() error { return nil }
	if record.Persistent {
		path := filepath.Join(m.droidDirectory, record.ID+".db")
		if record.DroidInitializedAt != nil {
			if _, err := os.Stat(path); err != nil {
				if errors.Is(err, os.ErrNotExist) {
					return nil, fmt.Errorf("%w: %s", ErrDroidStoreMissing, record.ID)
				}
				return nil, err
			}
		}
		sqliteStore, err := sqlitestore.Open(ctx, sqlitestore.Options{Path: path})
		if err != nil {
			return nil, fmt.Errorf("open droid store for session %q: %w", record.ID, err)
		}
		store = sqliteStore
		closeStore = sqliteStore.Close
	} else {
		store = droids.NewMemoryStore()
	}
	var interception *pluginInterceptorBridge
	var turnEvents *pluginTurnEventBridge
	if m.pluginFactory != nil {
		identity, err := identifier.New("interception_")
		if err != nil {
			_ = closeStore()
			return nil, err
		}
		interception = &pluginInterceptorBridge{bootstrap: identity}
		turnEvents = newPluginTurnEventBridge(m.pluginContext)
	}
	queueTurns := &queueTurnFeed{}
	var droid *droids.Droid
	var snapshot droids.Snapshot
	var model droids.Model
	if placeholder == nil {
		droid, snapshot, model, err = m.openDroid(ctx, record, store, bundle, interception, turnEvents, queueTurns)
	} else {
		droid, snapshot, model, err = m.openDroidWithModel(ctx, record, store, bundle, interception, turnEvents, queueTurns, *placeholder)
	}
	if err == nil && placeholder == nil {
		err = droid.ReconcileReasoning(ctx, record.ThinkingLevel, droids.PreserveReasoningEpoch)
		if err != nil {
			_ = droid.Close()
		}
	}
	if err != nil {
		if turnEvents != nil {
			closePluginTurnEventBridge(turnEvents)
		}
		_ = closeStore()
		return nil, fmt.Errorf("open runtime for session %q: %w", record.ID, err)
	}
	if record.Persistent && record.DroidInitializedAt == nil {
		if err := m.store.MarkDroidInitialized(ctx, record.ID, time.Now().UTC()); err != nil {
			if turnEvents != nil {
				closePluginTurnEventBridge(turnEvents)
			}
			_ = droid.Close()
			_ = closeStore()
			return nil, err
		}
		m.publishCatalog(CatalogChange{Kind: CatalogSessionUpdated, ID: record.ID})
	}
	events, err := newEventLog()
	if err != nil {
		if turnEvents != nil {
			closePluginTurnEventBridge(turnEvents)
		}
		_ = droid.Close()
		_ = closeStore()
		return nil, err
	}
	if turnEvents != nil {
		turnEvents.droid.Store(droid)
	}
	loaded = &runtime{
		sessionID: record.ID, queueTurns: queueTurns,
		cleanupOwner: &m.cleanups,
		interception: interception, turnEvents: turnEvents, droid: droid, model: model, store: store, closeStore: closeStore, bundle: cloneRuntimeBundle(bundle),
		workspace: workspace, events: events, eventCursor: snapshot.LastEvent, eventChanged: make(chan struct{}),
		runs: make(map[string]*liveRun), interactions: interactions,
		pluginImages: pluginImageStore{sessionID: record.ID, store: m.attachments},
	}
	loaded.pluginContributions.initialize(bundle.Subagents, bundle.Skills, droid)
	interactions.setDroid(droid)
	quiescent, err := droid.WaitQuiescent(ctx)
	if err != nil {
		_ = loaded.close(context.Background())
		return nil, err
	}
	// A waiting turn is followed as a run, as an interrupted one is resumed:
	// its answer continues it.
	if quiescent.Execution != nil && (quiescent.Execution.Status == droids.ExecutionPaused || quiescent.Execution.Status == droids.ExecutionInterrupted || quiescent.Execution.Status == droids.ExecutionWaiting) {
		turnID := string(quiescent.TurnID)
		run := &liveRun{record: RunProjection{ID: turnID, SessionID: record.ID, TurnID: turnID, Status: RunStatusRunning}, done: make(chan struct{}), autonomous: quiescent.Execution.BoundaryReaction}
		loaded.activeRun = turnID
		loaded.runs[turnID] = run
		copy := *quiescent.Execution
		loaded.recovery = &copy
		_ = loaded.events.append([]NewEvent{{SessionID: record.ID, TurnID: turnID, RunID: turnID, Kind: EventRunStarted, Status: RunStatusRunning}})
		loaded.events.invalidate()
	}
	loaded.mu.Lock()
	m.restoreFollowUpsLocked(ctx, loaded, record.ID)
	loaded.mu.Unlock()
	queueTurns.bind(func() bool { return m.startFollowingQueueTurns(loaded, record.ID) })
	if m.pluginFactory != nil {
		loaded.plugins = m.pluginFactory(m.pluginContext, PluginSession{ID: record.ID, Name: record.Name, CWD: record.CWD, SubagentNames: pluginSubagentNames(bundle.Subagents), ClientToolsChanged: loaded.refreshPluginContributions}, func() { loaded.refreshPluginContributions(); loaded.events.invalidate() })
		if loaded.plugins != nil {
			turnEvents.binding.Store(&pluginTurnEventBinding{host: loaded.plugins})
		}
		var policy PluginInterceptorHost = emptyPluginInterception{identity: interception.bootstrap}
		if host, ok := loaded.plugins.(PluginInterceptorHost); ok {
			policy = host
		}
		interception.binding.Store(&pluginInterceptorBinding{host: policy})
		if host, ok := loaded.plugins.(PluginToastHost); ok {
			host.SetToastObserver(loaded.pluginNotifications.publish)
		}
		if host, ok := loaded.plugins.(PluginStatusHost); ok {
			loaded.pluginStatus = newPluginStatusFeed(host, record, snapshot)
			loaded.events.observe(loaded.pluginStatus.observe)
		}
		if host, ok := loaded.plugins.(PluginInteractionHost); ok {
			host.SetInteractionObserver(func(ctx context.Context, input PluginInteractionInput, available func() bool) (PluginInteractionResult, error) {
				return loaded.interactions.askPlugin(ctx, input, available)
			})
		}
		if host, ok := loaded.plugins.(PluginURLHost); ok {
			host.SetURLObserver(func(ctx context.Context, request PluginURLRequest, current func() bool) error {
				return m.requestPluginURL(ctx, loaded, record.ID, request, current)
			})
		}
		if host, ok := loaded.plugins.(PluginClientHost); ok {
			host.SetClientPluginCallObserver(func(ctx context.Context, call ClientPluginCall) error {
				return m.publishClientPluginCall(ctx, loaded, record.ID, EventClientPluginCallRequested, call)
			}, func(call ClientPluginCall) {
				// A runtime that no longer owns the session has no stream to tell.
				_ = m.publishClientPluginCall(context.Background(), loaded, record.ID, EventClientPluginCallResolved, call)
			})
		}
		if host, ok := loaded.plugins.(PluginMessageHost); ok {
			host.SetMessageObserver(func(ctx context.Context, input PluginMessageInput, current func() bool) (PluginMessageResult, error) {
				return m.submitPluginMessage(ctx, loaded, record.ID, input, current)
			})
		}
		if host, ok := loaded.plugins.(PullRequestStatusHost); ok {
			// An unpublished runtime may be closed under m.mu, which waits for
			// this informer, so only a published one reacts at once. Loading
			// wakes the session for a reaction recorded before that.
			sessionID := record.ID
			react := &pullRequestReactor{
				start: func(ctx context.Context, boundary droids.BoundaryMessage, admit func() bool) bool {
					return loaded.published.Load() && m.reactToPullRequestStatus(ctx, loaded, sessionID, boundary, admit)
				},
				wake: func() {
					if loaded.published.Load() {
						m.wakeReactions(sessionID)
					}
				},
			}
			if err := startPullRequestInformer(sessionID, loaded, host, react); err != nil {
				_ = loaded.close(context.Background())
				return nil, fmt.Errorf("subscribe to pull request status: %w", err)
			}
		}
	}
	if m.pluginSubagents != nil && loaded.plugins != nil {
		cleanup, err := m.pluginSubagents.RegisterPluginCatalogProvider(record.ID, loaded.appliedPluginSubagentCatalog)
		if err != nil {
			_ = loaded.close(context.Background())
			return nil, fmt.Errorf("register plugin subagent catalog: %w", err)
		}
		loaded.closePluginSubagentCatalog = cleanup
	}
	return loaded, nil
}

func (m *Manager) applyModelContextWindow(selector string, model droids.Model) droids.Model {
	if m.modelContextWindow != nil {
		if contextWindow := m.modelContextWindow(selector); contextWindow > 0 {
			return model.WithContextWindow(contextWindow)
		}
	}
	return model
}

func (m *Manager) openDroid(ctx context.Context, record SessionRecord, store droids.Store, bundle RuntimeBundle, interception *pluginInterceptorBridge, turnEvents *pluginTurnEventBridge, queueTurns *queueTurnFeed) (*droids.Droid, droids.Snapshot, droids.Model, error) {
	selector := record.ModelProvider + "/" + record.ModelID
	model, err := m.resolveExactModel(selector)
	if err != nil {
		return nil, droids.Snapshot{}, droids.Model{}, err
	}
	if canonical := model.Provider + "/" + model.ID; canonical != selector {
		return nil, droids.Snapshot{}, droids.Model{}, fmt.Errorf("resolved model %q as %q", selector, canonical)
	}
	return m.openDroidWithModel(ctx, record, store, bundle, interception, turnEvents, queueTurns, model)
}

// openDroidWithModel opens record's runtime on model, which the caller has
// already resolved or built.
func (m *Manager) openDroidWithModel(ctx context.Context, record SessionRecord, store droids.Store, bundle RuntimeBundle, interception *pluginInterceptorBridge, turnEvents *pluginTurnEventBridge, queueTurns *queueTurnFeed, model droids.Model) (*droids.Droid, droids.Snapshot, droids.Model, error) {
	selector := model.Provider + "/" + model.ID
	model = m.applyModelContextWindow(selector, model)
	config := droids.Config{
		Store: store, Model: model,
		Reasoning: record.ThinkingLevel, SystemPrompt: bundle.Prompt.Prompt,
		Tools: bundle.Tools,
		// Kit follows every turn its queue starts, even across a restart.
		TrackStartedPrompts: true,
	}
	if m.compactionModel != nil {
		compactionSelector := m.compactionModel()
		if compactionSelector != "" {
			// A compaction model that left the catalog must not block the
			// session; the load reports it and compaction uses the session model.
			if compactionModel, resolveErr := m.resolveExactModel(compactionSelector); resolveErr == nil {
				config.Compaction.Model = m.applyModelContextWindow(compactionSelector, compactionModel)
			}
		}
	}
	if turnEvents != nil {
		config.TurnSettled = turnEvents.turnSettled
	}
	config.TurnStarted = func(id droids.TurnID) {
		if turnEvents != nil {
			turnEvents.started(id)
		}
		queueTurns.started(id)
	}
	if interception != nil {
		config.BeforeToolCall = interception.before
		config.BeforeToolCallIdentity = interception.identity
	}
	droid, err := droids.Spawn(ctx, droids.ConversationID(record.ID), config)
	if err != nil {
		return nil, droids.Snapshot{}, droids.Model{}, err
	}
	snapshot, err := droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
	if err != nil {
		_ = droid.Close()
		return nil, droids.Snapshot{}, droids.Model{}, err
	}
	return droid, snapshot, model, nil
}

func (m *Manager) resumeRuntimeWithLimits(loaded *runtime, sessionID string) {
	acquiredReactionSlot := false
	if loaded.recovery != nil && loaded.recovery.BoundaryReaction {
		select {
		case m.mailboxSlots <- struct{}{}:
			acquiredReactionSlot = true
		case <-m.mailboxContext.Done():
		}
	}
	m.resumeRuntime(loaded, sessionID)
	if acquiredReactionSlot {
		<-m.mailboxSlots
	}
}

func (m *Manager) resumeRuntime(loaded *runtime, sessionID string) {
	defer m.runs.Done()
	loaded.mu.Lock()
	turnID := loaded.activeRun
	run := loaded.runs[turnID]
	loaded.mu.Unlock()
	if run == nil {
		loaded.admissionMu.Unlock()
		return
	}
	subscription, err := loaded.droid.Subscribe(context.Background(), droids.SubscribeOptions{After: loaded.eventCursor, IncludeTransient: true, Buffer: 256})
	if err != nil {
		abortErr := loaded.droid.Abort(context.Background())
		state, waitErr := loaded.droid.WaitQuiescent(context.Background())
		status := RunStatusInterrupted
		if abortErr == nil && waitErr == nil && state.Execution != nil {
			status = projectExecutionStatus(state.Execution.Status)
		}
		result := PromptResult{
			SessionID: sessionID, TurnID: turnID, RunID: turnID, Status: status,
			ErrorMessage: "resume event subscription: " + errors.Join(err, abortErr, waitErr).Error(),
		}
		loaded.mu.Lock()
		loaded.events.invalidate()
		run.record.Status, run.record.Error, run.record.CompactionFailure, run.result = result.Status, result.ErrorMessage, result.CompactionFailure, result
		loaded.activeRun = ""
		loaded.signalEventChangedLocked()
		close(run.done)
		loaded.mu.Unlock()
		loaded.admissionMu.Unlock()
		m.startRestoredQueue(loaded, sessionID)
		m.wakeReactionsIfPending(loaded, sessionID)
		return
	}
	drainDone := make(chan error, 1)
	go func() { drainDone <- m.drainRunEvents(subscription, loaded, sessionID, turnID, turnID) }()
	state, waitErr := continueDroidToTerminal(loaded.droid, droids.TurnID(turnID), droids.ExecutionInterrupted)
	subscription.Close()
	drainErr := <-drainDone
	if drainErr != nil {
		loaded.events.invalidate()
	}
	outcome := droids.Outcome{Status: droids.ExecutionInterrupted}
	if state.Execution != nil {
		outcome.Status, outcome.Error = state.Execution.Status, state.Execution.Error
	}
	result := promptResultFromOutcome(sessionID, turnID, outcome, errors.Join(waitErr, drainErr))
	loaded.mu.Lock()
	if err := loaded.events.append([]NewEvent{{SessionID: sessionID, TurnID: turnID, RunID: turnID, Kind: EventRunFinished, Status: result.Status, ErrorKind: result.ErrorKind, ErrorMessage: result.ErrorMessage, CompactionFailure: result.CompactionFailure}}); err != nil {
		loaded.events.invalidate()
	}
	run.record.Status, run.record.Error, run.record.CompactionFailure, run.result = result.Status, result.ErrorMessage, result.CompactionFailure, result
	loaded.activeRun = ""
	loaded.signalEventChangedLocked()
	close(run.done)
	loaded.mu.Unlock()
	loaded.admissionMu.Unlock()
	// Prompts queued behind the resumed turn start once it has settled.
	m.startRestoredQueue(loaded, sessionID)
	m.wakeReactionsIfPending(loaded, sessionID)
}

func (r *runtime) close(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	done := r.startClose()
	select {
	case <-done:
		r.closeMu.Lock()
		err := r.closeErr
		r.closeMu.Unlock()
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

// startClose establishes cleanup ownership synchronously but never waits. It is
// safe for quarantine paths that still hold runtime transition locks.
func (r *runtime) startClose() <-chan struct{} {
	r.closeMu.Lock()
	defer r.closeMu.Unlock()
	if !r.closeStarted {
		r.closeStarted = true
		r.closeDone = make(chan struct{})
		if r.cleanupOwner != nil {
			r.cleanupOwner.Add(1)
		}
		go r.finishClose()
	}
	return r.closeDone
}

func (r *runtime) finishClose() {
	defer func() {
		if r.cleanupOwner != nil {
			r.cleanupOwner.Done()
		}
	}()
	var cleanupErr error
	// Views need nothing from the teardown below, so their streams end
	// first rather than waiting on it.
	r.viewReveals.close()
	if r.pullRequestInformerCancel != nil {
		r.pullRequestInformerCancel()
	}
	if r.pullRequestInformerSource != nil {
		r.pullRequestInformerSource.Close()
	}
	if r.pullRequestInformerDone != nil {
		<-r.pullRequestInformerDone
	}
	if r.turnEvents != nil {
		cleanupErr = r.turnEvents.close(context.Background())
	}
	// Subagents stop offering client-hosted tools before the host that runs
	// them closes.
	r.clientTools.close()
	if r.plugins != nil {
		cleanupErr = errors.Join(cleanupErr, r.plugins.Close(context.Background()))
	}
	// Close MCP after plugins, so plugin-driven tool calls have already stopped,
	// and before the droid shuts down, so in-flight namespace calls are cancelled
	// while the loop that owns them still exists.
	if r.bundle.MCP != nil {
		ctx, cancel := context.WithTimeout(context.Background(), mcpCloseDeadline)
		cleanupErr = errors.Join(cleanupErr, mcpruntime.CloseManager(ctx, r.bundle.MCP))
		cancel()
	}
	if r.closePluginSubagentCatalog != nil {
		r.closePluginSubagentCatalog()
	}
	// Keep notification subscribers available through plugin cleanup so a final
	// shutdown failure can still reach attached clients. No plugin callback can
	// publish after Close returns.
	r.pluginNotifications.close()
	cleanupErr = errors.Join(cleanupErr, r.droid.Shutdown(context.Background()), r.closeStore())
	r.closeMu.Lock()
	r.closeErr = cleanupErr
	close(r.closeDone)
	r.closeMu.Unlock()
}

func pruneRuns(runs map[string]*liveRun, limit int) {
	for len(runs) >= limit {
		removed := false
		for id, run := range runs {
			if run.record.Status != RunStatusRunning {
				delete(runs, id)
				removed = true
				break
			}
		}
		if !removed {
			return
		}
	}
}

// beginAdmission admits a prompt, bash command, or plugin message, which
// calls endAdmission when it has started or failed. It is refused once the
// server stops.
func (m *Manager) beginAdmission() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed || m.stopping {
		return ErrClosed
	}
	m.admissions.Add(1)
	m.admitting++
	m.workEpoch++
	return nil
}

// endAdmission ends an admission beginAdmission began.
func (m *Manager) endAdmission() {
	m.mu.Lock()
	m.admitting--
	m.workEpoch++
	m.mu.Unlock()
	m.admissions.Done()
}

// beginTransition begins configuring, compacting, or reloading sessionID,
// which calls endTransition when done. StopIfIdle counts the session as
// working meanwhile, and it is refused once the server stops.
func (m *Manager) beginTransition(sessionID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed || m.stopping {
		return ErrClosed
	}
	m.ops.Add(1)
	m.workEpoch++
	if m.transitioning == nil {
		m.transitioning = make(map[string]int)
	}
	m.transitioning[sessionID]++
	return nil
}

// endTransition ends a transition beginTransition began.
func (m *Manager) endTransition(sessionID string) {
	m.mu.Lock()
	if m.transitioning[sessionID]--; m.transitioning[sessionID] <= 0 {
		delete(m.transitioning, sessionID)
	}
	loaded := m.runtimes[sessionID]
	m.mu.Unlock()
	// A reaction that arrived during the transition waits on no turn.
	if loaded != nil && (loaded.reactionsPending.Load() || loaded.taskOutcomesPending.Load()) {
		m.wakeReactions(sessionID)
	}
	m.ops.Done()
}

// refusesWork reports whether StopIfIdle stopped the server.
func (m *Manager) refusesWork() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.stopping
}

func (m *Manager) beginOperation() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return ErrClosed
	}
	m.ops.Add(1)
	return nil
}

func projectDroidErrorKind(kind droids.ErrorKind) ProviderErrorKind {
	switch kind {
	case droids.ErrorAuthentication:
		return ProviderErrorAuthentication
	case droids.ErrorEntitlement:
		return ProviderErrorEntitlement
	case droids.ErrorUsageLimit:
		return ProviderErrorUsageLimit
	case droids.ErrorRateLimit:
		return ProviderErrorRateLimit
	case droids.ErrorTransport:
		return ProviderErrorTransport
	case droids.ErrorProtocol:
		return ProviderErrorProtocol
	default:
		return ""
	}
}

func validateThinkingLevel(model droids.Model, level string) error {
	if level == "" {
		return nil
	}
	if level == "none" || level == "off" {
		// These APIs turn reasoning off only on models that list "none".
		if (model.API != droids.ModelAPIOpenAIResponses && model.API != droids.ModelAPIOpenAICodexResponses &&
			model.API != droids.ModelAPIGoogleInteractions && model.ReasoningMode != droids.ReasoningModeRequired) || !model.Reasoning {
			return nil
		}
		for _, supported := range model.ReasoningLevels {
			if supported == "none" {
				return nil
			}
		}
		return fmt.Errorf("model %q does not support disabling reasoning", model.ID)
	}
	if !model.Reasoning {
		return fmt.Errorf("model %q does not support reasoning", model.ID)
	}
	for _, supported := range model.ReasoningLevels {
		if supported == level {
			return nil
		}
	}
	return fmt.Errorf("model %q does not support reasoning level %q", model.ID, level)
}
