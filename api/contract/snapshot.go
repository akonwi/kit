package contract

import (
	"encoding/json"
	"fmt"
	"math"
	"mime"
	"path/filepath"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/akonwi/kit/internal/identifier"
)

// Validate checks cumulative usage received across a transport boundary.
func (usage SessionUsage) Validate() error {
	for name, value := range map[string]int{
		"input": usage.Input, "output": usage.Output,
		"cache read": usage.CacheRead, "cache write": usage.CacheWrite,
		"reasoning": usage.Reasoning, "total": usage.TotalTokens,
	} {
		if value < 0 {
			return fmt.Errorf("%s tokens cannot be negative", name)
		}
	}
	for name, value := range map[string]float64{
		"input": usage.Cost.Input, "output": usage.Cost.Output,
		"cache read": usage.Cost.CacheRead, "cache write": usage.Cost.CacheWrite,
		"total": usage.Cost.Total,
	} {
		if value < 0 || math.IsNaN(value) || math.IsInf(value, 0) {
			return fmt.Errorf("%s cost is invalid", name)
		}
	}
	return nil
}

const maxMessagePageItems = 100

const (
	// DefaultBashHistoryPageSize bounds a direct-bash history read that the
	// composer issues without paging.
	DefaultBashHistoryPageSize = 50
	// MaxBashHistoryPageSize is the largest accepted bash history page.
	MaxBashHistoryPageSize = 200
	// MaxBashHistoryCommandBytes bounds one recalled command.
	MaxBashHistoryCommandBytes = 64 << 10
)

// Validate checks a newest-first page of direct shell history.
func (page BashHistoryPage) Validate() error {
	if !identifier.Valid(page.SessionID, "session_") {
		return fmt.Errorf("bash history page session identity is invalid")
	}
	if len(page.Entries) > MaxBashHistoryPageSize {
		return fmt.Errorf("bash history page has too many entries")
	}
	var previous int64
	for index := range page.Entries {
		entry := &page.Entries[index]
		if !identifier.Valid(entry.ID, "bash_") {
			return fmt.Errorf("bash history entry %d identity is invalid", index)
		}
		if entry.Command == "" || len(entry.Command) > MaxBashHistoryCommandBytes || !utf8.ValidString(entry.Command) {
			return fmt.Errorf("bash history entry %d command is invalid", index)
		}
		if _, err := time.Parse(time.RFC3339Nano, entry.StartedAt); err != nil {
			return fmt.Errorf("bash history entry %d startedAt is invalid: %w", index, err)
		}
		if entry.CompletedAt != "" {
			if _, err := time.Parse(time.RFC3339Nano, entry.CompletedAt); err != nil {
				return fmt.Errorf("bash history entry %d completedAt is invalid: %w", index, err)
			}
		}
		if index > 0 && entry.Sequence >= previous {
			return fmt.Errorf("bash history entries are not newest first")
		}
		previous = entry.Sequence
	}
	if page.HasMore {
		if len(page.Entries) == 0 || page.NextCursor == "" {
			return fmt.Errorf("bash history page cursor is required for more entries")
		}
		cursor, err := strconv.ParseUint(page.NextCursor, 10, 64)
		if err != nil || cursor == 0 || cursor != uint64(previous) {
			return fmt.Errorf("bash history page next cursor is invalid")
		}
	} else if page.NextCursor != "" {
		return fmt.Errorf("bash history page next cursor requires older entries")
	}
	return nil
}

// Validate checks a generic newest-first durable message page.
func (page MessagePage) Validate() error {
	if !identifier.Valid(page.SessionID, "session_") {
		return fmt.Errorf("message page session identity is invalid")
	}
	if len(page.Messages) > maxMessagePageItems {
		return fmt.Errorf("message page has too many messages")
	}
	if page.HasMore {
		cursor, err := strconv.ParseUint(page.NextCursor, 10, 64)
		if err != nil || cursor == 0 || len(page.Messages) == 0 || cursor != uint64(page.Messages[len(page.Messages)-1].Sequence) {
			return fmt.Errorf("message page next cursor is invalid")
		}
	} else if page.NextCursor != "" {
		return fmt.Errorf("message page next cursor requires older messages")
	}
	seen := make(map[string]struct{}, len(page.Messages))
	for index := range page.Messages {
		message := &page.Messages[index]
		if message.ID == "" || message.Sequence < 0 || len(message.Role) == 0 {
			return fmt.Errorf("message page message %d identity, sequence, or role is invalid", index)
		}
		if _, duplicate := seen[message.ID]; duplicate {
			return fmt.Errorf("message page message %d is duplicated", index)
		}
		seen[message.ID] = struct{}{}
		if index > 0 && message.Sequence >= page.Messages[index-1].Sequence {
			return fmt.Errorf("message page messages are not newest first")
		}
		if err := message.validate(); err != nil {
			return fmt.Errorf("message page message %d: %w", index, err)
		}
		if _, err := time.Parse(time.RFC3339Nano, message.CreatedAt); err != nil {
			return fmt.Errorf("message page message %d createdAt is invalid: %w", index, err)
		}
	}
	return nil
}

