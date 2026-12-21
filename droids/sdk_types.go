package droids

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"time"
)

// Input is role-safe caller input.
type Input struct {
	Content []InputContent
}

// InputContent is content accepted from callers.
type InputContent interface{ isInputContent() }

// TextInput is caller-provided text.
type TextInput struct {
	Text         string
	AttachmentID string
	Filename     string
	MediaType    string
}

func (TextInput) isInputContent() {}

// DisplayAttachmentInput retains an attachment reference in the conversation without
// including it in requests, context measurement, or compaction summaries.
type DisplayAttachmentInput struct {
	AttachmentID string
	Filename     string
	MediaType    string
}

func (DisplayAttachmentInput) isInputContent() {}

// AnnotationInput is one canonical model-facing annotation bundle plus the
// immutable structured snapshots retained with the user message.
type AnnotationInput struct {
	SubmissionID string
	Text         string
	Annotations  []SubmittedAnnotation
}

// PromptCommandInput is a user prompt expanded from a prompt command. Text is
// the expansion sent to the model; Name, Arguments, and Source record what the
// user invoked. The expansion is fixed when the prompt is submitted.
type PromptCommandInput struct {
	Name      string
	Arguments string
	Source    string
	Text      string
}

func (PromptCommandInput) isInputContent() {}

// SubmittedAnnotation is immutable evidence accepted with one user message.
// Kind is "workspace_file" or "working_tree_diff", whose Path is relative,
// or "host_file", whose Path is a cleaned absolute path on the host.
type SubmittedAnnotation struct {
	ID                uint64 `json:"id"`
	Kind              string `json:"kind"`
	WorkspaceID       string `json:"workspace_id,omitempty"`
	TargetID          string `json:"target_id,omitempty"`
	TargetRevision    string `json:"target_revision,omitempty"`
	TargetWorkspaceID string `json:"target_workspace_id,omitempty"`
	TargetKind        string `json:"target_kind,omitempty"`
	TargetBaseKind    string `json:"target_base_kind,omitempty"`
	TargetBaseOID     string `json:"target_base_oid,omitempty"`
	TargetHeadKind    string `json:"target_head_kind,omitempty"`
	TargetHeadOID     string `json:"target_head_oid,omitempty"`
	Side              string `json:"side,omitempty"`
	Path              string `json:"path"`
	FileRevision      string `json:"file_revision"`
	StartLine         int    `json:"start_line"`
	EndLine           int    `json:"end_line"`
	Preview           string `json:"preview"`
	Truncated         bool   `json:"truncated,omitempty"`
	Body              string `json:"body"`
}

func (AnnotationInput) isInputContent() {}

// FileInput is caller-provided file or image content. Providers select their
// representation from MediaType.
type FileInput struct {
	Filename     string
	MediaType    string
	URL          string
	AttachmentID string
}

func (FileInput) isInputContent() {}

// NewFileInputURL validates a caller-provided file or image URL.
func NewFileInputURL(filename, mediaType, rawURL string) (FileInput, error) {
	parsed, err := validateMediaType(mediaType)
	if err != nil {
		return FileInput{}, err
	}
	if filename == "" && !strings.HasPrefix(strings.ToLower(parsed), "image/") {
		return FileInput{}, fmt.Errorf("filename is required for non-image input")
	}
	if err := validateContentSource(rawURL, mediaType); err != nil {
		return FileInput{}, err
	}
	return FileInput{Filename: filename, MediaType: mediaType, URL: rawURL}, nil
}

// NewFileInputData constructs caller-provided inline file or image data.
func NewFileInputData(filename, mediaType string, data []byte) FileInput {
	return FileInput{Filename: filename, MediaType: mediaType, URL: dataURL(mediaType, data)}
}

// MessageEnvelope gives a canonical message durable identity and ordering
// metadata.
type MessageEnvelope struct {
	ID             MessageID
	Sequence       uint64
	ConversationID ConversationID
	TurnID         TurnID
	CreatedAt      time.Time
	Message        Message
}

// BoundaryMessage carries non-user agent-domain information into context.
type BoundaryMessage struct {
	// ID makes this materialized boundary identifiable when non-empty.
	ID string
	// ReceiptIDs atomically acknowledge source records represented by this
	// boundary. When empty, a non-empty ID is also its sole receipt.
	ReceiptIDs []string
	Kind       string
	Source     string
	Content    []InputContent
	Details    json.RawMessage
}

