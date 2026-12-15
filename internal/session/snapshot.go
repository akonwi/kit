package session

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	droidsmcp "github.com/akonwi/kit/droids/mcp"
	"github.com/akonwi/kit/internal/bgtask"
	"github.com/akonwi/kit/internal/inspectimage"
	"github.com/akonwi/kit/internal/scratchpad"
	"github.com/akonwi/kit/internal/showimage"
	"github.com/akonwi/kit/internal/subagent"
)

type TranscriptContentKind string

const (
	TranscriptContentText        TranscriptContentKind = "text"
	TranscriptContentThinking    TranscriptContentKind = "thinking"
	TranscriptContentToolCall    TranscriptContentKind = "toolCall"
	TranscriptContentImage       TranscriptContentKind = "image"
	TranscriptContentFile        TranscriptContentKind = "file"
	TranscriptContentAnnotations TranscriptContentKind = "annotations"
	// TranscriptContentPromptCommand is a prompt command invocation and the
	// expansion submitted for it.
	TranscriptContentPromptCommand TranscriptContentKind = "promptCommand"
)

type TranscriptContent struct {
	Kind               TranscriptContentKind        `json:"kind"`
	Text               string                       `json:"text,omitempty"`
	ToolCallID         string                       `json:"toolCallId,omitempty"`
	ToolName           string                       `json:"toolName,omitempty"`
	Arguments          string                       `json:"arguments,omitempty"`
	ArgumentsTruncated bool                         `json:"argumentsTruncated,omitempty"`
	Filename           string                       `json:"filename,omitempty"`
	MediaType          string                       `json:"mediaType,omitempty"`
	AttachmentID       string                       `json:"attachmentId,omitempty"`
	Annotations        []droids.SubmittedAnnotation `json:"annotations,omitempty"`
	Name               string                       `json:"name,omitempty"`
	Source             string                       `json:"source,omitempty"`
}

type TranscriptMessage struct {
	ID             string
	TurnID         string
	Sequence       int64
	Role           string
	Content        []TranscriptContent
	StopReason     string
	ErrorMessage   string
	ToolCallID     string
	ToolName       string
	BoundaryID     string
	BoundaryKind   string
	BoundarySource string
	Details        json.RawMessage
	IsError        bool
	CreatedAt      time.Time
}

type PromptCommand struct {
	ArgumentHint string
	Name         string
	Description  string
	Source       string
	Location     string
}

type SessionUsage struct {
	Input       int
	Output      int
	CacheRead   int
	CacheWrite  int
	Reasoning   int
	TotalTokens int
	Cost        SessionUsageCost
}

type SubagentDefinition struct {
	Name        string
	Description string
	Model       string
	Source      subagent.Source
}

type SubagentDiagnostic struct {
	Severity string
	Code     string
	Message  string
	Source   subagent.Source
}

type SubagentConversation struct {
	ID                  string
	AgentName           string
	Model               string
	ThinkingLevel       string
	State               string
	Generation          uint64
	ActiveTaskID        string
	QueuedTasks         int
	LastCompletedTaskID string
	LastResultSummary   string
	UpdatedAt           time.Time
	Tasks               []SubagentTask
}

type SubagentMailboxItem struct {
	ID             string
	Kind           subagent.ParentDeliveryKind
	ConversationID string
	AgentName      string
	State          string
	Summary        string
	Error          string
	CreatedAt      time.Time
}

type SubagentTask struct {
	ID                     string
	Sequence               uint64
	State                  string
	CancellationGeneration uint64
	QueuedAt               time.Time
	StartedAt              *time.Time
	FinishedAt             *time.Time
	ResultSummary          string
	Error                  string
}

const (
	transcriptPageMessageTarget = 50
	transcriptPageMinimumTurns  = 4
	transcriptHistoryReadLimit  = 64
)

type SessionUsageCost struct {
	Input      float64
	Output     float64
	CacheRead  float64
	CacheWrite float64
	Total      float64
}

// ProviderRetry is the authoritative provider retry currently delaying a run.
type ProviderRetry struct {
	Count   int
	RetryAt time.Time
}

// ActiveCompaction is an authoritative automatic compaction in progress.
type MCPServerStatus struct {
	Name, State, Transport, Description, Source, ConfigPath, LastError string
	ToolCount                                                          int
	OAuthSaved                                                         bool
}

type ActiveCompaction struct {
	ID    string
	RunID string
}

