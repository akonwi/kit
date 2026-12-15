package session

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"math"
	"mime"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
	kitannotation "github.com/akonwi/kit/internal/annotation"
	"github.com/akonwi/kit/internal/bgtask"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/scratchpad"
	"github.com/akonwi/kit/internal/weburl"
)

// EventKind identifies one renderer-neutral live session update.
type EventKind string

const (
	maxEventPayloadBytes  = 128 << 10
	maxLiveEventTextBytes = 64 << 10
	maxRetainedEventBytes = 8 << 20
	maxEventPageBytes     = 512 << 10
	maxRetainedEventCount = 4096
)

const (
	EventRunStarted             EventKind = "run.started"
	EventUserMessage            EventKind = "message.user"
	EventPluginMessage          EventKind = "message.plugin"
	EventAssistantStarted       EventKind = "assistant.started"
	EventAssistantTextDelta     EventKind = "assistant.text.delta"
	EventThinkingDelta          EventKind = "assistant.thinking.delta"
	EventAssistantCompleted     EventKind = "assistant.completed"
	EventToolPlanned            EventKind = "tool.planned"
	EventToolStarted            EventKind = "tool.started"
	EventToolUpdated            EventKind = "tool.updated"
	EventToolCompleted          EventKind = "tool.completed"
	EventCompactionStarted      EventKind = "compaction.started"
	EventCompactionCompleted    EventKind = "compaction.completed"
	EventCompactionFailed       EventKind = "compaction.failed"
	EventProviderRetryScheduled EventKind = "provider.retry.scheduled"
	EventProviderRetryStarted   EventKind = "provider.retry.started"
	EventContextUpdated         EventKind = "context.updated"
	EventUsageUpdated           EventKind = "usage.updated"
	EventRunFinished            EventKind = "run.finished"
	EventSessionRenamed         EventKind = "session.renamed"
	EventSessionCWDChanged      EventKind = "session.cwd.changed"
	// EventSessionConfigurationChanged carries the session's newly applied
	// model configuration.
	EventSessionConfigurationChanged EventKind = "session.configuration.changed"
	// EventFollowUpsChanged carries the follow-up queue after it changed.
	EventFollowUpsChanged     EventKind = "follow_ups.changed"
	EventSubagentChanged      EventKind = "subagent.changed"
	EventInteractionRequested EventKind = "interaction.requested"
	EventInteractionResolved  EventKind = "interaction.resolved"
	EventAnnotationCreated    EventKind = "annotation.created"
	EventAnnotationUpdated    EventKind = "annotation.updated"
	EventAnnotationDeleted    EventKind = "annotation.deleted"
	EventAnnotationSubmitted  EventKind = "annotation.submitted"
	EventScratchpadChanged    EventKind = "scratchpad.changed"
	EventBoundaryCreated      EventKind = "boundary.created"
	// EventURLOpenRequested asks attached clients to open a web page. It is
	// ephemeral: retained only in the live event log, never in snapshots or
	// the transcript.
	EventURLOpenRequested EventKind = "url.open.requested"
	// EventClientPluginCallRequested asks one attached client to run a tool it
	// hosts (ADR 0051). It is ephemeral like EventURLOpenRequested.
	EventClientPluginCallRequested EventKind = "client_plugin.call.requested"
	// EventClientPluginCallResolved reports how a client tool call ended. It is
	// ephemeral like EventURLOpenRequested.
	EventClientPluginCallResolved EventKind = "client_plugin.call.resolved"
	// EventBashStarted carries a direct shell command when it is admitted
	// (ADR 0072).
	EventBashStarted EventKind = "bash.started"
	// EventBashCompleted carries a direct shell command once it settled and
	// the session is no longer busy with it.
	EventBashCompleted EventKind = "bash.completed"
	// EventTaskStarted carries a background task once its process runs
	// (ADR 0091).
	EventTaskStarted EventKind = "task.started"
	// EventTaskCompleted carries a background task once its terminal state
	// is stored.
	EventTaskCompleted EventKind = "task.completed"
)

// MaxClientPluginCallInputBytes bounds the input of one client tool call.
const MaxClientPluginCallInputBytes = 64 << 10

// Client plugin call outcomes carried by EventClientPluginCallResolved.
const (
	ClientPluginCallCompleted   = "completed"
	ClientPluginCallFailed      = "failed"
	ClientPluginCallTimedOut    = "timed_out"
	ClientPluginCallWithdrawn   = "withdrawn"
	ClientPluginCallUnavailable = "unavailable"
)

// ClientPluginCall is one call to a client-hosted plugin tool. A requested
// event carries every field except Outcome; a resolved event carries only ID,
// InstanceID, and Outcome.
type ClientPluginCall struct {
	ID                     string
	InstanceID             string
	PluginID               string
	ToolID                 string
	ToolCallID             string
	TurnID                 string
	SubagentConversationID string
	Input                  json.RawMessage
	Outcome                string
}

func (call ClientPluginCall) payloadBytes() int {
	return len(call.ID) + len(call.InstanceID) + len(call.PluginID) + len(call.ToolID) + len(call.ToolCallID) + len(call.TurnID) + len(call.SubagentConversationID) + len(call.Input) + len(call.Outcome)
}

var clientPluginToolID = regexp.MustCompile(`^[a-z][a-z0-9_]*$`)

func validClientPluginOutcome(outcome string) bool {
	switch outcome {
	case ClientPluginCallCompleted, ClientPluginCallFailed, ClientPluginCallTimedOut, ClientPluginCallWithdrawn, ClientPluginCallUnavailable:
		return true
	}
	return false
}

func (call ClientPluginCall) validate(kind EventKind) error {
	if !identifier.Valid(call.ID, "clientcall_") || !identifier.Valid(call.InstanceID, "clientplugin_") {
		return fmt.Errorf("client plugin call requires call and instance identity")
	}
	if kind == EventClientPluginCallResolved {
		if !validClientPluginOutcome(call.Outcome) || call.PluginID != "" || call.ToolID != "" || call.ToolCallID != "" || call.TurnID != "" || call.SubagentConversationID != "" || len(call.Input) != 0 {
			return fmt.Errorf("client plugin call resolution carries invalid payload")
		}
		return nil
	}
	if call.Outcome != "" || !pluginInteractionDomain.MatchString(call.PluginID) || len(call.ToolID) > 64 || !clientPluginToolID.MatchString(call.ToolID) ||
		call.ToolCallID == "" || len(call.ToolCallID) > 512 || !utf8.ValidString(call.ToolCallID) || (call.TurnID == "") == (call.SubagentConversationID == "") ||
		len(call.TurnID) > 128 || len(call.SubagentConversationID) > 128 {
		return fmt.Errorf("client plugin call request carries invalid identity")
	}
	if len(call.Input) == 0 || len(call.Input) > MaxClientPluginCallInputBytes || !json.Valid(call.Input) || call.Input[0] != '{' {
		return fmt.Errorf("client plugin call input must be a bounded JSON object")
	}
	return nil
}

