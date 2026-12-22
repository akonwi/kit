// Package protocol owns Kit's renderer-neutral session wire vocabulary.
package contract

import (
	"encoding/json"
	"fmt"
	"strings"
)

// CreateSessionInput requests a new persisted or temporary session.
type CreateSessionInput struct {
	ID   string `json:"id,omitempty"`
	CWD  string `json:"cwd"`
	Name string `json:"name,omitempty"`
	// Model is an exact provider/model id. When it is empty the server
	// chooses, starting with its default model setting.
	Model string `json:"model,omitempty"`
	// ThinkingLevel, when empty, is the server's default thinking level
	// setting if the model supports it, otherwise the model's default.
	ThinkingLevel string `json:"thinkingLevel,omitempty"`
	Temporary     bool   `json:"temporary,omitempty"`
}

// ForkSessionInput requests a linked child from a persistent session's latest
// settled boundary. A running source keeps running, and its active turn is not
// copied. The server chooses the child's ID. When Prompt is present, the server admits
// it as the child's first turn as part of the fork; it is never admitted on the
// source. Fork prompts may carry text and source attachments, but not
// annotations. Invalid prompt input creates no child.
type ForkSessionInput struct {
	Name   string       `json:"name,omitempty"`
	Prompt *PromptInput `json:"prompt,omitempty"`
}

// ForkSessionResult reports a published fork. FirstTurnError is present when
// the request carried a prompt that could not start the child's first turn;
// the fork itself still succeeded, and clients treat the error like any failed
// prompt submission in the child.
type ForkSessionResult struct {
	Session        SessionInfo     `json:"session"`
	FirstTurnError *FirstTurnError `json:"firstTurnError,omitempty"`
}

// FirstTurnError is a renderer-safe reason a fork's first prompt did not start.
type FirstTurnError struct {
	Code    FirstTurnErrorCode `json:"code"`
	Message string             `json:"message"`
}

// FirstTurnErrorCode is the stable identity of a fork's first-turn failure. It
// uses the same codes as a failed prompt submission.
type FirstTurnErrorCode string

const (
	FirstTurnInvalidRequest FirstTurnErrorCode = "invalid_request"
	FirstTurnNotFound       FirstTurnErrorCode = "not_found"
	FirstTurnConflict       FirstTurnErrorCode = "conflict"
	FirstTurnUnavailable    FirstTurnErrorCode = "unavailable"
	FirstTurnInternal       FirstTurnErrorCode = "internal"
)

// Values returns every permitted first-turn error code.
func (FirstTurnErrorCode) Values() []FirstTurnErrorCode {
	return []FirstTurnErrorCode{FirstTurnInvalidRequest, FirstTurnNotFound, FirstTurnConflict, FirstTurnUnavailable, FirstTurnInternal}
}

// EnumValues returns the string values for contract reflection.
func (FirstTurnErrorCode) EnumValues() []string {
	values := FirstTurnErrorCode("").Values()
	result := make([]string, len(values))
	for index, value := range values {
		result[index] = string(value)
	}
	return result
}

// Validate checks a stable first-turn error code.
func (code FirstTurnErrorCode) Validate() error {
	for _, value := range code.Values() {
		if code == value {
			return nil
		}
	}
	return fmt.Errorf("first turn error code %q is invalid", code)
}

// Validate checks a fork result crossing a transport boundary.
func (result ForkSessionResult) Validate() error {
	if err := result.Session.Validate(); err != nil {
		return err
	}
	if result.Session.ParentSessionID == "" || result.Session.Temporary {
		return fmt.Errorf("forked session must be a persistent child")
	}
	if result.FirstTurnError != nil {
		if err := result.FirstTurnError.Code.Validate(); err != nil {
			return err
		}
		if !ValidErrorMessage(result.FirstTurnError.Message) {
			return fmt.Errorf("first turn error message is invalid")
		}
	}
	return nil
}

// RenameSessionInput requests a new non-empty display name for a session.
type RenameSessionInput struct {
	Name string `json:"name"`
}

// ChangeCWDInput requests a new filesystem scope for a session. Relative paths
// resolve from the session's current cwd.
type ChangeCWDInput struct {
	MutationID string `json:"mutationId"`
	Path       string `json:"path"`
}

// ThinkingLevel is one canonical provider-neutral reasoning effort.
type ThinkingLevel string

