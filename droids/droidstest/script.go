package droidstest

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strings"
	"sync"
	"time"

	"github.com/akonwi/kit/droids"
)

// ErrUnexpectedInput means a submission did not match the script. It leaves
// the script unchanged so a test can check rejection and then continue.
var ErrUnexpectedInput = errors.New("droidstest: unexpected input")

// Submission is an accepted prompt (Text) or response (InteractionID and Answer).
type Submission struct {
	Text          string
	InteractionID droids.InteractionID
	Answer        droids.Answer
}

const conversationID droids.ConversationID = "conversation_00000000000000000000000000000001"
const maxText = 32 << 10

var epoch = time.Date(2025, 1, 1, 0, 0, 0, 0, time.UTC)

// ScriptedDroid implements a subset of the public Droid API. Use a
// consumer-owned interface to substitute it for *droids.Droid in tests. It
// owns no provider, tool, storage or execution worker.
type ScriptedDroid struct {
	mu          sync.Mutex
	steps       Script
	next        int
	current     *scriptExecution
	turns       map[droids.TurnID]*scriptExecution
	requestSeq  int
	messageSeq  int
	submissions []Submission
	pending     []pendingRequest
	boundaries  []droids.PendingBoundarySnapshot
	receipts    map[string]droids.BoundaryStatus
	messages    []droids.MessageEnvelope
	durable     []droids.EventEnvelope
	subs        map[*scriptSubscription]struct{}
	closed      bool
}

type pendingRequest struct {
	key         string
	interaction droids.Interaction
}

// NewReply makes a one-turn fake accepting any nonblank text and replying with text.
func NewReply(text string) (*ScriptedDroid, error) {
	return NewScriptedDroid(Script{ExpectPrompt{}, TextDelta(text), Complete{}})
}

// NewScriptedDroid validates and copies the script. Invalid step order or
// unsupported input shapes are rejected before the test runs the script.
func NewScriptedDroid(script Script) (*ScriptedDroid, error) {
	steps, err := compile(script)
	if err != nil {
		return nil, err
	}
	d := &ScriptedDroid{steps: steps, next: -1, turns: make(map[droids.TurnID]*scriptExecution),
		receipts: make(map[string]droids.BoundaryStatus), subs: make(map[*scriptSubscription]struct{})}
	d.advance() // seed any boundary actions before the first prompt
	return d, nil
}

// Prompt matches the next ExpectPrompt and releases its following actions.
func (d *ScriptedDroid) Prompt(ctx context.Context, input droids.Input, options droids.PromptOptions) (droids.ExecutionHandle, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.check(ctx); err != nil {
		return nil, err
	}
	expected, ok := d.step().(ExpectPrompt)
	if !ok || options != (droids.PromptOptions{}) || len(input.Content) != 1 {
		return nil, fmt.Errorf("%w: step %d did not match a plain text prompt with default options", ErrUnexpectedInput, d.next+1)
	}
	text, ok := input.Content[0].(droids.TextInput)
	if !ok || text != (droids.TextInput{Text: text.Text}) || !validText(text.Text, maxText) || (expected.Text != "" && expected.Text != text.Text) {
		return nil, fmt.Errorf("%w: prompt did not match step %d", ErrUnexpectedInput, d.next+1)
	}
	n := len(d.turns) + 1
	turn := &scriptExecution{d: d, done: make(chan struct{}), attempt: droids.AttemptID(fmt.Sprintf("attempt_%032x", n)),
		outcome: droids.Outcome{ConversationID: conversationID, TurnID: droids.TurnID(fmt.Sprintf("turn_%032x", n)), Status: droids.ExecutionRunning}}
	d.current, d.turns[turn.TurnID()] = turn, turn
	d.submissions = append(d.submissions, Submission{Text: text.Text})
	boundaries := d.materializeBoundaries()
	user := d.persist(d.newMessageID(), droids.UserMessage{Content: []droids.InputContent{text}, Timestamp: epoch.UnixMilli()})
	d.lifecycle("turn.admitted", map[string]any{"message_id": user.ID})
	d.publishBoundaryConsumption(boundaries)
	d.advance()
	return turn, nil
}