// NewEvent is a live session update awaiting a runtime-local stream sequence.
type NewEvent struct {
	SessionID          string
	TurnID             string
	RunID              string
	MessageID          string
	Kind               EventKind
	ContentIndex       int
	Delta              string
	Text               string
	PluginID           string
	Thinking           string
	ToolCallID         string
	ToolName           string
	Arguments          string
	ArgumentsTruncated bool
	Content            []TranscriptContent
	ContentTruncated   bool
	Details            json.RawMessage
	DetailsOmitted     bool
	IsError            bool
	Status             RunStatus
	ErrorKind          ProviderErrorKind
	ErrorMessage       string
	CompactionID       string
	// CompactionFailure classifies a failed compaction, and a run that
	// failed because of one.
	CompactionFailure      CompactionFailureReason
	ProviderRetry          *ProviderRetry
	ContextTokens          int
	ContextWindow          int
	Usage                  *SessionUsage
	SessionName            string
	CWD                    string
	SubagentConversationID string
	SubagentTaskID         string
	Interaction            *InteractionRequest
	InteractionID          string
	InteractionResolution  string
	AnnotationID           uint64
	Annotation             *kitannotation.Record
	AnnotationIDs          []uint64
	AcceptedMessageID      string
	Scratchpad             *scratchpad.Record
	BoundaryID             string
	BoundaryKind           string
	BoundarySource         string
	CreatedAt              time.Time
	// URL is the canonical web address of a url.open.requested event.
	URL string
	// ClientPluginCall is the call of a client_plugin.call.* event.
	ClientPluginCall *ClientPluginCall
	// Configuration is the applied configuration of a
	// session.configuration.changed event.
	Configuration *SessionConfiguration
	// FollowUps is the queue of a follow_ups.changed event.
	FollowUps *FollowUpQueue
	// Bash is the execution of a bash.started or bash.completed event.
	Bash *BashExecution
	// Task is the background task of a task.started or task.completed
	// event.
	Task *bgtask.Task
}

// SessionConfiguration is a session's applied model configuration.
type SessionConfiguration struct {
	ModelProvider         string
	ModelID               string
	ThinkingLevel         string
	ConfigurationRevision uint64
}

func sessionConfiguration(record SessionRecord) *SessionConfiguration {
	return &SessionConfiguration{
		ModelProvider: record.ModelProvider, ModelID: record.ModelID,
		ThinkingLevel: record.ThinkingLevel, ConfigurationRevision: record.ConfigurationRevision,
	}
}

func (configuration SessionConfiguration) payloadBytes() int {
	return len(configuration.ModelProvider) + len(configuration.ModelID) + len(configuration.ThinkingLevel) + 8
}

func (queue FollowUpQueue) payloadBytes() int {
	size := 8 + len(queue.AnnotationIDs)*8 + len(queue.AdmissionFailure)
	for _, preview := range queue.Previews {
		size += len(preview)
	}
	return size
}

// Event is one ordered live update retained by a loaded runtime.
type Event struct {
	NewEvent
	StreamID    string
	Sequence    int64
	encodedSize int
}

// EventPage contains ordered updates after a caller's last seen sequence.
type EventPage struct {
	StreamID       string
	FirstSequence  int64
	LastSequence   int64
	ResyncRequired bool
	UsageBaseline  *SessionUsage
	Events         []Event
}

func validateSessionUsage(usage SessionUsage) error {
	for name, value := range map[string]int{
		"input": usage.Input, "output": usage.Output,
		"cache read": usage.CacheRead, "cache write": usage.CacheWrite,
		"reasoning": usage.Reasoning, "total": usage.TotalTokens,
	} {
		if value < 0 {
			return fmt.Errorf("session usage %s cannot be negative", name)
		}
	}
	for name, value := range map[string]float64{
		"input cost": usage.Cost.Input, "output cost": usage.Cost.Output,
		"cache read cost": usage.Cost.CacheRead, "cache write cost": usage.Cost.CacheWrite,
		"total cost": usage.Cost.Total,
	} {
		if value < 0 || math.IsNaN(value) || math.IsInf(value, 0) {
			return fmt.Errorf("session usage %s is invalid", name)
		}
	}
	return nil
}