// ValidateBefore checks a message page against its optional exclusive cursor.
func (page MessagePage) ValidateBefore(before string) error {
	if err := page.Validate(); err != nil {
		return err
	}
	if before == "" {
		return nil
	}
	cursor, err := strconv.ParseUint(before, 10, 64)
	if err != nil || cursor == 0 {
		return fmt.Errorf("requested message cursor is invalid")
	}
	for _, message := range page.Messages {
		if uint64(message.Sequence) >= cursor {
			return fmt.Errorf("message page message does not precede requested cursor")
		}
	}
	if page.HasMore {
		next, _ := strconv.ParseUint(page.NextCursor, 10, 64)
		if next >= cursor {
			return fmt.Errorf("message page cursor does not precede requested cursor")
		}
	}
	return nil
}

// Validate checks a transcript page received across a transport boundary.
func (page TranscriptPage) Validate() error {
	if !identifier.Valid(page.SessionID, "session_") {
		return fmt.Errorf("transcript page session identity is invalid")
	}
	if page.HasMoreMessages {
		cursor, err := strconv.ParseUint(page.PreviousMessageCursor, 10, 64)
		if err != nil || cursor == 0 || len(page.Messages) == 0 || cursor != uint64(page.Messages[0].Sequence) {
			return fmt.Errorf("transcript page previous-message cursor is invalid")
		}
	} else if page.PreviousMessageCursor != "" {
		return fmt.Errorf("transcript page previous-message cursor requires older messages")
	}
	previous := int64(-1)
	seen := make(map[string]struct{}, len(page.Messages))
	closedTurns := make(map[string]struct{})
	currentTurn := ""
	toolCallsByTurn := make(map[string]map[string]string)
	toolResultsByTurn := make(map[string]map[string]struct{})
	for index, message := range page.Messages {
		if message.ID == "" || message.TurnID == "" || message.Sequence <= previous {
			return fmt.Errorf("transcript page message %d identity or sequence is invalid", index)
		}
		if _, duplicate := seen[message.ID]; duplicate {
			return fmt.Errorf("transcript page message %d is duplicated", index)
		}
		seen[message.ID] = struct{}{}
		if message.TurnID != currentTurn {
			if _, reused := closedTurns[message.TurnID]; reused {
				return fmt.Errorf("transcript page message %d reopens noncontiguous turn %q", index, message.TurnID)
			}
			if currentTurn != "" {
				closedTurns[currentTurn] = struct{}{}
			}
			currentTurn = message.TurnID
		}
		switch message.Role {
		case "user", "assistant", "tool", "context":
		default:
			return fmt.Errorf("transcript page message %d role %q is invalid", index, message.Role)
		}
		if err := message.validate(); err != nil {
			return fmt.Errorf("transcript page message %d: %w", index, err)
		}
		if message.Role == "assistant" {
			calls := toolCallsByTurn[message.TurnID]
			if calls == nil {
				calls = make(map[string]string)
				toolCallsByTurn[message.TurnID] = calls
			}
			for _, block := range message.Content {
				call, ok := block.Payload.(ToolCallContent)
				if !ok {
					continue
				}
				if _, duplicate := calls[call.ToolCallID]; duplicate {
					return fmt.Errorf("transcript page message %d duplicates tool call %q in turn", index, call.ToolCallID)
				}
				calls[call.ToolCallID] = call.ToolName
			}
		}
		if message.Role == "tool" {
			callName, found := toolCallsByTurn[message.TurnID][message.ToolCallID]
			if !found {
				return fmt.Errorf("transcript page message %d has no preceding tool call %q in turn", index, message.ToolCallID)
			}
			if callName != message.ToolName {
				return fmt.Errorf("transcript page message %d tool name %q does not match call name %q", index, message.ToolName, callName)
			}
			results := toolResultsByTurn[message.TurnID]
			if results == nil {
				results = make(map[string]struct{})
				toolResultsByTurn[message.TurnID] = results
			}
			if _, duplicate := results[message.ToolCallID]; duplicate {
				return fmt.Errorf("transcript page message %d duplicates result for tool call %q", index, message.ToolCallID)
			}
			results[message.ToolCallID] = struct{}{}
		}
		if _, err := time.Parse(time.RFC3339Nano, message.CreatedAt); err != nil {
			return fmt.Errorf("transcript page message %d createdAt is invalid: %w", index, err)
		}
		previous = message.Sequence
	}
	return nil
}

