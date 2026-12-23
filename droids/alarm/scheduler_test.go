package alarm

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/sqlitestore"
)

const conversation droids.ConversationID = "conversation"

func TestRestartOpensDroidAndCoalescesRecurrence(t *testing.T) {
	ctx := t.Context()
	path := filepath.Join(t.TempDir(), "alarms.sqlite")
	s := openScheduler(t, Options{Path: path, WithDroid: func(ctx context.Context, _ droids.ConversationID, _ func(*droids.Droid) error) error {
		<-ctx.Done()
		return ctx.Err()
	}})
	recurring, err := s.Schedule(ctx, conversation, time.Now().Add(-3*time.Hour), time.Hour, "follow up")
	if err != nil {
		t.Fatal(err)
	}
	if err := s.Close(ctx); err != nil {
		t.Fatal(err)
	}

	requests := make(chan droids.Request, 2)
	opened := make(chan *droids.Droid, 1)
	model := testModel(t, func(_ context.Context, _ droids.Model, req droids.Request) droids.Stream {
		requests <- req
		return textReply()
	})
	s = openScheduler(t, Options{Path: path, WithDroid: func(ctx context.Context, id droids.ConversationID, deliver func(*droids.Droid) error) error {
		if id != conversation {
			return fmt.Errorf("unexpected conversation %q", id)
		}
		d, err := droids.Spawn(ctx, id, droids.Config{Model: model})
		if err != nil {
			return err
		}
		opened <- d
		return deliver(d)
	}})
	d := receive(t, opened)
	t.Cleanup(func() { _ = d.Close() })
	req := receive(t, requests)
	if len(req.Messages) != 1 {
		t.Fatalf("reaction messages = %#v", req.Messages)
	}
	note, ok := req.Messages[0].(droids.ContextMessage)
	if !ok || note.Kind != "alarm" || len(note.Content) != 2 || note.Content[1] != (droids.TextInput{Text: "follow up"}) {
		t.Fatalf("reaction context = %#v", req.Messages[0])
	}
	next := waitList(t, s, func(alarms []Alarm) bool {
		return len(alarms) == 1 && alarms[0].At.After(time.Now())
	})[0]
	if next.ID != recurring.ID || next.At.Sub(recurring.At)%time.Hour != 0 || next.At.Sub(time.Now()) > time.Hour {
		t.Fatalf("next occurrence = %#v; first = %#v", next, recurring)
	}
}

