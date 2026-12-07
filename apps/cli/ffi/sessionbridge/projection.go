package sessionbridge

import (
	"strings"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
)

// Event is the client-owned flat projection of one canonical session event.
// It keeps Ard rendering code independent of protocol union representation.
type Event struct {
	StreamID     string
	Sequence     int64
	SessionID    string
	TurnID       string
	Kind         string
	MessageID    string
	ContentIndex int
	Text         string
	Thinking     string
	Delta        string
	ToolCallID   string
	ToolName     string
	// Arguments is a planned or started call's JSON arguments, unless
	// ArgumentsTruncated reports that the server omitted them.
	Arguments          string
	ArgumentsTruncated bool
	Content            []Content
	ContentTruncated   bool
	// Details is a completed call's raw JSON details.
	Details        string
	DetailsOmitted bool
	IsError        bool
	ContextTokens  int
	ContextWindow  int
	ErrorMessage   string
	Status         string
	Scratchpad     *protocol.Scratchpad
	// CWD is the session's new working directory after session.cwd.changed,
	// and WorkspaceID identifies the workspace it opened.
	CWD           string
	WorkspaceID   string
	Interaction   *protocol.InteractionRequest
	InteractionID string
	// PluginID identifies the plugin that submitted a plugin message.
	PluginID string
	// Annotation is the created or updated annotation; AnnotationID names a
	// deleted one, and AnnotationIDs the annotations a message sent.
	Annotation    *Annotation
	AnnotationID  uint64
	AnnotationIDs []uint64
	// SubagentConversationID names the conversation a subagent.changed
	// event reports.
	SubagentConversationID string
	// Bash is the run a boundary.created event records when the boundary is
	// a composer command, and the command a bash.started or bash.completed
	// event carries.
	Bash *Bash
	// Peer is the message a boundary.created event records when another
	// session sent it.
	Peer *Peer
	// ResourceUpdate is the update a boundary.created event records when an
	// MCP server said subscribed resources changed. A later event with the
	// same boundary ID replaces it.
	ResourceUpdate *ResourceUpdate
	// SubagentBoundary is a visible message or outcome exchanged with a
	// subagent.
	SubagentBoundary *SubagentBoundary
	// SessionName is the session's new name after session.name.changed.
	SessionName string
	// Configuration is the session's applied configuration after
	// session.configuration.changed.
	Configuration *protocol.SessionConfiguration
	// FollowUps is the session's follow-up queue after follow_ups.changed.
	FollowUps *protocol.FollowUpQueue
	// CompactionID identifies the compaction a compaction event reports.
	CompactionID string
	// CompactionFailureReason is why a compaction failed, on its
	// compaction.completed event and on the turn.completed of a turn it
	// failed.
	CompactionFailureReason string
}

// Content is the client-owned flat projection of transcript content.
type Content struct {
	Kind       string
	Text       string
	ToolCallID string
	ToolName   string
	// Arguments is a tool call's JSON arguments, unless ArgumentsTruncated
	// reports that the server omitted them.
	Arguments          string
	ArgumentsTruncated bool
	Filename           string
	MediaType          string
	AttachmentID       string
	// Annotations are those an "annotations" block sent with the message.
	Annotations []Annotation
}

// Message is the client-owned projection of one persisted transcript message.
type Message struct {
	ID     string
	TurnID string
	// Sequence orders persisted messages within the session; it is zero for
	// messages that have not been persisted.
	Sequence     int
	Role         string
	Content      []Content
	ErrorMessage string
	ToolCallID   string
	ToolName     string
	// Details is a tool result's raw JSON details.
	Details    string
	IsError    bool
	StopReason string
	// Bash is set for a persisted bash run, whose Role is then "bash".
	Bash *Bash
	// PluginID identifies the plugin that submitted a message whose Role is
	// "plugin".
	PluginID string
	// Peer is set for a message another session sent, whose Role is then
	// "peer" and whose Content is the message's text.
	Peer *Peer
	// ResourceUpdate is set for resources an MCP server said changed, whose
	// Role is then "resource_update".
	ResourceUpdate *ResourceUpdate
	// SubagentBoundary is set for a visible subagent exchange, whose Role is
	// then "subagent_boundary".
	SubagentBoundary *SubagentBoundary
}