// Validate checks that an event is safe to persist and project to clients.
func (event NewEvent) Validate() error {
	if event.SessionID == "" {
		return fmt.Errorf("session id is required")
	}
	if event.Kind == EventScratchpadChanged {
		if event.TurnID != "" || event.RunID != "" || event.Scratchpad == nil {
			return fmt.Errorf("scratchpad event requires a record without parent turn identity")
		}
	} else if event.Kind == EventBoundaryCreated {
		if event.TurnID != "" || event.RunID != "" {
			return fmt.Errorf("boundary event cannot carry parent turn identity")
		}
	} else if event.Kind == EventSessionRenamed || event.Kind == EventSessionCWDChanged || event.Kind == EventSessionConfigurationChanged || event.Kind == EventFollowUpsChanged {
		if event.TurnID != "" || event.RunID != "" {
			return fmt.Errorf("session metadata event cannot carry parent turn identity")
		}
	} else if event.Kind == EventBashStarted || event.Kind == EventBashCompleted {
		if event.TurnID != "" || event.RunID != "" {
			return fmt.Errorf("bash event cannot carry parent turn identity")
		}
	} else if event.Kind == EventTaskStarted || event.Kind == EventTaskCompleted {
		if event.TurnID != "" || event.RunID != "" {
			return fmt.Errorf("task event cannot carry parent turn identity")
		}
	} else if (event.Kind == EventCompactionStarted || event.Kind == EventCompactionCompleted || event.Kind == EventCompactionFailed) && event.TurnID == "" && event.RunID == "" {
		// Explicit compaction, and compaction for a model change, run outside
		// any turn.
		if event.SubagentConversationID != "" || event.SubagentTaskID != "" || event.AnnotationID != 0 {
			return fmt.Errorf("session compaction event cannot carry external identity")
		}
	} else if event.Kind == EventURLOpenRequested {
		if event.TurnID != "" || event.RunID != "" {
			return fmt.Errorf("url open request cannot carry parent turn identity")
		}
	} else if event.Kind == EventClientPluginCallRequested || event.Kind == EventClientPluginCallResolved {
		if event.TurnID != "" || event.RunID != "" || event.ClientPluginCall == nil {
			return fmt.Errorf("client plugin call event requires a call without parent turn identity")
		}
	} else if event.Kind == EventSubagentChanged {
		if event.TurnID != "" || event.RunID != "" || event.SubagentConversationID == "" {
			return fmt.Errorf("subagent event requires conversation identity without parent turn identity")
		}
	} else if event.Kind == EventAnnotationCreated || event.Kind == EventAnnotationUpdated {
		if event.TurnID != "" || event.RunID != "" || event.AnnotationID == 0 || event.Annotation == nil || event.Annotation.ID != event.AnnotationID || event.Annotation.SessionID != event.SessionID {
			return fmt.Errorf("annotation change event is invalid")
		}
	} else if event.Kind == EventAnnotationDeleted {
		if event.TurnID != "" || event.RunID != "" || event.AnnotationID == 0 || event.Annotation != nil {
			return fmt.Errorf("annotation deletion event is invalid")
		}
	} else if event.Kind == EventAnnotationSubmitted {
		if event.TurnID != "" || event.RunID != "" || event.AnnotationID != 0 || event.Annotation != nil || !identifier.Valid(event.AcceptedMessageID, "message_") || len(event.AnnotationIDs) == 0 || len(event.AnnotationIDs) > 64 {
			return fmt.Errorf("annotation submission event is invalid")
		}
		seen := make(map[uint64]struct{}, len(event.AnnotationIDs))
		for _, id := range event.AnnotationIDs {
			if id == 0 {
				return fmt.Errorf("annotation submission id is invalid")
			}
			if _, duplicate := seen[id]; duplicate {
				return fmt.Errorf("annotation submission ids are duplicated")
			}
			seen[id] = struct{}{}
		}
	} else if (event.Kind == EventInteractionRequested || event.Kind == EventInteractionResolved) && event.RunID == "" {
		if event.TurnID != "" || event.SubagentConversationID != "" || event.SubagentTaskID != "" || event.AnnotationID != 0 {
			return fmt.Errorf("invalid session interaction identity")
		}
		if event.Kind == EventInteractionRequested && (event.Interaction == nil || event.Interaction.Plugin == nil) {
			return fmt.Errorf("session interaction requires plugin ownership")
		}
	} else {
		if event.TurnID == "" || event.RunID == "" {
			return fmt.Errorf("turn and run ids are required")
		}
		if event.RunID != event.TurnID {
			return fmt.Errorf("run identity must equal droid turn identity")
		}
		if event.SubagentConversationID != "" || event.SubagentTaskID != "" || event.AnnotationID != 0 {
			return fmt.Errorf("parent run event cannot carry external identity")
		}
	}
	if event.Kind != EventPluginMessage && event.PluginID != "" {
		return fmt.Errorf("event kind %q cannot carry a plugin id", event.Kind)
	}
	if len(event.Content) > maxLiveEventContentBlocks {
		return fmt.Errorf("event tool content exceeds %d blocks", maxLiveEventContentBlocks)
	}
	payloadBytes := len(event.Delta) + len(event.Text) + len(event.PluginID) + len(event.Thinking) + len(event.Arguments) + len(event.Details) + len(event.ErrorMessage) + len(event.CompactionID) + len(event.CompactionFailure) + len(event.SessionName) + len(event.CWD) + len(event.InteractionID) + len(event.InteractionResolution) + len(event.AcceptedMessageID) + len(event.AnnotationIDs)*8 + len(event.BoundaryID) + len(event.BoundaryKind) + len(event.BoundarySource) + len(event.URL)
	if event.Scratchpad != nil {
		payloadBytes += len(event.Scratchpad.OwnerSessionID) + len(event.Scratchpad.Content) + 64
	}
	if event.Annotation != nil {
		anchorBytes, _ := json.Marshal(event.Annotation.Anchor)
		payloadBytes += len(event.Annotation.SessionID) + len(anchorBytes) + len(event.Annotation.Body) + len(event.Annotation.Preview.Text) + 64
		if target := event.Annotation.DiffTarget; target != nil {
			payloadBytes += len(target.WorkspaceID) + len(target.Kind) + len(target.Base.Kind) + len(target.Base.OID) + len(target.Head.Kind) + len(target.Head.OID)
		}
	}
	if event.Interaction != nil {
		raw, err := json.Marshal(event.Interaction)
		if err != nil {
			return fmt.Errorf("encode interaction event: %w", err)
		}
		payloadBytes += len(raw)
	}
	if event.ClientPluginCall != nil {
		payloadBytes += event.ClientPluginCall.payloadBytes()
	}
	if event.Configuration != nil {
		payloadBytes += event.Configuration.payloadBytes()
	}
	if event.FollowUps != nil {
		payloadBytes += event.FollowUps.payloadBytes()
	}
	if event.Bash != nil {
		payloadBytes += event.Bash.payloadBytes()
	}
	if event.Task != nil {
		payloadBytes += taskPayloadBytes(*event.Task)
	}
	for _, block := range event.Content {
		payloadBytes += len(block.Text) + len(block.ToolCallID) + len(block.ToolName) + len(block.Arguments) + len(block.Filename) + len(block.MediaType)
	}
	if payloadBytes > maxEventPayloadBytes {
		return fmt.Errorf("event payload exceeds 128 KiB")
	}
	switch event.Kind {
	case EventRunStarted:
		if event.Status != RunStatusRunning {
			return fmt.Errorf("started run status must be running")
		}
	case EventUserMessage:
		if strings.TrimSpace(event.Text) == "" {
			return fmt.Errorf("user message text is required")
		}
	case EventPluginMessage:
		if strings.TrimSpace(event.Text) == "" || !pluginInteractionDomain.MatchString(event.PluginID) {
			return fmt.Errorf("plugin message requires text and a plugin id")
		}
	case EventAssistantStarted, EventAssistantCompleted:
		if event.MessageID == "" {
			return fmt.Errorf("assistant event requires a message id")
		}
	case EventAssistantTextDelta, EventThinkingDelta:
		if event.MessageID == "" || event.ContentIndex < 0 || event.Delta == "" {
			return fmt.Errorf("assistant delta requires a message id, content index, and text")
		}
	case EventToolPlanned, EventToolStarted:
		if event.ToolCallID == "" || event.ToolName == "" {
			return fmt.Errorf("tool event requires call id and name")
		}
		if event.Kind == EventToolPlanned && event.MessageID == "" {
			return fmt.Errorf("planned tool call requires an assistant message id")
		}
		if (event.Arguments == "") == !event.ArgumentsTruncated {
			return fmt.Errorf("tool event requires either complete or explicitly truncated arguments")
		}
	case EventToolUpdated:
		if event.ToolCallID == "" || event.ToolName == "" || len(event.Content) == 0 {
			return fmt.Errorf("tool update requires call id, name, and append-only content")
		}
		if event.ContentTruncated || len(event.Details) > 0 || event.DetailsOmitted {
			return fmt.Errorf("tool update cannot carry final result metadata")
		}
	case EventToolCompleted:
		if event.ToolCallID == "" || event.ToolName == "" {
			return fmt.Errorf("completed tool requires call id and name")
		}
	case EventCompactionStarted, EventCompactionCompleted:
		if !validLiveCompactionID(event.CompactionID) {
			return fmt.Errorf("compaction event requires a valid identity")
		}
	case EventCompactionFailed:
		if !validLiveCompactionID(event.CompactionID) || !event.CompactionFailure.Valid() {
			return fmt.Errorf("failed compaction requires a valid identity and a declared reason")
		}
	case EventProviderRetryScheduled:
		if event.ProviderRetry == nil || event.ProviderRetry.Count <= 0 || event.ProviderRetry.RetryAt.IsZero() {
			return fmt.Errorf("scheduled provider retry requires a positive count and deadline")
		}
	case EventProviderRetryStarted:
		if event.ProviderRetry == nil || event.ProviderRetry.Count <= 0 || !event.ProviderRetry.RetryAt.IsZero() {
			return fmt.Errorf("started provider retry requires a positive count without a deadline")
		}
	case EventContextUpdated:
		if event.ContextTokens < 0 || event.ContextWindow <= 0 {
			return fmt.Errorf("context update requires non-negative tokens and a positive window")
		}
	case EventUsageUpdated:
		if event.Usage == nil {
			return fmt.Errorf("usage update requires an absolute session total")
		}
		if err := validateSessionUsage(*event.Usage); err != nil {
			return err
		}
	case EventSessionRenamed:
		if strings.TrimSpace(event.SessionName) != event.SessionName || !validSessionName(event.SessionName) || event.SessionName == "" {
			return fmt.Errorf("session rename event requires a renderer-safe name")
		}
	case EventSessionCWDChanged:
		if !filepath.IsAbs(event.CWD) || !validWorkspacePath(event.CWD) {
			return fmt.Errorf("session cwd event requires a safe absolute cwd")
		}
	case EventAnnotationCreated, EventAnnotationUpdated:
		if err := validateAnnotationEventRecord(*event.Annotation); err != nil {
			return err
		}
	case EventScratchpadChanged:
		if !identifier.Valid(event.Scratchpad.OwnerSessionID, "session_") || event.Scratchpad.UpdatedAt.IsZero() {
			return fmt.Errorf("scratchpad event record identity or update time is invalid")
		}
		if err := scratchpad.ValidateRevision(event.Scratchpad.Revision); err != nil {
			return err
		}
		if err := scratchpad.ValidateContent(event.Scratchpad.Content); err != nil {
			return err
		}
	case EventURLOpenRequested:
		if !weburl.IsCanonical(event.URL) || payloadBytes != len(event.URL) || event.MessageID != "" || event.SubagentConversationID != "" || event.SubagentTaskID != "" {
			return fmt.Errorf("url open request requires only a canonical web address")
		}
	case EventClientPluginCallRequested, EventClientPluginCallResolved:
		if err := event.ClientPluginCall.validate(event.Kind); err != nil {
			return err
		}
		if payloadBytes != event.ClientPluginCall.payloadBytes() || event.MessageID != "" || event.SubagentConversationID != "" || event.SubagentTaskID != "" || event.ToolCallID != "" || event.ToolName != "" || event.IsError {
			return fmt.Errorf("client plugin call event carries invalid payload")
		}
	case EventSessionConfigurationChanged:
		configuration := event.Configuration
		if configuration == nil || payloadBytes != configuration.payloadBytes() || event.MessageID != "" || event.SubagentConversationID != "" || event.SubagentTaskID != "" || event.IsError ||
			!configuration.valid() {
			return fmt.Errorf("session configuration event requires only an applied configuration")
		}
	case EventFollowUpsChanged:
		queue := event.FollowUps
		if queue == nil || payloadBytes != queue.payloadBytes() || event.MessageID != "" || event.SubagentConversationID != "" || event.SubagentTaskID != "" || event.IsError ||
			!queue.valid() {
			return fmt.Errorf("follow-up queue event requires only a valid queue")
		}
	case EventBashStarted, EventBashCompleted:
		execution := event.Bash
		if execution == nil || payloadBytes != execution.payloadBytes() || execution.SessionID != event.SessionID || execution.ID == "" ||
			(event.Kind == EventBashStarted) != (execution.Status == BashExecutionRunning) || event.MessageID != "" ||
			event.SubagentConversationID != "" || event.SubagentTaskID != "" || event.IsError {
			return fmt.Errorf("bash event requires only an execution matching its kind")
		}
	case EventTaskStarted, EventTaskCompleted:
		task := event.Task
		if task == nil || payloadBytes != taskPayloadBytes(*task) || task.SessionID != event.SessionID || task.ID == "" ||
			(event.Kind == EventTaskStarted) != !task.Status.Settled() || event.MessageID != "" ||
			event.SubagentConversationID != "" || event.SubagentTaskID != "" || event.IsError {
			return fmt.Errorf("task event requires only a task matching its kind")
		}
	case EventSubagentChanged, EventAnnotationDeleted, EventAnnotationSubmitted:
	case EventBoundaryCreated:
		if event.BoundaryID == "" || event.BoundaryKind == "" || event.CreatedAt.IsZero() || len(event.Content) == 0 && !event.ContentTruncated {
			return fmt.Errorf("boundary event requires identity, kind, content, and creation time")
		}
	case EventInteractionRequested:
		if event.Interaction == nil || event.InteractionID != "" || event.Interaction.ID == "" || event.Interaction.SessionID != event.SessionID || event.Interaction.RunID != event.RunID {
			return fmt.Errorf("interaction request event is invalid")
		}
		if err := validateInteractionRequest(*event.Interaction); err != nil {
			return err
		}
	case EventInteractionResolved:
		if event.Interaction != nil || !identifier.Valid(event.InteractionID, "interaction_") || !validInteractionResolution(event.InteractionResolution) {
			return fmt.Errorf("interaction resolution event is invalid")
		}
	case EventRunFinished:
		switch event.Status {
		case RunStatusCompleted:
			if event.ErrorKind != "" || event.ErrorMessage != "" {
				return fmt.Errorf("completed run cannot carry error metadata")
			}
		case RunStatusFailed, RunStatusAborted, RunStatusInterrupted:
			if event.ErrorMessage == "" {
				return fmt.Errorf("terminal run status %q requires an error message", event.Status)
			}
		default:
			return fmt.Errorf("run finish status %q is invalid", event.Status)
		}
		if event.CompactionFailure != "" && (event.Status != RunStatusFailed || !event.CompactionFailure.Valid()) {
			return fmt.Errorf("only a failed run can carry a declared compaction failure reason")
		}
	default:
		return fmt.Errorf("event kind %q is invalid", event.Kind)
	}
	if event.Kind == EventSessionRenamed {
		if payloadBytes != len(event.SessionName) || event.MessageID != "" || event.Status != "" || event.ErrorKind != "" || event.Usage != nil ||
			event.ContextTokens != 0 || event.ContextWindow != 0 || event.SubagentConversationID != "" || event.SubagentTaskID != "" ||
			event.IsError || event.ArgumentsTruncated || event.ContentTruncated || event.DetailsOmitted {
			return fmt.Errorf("session rename event carries invalid payload")
		}
	}
	if event.Kind == EventSessionCWDChanged {
		if payloadBytes != len(event.CWD) || event.MessageID != "" || event.Status != "" || event.ErrorKind != "" || event.Usage != nil || event.ContextTokens != 0 || event.ContextWindow != 0 || event.IsError || event.ArgumentsTruncated || event.ContentTruncated || event.DetailsOmitted {
			return fmt.Errorf("session cwd event carries invalid payload")
		}
	}
	if event.Kind == EventScratchpadChanged {
		scratchpadBytes := len(event.Scratchpad.OwnerSessionID) + len(event.Scratchpad.Content) + 64
		if payloadBytes != scratchpadBytes || event.MessageID != "" || event.Status != "" || event.ErrorKind != "" || event.Usage != nil ||
			event.ContextTokens != 0 || event.ContextWindow != 0 || event.SubagentConversationID != "" || event.SubagentTaskID != "" ||
			event.IsError || event.ArgumentsTruncated || event.ContentTruncated || event.DetailsOmitted {
			return fmt.Errorf("scratchpad event carries invalid payload")
		}
	}
	if event.Kind == EventSubagentChanged {
		if !identifier.Valid(event.SubagentConversationID, "subagent_") ||
			(event.SubagentTaskID != "" && !identifier.Valid(event.SubagentTaskID, "task_")) ||
			payloadBytes != 0 || event.MessageID != "" || event.Status != "" || event.ErrorKind != "" || event.Usage != nil ||
			event.ContextTokens != 0 || event.ContextWindow != 0 || event.IsError || event.ArgumentsTruncated || event.ContentTruncated || event.DetailsOmitted {
			return fmt.Errorf("subagent event carries invalid identity or payload")
		}
	}
	switch event.ErrorKind {
	case "", ProviderErrorAuthentication, ProviderErrorEntitlement,
		ProviderErrorUsageLimit, ProviderErrorRateLimit, ProviderErrorTransport,
		ProviderErrorProtocol:
	default:
		return fmt.Errorf("error kind %q is invalid", event.ErrorKind)
	}
	if event.Kind != EventRunStarted && event.Kind != EventRunFinished && event.Status != "" {
		return fmt.Errorf("event kind %q cannot carry run status", event.Kind)
	}
	if event.Kind != EventRunFinished && (event.ErrorKind != "" || event.ErrorMessage != "") {
		return fmt.Errorf("event kind %q cannot carry run error metadata", event.Kind)
	}
	if event.Kind != EventRunFinished && event.Kind != EventCompactionFailed && event.CompactionFailure != "" {
		return fmt.Errorf("event kind %q cannot carry a compaction failure reason", event.Kind)
	}
	if event.Kind != EventUsageUpdated && event.Usage != nil {
		return fmt.Errorf("event kind %q cannot carry session usage", event.Kind)
	}
	if event.Kind != EventContextUpdated && (event.ContextTokens != 0 || event.ContextWindow != 0) {
		return fmt.Errorf("event kind %q cannot carry context usage", event.Kind)
	}
	isCompaction := event.Kind == EventCompactionStarted || event.Kind == EventCompactionCompleted || event.Kind == EventCompactionFailed
	if !isCompaction && event.CompactionID != "" {
		return fmt.Errorf("event kind %q cannot carry compaction identity", event.Kind)
	}
	if isCompaction && (event.ContentIndex != 0 || event.Delta != "" || event.Text != "" || event.Thinking != "") {
		return fmt.Errorf("compaction event cannot carry assistant content")
	}
	isRetry := event.Kind == EventProviderRetryScheduled || event.Kind == EventProviderRetryStarted
	if !isRetry && event.ProviderRetry != nil {
		return fmt.Errorf("event kind %q cannot carry provider retry state", event.Kind)
	}
	if isRetry && (event.ContentIndex != 0 || event.Delta != "" || event.Text != "" || event.Thinking != "") {
		return fmt.Errorf("provider retry event cannot carry assistant content")
	}
	if event.Kind != EventSessionRenamed && event.SessionName != "" {
		return fmt.Errorf("event kind %q cannot carry a session name", event.Kind)
	}
	if event.Kind != EventSessionCWDChanged && event.CWD != "" {
		return fmt.Errorf("event kind %q cannot carry a cwd", event.Kind)
	}
	if event.Kind != EventURLOpenRequested && event.URL != "" {
		return fmt.Errorf("event kind %q cannot carry a url", event.Kind)
	}
	if event.Kind != EventSessionConfigurationChanged && event.Configuration != nil {
		return fmt.Errorf("event kind %q cannot carry a session configuration", event.Kind)
	}
	if event.Kind != EventFollowUpsChanged && event.FollowUps != nil {
		return fmt.Errorf("event kind %q cannot carry a follow-up queue", event.Kind)
	}
	if event.Kind != EventTaskStarted && event.Kind != EventTaskCompleted && event.Task != nil {
		return fmt.Errorf("event kind %q cannot carry a background task", event.Kind)
	}
	if event.Kind != EventBashStarted && event.Kind != EventBashCompleted && event.Bash != nil {
		return fmt.Errorf("event kind %q cannot carry a bash execution", event.Kind)
	}
	if event.Kind != EventClientPluginCallRequested && event.Kind != EventClientPluginCallResolved && event.ClientPluginCall != nil {
		return fmt.Errorf("event kind %q cannot carry a client plugin call", event.Kind)
	}
	if event.Kind != EventInteractionRequested && event.Interaction != nil {
		return fmt.Errorf("event kind %q cannot carry an interaction request", event.Kind)
	}
	if event.Kind != EventInteractionResolved && (event.InteractionID != "" || event.InteractionResolution != "") {
		return fmt.Errorf("event kind %q cannot carry interaction resolution data", event.Kind)
	}
	if event.Kind != EventScratchpadChanged && event.Scratchpad != nil {
		return fmt.Errorf("event kind %q cannot carry a scratchpad", event.Kind)
	}
	isAnnotation := event.Kind == EventAnnotationCreated || event.Kind == EventAnnotationUpdated || event.Kind == EventAnnotationDeleted || event.Kind == EventAnnotationSubmitted
	if !isAnnotation && (event.AnnotationID != 0 || event.Annotation != nil || len(event.AnnotationIDs) > 0 || event.AcceptedMessageID != "") {
		return fmt.Errorf("event kind %q cannot carry annotation data", event.Kind)
	}
	isBoundary := event.Kind == EventBoundaryCreated
	if !isBoundary && (event.BoundaryID != "" || event.BoundaryKind != "" || event.BoundarySource != "" || !event.CreatedAt.IsZero()) {
		return fmt.Errorf("event kind %q cannot carry boundary data", event.Kind)
	}
	isTool := event.Kind == EventToolPlanned || event.Kind == EventToolStarted || event.Kind == EventToolUpdated || event.Kind == EventToolCompleted
	if !isTool && (event.ToolCallID != "" || event.ToolName != "" || event.Arguments != "" || event.ArgumentsTruncated || event.IsError) {
		return fmt.Errorf("event kind %q cannot carry tool data", event.Kind)
	}
	if !isTool && !isBoundary && (len(event.Content) > 0 || event.ContentTruncated || len(event.Details) > 0 || event.DetailsOmitted) {
		return fmt.Errorf("event kind %q cannot carry tool data", event.Kind)
	}
	if isTool && (event.Text != "" || event.Thinking != "" || event.Delta != "") {
		return fmt.Errorf("tool event cannot carry flattened text or assistant deltas")
	}
	if event.Kind != EventToolPlanned && event.Kind != EventToolStarted && (event.Arguments != "" || event.ArgumentsTruncated) {
		return fmt.Errorf("event kind %q cannot carry tool arguments", event.Kind)
	}
	if event.Kind != EventToolUpdated && event.Kind != EventToolCompleted && !isBoundary && (len(event.Content) > 0 || event.ContentTruncated || len(event.Details) > 0 || event.DetailsOmitted) {
		return fmt.Errorf("event kind %q cannot carry tool result data", event.Kind)
	}
	if event.DetailsOmitted && len(event.Details) > 0 {
		return fmt.Errorf("event cannot carry details and mark them omitted")
	}
	if len(event.Details) > 0 && !json.Valid(event.Details) {
		return fmt.Errorf("tool details are not valid JSON")
	}
	for index, block := range event.Content {
		if err := validateLiveToolContent(block); err != nil {
			return fmt.Errorf("tool content block %d: %w", index, err)
		}
	}
	carriesMessageID := event.Kind == EventAssistantStarted || event.Kind == EventAssistantTextDelta ||
		event.Kind == EventThinkingDelta || event.Kind == EventAssistantCompleted || event.Kind == EventToolPlanned
	if !carriesMessageID && event.MessageID != "" {
		return fmt.Errorf("event kind %q cannot carry a message id", event.Kind)
	}
	return nil
}