const (
	ThinkingOff     ThinkingLevel = "off"
	ThinkingMinimal ThinkingLevel = "minimal"
	ThinkingLow     ThinkingLevel = "low"
	ThinkingMedium  ThinkingLevel = "medium"
	ThinkingHigh    ThinkingLevel = "high"
	ThinkingXHigh   ThinkingLevel = "xhigh"
	ThinkingMax     ThinkingLevel = "max"
)

// ModelInputKind identifies one supported model input modality.
type ModelInputKind string

const (
	ModelInputText  ModelInputKind = "text"
	ModelInputImage ModelInputKind = "image"
)

// ModelCapability is one selectable exact provider/model configuration.
type ModelCapability struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Provider string `json:"provider"`
	// API names the provider wire protocol, such as "anthropic-messages". It
	// is an open vocabulary of short lowercase identifiers; clients treat it
	// as opaque.
	API             string           `json:"api"`
	ContextWindow   int              `json:"contextWindow"`
	MaxInputTokens  int              `json:"maxInputTokens,omitempty"`
	MaxOutputTokens int              `json:"maxOutputTokens,omitempty"`
	ThinkingLevels  []ThinkingLevel  `json:"thinkingLevels"`
	Inputs          []ModelInputKind `json:"inputs"`
	Available       bool             `json:"available"`
}

// ModelCatalog is the server-authoritative selectable model catalog.
type ModelCatalog struct {
	Models []ModelCapability `json:"models"`
}

// ConfigureSessionInput requests an atomic model/thinking transition.
type ConfigureSessionInput struct {
	ExpectedRevision uint64         `json:"expectedRevision"`
	Model            string         `json:"model"`
	ThinkingLevel    *ThinkingLevel `json:"thinkingLevel,omitempty"`
}

// ConfigureSessionResult reports the exact configuration and runtime stream applied.
type ConfigureSessionResult struct {
	Session       SessionInfo `json:"session"`
	EventStreamID string      `json:"eventStreamId"`
	Compacted     bool        `json:"compacted,omitempty"`
	CheckpointID  string      `json:"checkpointId,omitempty"`
	Warnings      []string    `json:"warnings,omitempty"`
}

// CompactSessionInput requests one idempotent explicit context compaction.
type CompactSessionInput struct {
	OperationID string `json:"operationId"`
}

// CompactSessionResult reports whether explicit compaction changed context.
type CompactSessionResult struct {
	OperationID   string `json:"operationId"`
	Compacted     bool   `json:"compacted"`
	CheckpointID  string `json:"checkpointId,omitempty"`
	EventStreamID string `json:"eventStreamId"`
}

// PromptSectionKind identifies one ordered source category in an assembled prompt.
type PromptSectionKind string

const (
	PromptSectionCore         PromptSectionKind = "core"
	PromptSectionFeature      PromptSectionKind = "feature"
	PromptSectionSkillCatalog PromptSectionKind = "skillCatalog"
	PromptSectionPlugin       PromptSectionKind = "plugin"
	PromptSectionContext      PromptSectionKind = "context"
)

// PromptSource identifies one source applied to a session prompt.
type PromptSource struct {
	SectionID string            `json:"sectionId"`
	ID        string            `json:"id"`
	Kind      PromptSectionKind `json:"kind"`
	Path      string            `json:"path,omitempty"`
}

// PromptDiagnostic reports non-fatal guidance omitted or altered during reload.
type PromptDiagnostic struct {
	Severity string       `json:"severity"`
	Code     string       `json:"code"`
	Message  string       `json:"message"`
	Source   PromptSource `json:"source"`
}

// ReloadSessionResult describes a newly applied prompt/tool bundle without
// exposing its server-local prompt text or implementation types.
type ReloadSessionResult struct {
	SessionID     string             `json:"sessionId"`
	EventStreamID string             `json:"eventStreamId"`
	Sources       []PromptSource     `json:"sources"`
	Diagnostics   []PromptDiagnostic `json:"diagnostics,omitempty"`
	Warnings      []string           `json:"warnings,omitempty"`
}

// TurnReservation acknowledges a droid-owned turn admission.
type TurnReservation struct {
	SessionID string `json:"sessionId"`
	TurnID    string `json:"turnId"`
}

// PromptInput requests admission of one droid-owned turn.
type PromptInput struct {
	// DeclineInteractionID is the request shown in the composer at submission.
	// Only submit accepts this option; an already settled request is ignored.
	DeclineInteractionID string   `json:"declineInteractionId,omitempty"`
	Text                 string   `json:"text"`
	AttachmentIDs        []string `json:"attachmentIds,omitempty"`
	AnnotationIDs        []uint64 `json:"annotationIds,omitempty"`
}