func TestBusyDroidQueuesAlarmInFollowUpOrder(t *testing.T) {
	ctx := t.Context()
	released := make(chan struct{})
	attempts := make(chan error, 4)
	requests := make(chan droids.Request, 4)
	model := testModel(t, func(ctx context.Context, _ droids.Model, req droids.Request) droids.Stream {
		requests <- req
		if len(req.Messages) == 1 {
			select {
			case <-released:
			case <-ctx.Done():
			}
		}
		return textReply()
	})
	d, err := droids.Spawn(ctx, conversation, droids.Config{Model: model})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	s := openScheduler(t, Options{Path: filepath.Join(t.TempDir(), "alarms.sqlite"), WithDroid: func(_ context.Context, _ droids.ConversationID, deliver func(*droids.Droid) error) error {
		err := deliver(d)
		attempts <- err
		return err
	}})
	input := func(text string) droids.Input {
		return droids.Input{Content: []droids.InputContent{droids.TextInput{Text: text}}}
	}
	handle, err := d.Prompt(ctx, input("keep working"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	receive(t, requests)
	if _, err := d.Enqueue(ctx, input("earlier follow-up"), droids.QueueOptions{}); err != nil {
		t.Fatal(err)
	}
	a, err := s.Schedule(ctx, conversation, time.Now(), 0, "one shot")
	if err != nil {
		t.Fatal(err)
	}
	if err := receive(t, attempts); err != nil {
		t.Fatalf("enqueue while busy: %v", err)
	}
	waitList(t, s, func(alarms []Alarm) bool { return len(alarms) == 0 })
	if _, err := d.Enqueue(ctx, input("later follow-up"), droids.QueueOptions{}); err != nil {
		t.Fatal(err)
	}
	queue, err := d.Queue(ctx)
	if err != nil || len(queue.Prompts) != 3 || queue.Prompts[1].Boundary == nil || len(queue.Prompts[1].Input.Content) != 0 {
		t.Fatalf("queue = %+v, %v", queue, err)
	}
	boundaryID := fmt.Sprintf("%s:%d", a.ID, a.At.UnixMilli())
	status, err := d.BoundaryStatus(ctx, boundaryID)
	if err != nil || !status.Received || !status.Pending || status.TurnID != "" {
		t.Fatalf("queued receipt = %+v, %v", status, err)
	}
	if promoted, err := d.Promote(ctx, queue.Prompts[1].ID); err != nil || len(promoted) != 0 {
		t.Fatalf("promote alarm = %+v, %v", promoted, err)
	}
	close(released)
	if _, err := handle.Wait(ctx); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"earlier follow-up", "one shot", "later follow-up"} {
		req := receive(t, requests)
		last := req.Messages[len(req.Messages)-1]
		if want == "one shot" {
			if note, ok := last.(droids.ContextMessage); !ok || note.Kind != "alarm" || note.BoundaryID != boundaryID || note.Content[len(note.Content)-1] != (droids.TextInput{Text: want}) {
				t.Fatalf("alarm context = %#v", last)
			}
		} else if user, ok := last.(droids.UserMessage); !ok || user.Content[0] != (droids.TextInput{Text: want}) {
			t.Fatalf("last = %#v, want %q", last, want)
		}
	}
	status, err = d.BoundaryStatus(ctx, boundaryID)
	if err != nil || !status.Received || status.Pending || status.TurnID == "" {
		t.Fatalf("consumed receipt = %+v, %v", status, err)
	}
}

func TestQueuedBoundaryAndReceiptSurviveReopen(t *testing.T) {
	ctx := t.Context()
	path := filepath.Join(t.TempDir(), "droid.sqlite")
	started := make(chan struct{}, 1)
	busy := testModel(t, func(ctx context.Context, _ droids.Model, _ droids.Request) droids.Stream {
		started <- struct{}{}
		<-ctx.Done()
		return textReply()
	})
	spawn := func(model droids.Model) *droids.Droid {
		store, err := sqlitestore.Open(ctx, sqlitestore.Options{Path: path})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = store.Close() })
		d, err := droids.Spawn(ctx, conversation, droids.Config{Model: model, Store: store})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = d.Close() })
		return d
	}
	d := spawn(busy)
	if _, err := d.Prompt(ctx, droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "keep working"}}}, droids.PromptOptions{}); err != nil {
		t.Fatal(err)
	}
	receive(t, started)
	b := droids.BoundaryMessage{ID: "alarm-occurrence", Kind: "alarm", Source: "scheduler", Content: []droids.InputContent{droids.TextInput{Text: "after restart"}}}
	a, err := d.EnqueueBoundary(ctx, b)
	if err != nil || a.Execution != nil {
		t.Fatalf("busy admission = %+v, %v", a, err)
	}
	b.Content = []droids.InputContent{droids.TextInput{Text: "revised before restart"}}
	if revised, err := d.ReviseBoundary(ctx, b); err != nil || !revised {
		t.Fatalf("revise queued boundary = %v, %v", revised, err)
	}
	if err := d.Close(); err != nil {
		t.Fatal(err)
	}
	requests := make(chan droids.Request, 1)
	d = spawn(testModel(t, func(_ context.Context, _ droids.Model, req droids.Request) droids.Stream {
		requests <- req
		return textReply()
	}))
	queue, err := d.Queue(ctx)
	if err != nil || !queue.Held || len(queue.Prompts) != 1 || queue.Prompts[0].ID != a.Prompt.ID || queue.Prompts[0].Boundary == nil {
		t.Fatalf("restored queue = %+v, %v", queue, err)
	}
	if _, err := d.EnqueueBoundary(ctx, b); !errors.Is(err, droids.ErrDuplicateBoundary) {
		t.Fatalf("replayed admission = %v", err)
	}
	status, err := d.BoundaryStatus(ctx, b.ID)
	if err != nil || !status.Pending || !status.Received || status.TurnID != "" {
		t.Fatalf("restored receipt = %+v, %v", status, err)
	}
	if err := d.Abort(ctx); err != nil {
		t.Fatal(err)
	}
	handle, err := d.StartQueue(ctx)
	if err != nil || handle == nil {
		t.Fatalf("start queue = %v, %v", handle, err)
	}
	req := receive(t, requests)
	if note, ok := req.Messages[len(req.Messages)-1].(droids.ContextMessage); !ok || note.BoundaryID != b.ID || len(note.Content) != 2 || note.Content[1] != b.Content[0] {
		t.Fatalf("restored alarm context = %+v", req.Messages)
	}
	if outcome, err := handle.Wait(ctx); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("restored alarm turn = %+v, %v", outcome, err)
	}
}