type Snapshot struct {
	Session               SessionRecord
	Messages              []TranscriptMessage
	PreviousMessageCursor uint64
	HasMoreMessages       bool
	ActiveRunID           string
	ProviderRetry         *ProviderRetry
	ActiveCompaction      *ActiveCompaction
	ActiveBashExecutionID string
	// BashExecutions lists the commands the transcript doesn't record, in
	// sequence order (ADR 0072).
	BashExecutions []BashExecution
	// Tasks lists the running background tasks and the settled ones whose
	// outcomes aren't delivered, oldest first.
	Tasks []bgtask.Task
	// MoreTasks reports that Tasks leaves some out.
	MoreTasks             bool
	EventStreamID         string
	EventCursor           int64
	EventReplayFrom       int64
	EventReplayAvailable  bool
	ContextTokens         int
	ContextWindow         int
	Usage                 SessionUsage
	PluginFooter          *PluginFooter
	PluginCommands        []PluginCommand
	PromptCommands        []PromptCommand
	FollowUps             FollowUpQueue
	Warnings              []string
	MCPServers            []MCPServerStatus
	MCPWarnings           []string
	SubagentDefinitions   []SubagentDefinition
	SubagentDiagnostics   []SubagentDiagnostic
	SubagentConversations []SubagentConversation
	SubagentMailbox       []SubagentMailboxItem
	PendingInteractions   []InteractionRequest
	Scratchpad            *scratchpad.Record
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
	NextCursor uint64
	HasMore    bool
}

// TranscriptPage is one page of older complete-turn history.
type TranscriptPage struct {
	Messages              []TranscriptMessage
	PreviousMessageCursor uint64
	HasMoreMessages       bool
	// activeBoundaries are the external boundaries in an omitted running
	// turn's history, newest first.
	activeBoundaries []droids.MessageEnvelope
}

// Snapshot projects canonical droid history directly. While a turn is active,
// its history is omitted because the runtime event stream owns its live view.
func (m *Manager) Snapshot(ctx context.Context, sessionID string) (Snapshot, error) {
	if err := m.beginOperation(); err != nil {
		return Snapshot{}, err
	}
	defer m.ops.Done()
	if ctx == nil {
		ctx = context.Background()
	}
	if strings.TrimSpace(sessionID) == "" {
		return Snapshot{}, fmt.Errorf("%w: session id is required", ErrInvalidInput)
	}
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return Snapshot{}, err
	}
	// A turn the droid's queue started belongs to a run once Kit follows it;
	// until then the session would look idle with the turn already in its
	// history.
	for {
		caughtUp, followed := loaded.queueTurns.caughtUp()
		if caughtUp {
			break
		}
		select {
		case <-ctx.Done():
			return Snapshot{}, ctx.Err()
		case <-followed:
		}
	}
	loaded.mu.Lock()
	defer loaded.mu.Unlock()
	for {
		droidSnapshot, err := loaded.droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
		if err != nil {
			return Snapshot{}, err
		}
		if loaded.activeRun != "" && loaded.eventCursor != droidSnapshot.LastEvent {
			if loaded.eventCursor > droidSnapshot.LastEvent {
				continue
			}
			published := loaded.eventChanged
			loaded.mu.Unlock()
			select {
			case <-ctx.Done():
				loaded.mu.Lock()
				return Snapshot{}, ctx.Err()
			case <-published:
			}
			loaded.mu.Lock()
			continue
		}
		unlockMetadata := m.lockSessionMetadata(sessionID)
		record, err := m.sessionRecordAtWorkspace(ctx, sessionID, loaded.workspace)
		if err != nil {
			unlockMetadata()
			return Snapshot{}, err
		}
		pendingInteractions := loaded.interactions.project(droidSnapshot.Pending.Interactions)
		loaded.events.mu.Lock()
		result, err := m.projectSnapshotLocked(ctx, sessionID, loaded, record, droidSnapshot, pendingInteractions)
		if err != nil {
			loaded.events.mu.Unlock()
			unlockMetadata()
			return Snapshot{}, err
		}
		if record.Persistent && m.scratchpads != nil {
			scratchpadRecord, scratchpadErr := m.scratchpads.Get(ctx, sessionID)
			if scratchpadErr != nil {
				loaded.events.mu.Unlock()
				unlockMetadata()
				return Snapshot{}, normalizeScratchpadReadError(scratchpadErr)
			}
			result.Scratchpad = &scratchpadRecord
		}
		latest, err := loaded.droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
		if err != nil {
			loaded.events.mu.Unlock()
			unlockMetadata()
			return Snapshot{}, err
		}
		if loaded.activeRun == "" || latest.LastEvent == droidSnapshot.LastEvent {
			loaded.events.mu.Unlock()
			unlockMetadata()
			return result, nil
		}
		loaded.events.mu.Unlock()
		unlockMetadata()
		published := loaded.eventChanged
		loaded.mu.Unlock()
		select {
		case <-ctx.Done():
			loaded.mu.Lock()
			return Snapshot{}, ctx.Err()
		case <-published:
		}
		loaded.mu.Lock()
	}
}