// FollowUpQueue is the renderer-safe projection of deferred session prompts.
type FollowUpQueue struct {
	Count    int      `json:"count"`
	Previews []string `json:"previews,omitempty"`
	// AnnotationIDs identifies annotations already assigned to queued messages.
	AnnotationIDs []uint64 `json:"annotationIds,omitempty"`
	// AdmissionFailure explains why the first queued message did not start
	// when the turn before it ended. The queue stays held, and new prompts
	// are refused, until a client restores it.
	AdmissionFailure *FollowUpAdmissionFailure `json:"admissionFailure,omitempty"`
}

// FollowUpAdmissionFailure is why a queued message could not start.
type FollowUpAdmissionFailure struct {
	Message string `json:"message"`
}

// SessionConfiguration is a session's applied model configuration.
type SessionConfiguration struct {
	Model         string `json:"model"`
	ThinkingLevel string `json:"thinkingLevel"`
	// Inputs lists what the model accepts in user messages, as on SessionInfo.
	Inputs                []ModelInputKind `json:"inputs,omitempty"`
	ConfigurationRevision uint64           `json:"configurationRevision"`
}

// PromptSubmission acknowledges a prompt that started, steered, or queued.
type PromptSubmission struct {
	// Steered means Reservation identifies an existing turn, not a new one.
	Steered     bool             `json:"steered,omitempty"`
	Reservation *TurnReservation `json:"reservation,omitempty"`
	Queued      bool             `json:"queued"`
	Queue       FollowUpQueue    `json:"queue"`
}

// RestoreFollowUpsResult returns every atomically drained follow-up.
type RestoreFollowUpsResult struct {
	Messages []PromptInput `json:"messages"`
	Queue    FollowUpQueue `json:"queue"`
}

// PromoteFollowUpsResult reports steering accepted from the follow-up queue.
type PromoteFollowUpsResult struct {
	Promoted int           `json:"promoted"`
	Queue    FollowUpQueue `json:"queue"`
}

// PromptCommandInput requests execution of one discovered prompt template.
type PromptCommandInput struct {
	Name string `json:"name"`
	Args string `json:"args,omitempty"`
}

// PromptCommand is renderer-safe metadata for one discovered prompt template.
type PromptCommand struct {
	ArgumentHint string `json:"argumentHint,omitempty"`
	Name         string `json:"name"`
	Description  string `json:"description"`
	Source       string `json:"source"`
	Location     string `json:"location"`
}

// BashExecutionInput requests one runtime-idempotent direct composer shell
// execution. Included terminal executions remain protected by their durable
// droid boundary receipt.
type BashExecutionInput struct {
	ExecutionID        string `json:"executionId"`
	Command            string `json:"command"`
	ExcludeFromContext bool   `json:"excludeFromContext,omitempty"`
}

// BashExecutionStatus is the canonical lifecycle state of direct shell work.
type BashExecutionStatus string

const (
	BashExecutionRunning     BashExecutionStatus = "running"
	BashExecutionCompleted   BashExecutionStatus = "completed"
	BashExecutionFailed      BashExecutionStatus = "failed"
	BashExecutionAborted     BashExecutionStatus = "aborted"
	BashExecutionInterrupted BashExecutionStatus = "interrupted"
)

// BashExecution is one renderer-neutral direct shell execution projection.
type BashExecution struct {
	ID                 string              `json:"id"`
	SessionID          string              `json:"sessionId"`
	Sequence           int64               `json:"sequence"`
	Command            string              `json:"command"`
	Status             BashExecutionStatus `json:"status"`
	Output             string              `json:"output,omitempty"`
	ExitCode           *int                `json:"exitCode,omitempty"`
	ExcludeFromContext bool                `json:"excludeFromContext,omitempty"`
	Truncated          bool                `json:"truncated,omitempty"`
	TimedOut           bool                `json:"timedOut,omitempty"`
	ErrorMessage       string              `json:"errorMessage,omitempty"`
	StartedAt          string              `json:"startedAt"`
	CompletedAt        string              `json:"completedAt,omitempty"`
}