// ValidateBefore checks a page against its requested exclusive cursor.
func (page TranscriptPage) ValidateBefore(before string) error {
	if err := page.Validate(); err != nil {
		return err
	}
	cursor, err := strconv.ParseUint(before, 10, 64)
	if err != nil || cursor == 0 {
		return fmt.Errorf("requested transcript cursor is invalid")
	}
	for _, message := range page.Messages {
		if message.Sequence < 0 || uint64(message.Sequence) >= cursor {
			return fmt.Errorf("transcript page message does not precede requested cursor")
		}
	}
	if page.HasMoreMessages {
		previous, _ := strconv.ParseUint(page.PreviousMessageCursor, 10, 64)
		if previous >= cursor {
			return fmt.Errorf("transcript page cursor does not precede requested cursor")
		}
	}
	return nil
}

// MaxSnapshotBashExecutions bounds the direct shell commands a snapshot lists.
const MaxSnapshotBashExecutions = 32

// validateSnapshotBashExecutions checks the commands a snapshot lists: valid,
// of the snapshot's session, in increasing sequence order, and running only
// as the active command, which they list when there is one.
func validateSnapshotBashExecutions(sessionID, activeID string, executions []BashExecution) error {
	if len(executions) > MaxSnapshotBashExecutions {
		return fmt.Errorf("snapshot lists more than %d bash executions", MaxSnapshotBashExecutions)
	}
	seen := make(map[string]struct{}, len(executions))
	listsActive := false
	for index, execution := range executions {
		if err := execution.Validate(); err != nil {
			return fmt.Errorf("snapshot bash execution %d: %w", index, err)
		}
		if execution.SessionID != sessionID {
			return fmt.Errorf("snapshot bash execution %d belongs to another session", index)
		}
		if _, duplicate := seen[execution.ID]; duplicate {
			return fmt.Errorf("snapshot bash execution %q is listed twice", execution.ID)
		}
		seen[execution.ID] = struct{}{}
		if index > 0 && execution.Sequence <= executions[index-1].Sequence {
			return fmt.Errorf("snapshot bash executions are not in sequence order")
		}
		if execution.Status == BashExecutionRunning {
			if execution.ID != activeID {
				return fmt.Errorf("snapshot bash execution %q is running but not active", execution.ID)
			}
			listsActive = true
		}
	}
	if activeID != "" && !listsActive {
		return fmt.Errorf("snapshot does not list its active bash execution")
	}
	return nil
}