// BoundaryStatus reports durable receipt and turn-consumption state.
type BoundaryStatus struct {
	Received bool
	Pending  bool
	TurnID   TurnID
}

// PromptOptions controls prompt admission behavior.
type PromptOptions struct {
	// Steer requires an active turn and durably adds the input at its next model
	// boundary. It returns ErrConflict rather than starting a new turn when idle.
	Steer bool
	// SteerInteraction restricts steering to one pending interaction owned by
	// the active turn. A stale or standalone ID returns ErrInteractionNotFound without
	// admitting the message. It requires Steer.
	SteerInteraction InteractionID
	// DeclineInteraction settles one standalone interaction atomically with
	// starting a turn. A stale ID is ignored. It cannot be used with Steer.
	DeclineInteraction InteractionID
	// AdmissionKey makes immediate prompt admission idempotent for an embedding
	// application crossing its own durable boundary. Reuse with different input
	// returns ErrConflict. Steering does not accept admission keys.
	AdmissionKey string
}

// RetryPolicy configures droid-owned provider retries.
type RetryPolicy struct {
	Enabled          bool
	MaxRetries       int
	BaseDelay        time.Duration
	MaxDelay         time.Duration
	UseProviderDelay bool
}

// DefaultRetryPolicy returns the SDK retry defaults.
func DefaultRetryPolicy() RetryPolicy {
	return RetryPolicy{
		Enabled: true, MaxRetries: 3, BaseDelay: 2 * time.Second,
		MaxDelay: 60 * time.Second, UseProviderDelay: true,
	}
}

// ExecutionBudget optionally bounds model cycles in one attempt. Zero is
// unbounded.
type ExecutionBudget struct {
	MaxModelCycles uint64
}

// ExecutionPolicy configures local execution bounds.
type ExecutionPolicy struct {
	Budget           ExecutionBudget
	ToolExecution    ExecutionMode
	MaxParallelTools int
	// MaxRepeatedToolFailures is how many times in a row one turn may make
	// the same tool call, with the same arguments, and have it fail. The
	// turn fails, with DroidErrorRepeatedToolFailure, when a call reaches
	// it, so a model that keeps repeating a call it can't fix doesn't spend
	// without end. Zero means the default of 5; a negative value is
	// unbounded.
	MaxRepeatedToolFailures int
}

// CompactionConfig contains the only public automatic-compaction overrides.
type CompactionConfig struct {
	Prompt string
	// Model is an optional resolved alternate model. Its zero value uses the active model.
	Model Model
}

// ToolContext identifies the durable call being processed.
type ToolContext struct {
	// BeforeHookIdentity is the durable policy identity captured at admission.
	BeforeHookIdentity string
	ConversationID     ConversationID
	TurnID             TurnID
	AttemptID          AttemptID
	ToolCallID         ToolCallID
}

// BeforeToolCallHook runs from a durable pre-execution hook phase.
type BeforeToolCallHook func(context.Context, ToolContext, ToolCall) (BeforeToolResult, error)

// AfterToolCallHook runs after the raw tool result is durable.
type AfterToolCallHook func(context.Context, ToolContext, ToolResult) (*ToolResult, error)

// Config configures one autonomous droid.
type Config struct {
	Store        Store
	Model        Model
	SystemPrompt string
	Reasoning    string
	Tools        []AnyTool

	Retry      *RetryPolicy
	Execution  *ExecutionPolicy
	Compaction CompactionConfig

	// BeforeToolCallIdentity optionally fences a before-hook policy across admission
	// and recovery. It must return nonempty UTF-8 of at most 256 bytes, be quick,
	// and support concurrent calls. Runtime authority is not held during lookup.
	BeforeToolCallIdentity func() string
	BeforeToolCall         BeforeToolCallHook
	AfterToolCall          AfterToolCallHook

	// TurnStarted runs after durable admission and before model or tool activity.
	// TurnSettled runs after a terminal state is durable and before handle completion.
	// Both must be quick, nonblocking, and safe for concurrent runtime ownership.
	TurnStarted func(TurnID)
	TurnSettled func(TurnID)

	// TrackStartedPrompts keeps each queued prompt that starts a turn until
	// the application acknowledges it with AcknowledgeStarted, across
	// restarts. While 128 are unacknowledged, the queue waits. Without it, a
	// started prompt is forgotten when its turn settles.
	TrackStartedPrompts bool
}