func validateAnnotationEventRecord(record kitannotation.Record) error {
	preview := protocol.AnnotationPreview{StartLine: record.Preview.StartLine, EndLine: record.Preview.EndLine, Text: record.Preview.Text, Truncated: record.Preview.Truncated}
	if record.ID == 0 || record.SessionID == "" || record.Anchor.Validate() != nil || preview.Validate(record.Anchor) != nil || !validAnnotationEventText(record.Body, false, 16<<10) || record.DiffTarget != nil && (record.Anchor.WorkingTreeDiff == nil || record.DiffTarget.Validate() != nil) {
		return fmt.Errorf("annotation event record is invalid")
	}
	return nil
}

func validAnnotationEventText(value string, allowEmpty bool, limit int) bool {
	if len(value) > limit || !utf8.ValidString(value) || !allowEmpty && strings.TrimSpace(value) == "" {
		return false
	}
	for _, character := range value {
		if character != '\n' && character != '\t' && (unicode.IsControl(character) || unicode.Is(unicode.Cf, character)) {
			return false
		}
	}
	return true
}

func validInteractionResolution(reason string) bool {
	switch reason {
	case "answered", "negative_confirmation", "user_cancelled", "run_abort", "deleted", "shutdown", "unavailable":
		return true
	default:
		return false
	}
}