// BashHistoryEntry is one recallable direct shell command in session history.
// It is a bounded projection: command, context mode, and timing, without the
// full output payload the transcript carries.
type BashHistoryEntry struct {
	ID                 string `json:"id"`
	Sequence           int64  `json:"sequence"`
	Command            string `json:"command"`
	Status             string `json:"status"`
	ExcludeFromContext bool   `json:"excludeFromContext,omitempty"`
	StartedAt          string `json:"startedAt"`
	CompletedAt        string `json:"completedAt,omitempty"`
}

// BashHistoryPage is one newest-first page of direct shell history.
type BashHistoryPage struct {
	SessionID  string             `json:"sessionId"`
	Entries    []BashHistoryEntry `json:"entries"`
	NextCursor string             `json:"nextCursor,omitempty"`
	HasMore    bool               `json:"hasMore"`
}

// SessionList is the authoritative ordered collection of session metadata.
//
// Order names the order the server applied when the client asked for one,
// and is absent otherwise. With SessionListOrderAttention, each listed
// session that is not idle carries its Activity, and the sessions follow
// CompareAttention.
type SessionList struct {
	Sessions []SessionInfo    `json:"sessions"`
	Order    SessionListOrder `json:"order,omitempty"`
}

// SessionListOrder names an order a client may ask the session list in.
type SessionListOrder string

const (
	// SessionListOrderAttention puts the sessions waiting on their user
	// first, the one waiting longest first; then the running sessions; then
	// the idle ones. Running and idle sessions are each most recently
	// updated first. See CompareAttention.
	SessionListOrderAttention SessionListOrder = "attention"
)

// Valid reports whether o is an order the server applies.
func (o SessionListOrder) Valid() bool { return o == SessionListOrderAttention }

// EnumValues returns the wire vocabulary used by contract generation.
func (SessionListOrder) EnumValues() []string { return []string{string(SessionListOrderAttention)} }

// SessionInfoActivity is what a listed session is doing, when it is not idle.
type SessionInfoActivity struct {
	Status SessionActivity `json:"status"`
	// Since is when the session's oldest pending interaction was created. It
	// is present only for SessionActivityAwaitingResponse.
	Since string `json:"since,omitempty"`
}

// SessionActivity is what a session is doing that its user would want to
// see. A session that is doing neither is idle and is not reported.
type SessionActivity string

const (
	// SessionActivityRunning means a turn, bash command, or subagent is working.
	SessionActivityRunning SessionActivity = "running"
	// SessionActivityAwaitingResponse means a request waits on the user. It
	// takes precedence over running.
	SessionActivityAwaitingResponse SessionActivity = "awaitingResponse"
)

// Valid reports whether a is a reported session activity.
func (a SessionActivity) Valid() bool {
	return a == SessionActivityRunning || a == SessionActivityAwaitingResponse
}

// EnumValues returns the wire vocabulary used by contract generation.
func (SessionActivity) EnumValues() []string {
	return []string{string(SessionActivityRunning), string(SessionActivityAwaitingResponse)}
}

// SessionActivityDetail names an optional projection of the activity report.
type SessionActivityDetail string

// SessionActivityDetailAttention adds the oldest pending interaction timestamp.
const SessionActivityDetailAttention SessionActivityDetail = "attention"

// EnumValues returns the wire vocabulary used by contract generation.
func (SessionActivityDetail) EnumValues() []string {
	return []string{string(SessionActivityDetailAttention)}
}

// SessionActivityEntry reports one session that is not idle.
type SessionActivityEntry struct {
	SessionID string          `json:"sessionId"`
	Status    SessionActivity `json:"status"`
	// Since is present only for awaitingResponse in an attention report.
	Since string `json:"since,omitempty"`
}

// SessionActivityList is a point-in-time report of the saved sessions that
// are not idle, ordered by session ID. A session it omits is idle.
type SessionActivityList struct {
	Sessions []SessionActivityEntry `json:"sessions"`
	// Detail echoes the applied projection even when Sessions is empty.
	Detail SessionActivityDetail `json:"detail,omitempty"`
}

