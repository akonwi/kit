package droidstest_test

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/droidstest"
)

func promptInput(text string) droids.Input {
	return droids.Input{Content: []droids.InputContent{droids.TextInput{Text: text}}}
}

func ExampleNewReply() {
	fake, err := droidstest.NewReply("hello from the fake")
	if err != nil {
		panic(err)
	}
	defer fake.Close()
	ctx := context.Background()
	turn, err := fake.Prompt(ctx, promptInput("hello"), droids.PromptOptions{})
	if err != nil {
		panic(err)
	}
	result, err := turn.Wait(ctx)
	if err != nil {
		panic(err)
	}
	fmt.Println(result.FinalMessage.Message.(droids.AssistantMessage).Text())
	// Output: hello from the fake
}

func TestScriptedCancellationAndTeardown(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	script := droidstest.Script{
		droidstest.ExpectPrompt{Text: "hello"},
		droidstest.Request{Key: "first", Question: droids.Question{Kind: droids.QuestionConfirm, Title: "Continue?"}},
		droidstest.Request{Key: "second", Question: droids.Question{Kind: droids.QuestionConfirm, Title: "Also this?"}},
		droidstest.ExpectResponse{Key: "first", Answer: droids.Answer{Declined: true}},
		droidstest.ExpectResponse{Key: "second", Answer: droids.Answer{Declined: true}},
		droidstest.TextDelta("done"),
		droidstest.Complete{},
	}
	fake, err := droidstest.NewScriptedDroid(script)
	if err != nil {
		t.Fatal(err)
	}
	defer fake.Close()
	subCtx, stop := context.WithCancel(ctx)
	defer stop()
	sub, err := fake.Subscribe(subCtx, droids.SubscribeOptions{})
	if err != nil {
		t.Fatal(err)
	}
	lagging, err := fake.Subscribe(ctx, droids.SubscribeOptions{Buffer: 1})
	if err != nil {
		t.Fatal(err)
	}
	defer lagging.Close()
	stop()
	select {
	case _, ok := <-sub.Events():
		if ok || !errors.Is(sub.Err(), context.Canceled) {
			t.Fatalf("cancelled subscription: open=%v, err=%v", ok, sub.Err())
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	turn, err := fake.Prompt(ctx, promptInput("hello"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	_ = receive(t, ctx, lagging)
	select {
	case _, ok := <-lagging.Events():
		if ok || !errors.Is(lagging.Err(), droids.ErrSubscriberLagged) {
			t.Fatalf("lagging subscription: open=%v, err=%v", ok, lagging.Err())
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
	live, err := fake.Subscribe(ctx, droids.SubscribeOptions{After: 3})
	if err != nil {
		t.Fatal(err)
	}
	_ = fake.Close()
	if outcome, err := turn.Wait(ctx); !errors.Is(err, droids.ErrClosed) || outcome.Status != droids.ExecutionWaiting || outcome.TurnID != turn.TurnID() {
		t.Fatalf("wait after close = %+v, %v", outcome, err)
	}
	select {
	case _, ok := <-live.Events():
		if ok || !errors.Is(live.Err(), droids.ErrClosed) {
			t.Fatalf("subscription after close: open=%v, err=%v", ok, live.Err())
		}
	case <-ctx.Done():
		t.Fatal(ctx.Err())
	}
}

func TestScriptedRejectsInvalidSDKOptions(t *testing.T) {
	fake, err := droidstest.NewReply("hello")
	if err != nil {
		t.Fatal(err)
	}
	defer fake.Close()
	for _, limit := range []int{-1, 1001} {
		if _, err := fake.Snapshot(t.Context(), droids.SnapshotOptions{RecentMessageLimit: limit}); err == nil {
			t.Fatalf("snapshot accepted limit %d", limit)
		}
	}
	if _, err := fake.Subscribe(t.Context(), droids.SubscribeOptions{Buffer: 4097}); err == nil {
		t.Fatal("subscribe accepted an oversized buffer")
	}
}

func receive(t *testing.T, ctx context.Context, sub droids.Subscription) droids.EventEnvelope {
	t.Helper()
	select {
	case e, ok := <-sub.Events():
		if !ok {
			t.Fatalf("subscription closed: %v", sub.Err())
		}
		return e
	case <-ctx.Done():
		t.Fatal(ctx.Err())
		return droids.EventEnvelope{}
	}
}

func TestScriptedTextRequestBetweenChunks(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	name := "Mars"
	fake, err := droidstest.NewScriptedDroid(droidstest.Script{
		droidstest.ExpectPrompt{},
		droidstest.TextDelta("Hello "),
		droidstest.Request{Key: "name", Question: droids.Question{Kind: droids.QuestionInput, Title: "Name?"}},
		droidstest.ExpectResponse{Key: "name", Answer: droids.Answer{Value: &name}},
		droidstest.TextDelta("Mars"),
		droidstest.Complete{},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer fake.Close()
	name = "changed" // constructor owns a copy
	stream, err := fake.Subscribe(ctx, droids.SubscribeOptions{IncludeTransient: true})
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Close()
	turn, err := fake.Prompt(ctx, promptInput("hello"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	_ = receive(t, ctx, stream) // turn.admitted
	_ = receive(t, ctx, stream) // message start
	if delta, ok := receive(t, ctx, stream).Event.(droids.MessageDelta); !ok || delta.Stream != (droids.StreamTextDelta{Delta: "Hello "}) {
		t.Fatalf("first chunk = %+v", delta)
	}
	requested, ok := receive(t, ctx, stream).Event.(droids.InteractionRequested)
	if !ok || requested.Interaction.Question.Kind != droids.QuestionInput {
		t.Fatalf("request = %+v", requested)
	}
	select {
	case event := <-stream.Events():
		t.Fatalf("script advanced without the answer: %+v", event)
	default:
	}
	name = "Mars"
	if err := fake.Respond(ctx, requested.Interaction.ID, droids.Answer{Value: &name}); err != nil {
		t.Fatal(err)
	}
	outcome, err := turn.Wait(ctx)
	if err != nil || outcome.Status != droids.ExecutionCompleted || outcome.FinalMessage.Message.(droids.AssistantMessage).Text() != "Hello Mars" {
		t.Fatalf("outcome = %+v, %v", outcome, err)
	}
}

func TestScriptedValidatesStepOrder(t *testing.T) {
	for _, script := range []droidstest.Script{
		{droidstest.TextDelta("too soon")},
		{droidstest.ExpectPrompt{}, droidstest.TextDelta("no ending")},
		{droidstest.ExpectPrompt{}, droidstest.ExpectResponse{Key: "missing", Answer: droids.Answer{Declined: true}}, droidstest.Complete{}},
		{droidstest.ExpectPrompt{}, droidstest.Request{Key: "unanswered", Question: droids.Question{Kind: droids.QuestionConfirm, Title: "Continue?"}}, droidstest.Complete{}},
		{droidstest.ExpectPrompt{}, droidstest.ToolResult{ID: "not-planned", Result: droids.ToolText("orphan")}, droidstest.Complete{}},
		{droidstest.ExpectPrompt{}, droidstest.ToolCall{Call: droids.ToolCall{ID: "call", Name: "lookup"}}, droidstest.TextDelta("too soon"), droidstest.Complete{}},
	} {
		if _, err := droidstest.NewScriptedDroid(script); err == nil {
			t.Fatalf("accepted invalid script: %#v", script)
		}
	}
}