// ForkOptions configures the independent Store used by a forked conversation.
type ForkOptions struct {
	Store Store
}

// ForkPoint identifies the exact settled source revision inherited by a fork.
type ForkPoint struct {
	ConversationID ConversationID `json:"conversation_id"`
	Revision       uint64         `json:"revision"`
	LastEvent      EventSequence  `json:"last_event"`
}

// ForkResult contains a newly attached child droid and its durable lineage.
type ForkResult struct {
	Droid *Droid
	Point ForkPoint
}

// ExecutionHandle observes one admitted execution without exposing its internal
// identity.
type ExecutionHandle interface {
	TurnID() TurnID
	Wait(context.Context) (Outcome, error)
	Snapshot(context.Context) (ExecutionSnapshot, error)
}

// ExecutionStatus describes current or terminal execution state.
type ExecutionStatus string

const (
	ExecutionReady    ExecutionStatus = "ready"
	ExecutionRunning  ExecutionStatus = "running"
	ExecutionRetrying ExecutionStatus = "retrying"
	ExecutionPausing  ExecutionStatus = "pausing"
	ExecutionPaused   ExecutionStatus = "paused"
	// ExecutionWaiting is a turn whose tool calls wait for the person to
	// answer declared interactions. It survives restarts, and the last answer
	// continues it.
	ExecutionWaiting     ExecutionStatus = "waiting"
	ExecutionAborting    ExecutionStatus = "aborting"
	ExecutionCompleted   ExecutionStatus = "completed"
	ExecutionFailed      ExecutionStatus = "failed"
	ExecutionAborted     ExecutionStatus = "aborted"
	ExecutionInterrupted ExecutionStatus = "interrupted"
)

// DroidErrorKind classifies stable runtime outcomes.
type DroidErrorKind string

const (
	DroidErrorProvider    DroidErrorKind = "provider"
	DroidErrorTool        DroidErrorKind = "tool"
	DroidErrorPersistence DroidErrorKind = "persistence"
	DroidErrorCompaction  DroidErrorKind = "compaction"
	DroidErrorUnsafe      DroidErrorKind = "unsafe_continuation"
	DroidErrorInternal    DroidErrorKind = "internal"
	// DroidErrorRepeatedToolFailure is a turn stopped because the model made
	// the same failing tool call ExecutionPolicy.MaxRepeatedToolFailures
	// times in a row.
	DroidErrorRepeatedToolFailure DroidErrorKind = "repeated_tool_failure"
)

// DroidError is safe, bounded terminal diagnostic information.
type DroidError struct {
	Kind      DroidErrorKind
	Message   string
	Retryable bool
	// CompactionFailure classifies a DroidErrorCompaction failure. It is
	// empty for other kinds and for failures recorded before it existed.
	CompactionFailure CompactionFailureReason
	Cause             error `json:"-"`
}

// ProviderRetry is the authoritative retry delay for an execution.
type ProviderRetry struct {
	Count   int
	RetryAt time.Time
}

// CompactionSnapshot is one active automatic context compaction.
type CompactionSnapshot struct {
	ID     string
	TurnID TurnID
}

// ExecutionSnapshot is the current execution projection.
type ExecutionSnapshot struct {
	TurnID TurnID
	// QueuedPromptID identifies the queued prompt that started the turn.
	QueuedPromptID   QueuedPromptID
	Status           ExecutionStatus
	BoundaryReaction bool
	Reason           string
	Error            *DroidError
	Retry            *ProviderRetry
	Compaction       *CompactionSnapshot
}

// Outcome is one execution's terminal or paused result.
type Outcome struct {
	ConversationID ConversationID
	TurnID         TurnID
	// QueuedPromptID identifies the queued prompt that started the turn.
	QueuedPromptID QueuedPromptID
	Status         ExecutionStatus
	FinalMessage   *MessageEnvelope
	Error          *DroidError
	CheckpointID   CheckpointID
	Usage          Usage
}

// QuiescentKind distinguishes ready, paused, and recoverable droids.
type QuiescentKind string

const (
	QuiescentSettled     QuiescentKind = "settled"
	QuiescentPaused      QuiescentKind = "paused"
	QuiescentRecoverable QuiescentKind = "recoverable"
	// QuiescentWaiting is a turn waiting for the person to answer.
	QuiescentWaiting QuiescentKind = "waiting"
)