// Respond matches the next ExpectResponse and settles only that request.
func (d *ScriptedDroid) Respond(ctx context.Context, id droids.InteractionID, answer droids.Answer) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.check(ctx); err != nil {
		return err
	}
	i := slices.IndexFunc(d.pending, func(r pendingRequest) bool { return r.interaction.ID == id })
	if i < 0 {
		return droids.ErrInteractionNotFound
	}
	request := d.pending[i]
	expected, ok := d.step().(ExpectResponse)
	if !ok || expected.Key != request.key || !reflect.DeepEqual(expected.Answer, answer) {
		return fmt.Errorf("%w: answer for %s did not match step %d", ErrUnexpectedInput, id, d.next+1)
	}
	d.pending = slices.Delete(d.pending, i, i+1)
	d.submissions = append(d.submissions, Submission{InteractionID: id, Answer: copyAnswer(answer)})
	settlement := droids.Settlement{Status: droids.InteractionAnswered, Answer: copyAnswer(answer)}
	if answer.Declined {
		settlement = droids.Settlement{Status: droids.InteractionDeclined, Reason: "the user declined"}
	}
	d.emit(true, droids.InteractionSettled{ID: id, TurnID: request.interaction.TurnID, ToolCallID: request.interaction.ToolCallID, Settlement: settlement})
	d.advance()
	return nil
}

func (d *ScriptedDroid) step() Step {
	if d.next == len(d.steps) {
		return nil
	}
	return d.steps[d.next]
}

// advance runs only validated steps. It leaves the next expectation unconsumed.
func (d *ScriptedDroid) advance() {
	turn := d.current
	for d.next++; ; d.next++ {
		switch step := d.step().(type) {
		case ExpectResponse:
			turn.outcome.Status = droids.ExecutionWaiting
			return
		case ExpectPrompt, nil:
			return
		case Request:
			d.requestSeq++
			interaction := droids.Interaction{ID: droids.InteractionID(fmt.Sprintf("interaction_%032x", d.requestSeq)),
				TurnID: turn.TurnID(), ToolCallID: droids.ToolCallID(fmt.Sprintf("call_%d", d.requestSeq)),
				Question: step.Question, CreatedAt: epoch}
			d.pending = append(d.pending, pendingRequest{key: step.Key, interaction: interaction})
			d.emit(true, droids.InteractionRequested{Interaction: interaction})
		case Boundary:
			d.acceptBoundary(step.Message)
		case ToolCall:
			d.planTool(step.Call)
		case ToolResult:
			d.settleTool(step.ID, step.Result)
		case TextDelta:
			d.startMessage()
			turn.text.WriteString(string(step))
			d.emit(false, droids.MessageDelta{MessageID: turn.reply.ID, Stream: droids.StreamTextDelta{Delta: string(step)}})
		case Complete:
			d.finish("")
		case Fail:
			d.finish(string(step))
		}
	}
}

func (d *ScriptedDroid) newMessageID() droids.MessageID {
	d.messageSeq++
	return droids.MessageID(fmt.Sprintf("message_%032x", d.messageSeq))
}

func (d *ScriptedDroid) startMessage() {
	if d.current.reply.ID == "" {
		d.consumeBoundaries()
		d.current.reply = droids.AssistantMessage{ID: string(d.newMessageID()), Model: "scripted", Timestamp: epoch.UnixMilli()}
		d.emit(false, droids.MessageStart{Message: d.current.reply})
	}
}

