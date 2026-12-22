package droidstest

import (
	"context"
	"fmt"
	"slices"

	"github.com/akonwi/kit/droids"
)

// Subscribe replays durable events after the cursor, then streams new events.
// The default buffer fits the entire script. A smaller explicit
// buffer (expanded to fit replay) fails with ErrSubscriberLagged instead of
// discarding live events silently.
func (d *ScriptedDroid) Subscribe(ctx context.Context, options droids.SubscribeOptions) (droids.Subscription, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.check(ctx); err != nil {
		return nil, err
	}
	if options.After > droids.EventSequence(len(d.durable)) || len(d.subs) >= 64 {
		return nil, ErrUnexpectedInput
	}
	if options.Buffer > 4096 {
		return nil, fmt.Errorf("droidstest: subscription buffer exceeds 4096")
	}
	capacity := 6 * len(d.steps) // includes boundary acceptance and later consumption
	if options.Buffer > 0 {
		capacity = max(int(droids.EventSequence(len(d.durable))-options.After)+1, min(capacity, options.Buffer))
	}
	sub := &scriptSubscription{d: d, events: make(chan droids.EventEnvelope, capacity), transient: options.IncludeTransient}
	d.subs[sub] = struct{}{}
	sub.stop = context.AfterFunc(ctx, func() { sub.close(ctx.Err()) })
	for _, event := range d.durable[options.After:] {
		if !sub.send(event) {
			break
		}
	}
	return sub, nil
}

func (d *ScriptedDroid) emit(durable bool, payload droids.Event) {
	event := droids.EventEnvelope{Durable: durable, OccurredAt: epoch,
		ConversationID: conversationID, Event: payload}
	if d.current != nil {
		event.TurnID, event.AttemptID = d.current.TurnID(), d.current.attempt
	}
	if durable {
		event.Sequence = droids.EventSequence(len(d.durable) + 1)
		d.durable = append(d.durable, event)
	}
	for sub := range d.subs {
		if durable || sub.transient {
			sub.send(event)
		}
	}
}

type scriptSubscription struct {
	d         *ScriptedDroid
	events    chan droids.EventEnvelope
	transient bool
	stop      func() bool
	err       error
}

func (s *scriptSubscription) Events() <-chan droids.EventEnvelope { return s.events }
func (s *scriptSubscription) Close()                              { s.close(nil) }

func (s *scriptSubscription) Err() error {
	s.d.mu.Lock()
	defer s.d.mu.Unlock()
	return s.err
}

func (s *scriptSubscription) close(err error) {
	s.d.mu.Lock()
	defer s.d.mu.Unlock()
	s.closeLocked(err)
}

func (s *scriptSubscription) closeLocked(err error) {
	if _, ok := s.d.subs[s]; ok {
		delete(s.d.subs, s)
		s.err = err
		s.stop()
		close(s.events)
	}
}

func (s *scriptSubscription) send(event droids.EventEnvelope) bool {
	switch payload := event.Event.(type) {
	case droids.MessageStart:
		payload.Message = copyMessage(payload.Message)
		event.Event = payload
	case droids.MessageDelta:
		if call, ok := payload.Stream.(droids.StreamToolCallEnd); ok {
			call.ToolCall.Arguments = slices.Clone(call.ToolCall.Arguments)
			payload.Stream = call
			event.Event = payload
		}
	case droids.ToolExecutionStart:
		payload.Arguments = slices.Clone(payload.Arguments)
		event.Event = payload
	case droids.ToolExecutionEnd:
		payload.Result = copyToolResult(payload.Result)
		event.Event = payload
	case droids.MessageEnd:
		payload.Message = copyMessage(payload.Message)
		event.Event = payload
	case droids.LifecycleEvent:
		payload.Data = slices.Clone(payload.Data)
		event.Event = payload
	case droids.InteractionRequested:
		payload.Interaction = copyInteraction(payload.Interaction)
		event.Event = payload
	case droids.InteractionSettled:
		payload.Settlement.Answer = copyAnswer(payload.Settlement.Answer)
		event.Event = payload
	}
	select {
	case s.events <- event:
		return true
	default:
		s.closeLocked(droids.ErrSubscriberLagged)
		return false
	}
}