// SessionInfo is the client-facing projection of authoritative session metadata.
type SessionInfo struct {
	ID                string `json:"id"`
	CWD               string `json:"cwd"`
	Name              string `json:"name,omitempty"`
	ParentSessionID   string `json:"parentSessionId,omitempty"`
	ParentSessionName string `json:"parentSessionName,omitempty"`
	Temporary         bool   `json:"temporary,omitempty"`
	Model             string `json:"model"`
	ThinkingLevel     string `json:"thinkingLevel"`
	// Inputs lists what the session's model accepts in user messages. It is
	// absent when the server cannot resolve the model or predates the field;
	// clients then allow attachments and rely on the submission check.
	Inputs                []ModelInputKind `json:"inputs,omitempty"`
	ConfigurationRevision uint64           `json:"configurationRevision"`
	CreatedAt             string           `json:"createdAt"`
	UpdatedAt             string           `json:"updatedAt"`
	// Activity is present only in a session list in SessionListOrderAttention,
	// for a session that is not idle.
	Activity *SessionInfoActivity `json:"activity,omitempty"`
}

// VCSHeadKind identifies the checked-out repository head shape.
type VCSHeadKind string

const (
	VCSHeadBranch   VCSHeadKind = "branch"
	VCSHeadDetached VCSHeadKind = "detached"
	VCSHeadUnborn   VCSHeadKind = "unborn"
)

// EnumValues returns the permitted head kinds for contract reflection.
func (VCSHeadKind) EnumValues() []string {
	return []string{string(VCSHeadBranch), string(VCSHeadDetached), string(VCSHeadUnborn)}
}

// VCSHead is renderer-neutral checked-out head metadata.
type VCSHead struct {
	Kind VCSHeadKind `json:"kind"`
	Name string      `json:"name,omitempty"`
	OID  string      `json:"oid,omitempty"`
}

// GitHubPullRequest is optional, cached metadata for the current named branch.
type GitHubPullRequest struct {
	Number int    `json:"number"`
	URL    string `json:"url"`
}

// VCSStatus is volatile repository status for a session workspace.
type VCSStatus struct {
	PullRequest *GitHubPullRequest `json:"pullRequest,omitempty"`
	Root        string             `json:"root"`
	Head        VCSHead            `json:"head"`
	Dirty       bool               `json:"dirty"`
}

// SessionVCSStatus binds volatile VCS status to the session and cwd that were
// inspected. Status is nil outside a usable Git worktree.
type SessionVCSStatus struct {
	SessionID string     `json:"sessionId"`
	CWD       string     `json:"cwd"`
	Status    *VCSStatus `json:"status,omitempty"`
}

// TranscriptMessage is one ordered persisted message projected for clients.
//
// A snapshot also lists boundaries that have not joined a completed turn as
// context messages with an empty TurnID and a zero Sequence, after every turn
// message. Their ID is the BoundaryID; clients reconcile a record by
// BoundaryID when it later appears in its turn with a history ID.
type TranscriptMessage struct {
	ID             string              `json:"id"`
	TurnID         string              `json:"turnId"`
	Sequence       int64               `json:"sequence"`
	Role           string              `json:"role"`
	Content        []TranscriptContent `json:"content"`
	StopReason     string              `json:"stopReason,omitempty"`
	ErrorMessage   string              `json:"errorMessage,omitempty"`
	ToolCallID     string              `json:"toolCallId,omitempty"`
	ToolName       string              `json:"toolName,omitempty"`
	BoundaryID     string              `json:"boundaryId,omitempty"`
	BoundaryKind   string              `json:"boundaryKind,omitempty"`
	BoundarySource string              `json:"boundarySource,omitempty"`
	Details        json.RawMessage     `json:"details,omitempty"`
	IsError        bool                `json:"isError,omitempty"`
	CreatedAt      string              `json:"createdAt"`
}

// TextContent joins the message's text blocks in their original order.
func (message TranscriptMessage) TextContent() string {
	parts := make([]string, 0, len(message.Content))
	for _, block := range message.Content {
		if text, ok := block.Payload.(TextContent); ok && text.Text != "" {
			parts = append(parts, text.Text)
		}
	}
	return strings.Join(parts, "\n")
}

// SessionUsage is the authoritative cumulative provider usage for one session.
type SessionUsage struct {
	Input       int              `json:"input"`
	Output      int              `json:"output"`
	CacheRead   int              `json:"cacheRead"`
	CacheWrite  int              `json:"cacheWrite"`
	Reasoning   int              `json:"reasoning"`
	TotalTokens int              `json:"totalTokens"`
	Cost        SessionUsageCost `json:"cost"`
}

// SessionUsageCost is cumulative provider cost in US dollars.
type SessionUsageCost struct {
	Input      float64 `json:"input"`
	Output     float64 `json:"output"`
	CacheRead  float64 `json:"cacheRead"`
	CacheWrite float64 `json:"cacheWrite"`
	Total      float64 `json:"total"`
}