func TestRetryAfterAdmissionDoesNotWakeTwice(t *testing.T) {
	ctx := t.Context()
	dir := t.TempDir()
	path := filepath.Join(dir, "alarms.sqlite")
	storePath := filepath.Join(dir, "conversation.sqlite")
	requests := make(chan droids.Request, 4)
	model := testModel(t, func(_ context.Context, _ droids.Model, req droids.Request) droids.Stream {
		requests <- req
		return textReply()
	})
	spawn := func() *droids.Droid {
		store, err := sqlitestore.Open(ctx, sqlitestore.Options{Path: storePath})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = store.Close() })
		d, err := droids.Spawn(ctx, conversation, droids.Config{Model: model, Store: store})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = d.Close() })
		return d
	}
	first := spawn()
	accepted := make(chan error, 1)
	s := openScheduler(t, Options{Path: path, WithDroid: func(ctx context.Context, _ droids.ConversationID, deliver func(*droids.Droid) error) error {
		err := deliver(first)
		accepted <- err
		<-ctx.Done() // Leave the scheduler's row claimed, as if the process died after admission.
		return ctx.Err()
	}})
	a, err := s.Schedule(ctx, conversation, time.Now(), 0, "only once")
	if err != nil {
		t.Fatal(err)
	}
	if err := receive(t, accepted); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Cancel(ctx, conversation, a.ID); !errors.Is(err, ErrDelivering) {
		t.Fatalf("cancel claimed alarm = %v", err)
	}
	receive(t, requests)
	if err := s.Close(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := first.WaitQuiescent(ctx); err != nil {
		t.Fatal(err)
	}
	if err := first.Close(); err != nil {
		t.Fatal(err)
	}
	second := spawn()
	replayed := make(chan error, 1)
	s = openScheduler(t, Options{Path: path, WithDroid: func(_ context.Context, _ droids.ConversationID, deliver func(*droids.Droid) error) error {
		err := deliver(second)
		replayed <- err
		return err
	}})
	if err := receive(t, replayed); err != nil {
		t.Fatal(err)
	}
	waitList(t, s, func(alarms []Alarm) bool { return len(alarms) == 0 })
	b, err := second.BoundaryStatus(ctx, fmt.Sprintf("%s:%d", a.ID, a.At.UnixMilli()))
	if err != nil || b.TurnID == "" {
		t.Fatalf("boundary status = %+v, %v", b, err)
	}
	snap, err := second.Snapshot(ctx, droids.SnapshotOptions{})
	if err != nil || len(snap.Recent.Messages) != 2 {
		t.Fatalf("expected one boundary and one response: %+v, %v", snap.Recent, err)
	}
}

func TestCancelScopeAndExclusiveOpen(t *testing.T) {
	ctx := t.Context()
	opts := Options{Path: filepath.Join(t.TempDir(), "alarms.sqlite"), WithDroid: func(_ context.Context, _ droids.ConversationID, _ func(*droids.Droid) error) error {
		t.Error("unexpected firing")
		return errors.New("unexpected firing")
	}}
	s := openScheduler(t, opts)
	if second, err := Open(ctx, opts); err == nil {
		_ = second.Close(ctx)
		t.Fatal("opened same store twice")
	}
	a, err := s.Schedule(ctx, conversation, time.Now().Add(time.Hour), 0, "cancel me")
	if err != nil {
		t.Fatal(err)
	}
	if list, err := s.List(ctx, "another"); err != nil || len(list) != 0 {
		t.Fatalf("other conversation list = %v, %v", list, err)
	}
	if ok, err := s.Cancel(ctx, "another", a.ID); ok || err != nil {
		t.Fatalf("other conversation cancel = %v, %v", ok, err)
	}
	if ok, err := s.Cancel(ctx, conversation, a.ID); !ok || err != nil {
		t.Fatalf("owner cancel = %v, %v", ok, err)
	}
	if list, err := s.List(ctx, conversation); err != nil || len(list) != 0 {
		t.Fatalf("owner list = %v, %v", list, err)
	}
}

func TestCloseRejectsNewCallsWhileDeliveryStops(t *testing.T) {
	ctx := t.Context()
	started, release := make(chan struct{}), make(chan struct{})
	s := openScheduler(t, Options{Path: filepath.Join(t.TempDir(), "alarms.sqlite"), WithDroid: func(ctx context.Context, _ droids.ConversationID, _ func(*droids.Droid) error) error {
		close(started)
		<-ctx.Done()
		<-release
		return ctx.Err()
	}})
	defer close(release)
	if _, err := s.Schedule(ctx, conversation, time.Now(), 0, "start delivery"); err != nil {
		t.Fatal(err)
	}
	receive(t, started)
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	if err := s.Close(cancelled); !errors.Is(err, context.Canceled) {
		t.Fatalf("first close = %v", err)
	}
	if _, err := s.Schedule(ctx, conversation, time.Now(), 0, "reject after close"); !errors.Is(err, ErrClosed) {
		t.Fatalf("schedule after close = %v", err)
	}
	if _, err := s.List(ctx, conversation); !errors.Is(err, ErrClosed) {
		t.Fatalf("list after close = %v", err)
	}
	if _, err := s.Cancel(ctx, conversation, "missing"); !errors.Is(err, ErrClosed) {
		t.Fatalf("cancel after close = %v", err)
	}
}