// Validate checks a session snapshot received across a transport boundary.
func (snapshot SessionSnapshot) Validate() error {
	if err := snapshot.Session.Validate(); err != nil {
		return fmt.Errorf("snapshot session: %w", err)
	}
	if snapshot.Workspace != nil {
		if err := snapshot.Workspace.Validate(); err != nil || snapshot.Workspace.SessionID != snapshot.Session.ID || snapshot.Workspace.CWD != snapshot.Session.CWD {
			return fmt.Errorf("snapshot workspace is invalid")
		}
	}
	if snapshot.Session.ThinkingLevel == "" {
		return fmt.Errorf("snapshot session thinking level is missing")
	}
	if snapshot.Scratchpad != nil {
		if snapshot.Session.Temporary {
			return fmt.Errorf("temporary snapshot cannot carry a scratchpad")
		}
		if err := snapshot.Scratchpad.Validate(); err != nil {
			return fmt.Errorf("snapshot scratchpad: %w", err)
		}
	}
	if err := validateSnapshotBashExecutions(snapshot.Session.ID, snapshot.ActiveBashExecutionID, snapshot.BashExecutions); err != nil {
		return err
	}
	if err := validateSnapshotBackgroundTasks(snapshot.Session.ID, snapshot.Tasks); err != nil {
		return err
	}
	if snapshot.ContextTokens < 0 || snapshot.ContextWindow < 0 || snapshot.EventCursor < 0 || snapshot.EventReplayFrom < 0 {
		return fmt.Errorf("snapshot context usage cannot be negative")
	}
	if snapshot.ContextWindow == 0 && snapshot.ContextTokens != 0 {
		return fmt.Errorf("snapshot context tokens require a context window")
	}
	if err := snapshot.Usage.Validate(); err != nil {
		return fmt.Errorf("snapshot usage: %w", err)
	}
	if snapshot.EventReplayAvailable && (snapshot.ActiveTurnID == "" || snapshot.EventStreamID == "" || snapshot.EventReplayFrom > snapshot.EventCursor) {
		return fmt.Errorf("snapshot replay metadata is incomplete")
	}
	if snapshot.ProviderRetry != nil {
		if snapshot.ActiveTurnID == "" || snapshot.ProviderRetry.Count <= 0 || snapshot.ProviderRetry.RetryAt == "" {
			return fmt.Errorf("snapshot provider retry requires an active turn, positive count, and deadline")
		}
		if _, err := time.Parse(time.RFC3339Nano, snapshot.ProviderRetry.RetryAt); err != nil {
			return fmt.Errorf("snapshot provider retry deadline is invalid: %w", err)
		}
	}
	if snapshot.ActiveCompaction != nil {
		if snapshot.ActiveTurnID == "" || snapshot.ActiveCompaction.TurnID != snapshot.ActiveTurnID ||
			!identifier.Valid(snapshot.ActiveCompaction.ID, "compact_") {
			return fmt.Errorf("snapshot active compaction requires matching valid turn and compaction identities")
		}
	}
	if snapshot.HasMoreMessages {
		cursor, err := strconv.ParseUint(snapshot.PreviousMessageCursor, 10, 64)
		if err != nil || cursor == 0 || len(snapshot.Messages) == 0 || cursor != uint64(snapshot.Messages[0].Sequence) {
			return fmt.Errorf("snapshot previous-message cursor is invalid")
		}
	} else if snapshot.PreviousMessageCursor != "" {
		return fmt.Errorf("snapshot previous-message cursor requires older messages")
	}
	if len(snapshot.PluginCommands) > 256 || len(snapshot.PromptCommands) > 128 || len(snapshot.Warnings) > 8 || len(snapshot.MCPWarnings) > 8 || len(snapshot.MCPServers) > 256 || len(snapshot.PendingInteractions) > MaxPendingInteractions || len(snapshot.Annotations) > MaxLiveAnnotationsPerSession ||
		len(snapshot.SubagentDefinitions) > 128 || len(snapshot.SubagentDiagnostics) > 128 || len(snapshot.SubagentConversations) > 128 || len(snapshot.SubagentMailbox) > 64 {
		return fmt.Errorf("snapshot has too many commands, warnings, or subagent records")
	}
	seenMCP := make(map[string]struct{}, len(snapshot.MCPServers))
	for index, server := range snapshot.MCPServers {
		_, duplicate := seenMCP[server.Name]
		if server.Name == "" || duplicate || server.ToolCount < 0 || utf8.RuneCountInString(server.Name) > 128 || len(server.Description) > 512 || len(server.ConfigPath) > 1024 || len(server.LastError) > 512 ||
			(server.Transport != "stdio" && server.Transport != "http") ||
			(server.Source != "kit-user" && server.Source != "shared-project" && server.Source != "kit-project") ||
			(server.State != "disabled" && server.State != "configured" && server.State != "connecting" && server.State != "authorizing" && server.State != "connected" && server.State != "error") {
			return fmt.Errorf("snapshot MCP server %d is invalid", index)
		}
		seenMCP[server.Name] = struct{}{}
	}
	if err := validateSubagentSnapshot(snapshot); err != nil {
		return err
	}
	if err := snapshot.FollowUps.Validate(); err != nil {
		return fmt.Errorf("snapshot follow-ups: %w", err)
	}
	var previousAnnotation uint64
	for index, annotation := range snapshot.Annotations {
		if err := annotation.Validate(); err != nil || annotation.ID <= previousAnnotation {
			return fmt.Errorf("snapshot annotation %d is invalid", index)
		}
		previousAnnotation = annotation.ID
	}
	seenInteractions := make(map[string]struct{}, len(snapshot.PendingInteractions))
	for index, interaction := range snapshot.PendingInteractions {
		if err := interaction.Validate(); err != nil {
			return fmt.Errorf("snapshot interaction %d: %w", index, err)
		}
		if interaction.SessionID != snapshot.Session.ID {
			return fmt.Errorf("snapshot interaction %d session identity mismatch", index)
		}
		if _, duplicate := seenInteractions[interaction.ID]; duplicate {
			return fmt.Errorf("snapshot interaction %d is duplicated", index)
		}
		seenInteractions[interaction.ID] = struct{}{}
	}
	for index, warning := range snapshot.Warnings {
		if !validRendererText(warning, 4096) || strings.TrimSpace(warning) == "" {
			return fmt.Errorf("snapshot warning %d is invalid", index)
		}
	}
	if snapshot.PluginFooter != nil {
		if err := snapshot.PluginFooter.Validate(); err != nil {
			return err
		}
	}
	seenPlugins := make(map[string]bool, len(snapshot.PluginCommands))
	for index, command := range snapshot.PluginCommands {
		if err := command.Validate(); err != nil {
			return fmt.Errorf("snapshot plugin command %d: %w", index, err)
		}
		if seenPlugins[command.ID] {
			return fmt.Errorf("snapshot plugin command %d duplicates %q", index, command.ID)
		}
		seenPlugins[command.ID] = true
	}
	seenCommands := make(map[string]struct{}, len(snapshot.PromptCommands))
	for index, command := range snapshot.PromptCommands {
		if !validPromptCommandName(command.Name) || !validRendererText(command.Description, 1024) ||
			(command.ArgumentHint != "" && !validRendererText(command.ArgumentHint, 1024)) ||
			!ValidPromptCommandSource(command.Source) || !filepath.IsAbs(command.Location) || !validRendererText(command.Location, 4096) {
			return fmt.Errorf("snapshot prompt command %d is invalid", index)
		}
		if _, duplicate := seenCommands[command.Name]; duplicate {
			return fmt.Errorf("snapshot prompt command %d duplicates %q", index, command.Name)
		}
		seenCommands[command.Name] = struct{}{}
	}
	previousSequence := int64(-1)
	messageIDs := make(map[string]struct{})
	closedTurns := make(map[string]struct{})
	currentTurn := ""
	toolCallsByTurn := make(map[string]map[string]string)
	toolResultsByTurn := make(map[string]map[string]struct{})
	seenBoundaries := make(map[string]struct{})
	recordsStarted := false
	for index, message := range snapshot.Messages {
		if message.ID == "" {
			return fmt.Errorf("snapshot message %d requires its message identity", index)
		}
		if _, duplicate := messageIDs[message.ID]; duplicate {
			return fmt.Errorf("snapshot message %d duplicates message id %q", index, message.ID)
		}
		messageIDs[message.ID] = struct{}{}
		// A record without a turn is a boundary that has not joined history,
		// so its boundary appears nowhere else in the snapshot.
		_, listed := seenBoundaries[message.BoundaryID]
		if message.TurnID == "" && listed {
			return fmt.Errorf("snapshot message %d duplicates boundary %q", index, message.BoundaryID)
		}
		if message.Role == "context" && message.BoundaryID != "" {
			seenBoundaries[message.BoundaryID] = struct{}{}
		}
		if message.TurnID == "" {
			// A boundary created since the last completed turn is a context
			// record that has not joined a turn's history yet. These records
			// follow every turn message and carry no history sequence.
			if message.Role != "context" || message.BoundaryID == "" || message.Sequence != 0 {
				return fmt.Errorf("snapshot message %d without a turn must be a boundary record without a sequence", index)
			}
			if _, err := time.Parse(time.RFC3339Nano, message.CreatedAt); err != nil {
				return fmt.Errorf("snapshot boundary record %d createdAt is invalid: %w", index, err)
			}
			if len(message.Content) == 0 {
				return fmt.Errorf("snapshot boundary record %d requires content", index)
			}
			if err := message.validate(); err != nil {
				return fmt.Errorf("snapshot message %d: %w", index, err)
			}
			recordsStarted = true
			continue
		}
		if recordsStarted {
			return fmt.Errorf("snapshot message %d follows boundary records that have not joined a turn", index)
		}
		if message.TurnID != currentTurn {
			if _, reused := closedTurns[message.TurnID]; reused {
				return fmt.Errorf("snapshot message %d reopens noncontiguous turn %q", index, message.TurnID)
			}
			if currentTurn != "" {
				closedTurns[currentTurn] = struct{}{}
			}
			currentTurn = message.TurnID
		}
		if message.Sequence <= previousSequence {
			return fmt.Errorf("snapshot message %d sequence %d is not increasing", index, message.Sequence)
		}
		previousSequence = message.Sequence
		switch message.Role {
		case "user", "assistant", "tool", "context":
		default:
			return fmt.Errorf("snapshot message %d role %q is invalid", index, message.Role)
		}
		if err := message.validate(); err != nil {
			return fmt.Errorf("snapshot message %d: %w", index, err)
		}
		if message.Role == "assistant" {
			calls := toolCallsByTurn[message.TurnID]
			if calls == nil {
				calls = make(map[string]string)
				toolCallsByTurn[message.TurnID] = calls
			}
			for _, block := range message.Content {
				call, ok := block.Payload.(ToolCallContent)
				if !ok {
					continue
				}
				if _, duplicate := calls[call.ToolCallID]; duplicate {
					return fmt.Errorf("snapshot message %d duplicates tool call %q in turn", index, call.ToolCallID)
				}
				calls[call.ToolCallID] = call.ToolName
			}
		}
		if message.Role == "tool" {
			callName, found := toolCallsByTurn[message.TurnID][message.ToolCallID]
			if !found {
				return fmt.Errorf("snapshot message %d has no preceding tool call %q in turn", index, message.ToolCallID)
			}
			if callName != message.ToolName {
				return fmt.Errorf("snapshot message %d tool name %q does not match call name %q", index, message.ToolName, callName)
			}
			results := toolResultsByTurn[message.TurnID]
			if results == nil {
				results = make(map[string]struct{})
				toolResultsByTurn[message.TurnID] = results
			}
			if _, duplicate := results[message.ToolCallID]; duplicate {
				return fmt.Errorf("snapshot message %d duplicates result for tool call %q", index, message.ToolCallID)
			}
			results[message.ToolCallID] = struct{}{}
		}
		if _, err := time.Parse(time.RFC3339Nano, message.CreatedAt); err != nil {
			return fmt.Errorf("snapshot message %d createdAt is invalid: %w", index, err)
		}
	}
	return nil
}