// SubagentSource is renderer-safe definition provenance.
type SubagentSource struct {
	Kind     string `json:"kind"`
	Path     string `json:"path"`
	PluginID string `json:"pluginId,omitempty"`
}

// SubagentDefinition is model- and renderer-safe catalog metadata.
type SubagentDefinition struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	Model       string         `json:"model,omitempty"`
	Source      SubagentSource `json:"source"`
}

// SubagentDiagnostic reports a non-fatal definition discovery problem.
type SubagentDiagnostic struct {
	Severity string         `json:"severity"`
	Code     string         `json:"code"`
	Message  string         `json:"message"`
	Source   SubagentSource `json:"source"`
}

// SubagentTask is one durable renderer-safe task projection.
type SubagentTask struct {
	ID                     string `json:"id"`
	Sequence               uint64 `json:"sequence"`
	State                  string `json:"state"`
	CancellationGeneration uint64 `json:"cancellationGeneration"`
	QueuedAt               string `json:"queuedAt"`
	StartedAt              string `json:"startedAt,omitempty"`
	FinishedAt             string `json:"finishedAt,omitempty"`
	ResultSummary          string `json:"resultSummary,omitempty"`
	Error                  string `json:"error,omitempty"`
}

// SubagentConversation is one retained roster entry with bounded recent tasks.
type SubagentConversation struct {
	ID                  string         `json:"id"`
	AgentName           string         `json:"agentName"`
	Model               string         `json:"model"`
	ThinkingLevel       string         `json:"thinkingLevel"`
	State               string         `json:"state"`
	Generation          uint64         `json:"generation"`
	ActiveTaskID        string         `json:"activeTaskId,omitempty"`
	QueuedTasks         int            `json:"queuedTasks"`
	LastCompletedTaskID string         `json:"lastCompletedTaskId,omitempty"`
	LastResultSummary   string         `json:"lastResultSummary,omitempty"`
	UpdatedAt           string         `json:"updatedAt"`
	Tasks               []SubagentTask `json:"tasks,omitempty"`
}

// SubagentMailboxItem is one pending bounded parent notification.
type SubagentMailboxItem struct {
	ID             string `json:"id"`
	Kind           string `json:"kind"`
	ConversationID string `json:"conversationId"`
	AgentName      string `json:"agentName"`
	State          string `json:"state"`
	Summary        string `json:"summary,omitempty"`
	Error          string `json:"error,omitempty"`
	CreatedAt      string `json:"createdAt"`
}

// ProviderRetry is an authoritative provider retry delay.
type ProviderRetry struct {
	Count   int    `json:"count"`
	RetryAt string `json:"retryAt,omitempty"`
}

// ActiveCompaction is an authoritative automatic compaction in progress.
type ActiveCompaction struct {
	ID     string `json:"id"`
	TurnID string `json:"turnId"`
}

// MCPServerStatus is a sanitized MCP server presentation record.
type MCPServerStatus struct {
	Name        string `json:"name"`
	State       string `json:"state"`
	Transport   string `json:"transport"`
	ToolCount   int    `json:"toolCount"`
	OAuthSaved  bool   `json:"oauthSaved"`
	Description string `json:"description,omitempty"`
	Source      string `json:"source"`
	ConfigPath  string `json:"configPath,omitempty"`
	LastError   string `json:"lastError,omitempty"`
}

