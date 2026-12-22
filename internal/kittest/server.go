package kittest

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/droidstest"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/version"
)

const (
	// SessionID is the fixture's sole session.
	SessionID = "session_00000000000000000000000000000001"
	streamID  = "stream_00000000000000000000000000000001"
)

// Server exposes the health, session snapshot, prompt submission, interaction
// response, turn status and event stream operations. It does not run a daemon
// or emulate auth, catalog discovery, or other unrelated routes.
type Server struct {
	URL string

	mu      sync.Mutex // serializes mutations, wire events and snapshot cursors
	droid   *droidstest.ScriptedDroid
	sub     droids.Subscription
	events  []protocol.SessionEvent
	changed chan struct{}
}

// NewServer starts a test-owned loopback stub serving an idle scripted session.
// The test can submit the initial prompt before attaching a watcher to start
// from a snapshot with pending confirmations. Cleanup closes even open streams.
func NewServer(t testing.TB, script droidstest.Script) *Server {
	t.Helper()
	fake, err := droidstest.NewScriptedDroid(script)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = fake.Close() })
	ctx, cancel := context.WithCancel(t.Context())
	sub, err := fake.Subscribe(context.Background(), droids.SubscribeOptions{IncludeTransient: true})
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	s := &Server{droid: fake, sub: sub, changed: make(chan struct{})}
	s.publish("") // replay any boundaries seeded before the first prompt
	mux := http.NewServeMux()
	options := httpapi.ServeOptions{MaxRequestBytes: 64 << 10, WriteError: writeError, StreamShutdown: ctx}
	httpapi.Handle(mux, options, httpapi.GetHealth, func(context.Context, httpapi.ServerPath, httpapi.NoBody) (httpapi.Health, error) {
		return httpapi.Health{
			InstanceID: "fixture", DatabaseReady: true, ProtocolVersion: version.SessionProtocolVersion, KitVersion: "test",
			ServerID: "server_00000000000000000000000000000001", MachineID: strings.Repeat("1", 64), Home: "/fixture", Providers: []string{},
		}, nil
	})
	httpapi.Handle(mux, options, httpapi.GetSession, s.snapshot)
	httpapi.Handle(mux, options, httpapi.SubmitPrompt, s.prompt)
	httpapi.Handle(mux, options, httpapi.RespondInteraction, s.respond)
	httpapi.Handle(mux, options, httpapi.GetTurn, s.getTurn)
	httpapi.HandleStream(mux, options, httpapi.StreamSessionEvents, s.openStream)
	server := httptest.NewUnstartedServer(mux)
	server.Config.ReadHeaderTimeout = 5 * time.Second
	server.Config.ReadTimeout = 5 * time.Second
	server.Start()
	s.URL = server.URL
	t.Cleanup(func() {
		cancel()
		server.Close()
	})
	return s
}

// Submissions returns accepted submissions in order. Rejected input is not
// recorded. Plain-text prompts and confirmation, text, or decline answers are supported.
func (s *Server) Submissions() []droidstest.Submission { return s.droid.Submissions() }

func (s *Server) prompt(ctx context.Context, path httpapi.SessionPath, input protocol.PromptInput) (protocol.PromptSubmission, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if path.SessionID != SessionID {
		return protocol.PromptSubmission{}, notFound()
	}
	if len(input.AttachmentIDs) != 0 || len(input.AnnotationIDs) != 0 {
		return protocol.PromptSubmission{}, invalid("fixture accepts only text")
	}
	handle, err := s.droid.Prompt(ctx, droids.Input{Content: []droids.InputContent{droids.TextInput{Text: input.Text}}}, droids.PromptOptions{})
	if err != nil {
		return protocol.PromptSubmission{}, err
	}
	s.publish(input.Text)
	return protocol.PromptSubmission{Reservation: &protocol.TurnReservation{SessionID: SessionID, TurnID: string(handle.TurnID())}}, nil
}

func (s *Server) respond(ctx context.Context, path httpapi.InteractionPath, input protocol.InteractionResponse) (protocol.InteractionResponseResult, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if path.SessionID != SessionID {
		return protocol.InteractionResponseResult{}, notFound()
	}
	if input.RequestID != path.InteractionID || input.Validate() != nil || (!input.Cancelled && input.Confirmed == nil && input.Value == nil) {
		return protocol.InteractionResponseResult{}, invalid("fixture expects a confirmation, text answer, or decline for the path interaction")
	}
	err := s.droid.Respond(ctx, droids.InteractionID(path.InteractionID), droids.Answer{Declined: input.Cancelled, Confirmed: input.Confirmed, Value: input.Value})
	if err != nil {
		return protocol.InteractionResponseResult{}, err
	}
	s.publish("")
	return protocol.InteractionResponseResult{Settled: true}, nil
}