// MessagePage returns matching durable messages in newest-first order.
func (m *Manager) MessagePage(ctx context.Context, sessionID string, query MessagePageQuery) (MessagePage, error) {
	if err := m.beginOperation(); err != nil {
		return MessagePage{}, err
	}
	defer m.ops.Done()
	if ctx == nil {
		ctx = context.Background()
	}
	if strings.TrimSpace(sessionID) == "" || query.Limit <= 0 || query.Limit > 100 {
		return MessagePage{}, fmt.Errorf("%w: session id and message page limit are required", ErrInvalidInput)
	}
	roles := make(map[string]struct{}, len(query.Roles))
	for _, role := range query.Roles {
		switch role {
		case "user", "assistant", "tool", "context":
		default:
			return MessagePage{}, fmt.Errorf("%w: message role is invalid", ErrInvalidInput)
		}
		if _, duplicate := roles[role]; duplicate {
			return MessagePage{}, fmt.Errorf("%w: message role is duplicated", ErrInvalidInput)
		}
		roles[role] = struct{}{}
	}
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return MessagePage{}, err
	}
	loaded.mu.Lock()
	defer loaded.mu.Unlock()

	page := MessagePage{SessionID: sessionID}
	cursor := query.Before
	for {
		history, err := loaded.droid.History(ctx, droids.HistoryQuery{
			Before: cursor, Limit: transcriptHistoryReadLimit, Descending: true,
		})
		if err != nil {
			return MessagePage{}, err
		}
		for _, envelope := range history.Messages {
			role, err := messageRole(envelope.Message)
			if err != nil {
				return MessagePage{}, err
			}
			if len(roles) > 0 {
				if _, include := roles[role]; !include {
					continue
				}
			}
			if len(page.Messages) == query.Limit {
				page.HasMore = true
				page.NextCursor = uint64(page.Messages[len(page.Messages)-1].Sequence)
				return page, nil
			}
			message, err := projectTranscriptMessage(envelope, int64(envelope.Sequence))
			if err != nil {
				return MessagePage{}, fmt.Errorf("project message %q: %w", envelope.ID, err)
			}
			page.Messages = append(page.Messages, message)
		}
		if !history.HasMore {
			return page, nil
		}
		if history.Next == 0 || history.Next >= cursor && cursor != 0 {
			return MessagePage{}, fmt.Errorf("droid message history pagination did not advance")
		}
		cursor = history.Next
	}
}

func messageRole(message droids.Message) (string, error) {
	switch message.(type) {
	case droids.UserMessage:
		return "user", nil
	case droids.AssistantMessage:
		return "assistant", nil
	case droids.ToolResultMessage:
		return "tool", nil
	case droids.ContextMessage:
		return "context", nil
	default:
		return "", fmt.Errorf("unsupported durable message %T", message)
	}
}

// TranscriptPage returns complete turns preceding the exclusive durable cursor.
func (m *Manager) TranscriptPage(ctx context.Context, sessionID string, before uint64) (TranscriptPage, error) {
	if err := m.beginOperation(); err != nil {
		return TranscriptPage{}, err
	}
	defer m.ops.Done()
	if ctx == nil {
		ctx = context.Background()
	}
	if strings.TrimSpace(sessionID) == "" || before == 0 {
		return TranscriptPage{}, fmt.Errorf("%w: session id and transcript cursor are required", ErrInvalidInput)
	}
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return TranscriptPage{}, err
	}
	loaded.mu.Lock()
	defer loaded.mu.Unlock()
	anchor, err := loaded.droid.History(ctx, droids.HistoryQuery{After: before - 1, Limit: 1})
	if err != nil {
		return TranscriptPage{}, err
	}
	if len(anchor.Messages) != 1 || anchor.Messages[0].Sequence != before {
		return TranscriptPage{}, ErrTranscriptCursorUnavailable
	}
	preceding, err := loaded.droid.History(ctx, droids.HistoryQuery{Before: before, Limit: 1, Descending: true})
	if err != nil {
		return TranscriptPage{}, err
	}
	if len(preceding.Messages) == 1 && anchor.Messages[0].TurnID != "" && preceding.Messages[0].TurnID == anchor.Messages[0].TurnID {
		return TranscriptPage{}, ErrTranscriptCursorUnavailable
	}
	return projectTranscriptPage(ctx, loaded.droid, before, "", false)
}

func safeMCPError(errText string) string {
	if strings.TrimSpace(errText) == "" {
		return ""
	}
	return "Connection failed."
}

func boundedMCPText(value string, limit int) string {
	value = strings.ToValidUTF8(strings.TrimSpace(value), "�")
	if len(value) <= limit {
		return value
	}
	value = value[:limit-3]
	for !utf8.ValidString(value) {
		value = value[:len(value)-1]
	}
	return value + "..."
}