// SessionSnapshot is an authoritative point-in-time session presentation.
type SessionSnapshot struct {
	Session               SessionInfo            `json:"session"`
	Workspace             *WorkspaceRef          `json:"workspace,omitempty"`
	Messages              []TranscriptMessage    `json:"messages"`
	PreviousMessageCursor string                 `json:"previousMessageCursor,omitempty"`
	HasMoreMessages       bool                   `json:"hasMoreMessages,omitempty"`
	ActiveTurnID          string                 `json:"activeTurnId,omitempty"`
	ProviderRetry         *ProviderRetry         `json:"providerRetry,omitempty"`
	ActiveCompaction      *ActiveCompaction      `json:"activeCompaction,omitempty"`
	ActiveBashExecutionID string                 `json:"activeBashExecutionId,omitempty"`
	EventStreamID         string                 `json:"eventStreamId,omitempty"`
	EventCursor           int64                  `json:"eventCursor,omitempty"`
	EventReplayFrom       int64                  `json:"eventReplayFrom,omitempty"`
	EventReplayAvailable  bool                   `json:"eventReplayAvailable,omitempty"`
	ContextTokens         int                    `json:"contextTokens,omitempty"`
	ContextWindow         int                    `json:"contextWindow,omitempty"`
	Usage                 SessionUsage           `json:"usage"`
	PluginFooter          *PluginFooter          `json:"pluginFooter,omitempty"`
	PluginCommands        []PluginCommand        `json:"pluginCommands,omitempty"`
	PromptCommands        []PromptCommand        `json:"promptCommands,omitempty"`
	FollowUps             FollowUpQueue          `json:"followUps"`
	Warnings              []string               `json:"warnings,omitempty"`
	MCPServers            []MCPServerStatus      `json:"mcpServers,omitempty"`
	MCPWarnings           []string               `json:"mcpWarnings,omitempty"`
	SubagentDefinitions   []SubagentDefinition   `json:"subagentDefinitions,omitempty"`
	SubagentDiagnostics   []SubagentDiagnostic   `json:"subagentDiagnostics,omitempty"`
	SubagentConversations []SubagentConversation `json:"subagentConversations,omitempty"`
	SubagentMailbox       []SubagentMailboxItem  `json:"subagentMailbox,omitempty"`
	PendingInteractions   []InteractionRequest   `json:"pendingInteractions,omitempty"`
	Annotations           []AnnotationSummary    `json:"annotations,omitempty"`
	Scratchpad            *Scratchpad            `json:"scratchpad,omitempty"`
	// BashExecutions lists, in sequence order, the direct shell commands the
	// transcript doesn't record: the running command, excluded commands, and
	// included commands that settled without joining the conversation. It
	// covers commands started no earlier than the oldest listed message, or
	// all of them when the snapshot lists the whole transcript, keeping the
	// MaxSnapshotBashExecutions most recent (ADR 0072).
	BashExecutions []BashExecution `json:"bashExecutions,omitempty"`
	// Tasks lists the session's running background tasks, oldest first,
	// then the settled ones whose outcomes the session's droid doesn't hold
	// yet, oldest first, at most MaxSnapshotBackgroundTasks in all
	// (ADR 0091).
	Tasks []BackgroundTask `json:"tasks,omitempty"`
	// MoreTasks reports that Tasks leaves some out; clients list them with
	// the task query.
	MoreTasks bool `json:"moreTasks,omitempty"`
}

// MessagePageQuery filters newest-first durable message history.
type MessagePageQuery struct {
	Before uint64
	Limit  int
	Roles  []string
}

// MessagePage is one newest-first page of durable session messages.
type MessagePage struct {
	SessionID  string
	Messages   []TranscriptMessage
	NextCursor string `json:"nextCursor,omitempty"`
	HasMore    bool
}

// TranscriptPage is one complete-turn-bounded page preceding a cursor.
type TranscriptPage struct {
	SessionID             string              `json:"sessionId"`
	Messages              []TranscriptMessage `json:"messages"`
	PreviousMessageCursor string              `json:"previousMessageCursor,omitempty"`
	HasMoreMessages       bool                `json:"hasMoreMessages,omitempty"`
}

// TurnStatus is a canonical parent-turn terminal state on the wire.
type TurnStatus string

const (
	TurnStatusQueued      TurnStatus = "queued"
	TurnStatusRunning     TurnStatus = "running"
	TurnStatusCompleted   TurnStatus = "completed"
	TurnStatusFailed      TurnStatus = "failed"
	TurnStatusAborted     TurnStatus = "aborted"
	TurnStatusInterrupted TurnStatus = "interrupted"
)

// ProviderErrorKind is the canonical recovery class for provider failures.
type ProviderErrorKind string

const (
	ProviderErrorAuthentication ProviderErrorKind = "authentication"
	ProviderErrorEntitlement    ProviderErrorKind = "entitlement"
	ProviderErrorUsageLimit     ProviderErrorKind = "usage_limit"
	ProviderErrorRateLimit      ProviderErrorKind = "rate_limit"
	ProviderErrorTransport      ProviderErrorKind = "transport"
	ProviderErrorProtocol       ProviderErrorKind = "protocol"
)

// CompactionFailureReason classifies why a context compaction failed. The
// vocabulary is closed: it never carries provider text, credentials, or
// conversation content, and clients word each reason themselves.
type CompactionFailureReason string