// Events projects canonical event unions for the Ard client.
func Events(source []protocol.SessionEvent) []Event {
	result := make([]Event, 0, len(source))
	for _, event := range source {
		// Kinds this protocol doesn't declare change nothing shown (ADR 0072).
		if _, unrecognized := event.Payload.(protocol.UnrecognizedSessionEvent); unrecognized {
			continue
		}
		projected := Event{StreamID: event.StreamID, Sequence: event.Sequence, SessionID: event.SessionID, TurnID: event.TurnID, Kind: string(event.Kind())}
		switch payload := event.Payload.(type) {
		case protocol.UserMessageAddedEvent:
			projected.Text = payload.Text
		case protocol.PluginMessageAddedEvent:
			projected.Text, projected.PluginID = payload.Text, payload.PluginID
		case protocol.AssistantStartedEvent:
			projected.MessageID, projected.Text, projected.Thinking = payload.MessageID, payload.Text, payload.Thinking
		case protocol.AssistantTextDeltaEvent:
			projected.MessageID, projected.ContentIndex, projected.Delta = payload.MessageID, payload.ContentIndex, payload.Delta
		case protocol.ThinkingDeltaEvent:
			projected.MessageID, projected.ContentIndex, projected.Delta = payload.MessageID, payload.ContentIndex, payload.Delta
		case protocol.AssistantCompletedEvent:
			projected.MessageID, projected.Text, projected.Thinking = payload.MessageID, payload.Text, payload.Thinking
		case protocol.ToolPlannedEvent:
			projected.MessageID, projected.ContentIndex, projected.ToolCallID, projected.ToolName = payload.MessageID, payload.ContentIndex, payload.ToolCallID, payload.ToolName
			projected.Arguments, projected.ArgumentsTruncated = payload.Arguments, payload.ArgumentsTruncated
		case protocol.ToolStartedEvent:
			projected.ToolCallID, projected.ToolName = payload.ToolCallID, payload.ToolName
			projected.Arguments, projected.ArgumentsTruncated = payload.Arguments, payload.ArgumentsTruncated
		case protocol.ToolOutputDeltaEvent:
			projected.ToolCallID, projected.ToolName, projected.Content, projected.IsError = payload.ToolCallID, payload.ToolName, content(payload.Content), payload.IsError
		case protocol.ToolCompletedEvent:
			projected.ToolCallID, projected.ToolName, projected.Content, projected.IsError = payload.ToolCallID, payload.ToolName, content(payload.Content), payload.IsError
			projected.ContentTruncated, projected.DetailsOmitted = payload.ContentTruncated, payload.DetailsOmitted
			projected.Details = string(payload.Details)
		case protocol.ContextChangedEvent:
			projected.ContextTokens, projected.ContextWindow = payload.ContextTokens, payload.ContextWindow
		case protocol.ScratchpadChangedEvent:
			projected.Scratchpad = payload.Scratchpad
		case protocol.SessionCWDChangedEvent:
			if payload.Workspace != nil {
				projected.CWD, projected.WorkspaceID = payload.Workspace.CWD, payload.Workspace.WorkspaceID
			}
		case protocol.InteractionRequestedEvent:
			projected.Interaction = payload.Interaction
			if payload.Interaction != nil {
				projected.InteractionID = payload.Interaction.ID
			}
		case protocol.InteractionResolvedEvent:
			projected.InteractionID = payload.InteractionID
		case protocol.AnnotationCreatedEvent:
			projected.AnnotationID = payload.AnnotationID
			if payload.Annotation != nil {
				annotation := Record(*payload.Annotation)
				projected.Annotation = &annotation
			}
		case protocol.AnnotationUpdatedEvent:
			projected.AnnotationID = payload.AnnotationID
			if payload.Annotation != nil {
				annotation := Record(*payload.Annotation)
				projected.Annotation = &annotation
			}
		case protocol.AnnotationDeletedEvent:
			projected.AnnotationID = payload.AnnotationID
		case protocol.AnnotationSubmittedEvent:
			projected.AnnotationIDs = payload.AnnotationIDs
		case protocol.TurnCompletedEvent:
			projected.Status, projected.ErrorMessage = string(payload.Status), payload.ErrorMessage
			projected.CompactionFailureReason = string(payload.CompactionFailureReason)
		case protocol.CompactionStartedEvent:
			projected.CompactionID = payload.CompactionID
		case protocol.CompactionCompletedEvent:
			projected.CompactionID = payload.CompactionID
			projected.CompactionFailureReason = string(payload.CompactionFailureReason)
		case protocol.SessionNameChangedEvent:
			projected.SessionName = payload.SessionName
		case protocol.SessionConfigurationChangedEvent:
			projected.Configuration = payload.Configuration
		case protocol.FollowUpsChangedEvent:
			projected.FollowUps = payload.FollowUps
		case protocol.SubagentChangedEvent:
			projected.SubagentConversationID = payload.SubagentConversationID
		case protocol.BashStartedEvent:
			if payload.BashExecution != nil {
				bash := BashOf(*payload.BashExecution)
				projected.Bash = &bash
			}
		case protocol.BashCompletedEvent:
			if payload.BashExecution != nil {
				bash := BashOf(*payload.BashExecution)
				projected.Bash = &bash
			}
		case protocol.BoundaryCreatedEvent:
			if bash, ok := bashBoundary(payload.BoundaryID, payload.BoundaryKind, payload.BoundarySource, payload.Content, payload.Details); ok {
				projected.Bash = &bash
			} else if peer, ok := peerBoundary(payload.BoundaryID, payload.BoundaryKind, payload.BoundarySource, payload.Details); ok {
				projected.Peer = &peer
			} else if update, ok := resourceUpdateBoundary(payload.BoundaryID, payload.BoundaryKind, payload.BoundarySource, payload.Details); ok {
				projected.ResourceUpdate = &update
			} else if exchange, ok := subagentBoundary(payload.BoundaryID, payload.BoundaryKind, payload.BoundarySource, boundaryBody(content(payload.Content)), payload.Details); ok {
				projected.SubagentBoundary = &exchange
			}
		}
		result = append(result, projected)
	}
	return result
}