// QuiescentState describes an atomic non-running droid state.
type QuiescentState struct {
	Kind      QuiescentKind
	TurnID    TurnID
	Execution *ExecutionSnapshot
	LastEvent EventSequence
}

// ConversationSnapshot is the conversation-level snapshot header.
type ConversationSnapshot struct {
	ID         ConversationID
	Revision   uint64
	ForkedFrom *ForkPoint
}

// PendingBoundarySnapshot is one durable external boundary awaiting a safe
// model-context boundary.
type PendingBoundarySnapshot struct {
	Message    BoundaryMessage
	AcceptedAt time.Time
}

// PendingInputSnapshot reports durable pending steering and boundary state.
type PendingInputSnapshot struct {
	Steering int
	// Queued counts prompts waiting to start turns; Droid.Queue lists them.
	Queued     int
	Boundary   int
	Boundaries []PendingBoundarySnapshot
	// Interactions are the pending interactions, oldest first.
	Interactions []Interaction
}

// ContextSnapshot reports the active provider context checkpoint.
type ContextSnapshot struct {
	CheckpointID CheckpointID
	Messages     int
	Usage        ContextUsage
}

// ContextTarget identifies a model configuration against which active context
// should be measured or compacted.
type ContextTarget struct {
	Model     Model
	Reasoning string
}

// ContextAssessment reports whether settled active context is replayable and
// fits one target model configuration.
type ContextAssessment struct {
	Target             ContextTarget
	Usage              ContextUsage
	ReplayCompatible   bool
	RequiresCompaction bool
}

// CompactContextOptions configures one idempotent, quiescent context
// adaptation. OperationID, Target, and Force must remain stable across
// ambiguous retries.
type CompactContextOptions struct {
	OperationID string
	Target      ContextTarget
	// Force requests compaction even when context is replayable and below the
	// automatic compaction threshold. Empty context remains a no-op.
	Force bool
}

// CompactContextResult describes the durable outcome of one context-adaptation
// operation.
type CompactContextResult struct {
	OperationID  string
	Target       ContextTarget
	Forced       bool
	Compacted    bool
	CheckpointID CheckpointID
	Before       ContextUsage
	After        ContextUsage
}

// SnapshotOptions bounds recent diagnostic history.
type SnapshotOptions struct {
	RecentMessageLimit int
}

// Snapshot is a bounded, atomic droid projection.
type Snapshot struct {
	Conversation ConversationSnapshot
	Recent       MessagePage
	Active       *ExecutionSnapshot
	Pending      PendingInputSnapshot
	Context      ContextSnapshot
	Usage        SessionUsage
	LastEvent    EventSequence
}

// TurnSnapshot is the durable terminal state of one settled turn.
type TurnSnapshot struct {
	ID TurnID
	// QueuedPromptID identifies the queued prompt that started the turn.
	QueuedPromptID QueuedPromptID
	Status         ExecutionStatus
	Error          *DroidError
	Usage          Usage
	// FinalMessage is the turn's final message, when it produced one.
	FinalMessage *MessageEnvelope
}

// HistoryQuery pages canonical messages.
type HistoryQuery struct {
	After      uint64
	Before     uint64
	Limit      int
	Descending bool
}

// MessagePage is one page of canonical diagnostic messages.
type MessagePage struct {
	Messages []MessageEnvelope
	Next     uint64
	HasMore  bool
}

// SubscribeOptions configures durable replay and transient delivery.
type SubscribeOptions struct {
	After            EventSequence
	IncludeTransient bool
	Buffer           int
}

// EventEnvelope anchors one event to durable droid identities.
type EventEnvelope struct {
	Sequence       EventSequence
	Durable        bool
	OccurredAt     time.Time
	ConversationID ConversationID
	TurnID         TurnID
	AttemptID      AttemptID
	Event          Event
}

// LifecycleEvent is the generic, versioned event payload used by the core
// state machine. Provider stream events retain their existing concrete types.
type LifecycleEvent struct {
	Kind string
	Data json.RawMessage
}

func (LifecycleEvent) isEvent() {}

// Subscription is a bounded droid event stream.
type Subscription interface {
	Events() <-chan EventEnvelope
	Err() error
	Close()
}