const (
	// CompactionFailureSummaryTruncated: the summary stopped at the
	// compaction model's output limit.
	CompactionFailureSummaryTruncated CompactionFailureReason = "summary_truncated"
	// CompactionFailureSummaryInvalid: the compaction model returned no usable
	// summary, such as empty text or tool calls.
	CompactionFailureSummaryInvalid CompactionFailureReason = "summary_invalid"
	// CompactionFailurePolicyStop: the provider stopped the summary under its
	// usage policy.
	CompactionFailurePolicyStop CompactionFailureReason = "policy_stop"
	// CompactionFailureProviderError: a request to the model provider failed.
	CompactionFailureProviderError CompactionFailureReason = "provider_error"
	// CompactionFailureNotAdaptable: the conversation cannot be reduced to fit
	// the model's context.
	CompactionFailureNotAdaptable CompactionFailureReason = "not_adaptable"
	// CompactionFailureCanceled: compaction was canceled, timed out, or its
	// runtime closed before it finished.
	CompactionFailureCanceled CompactionFailureReason = "canceled"
	// CompactionFailureConflict: the session changed while compacting.
	CompactionFailureConflict CompactionFailureReason = "conflict"
	// CompactionFailureInternal: any other failure.
	CompactionFailureInternal CompactionFailureReason = "internal_error"
)

// Values returns every declared compaction failure reason.
func (CompactionFailureReason) Values() []CompactionFailureReason {
	return []CompactionFailureReason{
		CompactionFailureSummaryTruncated, CompactionFailureSummaryInvalid, CompactionFailurePolicyStop,
		CompactionFailureProviderError, CompactionFailureNotAdaptable, CompactionFailureCanceled,
		CompactionFailureConflict, CompactionFailureInternal,
	}
}

// EnumValues returns the string values for contract reflection.
func (CompactionFailureReason) EnumValues() []string {
	values := CompactionFailureReason("").Values()
	result := make([]string, len(values))
	for index, value := range values {
		result[index] = string(value)
	}
	return result
}

// Valid reports whether reason is declared.
func (reason CompactionFailureReason) Valid() bool {
	for _, value := range reason.Values() {
		if reason == value {
			return true
		}
	}
	return false
}

// validateTurnCompactionFailure checks that only a failed turn carries a
// compaction failure reason, and that the reason is declared.
func validateTurnCompactionFailure(status TurnStatus, reason CompactionFailureReason) error {
	if reason == "" {
		return nil
	}
	if status != TurnStatusFailed {
		return fmt.Errorf("turn status %q cannot carry a compaction failure reason", status)
	}
	if !reason.Valid() {
		return fmt.Errorf("compaction failure reason %q is invalid", reason)
	}
	return nil
}

// CompactionFailedErrorDetails are the details of a compaction_failed error.
type CompactionFailedErrorDetails struct {
	Reason CompactionFailureReason `json:"reason"`
}

// Validate checks compaction failure details from a remote boundary.
func (details CompactionFailedErrorDetails) Validate() error {
	if !details.Reason.Valid() {
		return fmt.Errorf("compaction failure reason %q is invalid", details.Reason)
	}
	return nil
}

// TurnInfo is the canonical status of one droid turn.
type TurnInfo struct {
	SessionID    string     `json:"sessionId"`
	TurnID       string     `json:"turnId"`
	Status       TurnStatus `json:"status"`
	ErrorMessage string     `json:"errorMessage,omitempty"`
	// CompactionFailureReason is set on a turn that failed because its
	// context could not be compacted.
	CompactionFailureReason CompactionFailureReason `json:"compactionFailureReason,omitempty"`
}

// TurnAbortResult acknowledges that cancellation was requested for a turn.
type TurnAbortResult struct {
	Aborting bool `json:"aborting"`
}

// InteractionResponseResult acknowledges that an interaction was settled.
type InteractionResponseResult struct {
	Settled bool `json:"settled"`
}

// PromptOutcome is the terminal projection of one droid turn.
type PromptOutcome struct {
	SessionID    string            `json:"sessionId"`
	TurnID       string            `json:"turnId"`
	Text         string            `json:"text"`
	StopReason   string            `json:"stopReason"`
	Status       TurnStatus        `json:"status"`
	ErrorKind    ProviderErrorKind `json:"errorKind,omitempty"`
	ErrorMessage string            `json:"errorMessage,omitempty"`
	// CompactionFailureReason is set on a turn that failed because its
	// context could not be compacted.
	CompactionFailureReason CompactionFailureReason `json:"compactionFailureReason,omitempty"`
}