func validateSubagentSnapshot(snapshot SessionSnapshot) error {
	seenDefinitions := make(map[string]struct{}, len(snapshot.SubagentDefinitions))
	for index, definition := range snapshot.SubagentDefinitions {
		if !validRendererText(definition.Name, 128) || strings.ContainsAny(definition.Name, " /\\\t\r\n") ||
			!validRendererText(definition.Description, 1024) || !validSubagentSource(definition.Source) {
			return fmt.Errorf("snapshot subagent definition %d is invalid", index)
		}
		if definition.Model != "" && !validRendererText(definition.Model, 256) {
			return fmt.Errorf("snapshot subagent definition %d model is invalid", index)
		}
		if _, duplicate := seenDefinitions[definition.Name]; duplicate {
			return fmt.Errorf("snapshot subagent definition %d duplicates %q", index, definition.Name)
		}
		seenDefinitions[definition.Name] = struct{}{}
	}
	for index, diagnostic := range snapshot.SubagentDiagnostics {
		if diagnostic.Severity != "warning" || !validRendererText(diagnostic.Code, 256) ||
			!validRendererText(diagnostic.Message, 4096) || !validSubagentSource(diagnostic.Source) {
			return fmt.Errorf("snapshot subagent diagnostic %d is invalid", index)
		}
	}
	for index, item := range snapshot.SubagentMailbox {
		if !identifier.Valid(item.ID, "mail_") || (item.Kind != "task" && item.Kind != "request") ||
			!identifier.Valid(item.ConversationID, "subagent_") || !validRendererText(item.AgentName, 128) ||
			!validSubagentTaskState(item.State) || item.State == "queued" || item.State == "running" || len(item.Summary) > 16<<10 || len(item.Error) > 16<<10 {
			return fmt.Errorf("snapshot subagent mailbox item %d is invalid", index)
		}
		if _, err := time.Parse(time.RFC3339Nano, item.CreatedAt); err != nil {
			return fmt.Errorf("snapshot subagent mailbox item %d createdAt is invalid", index)
		}
	}
	seenConversations := make(map[string]struct{}, len(snapshot.SubagentConversations))
	for index, conversation := range snapshot.SubagentConversations {
		if !identifier.Valid(conversation.ID, "subagent_") || !validRendererText(conversation.AgentName, 128) ||
			!validRendererText(conversation.Model, 256) || strings.Count(conversation.Model, "/") != 1 ||
			ThinkingLevel(conversation.ThinkingLevel).Validate() != nil || conversation.Generation == 0 || conversation.QueuedTasks < 0 ||
			(conversation.ActiveTaskID != "" && !identifier.Valid(conversation.ActiveTaskID, "task_")) ||
			(conversation.LastCompletedTaskID != "" && !identifier.Valid(conversation.LastCompletedTaskID, "task_")) ||
			!validSubagentConversationState(conversation.State) || len(conversation.Tasks) > 20 {
			return fmt.Errorf("snapshot subagent conversation %d is invalid", index)
		}
		if _, err := time.Parse(time.RFC3339Nano, conversation.UpdatedAt); err != nil {
			return fmt.Errorf("snapshot subagent conversation %d updatedAt is invalid", index)
		}
		if _, duplicate := seenConversations[conversation.ID]; duplicate {
			return fmt.Errorf("snapshot subagent conversation %d is duplicated", index)
		}
		seenConversations[conversation.ID] = struct{}{}
		var previous uint64
		for taskIndex, task := range conversation.Tasks {
			if !identifier.Valid(task.ID, "task_") || task.Sequence == 0 || task.Sequence <= previous || task.QueuedAt == "" ||
				task.CancellationGeneration == 0 || !validSubagentTaskState(task.State) {
				return fmt.Errorf("snapshot subagent conversation %d task %d is invalid", index, taskIndex)
			}
			previous = task.Sequence
			for name, value := range map[string]string{"queuedAt": task.QueuedAt, "startedAt": task.StartedAt, "finishedAt": task.FinishedAt} {
				if value != "" {
					if _, err := time.Parse(time.RFC3339Nano, value); err != nil {
						return fmt.Errorf("snapshot subagent conversation %d task %d %s is invalid", index, taskIndex, name)
					}
				}
			}
			queuedAt, _ := time.Parse(time.RFC3339Nano, task.QueuedAt)
			if task.StartedAt != "" {
				startedAt, _ := time.Parse(time.RFC3339Nano, task.StartedAt)
				if startedAt.Before(queuedAt) {
					return fmt.Errorf("snapshot subagent conversation %d task %d starts before queue admission", index, taskIndex)
				}
			}
			if terminalSubagentTaskState(task.State) != (task.FinishedAt != "") {
				return fmt.Errorf("snapshot subagent conversation %d task %d terminal timestamp mismatch", index, taskIndex)
			}
		}
	}
	return nil
}