func (s *Server) getTurn(ctx context.Context, path httpapi.TurnPath, _ httpapi.NoBody) (protocol.TurnInfo, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if path.SessionID != SessionID {
		return protocol.TurnInfo{}, notFound()
	}
	result := protocol.TurnInfo{SessionID: SessionID, TurnID: path.TurnID}
	turn, err := s.droid.Turn(ctx, droids.TurnID(path.TurnID))
	if errors.Is(err, droids.ErrTurnNotFound) {
		snapshot, err := s.droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
		if err != nil {
			return protocol.TurnInfo{}, err
		}
		if snapshot.Active == nil || string(snapshot.Active.TurnID) != path.TurnID {
			return protocol.TurnInfo{}, notFound()
		}
		result.Status = protocol.TurnStatusRunning
		return result, nil
	}
	if err != nil {
		return protocol.TurnInfo{}, err
	}
	result.Status = protocol.TurnStatus(turn.Status)
	if turn.Error != nil {
		result.ErrorMessage = turn.Error.Message
	}
	return result, result.Validate()
}

func (s *Server) snapshot(ctx context.Context, path httpapi.SessionPath, _ httpapi.NoBody) (protocol.SessionSnapshot, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if path.SessionID != SessionID {
		return protocol.SessionSnapshot{}, notFound()
	}
	state, err := s.droid.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1000})
	if err != nil {
		return protocol.SessionSnapshot{}, err
	}
	result := protocol.SessionSnapshot{
		Session: protocol.SessionInfo{ID: SessionID, Name: "Scripted session", CWD: "/fixture", Model: "fixture/scripted", ThinkingLevel: "off", ConfigurationRevision: 1,
			CreatedAt: "2025-01-01T00:00:00Z", UpdatedAt: "2025-01-01T00:00:00Z"},
		EventStreamID: streamID, EventCursor: int64(len(s.events)), Messages: []protocol.TranscriptMessage{},
	}
	if state.Active != nil {
		result.ActiveTurnID = string(state.Active.TurnID)
	}
	for _, interaction := range state.Pending.Interactions {
		result.PendingInteractions = append(result.PendingInteractions, projectRequest(interaction))
	}
	for _, message := range state.Recent.Messages {
		wire := protocol.TranscriptMessage{ID: string(message.ID), TurnID: string(message.TurnID), Sequence: int64(message.Sequence),
			Role: string(message.Message.Role()), CreatedAt: message.CreatedAt.Format(time.RFC3339Nano)}
		switch value := message.Message.(type) {
		case droids.UserMessage:
			wire.Content = []protocol.TranscriptContent{protocol.TextBlock(value.Content[0].(droids.TextInput).Text)}
		case droids.AssistantMessage:
			wire.Content = make([]protocol.TranscriptContent, 0, len(value.Content))
			for _, block := range value.Content {
				switch content := block.(type) {
				case droids.TextContent:
					wire.Content = append(wire.Content, protocol.TextBlock(content.Text))
				case droids.ToolCall:
					wire.Content = append(wire.Content, protocol.NewTranscriptContent(protocol.ToolCallContent{
						ToolCallID: string(content.ID), ToolName: content.Name, Arguments: string(content.Arguments),
					}))
				}
			}
			wire.StopReason, wire.ErrorMessage = string(value.StopReason), value.ErrorMessage
			wire.IsError = value.StopReason == droids.StopReasonError || value.StopReason == droids.StopReasonAborted
		case droids.ToolResultMessage:
			wire.Role, wire.ToolCallID, wire.ToolName = "tool", string(value.ToolCallID), value.ToolName
			wire.Content, wire.Details, wire.IsError = resultContent(value.Content), value.Details, value.IsError
		case droids.ContextMessage:
			wire.BoundaryID, wire.BoundaryKind, wire.BoundarySource = value.BoundaryID, value.Kind, value.Source
			wire.Content, wire.Details = boundaryContent(value.Content), value.Details
		}
		result.Messages = append(result.Messages, wire)
	}
	for _, pending := range state.Pending.Boundaries {
		msg := pending.Message
		result.Messages = append(result.Messages, protocol.TranscriptMessage{ID: msg.ID,
			Role: "context", BoundaryID: msg.ID, BoundaryKind: msg.Kind, BoundarySource: msg.Source,
			Content: pendingBoundaryContent(msg), Details: msg.Details, CreatedAt: pending.AcceptedAt.Format(time.RFC3339Nano)})
	}
	return result, result.Validate()
}

func pendingBoundaryContent(message droids.BoundaryMessage) []protocol.TranscriptContent {
	return append([]protocol.TranscriptContent{protocol.TextBlock(droids.BoundaryFraming(message.Kind, message.Source))}, boundaryContent(message.Content)...)
}