func (d *ScriptedDroid) finish(failure string) {
	turn := d.current
	if failure != "" || turn.reply.ID != "" {
		d.startMessage()
		stop := droids.StopReasonStop
		if failure != "" {
			stop = droids.StopReasonError
		}
		final := d.finishMessage(stop, failure)
		turn.outcome.FinalMessage = &final
	}
	turn.outcome.Status = droids.ExecutionCompleted
	if failure != "" {
		turn.outcome.Status = droids.ExecutionFailed
		turn.outcome.Error = &droids.DroidError{Kind: droids.DroidErrorProvider, Message: failure}
	}
	d.lifecycle("turn.settled", map[string]any{"status": turn.outcome.Status, "error": turn.outcome.Error})
	close(turn.done)
	d.current = nil
}

func (d *ScriptedDroid) lifecycle(kind string, data map[string]any) {
	encoded, err := json.Marshal(data)
	if err != nil {
		panic(err) // only fixture-owned JSON-safe values are supplied
	}
	d.emit(true, droids.LifecycleEvent{Kind: kind, Data: encoded})
}

func (d *ScriptedDroid) persist(id droids.MessageID, content droids.Message) droids.MessageEnvelope {
	msg := droids.MessageEnvelope{ID: id, Sequence: uint64(len(d.messages) + 1), ConversationID: conversationID,
		TurnID: d.current.TurnID(), CreatedAt: epoch, Message: content}
	d.messages = append(d.messages, msg)
	return msg
}

// Interactions returns the currently pending requests, oldest first.
func (d *ScriptedDroid) Interactions(ctx context.Context) ([]droids.Interaction, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.check(ctx); err != nil {
		return nil, err
	}
	return d.interactions(), nil
}

func (d *ScriptedDroid) interactions() []droids.Interaction {
	var result []droids.Interaction
	for _, request := range d.pending {
		result = append(result, copyInteraction(request.interaction))
	}
	return result
}

// Submissions returns independent copies of accepted inputs, in admission order.
func (d *ScriptedDroid) Submissions() []Submission {
	d.mu.Lock()
	defer d.mu.Unlock()
	result := slices.Clone(d.submissions)
	for i := range result {
		result[i].Answer = copyAnswer(result[i].Answer)
	}
	return result
}

// Snapshot returns an atomic projection of the fake's turn, transcript and cursor.
func (d *ScriptedDroid) Snapshot(ctx context.Context, options droids.SnapshotOptions) (droids.Snapshot, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.check(ctx); err != nil {
		return droids.Snapshot{}, err
	}
	result := droids.Snapshot{
		Conversation: droids.ConversationSnapshot{ID: conversationID, Revision: uint64(len(d.durable)) + 1},
		LastEvent:    droids.EventSequence(len(d.durable)),
		Pending:      droids.PendingInputSnapshot{Interactions: d.interactions(), Boundary: len(d.boundaries)},
	}
	for _, boundary := range d.boundaries {
		boundary.Message = copyBoundary(boundary.Message)
		result.Pending.Boundaries = append(result.Pending.Boundaries, boundary)
	}
	if d.current != nil {
		result.Active = &droids.ExecutionSnapshot{TurnID: d.current.TurnID(), Status: d.current.outcome.Status}
	}
	// Zero uses the SDK default; the SDK defaults to 50 recent messages.
	limit := options.RecentMessageLimit
	if limit < 0 || limit > 1000 {
		return droids.Snapshot{}, fmt.Errorf("droidstest: recent message limit must be between 0 and 1000")
	}
	start := 0
	if limit == 0 {
		limit = 50
	}
	start = max(0, len(d.messages)-limit)
	result.Recent.HasMore = start > 0
	for _, msg := range d.messages[start:] {
		msg.Message = copyMessage(msg.Message)
		result.Recent.Messages = append(result.Recent.Messages, msg)
	}
	if start < len(d.messages) {
		result.Recent.Next = d.messages[start].Sequence
	}
	return result, nil
}