// Messages projects canonical persisted transcript content for the Ard client.
func Messages(source []protocol.TranscriptMessage) []Message {
	result := make([]Message, 0, len(source))
	for _, message := range source {
		projected := Message{
			ID: message.ID, TurnID: message.TurnID, Sequence: int(message.Sequence), Role: message.Role, Content: content(message.Content),
			ErrorMessage: message.ErrorMessage, ToolCallID: message.ToolCallID, ToolName: message.ToolName,
			IsError: message.IsError, StopReason: message.StopReason,
		}
		if message.Role == "tool" {
			projected.Details = string(message.Details)
		}
		if message.Role == "context" {
			if bash, ok := bashBoundary(message.BoundaryID, message.BoundaryKind, message.BoundarySource, message.Content, message.Details); ok {
				projected.Role, projected.Bash = "bash", &bash
			} else if message.BoundaryKind == protocol.PluginMessageBoundaryKind {
				projected.Role, projected.PluginID = "plugin", message.BoundarySource
			} else if peer, ok := peerBoundary(message.BoundaryID, message.BoundaryKind, message.BoundarySource, message.Details); ok {
				projected.Role, projected.Peer = "peer", &peer
				projected.Content = []Content{{Kind: "text", Text: peer.Text}}
			} else if update, ok := resourceUpdateBoundary(message.BoundaryID, message.BoundaryKind, message.BoundarySource, message.Details); ok {
				projected.Role, projected.ResourceUpdate = "resource_update", &update
			} else if exchange, ok := subagentBoundary(message.BoundaryID, message.BoundaryKind, message.BoundarySource, boundaryBody(projected.Content), message.Details); ok {
				projected.Role, projected.SubagentBoundary = "subagent_boundary", &exchange
			}
		}
		result = append(result, projected)
	}
	return result
}

// SnapshotMessages projects a snapshot's transcript with the shell commands it
// lists but doesn't record. Each command is a "bash" message placed after the
// last message created before it started.
func SnapshotMessages(source []protocol.TranscriptMessage, executions []protocol.BashExecution) []Message {
	messages := Messages(source)
	result := make([]Message, 0, len(messages)+len(executions))
	next := 0
	place := func(before string) {
		for ; next < len(executions); next++ {
			if before != "" && !startedBefore(executions[next].StartedAt, before) {
				return
			}
			bash := BashOf(executions[next])
			result = append(result, Message{ID: bash.ID, Role: "bash", Bash: &bash})
		}
	}
	for index, message := range messages {
		place(source[index].CreatedAt)
		result = append(result, message)
	}
	place("")
	return result
}

// startedBefore reports whether a command that started at started began before
// a message created at created. Unparseable times sort the command last.
func startedBefore(started, created string) bool {
	start, err := time.Parse(time.RFC3339Nano, started)
	if err != nil {
		return false
	}
	creation, err := time.Parse(time.RFC3339Nano, created)
	return err == nil && start.Before(creation)
}

func boundaryBody(source []Content) string {
	last := ""
	for _, block := range source {
		if block.Kind == "text" && strings.TrimSpace(block.Text) != "" {
			last = block.Text
		}
	}
	// Child live events flatten the model-facing heading and its following
	// body into one string. Persisted records keep the body as its own block.
	lines := strings.Split(last, "\n")
	for index, line := range lines {
		if strings.HasPrefix(line, "Message submsg_") && strings.HasSuffix(line, ":") && index+1 < len(lines) {
			return strings.Join(lines[index+1:], "\n")
		}
	}
	return last
}

func content(source []protocol.TranscriptContent) []Content {
	result := make([]Content, 0, len(source))
	for _, block := range source {
		projected := Content{Kind: string(block.Kind())}
		switch payload := block.Payload.(type) {
		case protocol.TextContent:
			projected.Text = payload.Text
		case protocol.ThinkingContent:
			projected.Text = payload.Text
		case protocol.ToolCallContent:
			projected.ToolCallID, projected.ToolName = payload.ToolCallID, payload.ToolName
			projected.Arguments, projected.ArgumentsTruncated = payload.Arguments, payload.ArgumentsTruncated
		case protocol.ImageContent:
			projected.Filename, projected.AttachmentID = payload.Filename, payload.AttachmentID
		case protocol.FileContent:
			projected.MediaType = payload.MediaType
			projected.Filename, projected.AttachmentID = payload.Filename, payload.AttachmentID
		case protocol.AnnotationsContent:
			projected.Annotations = Submitted(payload.Annotations)
		case protocol.PromptCommandContent:
			// A prompt command's message reads as the invocation the user typed.
			projected.Text = payload.InvocationText()
		}
		result = append(result, projected)
	}
	return result
}