func validSubagentSource(source SubagentSource) bool {
	if source.Kind != "user" && source.Kind != "project" && source.Kind != "plugin" {
		return false
	}
	if !validRendererText(source.Path, 4096) {
		return false
	}
	if source.Kind != "plugin" && !filepath.IsAbs(source.Path) {
		return false
	}
	if source.Kind == "plugin" {
		return validRendererText(source.PluginID, 256)
	}
	return source.PluginID == ""
}

func validSubagentConversationState(state string) bool {
	switch state {
	case "idle", "running", "failed", "aborted", "interrupted":
		return true
	default:
		return false
	}
}

func terminalSubagentTaskState(state string) bool {
	return state == "completed" || state == "failed" || state == "aborted" || state == "interrupted"
}

func validSubagentTaskState(state string) bool {
	switch state {
	case "queued", "running", "completed", "failed", "aborted", "interrupted":
		return true
	default:
		return false
	}
}

func (message TranscriptMessage) validate() error {
	if message.Details != nil && !json.Valid(message.Details) {
		return fmt.Errorf("details are not valid JSON")
	}
	for index, block := range message.Content {
		if err := block.validate(); err != nil {
			return fmt.Errorf("content block %d: %w", index, err)
		}
		if !contentAllowedForRole(message.Role, block.Kind()) {
			return fmt.Errorf("content block %d kind %q is invalid for role %q", index, block.Kind(), message.Role)
		}
	}
	switch message.Role {
	case "user":
		if message.StopReason != "" || message.ErrorMessage != "" || message.ToolCallID != "" || message.ToolName != "" || message.BoundaryID != "" || message.BoundaryKind != "" || message.BoundarySource != "" || message.Details != nil || message.IsError {
			return fmt.Errorf("user message carries assistant or tool metadata")
		}
	case "assistant":
		switch message.StopReason {
		case "", "stop", "length", "toolUse", "contextWindow", "error", "aborted":
		default:
			return fmt.Errorf("assistant stop reason %q is invalid", message.StopReason)
		}
		if message.ToolCallID != "" || message.ToolName != "" || message.BoundaryID != "" || message.BoundaryKind != "" || message.BoundarySource != "" || message.Details != nil {
			return fmt.Errorf("assistant message carries tool-result metadata")
		}
		shouldBeError := message.StopReason == "error" || message.StopReason == "aborted"
		if message.IsError != shouldBeError {
			return fmt.Errorf("assistant error state does not match stop reason")
		}
	case "context":
		if message.StopReason != "" || message.ErrorMessage != "" || message.ToolCallID != "" || message.ToolName != "" || message.IsError {
			return fmt.Errorf("context message carries unrelated metadata")
		}
		if message.BoundaryKind == "" || message.BoundaryKind != "summary" && message.BoundaryID == "" {
			return fmt.Errorf("context message requires kind and external boundaries require identity")
		}
		if err := validateBoundaryDetails(message.BoundaryKind, message.BoundarySource, message.Details); err != nil {
			return err
		}
	case "tool":
		if message.ToolCallID == "" || message.ToolName == "" {
			return fmt.Errorf("tool result requires call id and name")
		}
		if message.StopReason != "" || message.ErrorMessage != "" || message.BoundaryID != "" || message.BoundaryKind != "" || message.BoundarySource != "" {
			return fmt.Errorf("tool result carries assistant metadata")
		}
	}
	return nil
}