func projectProviderRetry(activeRunID string, active *droids.ExecutionSnapshot) *ProviderRetry {
	if activeRunID == "" || active == nil || string(active.TurnID) != activeRunID || active.Retry == nil ||
		(active.Status != droids.ExecutionRetrying && active.Status != droids.ExecutionInterrupted) {
		return nil
	}
	return &ProviderRetry{Count: active.Retry.Count, RetryAt: active.Retry.RetryAt}
}

func projectActiveCompaction(activeRunID string, active *droids.ExecutionSnapshot) *ActiveCompaction {
	if activeRunID == "" || active == nil || string(active.TurnID) != activeRunID || active.Compaction == nil ||
		active.Compaction.ID == "" || string(active.Compaction.TurnID) != activeRunID {
		return nil
	}
	return &ActiveCompaction{ID: active.Compaction.ID, RunID: activeRunID}
}

func (m *Manager) projectSnapshotLocked(ctx context.Context, sessionID string, loaded *runtime, record SessionRecord, droidSnapshot droids.Snapshot, pendingInteractions []InteractionRequest) (Snapshot, error) {
	activeRunID := loaded.activeRun
	completeActiveStream := activeRunID != "" && loaded.runs[activeRunID] != nil &&
		loaded.runs[activeRunID].completeStream && loaded.events.replayAvailable &&
		len(loaded.events.events) > 0 && loaded.events.events[0].Kind == EventRunStarted &&
		loaded.events.events[0].RunID == activeRunID
	result := Snapshot{
		Session: record, ActiveRunID: activeRunID,
		EventStreamID: loaded.events.streamID, EventCursor: loaded.events.next - 1,
		EventReplayAvailable: completeActiveStream,
		ContextTokens:        droidSnapshot.Context.Usage.EstimatedInput,
		ContextWindow:        droidSnapshot.Context.Usage.ContextWindow,
		Usage:                projectSessionUsage(droidSnapshot.Usage),
		FollowUps:            loaded.followUps,
		Warnings:             runtimeWarnings(loaded),
		PendingInteractions:  pendingInteractions,
	}
	const maxMCPWarnings = 8
	for _, warning := range loaded.bundle.MCPWarnings {
		if len(result.MCPWarnings) == maxMCPWarnings {
			break
		}
		result.MCPWarnings = append(result.MCPWarnings, boundedMCPText(warning, 512))
	}
	runtimeStatus := map[string]droidsmcp.Status{}
	if loaded.bundle.MCP != nil {
		for _, status := range loaded.bundle.MCP.Statuses(ctx) {
			runtimeStatus[status.Name] = status
		}
	}
	for _, configured := range loaded.bundle.MCPServers {
		state := "configured"
		if configured.Disabled {
			state = "disabled"
		}
		status := runtimeStatus[configured.Name]
		if status.State != "" {
			state = status.State
		}
		lastError := safeMCPError(status.LastError)
		oauthSaved := false
		if configured.OAuthSaved != nil {
			oauthSaved, _ = configured.OAuthSaved(ctx)
		}
		if status.Name != "" {
			oauthSaved = status.OAuthSaved
		}
		result.MCPServers = append(result.MCPServers, MCPServerStatus{
			Name: configured.Name, State: state, Transport: configured.Transport,
			ToolCount: status.ToolCount, OAuthSaved: oauthSaved,
			Description: boundedMCPText(configured.Description, 512), Source: configured.Source,
			ConfigPath: boundedMCPText(configured.Path, 1024), LastError: lastError,
		})
	}
	result.ProviderRetry = projectProviderRetry(activeRunID, droidSnapshot.Active)
	result.ActiveCompaction = projectActiveCompaction(activeRunID, droidSnapshot.Active)
	subagents := loaded.pluginContributions.snapshot()
	for _, definition := range subagents.Catalog.Definitions() {
		result.SubagentDefinitions = append(result.SubagentDefinitions, SubagentDefinition{
			Name: definition.Name, Description: definition.Description, Model: definition.Model, Source: definition.Source,
		})
	}
	for _, diagnostic := range subagents.Diagnostics {
		result.SubagentDiagnostics = append(result.SubagentDiagnostics, SubagentDiagnostic{
			Severity: string(diagnostic.Severity), Code: diagnostic.Code, Message: diagnostic.Message, Source: diagnostic.Source,
		})
	}
	if m.mailbox != nil {
		mailbox, err := m.mailbox.PendingMailbox(ctx, sessionID, 64)
		if err != nil {
			return Snapshot{}, err
		}
		for _, item := range mailbox {
			result.SubagentMailbox = append(result.SubagentMailbox, SubagentMailboxItem{
				ID: item.ID, Kind: item.Kind, ConversationID: string(item.ConversationID),
				AgentName: item.AgentName, State: string(item.State), Summary: item.Summary, Error: item.Error, CreatedAt: item.CreatedAt,
			})
		}
		conversations, err := m.mailbox.ListConversations(ctx, sessionID)
		if err != nil {
			return Snapshot{}, err
		}
		for _, conversation := range conversations {
			projected := SubagentConversation{
				ID: string(conversation.ID), AgentName: conversation.Agent.Name, Model: conversation.Model,
				ThinkingLevel: conversation.ThinkingLevel, State: string(conversation.State), Generation: conversation.Generation,
				ActiveTaskID: string(conversation.ActiveTaskID), QueuedTasks: conversation.QueuedTasks,
				LastCompletedTaskID: string(conversation.LastCompletedTaskID), LastResultSummary: conversation.LastResultSummary,
				UpdatedAt: conversation.UpdatedAt,
			}
			tasks, err := m.mailbox.ListTasks(ctx, conversation.ID)
			if err != nil {
				return Snapshot{}, err
			}
			if len(tasks) > 20 {
				tasks = tasks[len(tasks)-20:]
			}
			for _, task := range tasks {
				projected.Tasks = append(projected.Tasks, SubagentTask{
					ID: string(task.ID), Sequence: task.Sequence, State: string(task.State),
					CancellationGeneration: task.CancellationGeneration,
					QueuedAt:               task.QueuedAt, StartedAt: task.StartedAt, FinishedAt: task.FinishedAt,
					ResultSummary: task.ResultSummary, Error: task.Error,
				})
			}
			result.SubagentConversations = append(result.SubagentConversations, projected)
		}
	}
	if host, ok := loaded.plugins.(PluginFooterHost); ok {
		footer := host.Footer()
		result.PluginFooter = &footer
	}
	if host, ok := loaded.plugins.(PluginCommandHost); ok {
		result.PluginCommands = host.Commands()
	}
	if loaded.bundle.PromptCommands != nil {
		for _, command := range loaded.bundle.PromptCommands.Commands() {
			result.PromptCommands = append(result.PromptCommands, PromptCommand{
				Name: command.Name, Description: command.Description, ArgumentHint: command.ArgumentHint,
				Source: string(command.Source), Location: command.Location,
			})
		}
	}
	page, err := projectTranscriptPage(ctx, loaded.droid, 0, activeRunID, completeActiveStream)
	if err != nil {
		return Snapshot{}, err
	}
	// Commands the transcript doesn't record are listed from the oldest
	// message the snapshot includes, or from the start when it includes all.
	var bashSince time.Time
	if page.HasMoreMessages && len(page.Messages) > 0 {
		bashSince = page.Messages[0].CreatedAt
	}
	m.bashMu.Lock()
	if active := m.bashActive[sessionID]; active != nil {
		result.ActiveBashExecutionID = active.id
	}
	result.BashExecutions, err = m.snapshotBashExecutionsLocked(ctx, sessionID, bashSince)
	m.bashMu.Unlock()
	if err != nil {
		return Snapshot{}, err
	}
	// Read under the event log's lock, so a task event either precedes the
	// snapshot's cursor or follows the state read here.
	if result.Tasks, result.MoreTasks, err = m.snapshotTasks(ctx, sessionID); err != nil {
		return Snapshot{}, err
	}
	records, err := projectBoundaryRecords(loaded, droidSnapshot, page.activeBoundaries, completeActiveStream)
	if err != nil {
		return Snapshot{}, err
	}
	result.Messages = append(page.Messages, records...)
	result.PreviousMessageCursor = page.PreviousMessageCursor
	result.HasMoreMessages = page.HasMoreMessages
	return result, nil
}