func TestDroidToolsSetListCancel(t *testing.T) {
	ctx := t.Context()
	s := openScheduler(t, Options{Path: filepath.Join(t.TempDir(), "alarms.sqlite"), WithDroid: func(_ context.Context, _ droids.ConversationID, _ func(*droids.Droid) error) error {
		return errors.New("unexpected firing")
	}})
	toolCalls := 0 // only accessed by the single test turn
	model := testModel(t, func(_ context.Context, _ droids.Model, req droids.Request) droids.Stream {
		toolCalls++
		call := droids.ToolCall{ID: droids.ToolCallID(fmt.Sprintf("call_%d", toolCalls))}
		switch toolCalls {
		case 1:
			call.Name, call.Arguments = "set_alarm", json.RawMessage(`{"in_seconds":3600,"repeat_seconds":60,"note":"check in"}`)
		case 2:
			call.Name, call.Arguments = "list_alarms", json.RawMessage(`{}`)
		case 3:
			alarms, err := s.List(ctx, conversation)
			if err != nil || len(alarms) != 1 || alarms[0].RepeatSeconds != 60 || alarms[0].Note != "check in" {
				t.Errorf("stored alarms = %v, %v", alarms, err)
				return textReply()
			}
			call.Name, call.Arguments = "cancel_alarm", json.RawMessage(fmt.Sprintf(`{"id":%q}`, alarms[0].ID))
		default:
			return textReply()
		}
		return testStream{droids.AssistantMessage{Provider: "test", Model: "alarm", StopReason: droids.StopReasonToolUse, Content: []droids.AssistantContent{call}}}
	})
	d, err := droids.Spawn(ctx, conversation, droids.Config{Model: model, Tools: s.Tools()})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = d.Close() })
	handle, err := d.Prompt(ctx, droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "exercise the alarm tools"}}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if outcome, err := handle.Wait(ctx); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("tool turn = %+v, %v", outcome, err)
	}
	if n := toolCalls; n != 4 {
		t.Fatalf("model calls = %d, want 4", n)
	}
	if list, err := s.List(ctx, conversation); err != nil || len(list) != 0 {
		t.Fatalf("alarms after cancel = %v, %v", list, err)
	}
}

func openScheduler(t *testing.T, opts Options) *Scheduler {
	t.Helper()
	s, err := Open(t.Context(), opts)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := s.Close(ctx); err != nil {
			t.Error(err)
		}
	})
	return s
}

func receive[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case value := <-ch:
		return value
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for delivery")
		var zero T
		return zero
	}
}

func waitList(t *testing.T, s *Scheduler, done func([]Alarm) bool) []Alarm {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	for {
		list, err := s.List(ctx, conversation)
		if err != nil {
			t.Fatal(err)
		}
		if done(list) {
			return list
		}
		select {
		case <-ctx.Done():
			t.Fatalf("timed out waiting for alarm state; last list: %+v", list)
		case <-ticker.C:
		}
	}
}

func testModel(t *testing.T, stream func(context.Context, droids.Model, droids.Request) droids.Stream) droids.Model {
	t.Helper()
	model := droids.Model{ID: "alarm", Provider: "test", API: droids.ModelAPIOpenAIResponses, ContextWindow: 128_000, MaxOutputTokens: 8_192}
	bound, err := droids.BindModel(droids.AdaptProvider("test", []droids.Model{model}, stream), model)
	if err != nil {
		t.Fatal(err)
	}
	return bound
}

type testStream struct{ message droids.AssistantMessage }

func textReply() testStream {
	return testStream{droids.AssistantMessage{Provider: "test", Model: "alarm", StopReason: droids.StopReasonStop, Content: []droids.AssistantContent{droids.TextContent{Text: "Done."}}}}
}

func (s testStream) Events() <-chan droids.StreamEvent {
	events := make(chan droids.StreamEvent, 2)
	events <- droids.StreamStart{Partial: droids.AssistantMessage{Provider: "test", Model: "alarm"}}
	events <- droids.StreamDone{Message: s.message}
	close(events)
	return events
}

func (s testStream) Result() droids.AssistantMessage { return s.message }