type eventLog struct {
	mu              sync.Mutex
	streamID        string
	next            int64
	events          []Event
	replayAvailable bool
	tailFrom        int64
	retainedBytes   int
	changed         chan struct{}
	// observer sees every appended batch while mu is held; it must not
	// wait or take locks other than leaf locks.
	observer func([]NewEvent)
}

// observe installs fn as the log's observer of appended events.
func (log *eventLog) observe(fn func([]NewEvent)) {
	log.mu.Lock()
	defer log.mu.Unlock()
	log.observer = fn
}

func newEventLog() (*eventLog, error) {
	id, err := identifier.New("stream_")
	if err != nil {
		return nil, err
	}
	return &eventLog{streamID: id, next: 1, replayAvailable: true, changed: make(chan struct{})}, nil
}

// boundaryIDsLocked returns the boundaries the retained stream has announced.
// Callers hold log.mu.
func (log *eventLog) boundaryIDsLocked() map[string]struct{} {
	ids := make(map[string]struct{})
	for _, event := range log.events {
		if event.Kind == EventBoundaryCreated {
			ids[event.BoundaryID] = struct{}{}
		}
	}
	return ids
}

func (log *eventLog) reset() error {
	id, err := identifier.New("stream_")
	if err != nil {
		return err
	}
	log.mu.Lock()
	log.streamID = id
	log.next = 1
	log.events = nil
	log.replayAvailable = true
	log.tailFrom = 0
	log.retainedBytes = 0
	log.signalChangedLocked()
	log.mu.Unlock()
	return nil
}