// projectBoundaryRecords lists boundaries that have not joined a completed
// turn as context records without a turn, in creation order. They follow the
// transcript because that is where they join history.
//
// When the snapshot omits a running turn that clients replay from the live
// stream, it lists the boundaries that joined the turn at its start; the
// stream's boundary.created events carry those created during the turn, so
// they are left out here. Plugin messages are left out because they start a
// turn whose plugin.message.added event presents them.
func projectBoundaryRecords(loaded *runtime, droidSnapshot droids.Snapshot, activeBoundaries []droids.MessageEnvelope, omitActive bool) ([]TranscriptMessage, error) {
	streamed := map[string]struct{}{}
	if omitActive {
		streamed = loaded.events.boundaryIDsLocked()
	}
	listed := make(map[string]struct{})
	var records []TranscriptMessage
	add := func(record TranscriptMessage) {
		if record.BoundaryKind == PluginMessageBoundaryKind {
			return
		}
		if _, skip := streamed[record.BoundaryID]; skip {
			return
		}
		if _, duplicate := listed[record.BoundaryID]; duplicate {
			return
		}
		listed[record.BoundaryID] = struct{}{}
		records = append(records, record)
	}
	for index := len(activeBoundaries) - 1; index >= 0; index-- {
		envelope := activeBoundaries[index]
		message, err := projectTranscriptMessage(envelope, int64(envelope.Sequence))
		if err != nil {
			return nil, fmt.Errorf("project message %q: %w", envelope.ID, err)
		}
		message.ID, message.TurnID, message.Sequence = message.BoundaryID, "", 0
		add(message)
	}
	for _, pending := range droidSnapshot.Pending.Boundaries {
		if pending.Message.ID == "" {
			continue
		}
		record, err := boundaryRecord(pending.Message, pending.AcceptedAt)
		if err != nil {
			return nil, err
		}
		add(record)
	}
	return records, nil
}