func boundaryContent(content []droids.InputContent) []protocol.TranscriptContent {
	result := make([]protocol.TranscriptContent, 0, len(content))
	for _, block := range content {
		result = append(result, protocol.TextBlock(block.(droids.TextInput).Text))
	}
	return result
}

func resultContent(content []droids.ResultContent) []protocol.TranscriptContent {
	result := make([]protocol.TranscriptContent, 0, len(content))
	for _, block := range content {
		result = append(result, protocol.TextBlock(block.(droids.TextContent).Text))
	}
	return result
}

func projectRequest(request droids.Interaction) protocol.InteractionRequest {
	return protocol.InteractionRequest{ID: string(request.ID), SessionID: SessionID, TurnID: string(request.TurnID), ToolCallID: string(request.ToolCallID),
		Kind: protocol.InteractionKind(request.Question.Kind), Title: request.Question.Title, Detail: request.Question.Detail,
		ConfirmLabel: request.Question.ConfirmLabel, CancelLabel: request.Question.CancelLabel, DefaultValue: request.Question.Default,
		Placeholder: request.Question.Placeholder, InitialValue: request.Question.InitialValue, CreatedAt: request.CreatedAt.Format(time.RFC3339Nano)}
}

// publish runs under mu immediately after each successful submission. The
// fake has already enqueued the resulting SDK events, so no pump or wait
// is needed and a snapshot can never observe a partially advanced cursor.
func (s *Server) publish(prompt string) {
	add := func(turn droids.TurnID, payload protocol.SessionEventPayload) {
		s.events = append(s.events, protocol.SessionEvent{
			StreamID: streamID, Sequence: int64(len(s.events)) + 1, SessionID: SessionID, TurnID: string(turn), Payload: payload,
		})
	}
	defer func() {
		close(s.changed)
		s.changed = make(chan struct{})
	}()
	for {
		select {
		case envelope, ok := <-s.sub.Events():
			if !ok {
				return
			}
			switch event := envelope.Event.(type) {
			case droids.LifecycleEvent:
				switch event.Kind {
				case "turn.admitted":
					add(envelope.TurnID, protocol.TurnStartedEvent{Status: protocol.TurnStatusRunning})
					add(envelope.TurnID, protocol.UserMessageAddedEvent{Text: prompt})
				case "boundary.accepted":
					var accepted struct {
						ID string `json:"id"`
					}
					if err := json.Unmarshal(event.Data, &accepted); err != nil {
						panic("invalid fixture lifecycle event: " + err.Error())
					}
					add("", s.projectBoundary(accepted.ID))
				case "turn.settled":
					var settled struct {
						Status droids.ExecutionStatus `json:"status"`
						Error  *droids.DroidError     `json:"error"`
					}
					if err := json.Unmarshal(event.Data, &settled); err != nil {
						panic("invalid fixture lifecycle event: " + err.Error())
					}
					payload := protocol.TurnCompletedEvent{Status: protocol.TurnStatus(settled.Status)}
					if settled.Error != nil {
						payload.ErrorMessage = settled.Error.Message
					}
					add(envelope.TurnID, payload)
				}
			case droids.InteractionRequested:
				request := projectRequest(event.Interaction)
				add(envelope.TurnID, protocol.InteractionRequestedEvent{Interaction: &request})
			case droids.InteractionSettled:
				resolution := "answered"
				if event.Settlement.Status == droids.InteractionDeclined {
					resolution = "user_cancelled"
				} else if answer := event.Settlement.Answer.Confirmed; answer != nil && !*answer {
					resolution = "negative_confirmation"
				}
				add(envelope.TurnID, protocol.InteractionResolvedEvent{InteractionID: string(event.ID), InteractionResolution: resolution})
			case droids.MessageStart:
				add(envelope.TurnID, protocol.AssistantStartedEvent{MessageID: event.Message.(droids.AssistantMessage).ID})
			case droids.MessageDelta:
				switch delta := event.Stream.(type) {
				case droids.StreamTextDelta:
					add(envelope.TurnID, protocol.AssistantTextDeltaEvent{MessageID: event.MessageID, ContentIndex: delta.ContentIndex, Delta: delta.Delta})
				case droids.StreamToolCallEnd:
					call := delta.ToolCall
					add(envelope.TurnID, protocol.ToolPlannedEvent{MessageID: event.MessageID, ContentIndex: delta.ContentIndex,
						ToolCallID: string(call.ID), ToolName: call.Name, Arguments: string(call.Arguments)})
				}
			case droids.ToolExecutionStart:
				add(envelope.TurnID, protocol.ToolStartedEvent{ToolCallID: string(event.ToolCallID), ToolName: event.ToolName, Arguments: string(event.Arguments)})
			case droids.ToolExecutionEnd:
				add(envelope.TurnID, protocol.ToolCompletedEvent{ToolCallID: string(event.ToolCallID), ToolName: event.ToolName,
					Content: resultContent(event.Result.Content), Details: event.Result.Details, IsError: event.IsError})
			case droids.MessageEnd:
				message := event.Message.(droids.AssistantMessage)
				add(envelope.TurnID, protocol.AssistantCompletedEvent{MessageID: message.ID, Text: message.Text()})
			}
		default:
			return
		}
	}
}