func (log *eventLog) replace(replacement *eventLog) {
	replacement.mu.Lock()
	streamID := replacement.streamID
	next := replacement.next
	replayAvailable := replacement.replayAvailable
	tailFrom := replacement.tailFrom
	replacement.mu.Unlock()

	log.mu.Lock()
	log.streamID = streamID
	log.next = next
	log.events = nil
	log.replayAvailable = replayAvailable
	log.tailFrom = tailFrom
	log.retainedBytes = 0
	log.signalChangedLocked()
	log.mu.Unlock()
}

func (log *eventLog) append(events []NewEvent) error {
	for _, event := range events {
		if err := event.Validate(); err != nil {
			return err
		}
	}
	log.mu.Lock()
	defer log.mu.Unlock()
	var previousUsage *SessionUsage
	for index := len(log.events) - 1; index >= 0; index-- {
		if log.events[index].Usage != nil {
			copy := *log.events[index].Usage
			previousUsage = &copy
			break
		}
	}
	for _, event := range events {
		if event.Usage == nil {
			continue
		}
		if previousUsage != nil && sessionUsageDecreased(*previousUsage, *event.Usage) {
			return fmt.Errorf("session usage decreased within event stream")
		}
		copy := *event.Usage
		previousUsage = &copy
	}
	for _, event := range events {
		retained := Event{NewEvent: event, StreamID: log.streamID, Sequence: log.next}
		encoded, err := json.Marshal(retained)
		if err != nil {
			return fmt.Errorf("encode retained event: %w", err)
		}
		retained.encodedSize = len(encoded)
		log.events = append(log.events, retained)
		log.retainedBytes += retained.encodedSize
		log.next++
	}
	if log.observer != nil {
		log.observer(events)
	}
	for len(log.events) > maxRetainedEventCount || log.retainedBytes > maxRetainedEventBytes {
		evict := 0
		if log.protectsActiveRunStartLocked() && len(log.events) > 1 {
			evict = 1
		}
		log.retainedBytes -= log.events[evict].encodedSize
		log.events = append(log.events[:evict], log.events[evict+1:]...)
		log.replayAvailable = false
		if len(log.events) > 1 && log.events[0].Kind == EventRunStarted {
			log.tailFrom = log.events[1].Sequence - 1
		} else if len(log.events) > 0 {
			log.tailFrom = log.events[0].Sequence - 1
		}
	}
	if len(events) > 0 {
		log.signalChangedLocked()
	}
	return nil
}

func (log *eventLog) protectsActiveRunStartLocked() bool {
	if len(log.events) == 0 || log.events[0].Kind != EventRunStarted {
		return false
	}
	runID := log.events[0].RunID
	for _, event := range log.events[1:] {
		if event.Kind == EventRunFinished && event.RunID == runID {
			return false
		}
	}
	return true
}

func (log *eventLog) invalidate() {
	streamID, err := identifier.New("stream_")
	log.mu.Lock()
	if err != nil {
		// Preserve a canonical, guaranteed-distinct identity even if the random
		// identifier source is unavailable during recovery.
		suffix := []byte(strings.TrimPrefix(log.streamID, "stream_"))
		if suffix[0] == '0' {
			suffix[0] = '1'
		} else {
			suffix[0] = '0'
		}
		streamID = "stream_" + string(suffix)
	}
	log.streamID = streamID
	log.next = 1
	log.events = nil
	log.tailFrom = 0
	log.retainedBytes = 0
	log.replayAvailable = false
	log.signalChangedLocked()
	log.mu.Unlock()
}

func (log *eventLog) signalChangedLocked() {
	close(log.changed)
	log.changed = make(chan struct{})
}

func sessionUsageDecreased(before, after SessionUsage) bool {
	return after.Input < before.Input || after.Output < before.Output ||
		after.CacheRead < before.CacheRead || after.CacheWrite < before.CacheWrite ||
		after.Reasoning < before.Reasoning || after.TotalTokens < before.TotalTokens ||
		after.Cost.Input < before.Cost.Input || after.Cost.Output < before.Cost.Output ||
		after.Cost.CacheRead < before.Cost.CacheRead || after.Cost.CacheWrite < before.Cost.CacheWrite ||
		after.Cost.Total < before.Cost.Total
}

func (log *eventLog) page(expectedStream string, after int64) EventPage {
	log.mu.Lock()
	defer log.mu.Unlock()
	return log.pageLocked(expectedStream, after)
}

func (log *eventLog) pageLocked(expectedStream string, after int64) EventPage {
	page := EventPage{StreamID: log.streamID, LastSequence: log.next - 1}
	if len(log.events) > 0 {
		page.FirstSequence = log.events[0].Sequence
	}
	if expectedStream != "" && expectedStream != log.streamID {
		page.ResyncRequired = true
		return page
	}
	if !log.replayAvailable && expectedStream == "" {
		page.ResyncRequired = true
		return page
	}
	if !log.replayAvailable && after < log.tailFrom {
		page.ResyncRequired = true
		return page
	}
	if after > page.LastSequence || page.FirstSequence > after+1 {
		page.ResyncRequired = true
		return page
	}
	pageBytes := 0
	for _, event := range log.events {
		if event.Sequence <= after && event.Usage != nil {
			copy := *event.Usage
			page.UsageBaseline = &copy
		}
		if event.Sequence > after {
			if len(page.Events) > 0 && pageBytes+event.encodedSize > maxEventPageBytes {
				break
			}
			page.Events = append(page.Events, event)
			pageBytes += event.encodedSize
			if len(page.Events) == 32 {
				break
			}
		}
	}
	return page
}

func (log *eventLog) wait(ctx context.Context, expectedStream string, after int64) (EventPage, error) {
	for {
		log.mu.Lock()
		page := log.pageLocked(expectedStream, after)
		if page.ResyncRequired || len(page.Events) > 0 {
			log.mu.Unlock()
			return page, nil
		}
		changed := log.changed
		log.mu.Unlock()
		select {
		case <-ctx.Done():
			return EventPage{}, ctx.Err()
		case <-changed:
		}
	}
}