// boundaryRecord projects a boundary as the context record it becomes when it
// joins a turn, including the source line that frames it for the model.
func boundaryRecord(message droids.BoundaryMessage, createdAt time.Time) (TranscriptMessage, error) {
	content, err := projectDroidContent(append([]droids.InputContent{droids.TextInput{Text: droids.BoundaryFraming(message.Kind, message.Source)}}, message.Content...))
	if err != nil {
		return TranscriptMessage{}, fmt.Errorf("project boundary %q: %w", message.ID, err)
	}
	return TranscriptMessage{
		ID: message.ID, Role: "context", Content: content,
		BoundaryID: message.ID, BoundaryKind: message.Kind, BoundarySource: message.Source,
		Details: append(json.RawMessage(nil), message.Details...), CreatedAt: createdAt.UTC(),
	}, nil
}

// sessionRecordAtWorkspace reads a record at a stable workspace publication.
// Persistence is prepared before the lock-free workspace state is published,
// so a concurrent model tool can briefly expose a newer record. Retry that
// narrow window rather than blocking readers on mutation I/O.
func (m *Manager) sessionRecordAtWorkspace(ctx context.Context, sessionID string, workspace *workspaceScope) (SessionRecord, error) {
	cwd, generation := workspace.snapshot()
	record, err := m.sessionRecord(ctx, sessionID)
	if err != nil {
		return SessionRecord{}, err
	}
	afterCWD, afterGeneration := workspace.snapshot()
	if cwd == afterCWD && generation == afterGeneration && record.CWD == afterCWD {
		return record, nil
	}

	workspace.mutationMu.Lock()
	defer workspace.mutationMu.Unlock()
	record, err = m.sessionRecord(ctx, sessionID)
	if err != nil {
		return SessionRecord{}, err
	}
	cwd, _ = workspace.snapshot()
	if record.CWD != cwd {
		return SessionRecord{}, fmt.Errorf("%w: persisted cwd %q does not match runtime cwd %q", ErrBusy, record.CWD, cwd)
	}
	return record, nil
}

func projectSessionUsage(usage droids.SessionUsage) SessionUsage {
	return SessionUsage{
		Input: usage.Input, Output: usage.Output,
		CacheRead: usage.CacheRead, CacheWrite: usage.CacheWrite,
		Reasoning: usage.Reasoning, TotalTokens: usage.TotalTokens,
		Cost: SessionUsageCost{
			Input: usage.Cost.Input, Output: usage.Cost.Output,
			CacheRead: usage.Cost.CacheRead, CacheWrite: usage.Cost.CacheWrite,
			Total: usage.Cost.Total,
		},
	}
}

func projectTranscriptPage(ctx context.Context, droid *droids.Droid, before uint64, activeRunID string, omitActive bool) (TranscriptPage, error) {
	var selected []droids.MessageEnvelope
	var candidate []droids.MessageEnvelope
	var candidateTurn string
	var activeBoundaries []droids.MessageEnvelope
	cursor := before
	turns := 0
	// The running turn is the newest, so its history is read before any
	// page can stop.
	finish := func(hasMore bool) (TranscriptPage, error) {
		page, err := projectSelectedTranscript(selected, hasMore)
		page.activeBoundaries = activeBoundaries
		return page, err
	}

	includeCandidate := func() bool {
		if len(candidate) == 0 {
			return true
		}
		if turns >= transcriptPageMinimumTurns && len(selected)+len(candidate) > transcriptPageMessageTarget {
			return false
		}
		selected = append(selected, candidate...)
		candidate = nil
		if candidateTurn != activeRunID {
			turns++
		}
		candidateTurn = ""
		return true
	}

	for {
		page, err := droid.History(ctx, droids.HistoryQuery{
			Before: cursor, Limit: transcriptHistoryReadLimit, Descending: true,
		})
		if err != nil {
			return TranscriptPage{}, err
		}
		for _, envelope := range page.Messages {
			if omitActive && string(envelope.TurnID) == activeRunID {
				if boundary, ok := envelope.Message.(droids.ContextMessage); ok && boundary.BoundaryID != "" {
					activeBoundaries = append(activeBoundaries, envelope)
				}
				continue
			}
			turnID := string(envelope.TurnID)
			if turnID == "" {
				turnID = string(envelope.ID)
			}
			if len(candidate) > 0 && turnID != candidateTurn {
				if !includeCandidate() {
					return finish(true)
				}
			}
			if len(candidate) == 0 {
				candidateTurn = turnID
			}
			candidate = append(candidate, envelope)
		}
		if !page.HasMore {
			if !includeCandidate() {
				return finish(true)
			}
			return finish(false)
		}
		cursor = page.Next
	}
}