// Turn returns a settled turn or ErrTurnNotFound before its settlement.
func (d *ScriptedDroid) Turn(ctx context.Context, id droids.TurnID) (droids.TurnSnapshot, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.check(ctx); err != nil {
		return droids.TurnSnapshot{}, err
	}
	turn, ok := d.turns[id]
	if !ok || turn == d.current {
		return droids.TurnSnapshot{}, droids.ErrTurnNotFound
	}
	outcome := copyOutcome(turn.outcome)
	return droids.TurnSnapshot{ID: id, Status: outcome.Status, FinalMessage: outcome.FinalMessage, Error: outcome.Error}, nil
}

// Close releases all subscribers and unblocks waits. It is safe to repeat.
func (d *ScriptedDroid) Close() error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if !d.closed {
		d.closed = true
		if d.current != nil {
			close(d.current.done)
		}
		for sub := range d.subs {
			sub.closeLocked(droids.ErrClosed)
		}
	}
	return nil
}

func (d *ScriptedDroid) check(ctx context.Context) error {
	if ctx != nil && ctx.Err() != nil {
		return ctx.Err()
	}
	if d.closed {
		return droids.ErrClosed
	}
	return nil
}

func copyPtr[T any](value *T) *T {
	if value == nil {
		return nil
	}
	copy := *value
	return &copy
}

func copyAnswer(answer droids.Answer) droids.Answer {
	answer.Confirmed, answer.Value = copyPtr(answer.Confirmed), copyPtr(answer.Value)
	return answer
}

func copyInteraction(interaction droids.Interaction) droids.Interaction {
	interaction.Question.Default = copyPtr(interaction.Question.Default)
	return interaction
}

func copyMessage(message droids.Message) droids.Message {
	switch value := message.(type) {
	case droids.UserMessage:
		value.Content = slices.Clone(value.Content)
		return value
	case droids.AssistantMessage:
		value.Content = slices.Clone(value.Content)
		for i, block := range value.Content {
			if call, ok := block.(droids.ToolCall); ok {
				call.Arguments = slices.Clone(call.Arguments)
				value.Content[i] = call
			}
		}
		return value
	case droids.ToolResultMessage:
		value.Content, value.Details = slices.Clone(value.Content), slices.Clone(value.Details)
		return value
	case droids.ContextMessage:
		value.Content, value.Details = slices.Clone(value.Content), slices.Clone(value.Details)
		return value
	default:
		return message
	}
}

func copyOutcome(outcome droids.Outcome) droids.Outcome {
	outcome.Error = copyPtr(outcome.Error)
	if outcome.FinalMessage != nil {
		outcome.FinalMessage = copyPtr(outcome.FinalMessage)
		outcome.FinalMessage.Message = copyMessage(outcome.FinalMessage.Message)
	}
	return outcome
}

type scriptExecution struct {
	d       *ScriptedDroid
	done    chan struct{}
	attempt droids.AttemptID
	outcome droids.Outcome
	reply   droids.AssistantMessage
	calls   map[droids.ToolCallID]droids.ToolCall
	text    strings.Builder
}

// TurnID is immutable from admission. The other outcome fields are guarded by d.mu.
func (e *scriptExecution) TurnID() droids.TurnID { return e.outcome.TurnID }

func (e *scriptExecution) Snapshot(ctx context.Context) (droids.ExecutionSnapshot, error) {
	e.d.mu.Lock()
	defer e.d.mu.Unlock()
	return droids.ExecutionSnapshot{TurnID: e.TurnID(), Status: e.outcome.Status, Error: copyPtr(e.outcome.Error)}, e.d.check(ctx)
}

func (e *scriptExecution) Wait(ctx context.Context) (droids.Outcome, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	select {
	case <-ctx.Done():
		return droids.Outcome{}, ctx.Err()
	case <-e.done:
		e.d.mu.Lock()
		defer e.d.mu.Unlock()
		outcome := copyOutcome(e.outcome)
		if e.d.current == e {
			return outcome, droids.ErrClosed
		}
		return outcome, nil
	}
}