// Events returns a bounded page from the loaded runtime's transient stream.
func (m *Manager) Events(ctx context.Context, sessionID, streamID string, after int64) (EventPage, error) {
	if err := m.beginOperation(); err != nil {
		return EventPage{}, err
	}
	defer m.ops.Done()
	if strings.TrimSpace(sessionID) == "" || after < 0 {
		return EventPage{}, fmt.Errorf("%w: session id and non-negative sequence are required", ErrInvalidInput)
	}
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return EventPage{}, err
	}
	return loaded.events.page(streamID, after), nil
}

// WaitEvents waits until a bounded event page or resynchronization signal is available.
func (m *Manager) WaitEvents(ctx context.Context, sessionID, streamID string, after int64) (EventPage, error) {
	if err := m.beginOperation(); err != nil {
		return EventPage{}, err
	}
	defer m.ops.Done()
	if strings.TrimSpace(sessionID) == "" || after < 0 {
		return EventPage{}, fmt.Errorf("%w: session id and non-negative sequence are required", ErrInvalidInput)
	}
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return EventPage{}, err
	}
	return loaded.events.wait(ctx, streamID, after)
}

func projectDroidEvent(sessionID, turnID, runID string, event droids.Event) []NewEvent {
	base := NewEvent{SessionID: sessionID, TurnID: turnID, RunID: runID}
	switch typed := event.(type) {
	case droids.InteractionRequested:
		request := projectDroidInteraction(sessionID, typed.Interaction)
		if request.Plugin == nil {
			request.RunID = runID
		} else {
			// A plugin's dialog belongs to the session, not the turn.
			base.TurnID, base.RunID = "", ""
		}
		base.Kind, base.Interaction = EventInteractionRequested, &request
		return []NewEvent{base}
	case droids.InteractionSettled:
		base.Kind, base.InteractionID, base.InteractionResolution = EventInteractionResolved, string(typed.ID), droidInteractionResolution(typed.Settlement)
		return []NewEvent{base}
	case droids.MessageStart:
		switch message := typed.Message.(type) {
		case droids.UserMessage:
			base.Kind = EventUserMessage
			base.Text = boundedLiveText(contentText(message.Content))
			return []NewEvent{base}
		case droids.AssistantMessage:
			if message.ID == "" {
				return nil
			}
			base.Kind = EventAssistantStarted
			base.MessageID = message.ID
			return []NewEvent{base}
		default:
			return nil
		}
	case droids.MessageDelta:
		if typed.MessageID == "" {
			return nil
		}
		base.MessageID = typed.MessageID
		switch delta := typed.Stream.(type) {
		case droids.StreamTextDelta:
			if delta.Delta == "" {
				return nil
			}
			base.Kind = EventAssistantTextDelta
			base.ContentIndex = delta.ContentIndex
			return splitLiveDelta(base, delta.Delta)
		case droids.StreamThinkingDelta:
			if delta.Delta == "" {
				return nil
			}
			base.Kind = EventThinkingDelta
			base.ContentIndex = delta.ContentIndex
			return splitLiveDelta(base, delta.Delta)
		case droids.StreamToolCallEnd:
			if delta.ToolCall.ID == "" || delta.ToolCall.Name == "" {
				return nil
			}
			base.Kind = EventToolPlanned
			base.ContentIndex = delta.ContentIndex
			base.ToolCallID = string(delta.ToolCall.ID)
			base.ToolName = delta.ToolCall.Name
			base.Arguments, base.ArgumentsTruncated = presentationToolArguments(delta.ToolCall.Arguments)
			return []NewEvent{base}
		}
	case droids.MessageEnd:
		message, ok := typed.Message.(droids.AssistantMessage)
		if !ok || message.ID == "" {
			return nil
		}
		base.Kind = EventAssistantCompleted
		base.MessageID = message.ID
		return []NewEvent{base}
	case droids.ToolExecutionStart:
		base.Kind = EventToolStarted
		base.ToolCallID = string(typed.ToolCallID)
		base.ToolName = typed.ToolName
		base.Arguments, base.ArgumentsTruncated = presentationToolArguments(typed.Arguments)
		return []NewEvent{base}
	case droids.ToolExecutionUpdate:
		base.Kind = EventToolUpdated
		base.ToolCallID = string(typed.ToolCallID)
		base.ToolName = typed.ToolName
		base.IsError = typed.Delta.IsError
		return projectToolContentDelta(base, typed.Delta.Content)
	case droids.ToolExecutionEnd:
		base.Kind = EventToolCompleted
		base.ToolCallID = string(typed.ToolCallID)
		base.ToolName = typed.ToolName
		base.Content, base.ContentTruncated = boundedLiveToolContent(typed.Result.Content)
		base.Details, base.DetailsOmitted = boundedLiveToolDetails(typed.Result.Details)
		base.IsError = typed.IsError
		base.Content = projectToolPresentation(base.Content, typed.ToolName, typed.IsError || base.DetailsOmitted, base.Details)
		if len(base.Content) > maxLiveEventContentBlocks {
			base.Content[maxLiveEventContentBlocks-1] = base.Content[len(base.Content)-1]
			base.Content = base.Content[:maxLiveEventContentBlocks]
			base.ContentTruncated = true
		}
		return []NewEvent{base}
	case droids.LifecycleEvent:
		switch typed.Kind {
		case "compaction.started", "compaction.completed", "compaction.failed":
			var data struct {
				CompactionID string                         `json:"compaction_id"`
				OperationID  string                         `json:"operation_id"`
				Reason       droids.CompactionFailureReason `json:"reason"`
			}
			if json.Unmarshal(typed.Data, &data) != nil {
				return nil
			}
			base.CompactionID = data.CompactionID
			if base.CompactionID == "" {
				base.CompactionID = data.OperationID
			}
			if !validLiveCompactionID(base.CompactionID) {
				return nil
			}
			switch typed.Kind {
			case "compaction.started":
				base.Kind = EventCompactionStarted
			case "compaction.completed":
				base.Kind = EventCompactionCompleted
			case "compaction.failed":
				// A failure recorded before reasons existed is unclassified.
				base.Kind = EventCompactionFailed
				base.CompactionFailure = projectCompactionFailure(data.Reason)
			}
		case "attempt.retry_scheduled":
			var data struct {
				Retry   int       `json:"retry"`
				RetryAt time.Time `json:"retry_at"`
			}
			if json.Unmarshal(typed.Data, &data) != nil || data.Retry <= 0 || data.RetryAt.IsZero() {
				return nil
			}
			base.Kind = EventProviderRetryScheduled
			base.ProviderRetry = &ProviderRetry{Count: data.Retry, RetryAt: data.RetryAt}
		case "attempt.started":
			var data struct {
				Retry int `json:"retry"`
			}
			if json.Unmarshal(typed.Data, &data) != nil || data.Retry <= 0 {
				return nil
			}
			base.Kind = EventProviderRetryStarted
			base.ProviderRetry = &ProviderRetry{Count: data.Retry}
		case "context.updated":
			var data struct {
				EstimatedInput int `json:"estimated_input"`
				ContextWindow  int `json:"context_window"`
			}
			if json.Unmarshal(typed.Data, &data) != nil || data.EstimatedInput < 0 || data.ContextWindow <= 0 {
				return nil
			}
			base.Kind = EventContextUpdated
			base.ContextTokens = data.EstimatedInput
			base.ContextWindow = data.ContextWindow
		default:
			return nil
		}
		return []NewEvent{base}
	case droids.UsageUpdated:
		usage := projectSessionUsage(typed.Usage)
		base.Kind = EventUsageUpdated
		base.Usage = &usage
		return []NewEvent{base}
	default:
		return nil
	}
	return nil
}