func projectSelectedTranscript(descending []droids.MessageEnvelope, hasMore bool) (TranscriptPage, error) {
	result := TranscriptPage{HasMoreMessages: hasMore}
	if hasMore && len(descending) > 0 {
		result.PreviousMessageCursor = descending[len(descending)-1].Sequence
	}
	for index := len(descending) - 1; index >= 0; index-- {
		envelope := descending[index]
		message, err := projectTranscriptMessage(envelope, int64(envelope.Sequence))
		if err != nil {
			return TranscriptPage{}, fmt.Errorf("project message %q: %w", envelope.ID, err)
		}
		result.Messages = append(result.Messages, message)
	}
	return result, nil
}

func projectTranscriptMessage(envelope droids.MessageEnvelope, sequence int64) (TranscriptMessage, error) {
	content, err := projectTranscriptContent(envelope.Message)
	if err != nil {
		return TranscriptMessage{}, err
	}
	projected := TranscriptMessage{
		ID: string(envelope.ID), TurnID: string(envelope.TurnID), Sequence: sequence,
		Content: content, CreatedAt: envelope.CreatedAt,
	}
	switch typed := envelope.Message.(type) {
	case droids.UserMessage:
		projected.Role = "user"
	case droids.AssistantMessage:
		projected.Role = "assistant"
		projected.StopReason = string(typed.StopReason)
		projected.ErrorMessage = typed.ErrorExplanation()
		projected.IsError = typed.StopReason == droids.StopReasonError || typed.StopReason == droids.StopReasonAborted
	case droids.ToolResultMessage:
		projected.Role = "tool"
		projected.ToolCallID = string(typed.ToolCallID)
		projected.ToolName = typed.ToolName
		projected.Details = append(json.RawMessage(nil), typed.Details...)
		projected.IsError = typed.IsError
		projected.Content = projectToolPresentation(projected.Content, typed.ToolName, typed.IsError, typed.Details)
	case droids.ContextMessage:
		projected.Role = "context"
		projected.BoundaryID = typed.BoundaryID
		projected.BoundaryKind = typed.Kind
		projected.BoundarySource = typed.Source
		projected.Details = append(json.RawMessage(nil), typed.Details...)
	default:
		return TranscriptMessage{}, fmt.Errorf("unsupported message %T", envelope.Message)
	}
	return projected, nil
}

func projectToolPresentation(content []TranscriptContent, toolName string, isError bool, raw json.RawMessage) []TranscriptContent {
	content = projectToolImagePresentation(content, toolName, isError, raw)
	return projectVideoPresentation(content, toolName, isError, raw)
}

func projectToolImagePresentation(content []TranscriptContent, toolName string, isError bool, raw json.RawMessage) []TranscriptContent {
	details, marked := showimage.ParseDetails(raw)
	marked = marked && !isError && toolName == showimage.ToolName
	promoted := false
	for index := range content {
		block := &content[index]
		attachmentID := block.AttachmentID
		// Images a plugin tool returned are stored for clients to show with
		// the call; inspect_image's are for the model alone.
		if block.Kind == TranscriptContentImage && attachmentID != "" && toolName != inspectimage.ToolName && toolName != showimage.ToolName {
			continue
		}
		block.AttachmentID = ""
		if !promoted && marked && block.Kind == TranscriptContentImage && attachmentID == details.AttachmentID &&
			block.Filename == details.Filename && block.MediaType == details.MediaType {
			block.AttachmentID = attachmentID
			promoted = true
		}
	}
	if marked && !promoted {
		content = append(content, TranscriptContent{
			Kind: TranscriptContentImage, Filename: details.Filename,
			MediaType: details.MediaType, AttachmentID: details.AttachmentID,
		})
	}
	return content
}

func projectTranscriptContent(message droids.Message) ([]TranscriptContent, error) {
	switch typed := message.(type) {
	case droids.UserMessage:
		return projectDroidContent(typed.Content)
	case droids.ContextMessage:
		return projectDroidContent(pluginMessagePresentationContent(typed))
	case droids.AssistantMessage:
		return projectDroidContent(typed.Content)
	case droids.ToolResultMessage:
		return projectDroidContent(typed.Content)
	default:
		return nil, fmt.Errorf("unsupported message %T", message)
	}
}

// maxPresentationToolArgumentsBytes bounds tool arguments carried by one live
// event. Durable transcript projections are bounded by pagination instead and
// always carry complete arguments.
const maxPresentationToolArgumentsBytes = 64 << 10