func validatePluginMessageDetails(source string, details json.RawMessage) error {
	var payload struct {
		Version  int    `json:"version"`
		PluginID string `json:"pluginId"`
	}
	if err := json.Unmarshal(details, &payload); err != nil {
		return fmt.Errorf("decode plugin message details: %w", err)
	}
	if payload.Version != 1 || !pluginCommandPluginID.MatchString(payload.PluginID) || payload.PluginID != source {
		return fmt.Errorf("plugin message details require version 1 and the source plugin id")
	}
	return nil
}

func contentAllowedForRole(role string, kind TranscriptContentKind) bool {
	switch role {
	case "user":
		return kind == TranscriptContentText || kind == TranscriptContentImage || kind == TranscriptContentFile || kind == TranscriptContentAnnotations || kind == TranscriptContentPromptCommand
	case "context":
		return kind == TranscriptContentText || kind == TranscriptContentImage || kind == TranscriptContentFile
	case "assistant":
		return kind == TranscriptContentText || kind == TranscriptContentThinking || kind == TranscriptContentToolCall
	case "tool":
		return kind == TranscriptContentText || kind == TranscriptContentImage || kind == TranscriptContentFile
	default:
		return false
	}
}

func validMediaType(raw string, imageOnly bool) bool {
	parsed, _, err := mime.ParseMediaType(raw)
	parts := strings.Split(parsed, "/")
	if err != nil || len(parts) != 2 || parts[0] == "" || parts[1] == "" || parts[0] == "*" || parts[1] == "*" {
		return false
	}
	return !imageOnly || strings.EqualFold(parts[0], "image")
}