// A synchronous script may already have consumed the boundary by the time the
// adapter drains its acceptance event. Consult either projection of the same record.
func (s *Server) projectBoundary(id string) protocol.BoundaryCreatedEvent {
	state, err := s.droid.Snapshot(context.Background(), droids.SnapshotOptions{RecentMessageLimit: 1000})
	if err != nil {
		panic(err) // the server owns the fake and closes it after handlers stop
	}
	for _, pending := range state.Pending.Boundaries {
		msg := pending.Message
		if msg.ID == id {
			return protocol.BoundaryCreatedEvent{BoundaryID: id, BoundaryKind: msg.Kind, BoundarySource: msg.Source,
				Content: pendingBoundaryContent(msg), Details: msg.Details, CreatedAt: pending.AcceptedAt.Format(time.RFC3339Nano)}
		}
	}
	for _, message := range state.Recent.Messages {
		if msg, ok := message.Message.(droids.ContextMessage); ok && msg.BoundaryID == id {
			return protocol.BoundaryCreatedEvent{BoundaryID: id, BoundaryKind: msg.Kind, BoundarySource: msg.Source,
				Content: boundaryContent(msg.Content), Details: msg.Details, CreatedAt: message.CreatedAt.Format(time.RFC3339Nano)}
		}
	}
	panic("missing fixture boundary " + id)
}

func notFound() error {
	return httpapi.NewAPIError(http.StatusNotFound, httpapi.ErrorNotFound, "fixture resource not found", nil)
}
func invalid(message string) error {
	return httpapi.NewAPIError(http.StatusBadRequest, httpapi.ErrorInvalidRequest, message, nil)
}

func writeError(w http.ResponseWriter, err error) {
	var apiErr *httpapi.APIError
	switch {
	case errors.As(err, &apiErr):
	case errors.Is(err, droids.ErrInteractionNotFound):
		apiErr = httpapi.NewAPIError(http.StatusNotFound, httpapi.ErrorNotFound, err.Error(), nil)
	case errors.Is(err, droidstest.ErrUnexpectedInput):
		apiErr = httpapi.NewAPIError(http.StatusConflict, httpapi.ErrorConflict, err.Error(), nil)
	default:
		apiErr = httpapi.NewAPIError(http.StatusInternalServerError, httpapi.ErrorInternal, err.Error(), nil)
	}
	httpapi.WriteError(w, apiErr)
}

func (s *Server) openStream(_ context.Context, path httpapi.EventStreamPath) (httpapi.StreamSource[protocol.SessionEventBatch], error) {
	if path.SessionID != SessionID {
		return nil, notFound()
	}
	id, after := path.StreamID, path.After
	if path.LastEventID != "" {
		prefix, sequence, ok := strings.Cut(path.LastEventID, ":")
		var err error
		after, err = strconv.ParseInt(sequence, 10, 64)
		if !ok || err != nil {
			return nil, invalid("invalid fixture event cursor")
		}
		id = prefix
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if (id != streamID && (id != "" || after != 0)) || after < 0 || after > int64(len(s.events)) || path.ClientPlugin != "" {
		return nil, invalid("invalid fixture event cursor or unsupported stream option")
	}
	return &eventSource{s: s, after: after}, nil
}

type eventSource struct {
	s     *Server
	after int64
}

func (source *eventSource) Next(ctx context.Context) (httpapi.StreamRecord[protocol.SessionEventBatch], error) {
	for ctx.Err() == nil {
		source.s.mu.Lock()
		if source.after < int64(len(source.s.events)) {
			event := source.s.events[source.after]
			last := int64(len(source.s.events))
			source.after = event.Sequence
			source.s.mu.Unlock()
			return httpapi.StreamRecord[protocol.SessionEventBatch]{Name: httpapi.SessionEventsRecord, ID: fmt.Sprintf("%s:%d", streamID, event.Sequence),
				Payload: protocol.SessionEventBatch{StreamID: streamID, FirstSequence: 1, LastSequence: last, Events: []protocol.SessionEvent{event}}}, nil
		}
		changed := source.s.changed
		source.s.mu.Unlock()
		select {
		case <-ctx.Done():
		case <-changed:
		}
	}
	return httpapi.StreamRecord[protocol.SessionEventBatch]{}, ctx.Err()
}

func (*eventSource) Close() {}