// presentationToolArguments returns canonical arguments for a live event,
// omitting them when they exceed the per-event bound.
func presentationToolArguments(raw []byte) (string, bool) {
	canonical := canonicalToolArguments(raw)
	if len(canonical) > maxPresentationToolArgumentsBytes {
		return "", true
	}
	return canonical, false
}

// canonicalToolArguments normalizes a JSON object, falling back to valid UTF-8
// text for arguments that are not a single object.
func canonicalToolArguments(raw []byte) string {
	canonical, err := normalizeJSONObject(raw)
	if err != nil {
		return strings.ToValidUTF8(string(raw), "�")
	}
	return string(canonical)
}

func normalizeJSONObject(raw []byte) (json.RawMessage, error) {
	if len(raw) == 0 {
		raw = []byte("{}")
	}
	var value map[string]any
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	if err := decoder.Decode(&value); err != nil || value == nil {
		if err == nil {
			err = fmt.Errorf("value is not an object")
		}
		return nil, fmt.Errorf("decode JSON object: %w", err)
	}
	if err := decoder.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		if err == nil {
			err = fmt.Errorf("multiple JSON values")
		}
		return nil, fmt.Errorf("decode JSON object: %w", err)
	}
	return json.Marshal(value)
}

func contentText[T any](content []T) string {
	parts := make([]string, 0, len(content))
	for _, raw := range content {
		switch block := any(raw).(type) {
		case droids.TextInput:
			parts = append(parts, block.Text)
		case droids.AnnotationInput:
			parts = append(parts, fmt.Sprintf("[annotations: %d]", len(block.Annotations)))
		case droids.PromptCommandInput:
			parts = append(parts, (&promptCommandInvocation{name: block.Name, arguments: block.Arguments}).text())
		case droids.TextContent:
			parts = append(parts, block.Text)
		case droids.FileInput:
			parts = append(parts, "[file: "+block.Filename+"]")
		case droids.FileContent:
			parts = append(parts, "[file: "+block.Filename+"]")
		case droids.ToolCall:
			parts = append(parts, "[tool: "+block.Name+"]")
		}
	}
	return strings.Join(parts, "\n")
}

func projectDroidContent[T any](content []T) ([]TranscriptContent, error) {
	result := make([]TranscriptContent, 0, len(content))
	for _, raw := range content {
		switch block := any(raw).(type) {
		case droids.DisplayAttachmentInput:
			result = append(result, TranscriptContent{Kind: TranscriptContentFile, Filename: block.Filename, MediaType: block.MediaType, AttachmentID: block.AttachmentID})
		case droids.TextInput:
			if block.AttachmentID != "" {
				result = append(result, TranscriptContent{Kind: TranscriptContentFile, Filename: block.Filename, MediaType: block.MediaType, AttachmentID: block.AttachmentID})
			} else if block.Text != "" {
				result = append(result, TranscriptContent{Kind: TranscriptContentText, Text: block.Text})
			}
		case droids.PromptCommandInput:
			result = append(result, TranscriptContent{Kind: TranscriptContentPromptCommand, Name: block.Name, Arguments: block.Arguments, Source: block.Source, Text: block.Text})
		case droids.AnnotationInput:
			if len(block.Annotations) > 0 {
				result = append(result, TranscriptContent{Kind: TranscriptContentAnnotations, Annotations: append([]droids.SubmittedAnnotation(nil), block.Annotations...)})
			}
		case droids.TextContent:
			if block.Text != "" {
				result = append(result, TranscriptContent{Kind: TranscriptContentText, Text: block.Text})
			}
		case droids.ThinkingContent:
			if block.Thinking != "" && !block.Redacted {
				result = append(result, TranscriptContent{Kind: TranscriptContentThinking, Text: block.Thinking})
			}
		case droids.ToolCall:
			result = append(result, TranscriptContent{
				Kind: TranscriptContentToolCall, ToolCallID: string(block.ID), ToolName: block.Name,
				Arguments: canonicalToolArguments(block.Arguments),
			})
		case droids.FileInput:
			kind := TranscriptContentFile
			if strings.HasPrefix(strings.ToLower(block.MediaType), "image/") {
				kind = TranscriptContentImage
			}
			result = append(result, TranscriptContent{Kind: kind, Filename: block.Filename, MediaType: block.MediaType, AttachmentID: block.AttachmentID})
		case droids.FileContent:
			kind := TranscriptContentFile
			if strings.HasPrefix(strings.ToLower(block.MediaType), "image/") {
				kind = TranscriptContentImage
			}
			result = append(result, TranscriptContent{Kind: kind, Filename: block.Filename, MediaType: block.MediaType, AttachmentID: block.AttachmentID})
		default:
			return nil, fmt.Errorf("unsupported content %T", raw)
		}
	}
	return result, nil
}