// PluginMessageBoundaryKind identifies a plugin-submitted context message.
// Its source is the submitting plugin ID and its content is the submitted text.
const PluginMessageBoundaryKind = "plugin_message"

// MCPResourceUpdatedBoundaryKind identifies resources an MCP server said
// changed since the session's model last heard. Its source is the server's
// name and its details are MCPResourceUpdatedDetails.
const MCPResourceUpdatedBoundaryKind = "mcp_resource_updated"

// MCPResourceUpdatedDetails names the changed resources of one MCP server.
type MCPResourceUpdatedDetails struct {
	Version int    `json:"version"`
	Server  string `json:"server"`
	// URIs are the changed resources, each once, in the order the server
	// reported them.
	URIs []string `json:"uris"`
	// More counts the further resources that changed beyond URIs.
	More int `json:"more,omitempty"`
}

// Validate reports whether details are a version 1 update from source.
func (details MCPResourceUpdatedDetails) Validate(source string) error {
	if details.Version != 1 || strings.TrimSpace(details.Server) == "" || details.Server != source || len(details.URIs) == 0 || details.More < 0 {
		return fmt.Errorf("MCP resource update details require version 1, the source server, and a resource")
	}
	for _, uri := range details.URIs {
		if strings.TrimSpace(uri) == "" || strings.IndexFunc(uri, unicode.IsControl) >= 0 {
			return fmt.Errorf("MCP resource update URIs must be non-empty without control characters")
		}
	}
	return nil
}

func validateBoundaryDetails(kind, source string, details json.RawMessage) error {
	if kind == PluginMessageBoundaryKind {
		return validatePluginMessageDetails(source, details)
	}
	if len(details) == 0 {
		return nil // Grandfathered boundary records predate structured details.
	}
	if !json.Valid(details) {
		return fmt.Errorf("boundary details are not valid JSON")
	}
	if kind == TaskResultBoundaryKind {
		return validateTaskResultDetails(source, details)
	}
	if kind == MCPResourceUpdatedBoundaryKind {
		var payload MCPResourceUpdatedDetails
		if err := json.Unmarshal(details, &payload); err != nil {
			return fmt.Errorf("decode MCP resource update details: %w", err)
		}
		return payload.Validate(source)
	}
	if kind != "bash" {
		return nil
	}
	var payload struct {
		Version      int    `json:"version"`
		Command      string `json:"command"`
		Status       string `json:"status"`
		ExitCode     *int   `json:"exitCode"`
		ErrorMessage string `json:"errorMessage"`
		StartedAt    string `json:"startedAt"`
		CompletedAt  string `json:"completedAt"`
	}
	if err := json.Unmarshal(details, &payload); err != nil {
		return fmt.Errorf("decode bash boundary details: %w", err)
	}
	if payload.Version != 1 || strings.TrimSpace(payload.Command) == "" {
		return fmt.Errorf("bash boundary details require version 1 and command")
	}
	if _, err := time.Parse(time.RFC3339Nano, payload.StartedAt); err != nil {
		return fmt.Errorf("bash boundary startedAt is invalid")
	}
	if _, err := time.Parse(time.RFC3339Nano, payload.CompletedAt); err != nil {
		return fmt.Errorf("bash boundary completedAt is invalid")
	}
	switch payload.Status {
	case "completed":
		if payload.ErrorMessage != "" {
			return fmt.Errorf("completed bash boundary carries an error")
		}
	case "failed", "aborted":
		if strings.TrimSpace(payload.ErrorMessage) == "" {
			return fmt.Errorf("bash boundary status %q requires an error", payload.Status)
		}
	default:
		return fmt.Errorf("bash boundary status %q is invalid", payload.Status)
	}
	return nil
}
