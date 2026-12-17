package droids_test

import (
	"context"
	"errors"
	"sync/atomic"
	"testing"

	"github.com/akonwi/kit/droids"
)

// failingTool always fails, as a call the model can't fix does.
func failingTool() droids.AnyTool {
	return droids.MustTool(droids.Tool[dangerArgs]{Name: "delete", Execute: func(context.Context, droids.ToolContext, dangerArgs, droids.ToolUpdate) (droids.ToolResult, error) {
		return droids.ToolResult{}, errors.New("missing properties: name")
	}})
}

// A model that keeps making the same failing call ends its turn at the
// bound, rather than spending without end.
func TestRepeatingAFailingToolCallFailsTheTurn(t *testing.T) {
	script := make([]droids.AssistantMessage, 0, 20)
	for index := range 20 {
		// Spacing and member order don't make a call different.
		arguments := `{"target":"","x":1}`
		if index%2 == 1 {
			arguments = `{ "x": 1, "target": "" }`
		}
		script = append(script, callTools(toolCall("call_"+string(rune('a'+index)), "delete", arguments)))
	}
	providers := newInteractionProviders(script...)
	droid := spawnInteractionDroid(t, "conversation_repeat", droids.NewMemoryStore(), providers, failingTool())
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	outcome := settle(t, handle)
	if outcome.Status != droids.ExecutionFailed || outcome.Error == nil || outcome.Error.Kind != droids.DroidErrorRepeatedToolFailure {
		t.Fatalf("outcome = %s %#v", outcome.Status, outcome.Error)
	}
	if want := "The model made the same failing delete call 5 times in a row, so the turn stopped. Ask it to try another way."; outcome.Error.Message != want {
		t.Fatalf("message = %q, want %q", outcome.Error.Message, want)
	}
	if got := len(providers.requests); got != 5 {
		t.Fatalf("model requests = %d, want 5", got)
	}
}

// Failures of calls with different arguments aren't a repeated failure.
func TestFailingCallsWithDifferentArgumentsKeepGoing(t *testing.T) {
	script := make([]droids.AssistantMessage, 0, 12)
	for index := range 12 {
		script = append(script, callTools(toolCall("call_"+string(rune('a'+index)), "delete", `{"target":"`+string(rune('a'+index))+`"}`)))
	}
	providers := newInteractionProviders(script...)
	droid := spawnInteractionDroid(t, "conversation_vary", droids.NewMemoryStore(), providers, failingTool())
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if outcome := settle(t, handle); outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %s %#v", outcome.Status, outcome.Error)
	}
}

// A call that succeeds starts its count again.
func TestASuccessStartsTheCountAgain(t *testing.T) {
	script := make([]droids.AssistantMessage, 0, 9)
	for index := range 9 {
		script = append(script, callTools(toolCall("call_"+string(rune('a'+index)), "flaky", `{"target":"x"}`)))
	}
	providers := newInteractionProviders(script...)
	var calls atomic.Int32
	flaky := droids.MustTool(droids.Tool[dangerArgs]{Name: "flaky", Execute: func(context.Context, droids.ToolContext, dangerArgs, droids.ToolUpdate) (droids.ToolResult, error) {
		if calls.Add(1) == 5 {
			return droids.ToolText("ok"), nil
		}
		return droids.ToolResult{}, errors.New("try again")
	}})
	droid := spawnInteractionDroid(t, "conversation_flaky", droids.NewMemoryStore(), providers, flaky)
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if outcome := settle(t, handle); outcome.Status != droids.ExecutionCompleted || calls.Load() != 9 {
		t.Fatalf("outcome = %s %#v after %d calls", outcome.Status, outcome.Error, calls.Load())
	}
}

// A negative bound turns the guard off.
func TestRepeatedToolFailuresCanBeUnbounded(t *testing.T) {
	script := make([]droids.AssistantMessage, 0, 8)
	for index := range 8 {
		script = append(script, callTools(toolCall("call_"+string(rune('a'+index)), "delete", `{"target":""}`)))
	}
	providers := newInteractionProviders(script...)
	droid, err := droids.Spawn(t.Context(), "conversation_unbounded", droids.Config{
		Store: droids.NewMemoryStore(), Model: resolvedTestModel(providers, "test/read"), Tools: []droids.AnyTool{failingTool()},
		Execution: &droids.ExecutionPolicy{MaxRepeatedToolFailures: -1},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if outcome := settle(t, handle); outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %s %#v", outcome.Status, outcome.Error)
	}
}