func projectToolContentDelta(base NewEvent, content []droids.ResultContent) []NewEvent {
	projected, _ := boundedLiveToolContent(content)
	if len(projected) == 0 {
		return nil
	}
	base.Content = projected
	return []NewEvent{base}
}

const (
	maxLiveEventContentBytes  = 60 << 10
	maxLiveEventContentBlocks = 128
)

func boundedLiveToolContent(content []droids.ResultContent) ([]TranscriptContent, bool) {
	projected, err := projectDroidContent(content)
	if err != nil {
		return nil, true
	}
	return boundLiveContent(projected)
}

// boundLiveContent keeps the leading content that fits one live event and
// reports whether any was dropped.
func boundLiveContent(projected []TranscriptContent) ([]TranscriptContent, bool) {
	result := make([]TranscriptContent, 0, min(len(projected), maxLiveEventContentBlocks))
	remaining := maxLiveEventContentBytes
	truncated := false
	for _, block := range projected {
		if len(result) == maxLiveEventContentBlocks {
			truncated = true
			break
		}
		if err := validateLiveToolContent(block); err != nil {
			truncated = true
			continue
		}
		size := liveToolContentSize(block)
		if size <= remaining {
			result = append(result, block)
			remaining -= size
			continue
		}
		if block.Kind == TranscriptContentText && remaining > 0 {
			end := min(len(block.Text), remaining)
			for end > 0 && end < len(block.Text) && !utf8.RuneStart(block.Text[end]) {
				end--
			}
			if end > 0 {
				block.Text = block.Text[:end]
				result = append(result, block)
			}
		}
		truncated = true
		break
	}
	return result, truncated
}

func liveToolContentSize(block TranscriptContent) int {
	return len(block.Kind) + len(block.Text) + len(block.Filename) + len(block.MediaType)
}

const maxLiveEventDetailsBytes = 48 << 10

func boundedLiveToolDetails(details json.RawMessage) (json.RawMessage, bool) {
	if len(details) == 0 || bytes.Equal(details, []byte("null")) {
		return nil, false
	}
	if !json.Valid(details) || len(details) > maxLiveEventDetailsBytes {
		return nil, true
	}
	return append(json.RawMessage(nil), details...), false
}

func validateLiveToolContent(block TranscriptContent) error {
	switch block.Kind {
	case TranscriptContentText:
		if block.Text == "" {
			return fmt.Errorf("text content is empty")
		}
	case TranscriptContentImage:
		if block.Text != "" || !validLiveMediaType(block.MediaType, true) {
			return fmt.Errorf("image content requires an image media type without text")
		}
	case TranscriptContentFile:
		if strings.TrimSpace(block.Filename) == "" || block.Text != "" || !validLiveMediaType(block.MediaType, false) {
			return fmt.Errorf("file content requires filename and media type")
		}
	default:
		return fmt.Errorf("kind %q is invalid for a tool result", block.Kind)
	}
	if block.ToolCallID != "" || block.ToolName != "" || block.Arguments != "" || block.ArgumentsTruncated {
		return fmt.Errorf("tool result content carries tool-call metadata")
	}
	return nil
}

func validLiveMediaType(raw string, imageOnly bool) bool {
	parsed, _, err := mime.ParseMediaType(raw)
	parts := strings.Split(parsed, "/")
	if err != nil || len(parts) != 2 || parts[0] == "" || parts[1] == "" || parts[0] == "*" || parts[1] == "*" {
		return false
	}
	return !imageOnly || strings.EqualFold(parts[0], "image")
}

func splitLiveDelta(base NewEvent, delta string) []NewEvent {
	result := make([]NewEvent, 0, len(delta)/maxLiveEventTextBytes+1)
	for len(delta) > 0 {
		end := liveTextChunkEnd(delta)
		event := base
		event.Delta = delta[:end]
		result = append(result, event)
		delta = delta[end:]
	}
	return result
}

func liveTextChunkEnd(text string) int {
	end := min(len(text), maxLiveEventTextBytes)
	for end > 0 && end < len(text) && !utf8.RuneStart(text[end]) {
		end--
	}
	if end == 0 {
		_, end = utf8.DecodeRuneInString(text)
	}
	return end
}

func validLiveCompactionID(id string) bool {
	return id != "" && len(id) <= 256 && rendererSafeLiveError(id) == id
}

func rendererSafeLiveError(text string) string {
	text = rendererSafeText(text)
	if text == "" {
		return "Context compaction failed"
	}
	return truncateRendererText(text, maxLiveEventTextBytes)
}

// rendererSafeText is text as one line of valid UTF-8 that renderers can
// show as it is: control and format characters become spaces, and runs of
// spaces collapse to one. It is empty when text has nothing visible.
func rendererSafeText(text string) string {
	text = strings.ToValidUTF8(text, "�")
	text = strings.Map(func(character rune) rune {
		if unicode.IsControl(character) || unicode.Is(unicode.Cf, character) {
			return ' '
		}
		return character
	}, text)
	return strings.Join(strings.Fields(text), " ")
}

// truncateRendererText bounds text to limit bytes, ending a shortened text
// with an ellipsis.
func truncateRendererText(text string, limit int) string {
	if len(text) <= limit {
		return text
	}
	end := limit - len("…")
	for end > 0 && !utf8.RuneStart(text[end]) {
		end--
	}
	return text[:end] + "…"
}

// validRendererLine reports whether text is nonblank renderer-safe text of
// at most limit bytes.
func validRendererLine(text string, limit int) bool {
	return text != "" && len(text) <= limit && rendererSafeText(text) == text
}

// valid reports whether queue is a follow-up queue that clients accept.
func (queue FollowUpQueue) valid() bool {
	if queue.Count < 0 || queue.Count > maxFollowUps || len(queue.Previews) > queue.Count {
		return false
	}
	for _, preview := range queue.Previews {
		if !validRendererLine(preview, maxFollowUpTextBytes) {
			return false
		}
	}
	return queue.AdmissionFailure == "" || queue.Count > 0 && validRendererLine(queue.AdmissionFailure, maxFollowUpTextBytes)
}

// valid reports whether configuration is an applied configuration that
// clients accept.
func (configuration SessionConfiguration) valid() bool {
	return validRendererLine(configuration.ModelProvider, 128) && validRendererLine(configuration.ModelID, 256) &&
		slices.Contains(canonicalThinkingLevels, configuration.ThinkingLevel) &&
		configuration.ConfigurationRevision > 0 && configuration.ConfigurationRevision <= math.MaxInt64
}

func boundedLiveText(text string) string {
	if len(text) <= maxLiveEventTextBytes {
		return text
	}
	end := maxLiveEventTextBytes
	for end > 0 && !utf8.RuneStart(text[end]) {
		end--
	}
	return text[:end] + "\n… live output truncated"
}

func assistantPresentation(message droids.AssistantMessage) (string, string) {
	var textParts, thinkingParts []string
	for _, block := range message.Content {
		switch typed := block.(type) {
		case droids.TextContent:
			if typed.Text != "" {
				textParts = append(textParts, typed.Text)
			}
		case droids.ThinkingContent:
			if !typed.Redacted && typed.Thinking != "" {
				thinkingParts = append(thinkingParts, typed.Thinking)
			}
		}
	}
	return strings.Join(textParts, "\n"), strings.Join(thinkingParts, "\n")
}

// identity reads the current stream under event-log authority. Plugin changes
// may invalidate the stream independently of runtime mutation locks.
func (log *eventLog) identity() string {
	log.mu.Lock()
	defer log.mu.Unlock()
	return log.streamID
}
