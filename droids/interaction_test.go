package droids_test

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
)

// interactionProviders answers each request with the next scripted assistant
// message, then with "done", and records the tool results the model saw.
type interactionProviders struct {
	*readProviders
	mu       sync.Mutex
	script   []droids.AssistantMessage
	seen     []droids.ToolResultMessage
	requests []droids.Request
}

func newInteractionProviders(script ...droids.AssistantMessage) *interactionProviders {
	return &interactionProviders{readProviders: newReadProviders(), script: script}
}

func (p *interactionProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, errors.New("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}

func (p *interactionProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.requests = append(p.requests, request)
	p.seen = nil
	for _, message := range request.Messages {
		if result, ok := message.(droids.ToolResultMessage); ok {
			p.seen = append(p.seen, result)
		}
	}
	if len(p.script) > 0 {
		next := p.script[0]
		p.script = p.script[1:]
		return sdkStaticStream(next)
	}
	return sdkStaticStream(droids.AssistantMessage{Provider: "test", Model: "read", StopReason: droids.StopReasonStop, Content: []droids.AssistantContent{droids.TextContent{Text: "done"}}})
}

// results returns the text of each tool result the model last saw, by the
// call ID the model gave.
func (p *interactionProviders) results() map[string]string {
	p.mu.Lock()
	defer p.mu.Unlock()
	texts := make(map[string]string, len(p.seen))
	for _, result := range p.seen {
		for _, part := range result.Content {
			if text, ok := part.(droids.TextContent); ok {
				texts[result.ProviderCallID] += text.Text
			}
		}
	}
	return texts
}

func callTools(calls ...droids.ToolCall) droids.AssistantMessage {
	content := make([]droids.AssistantContent, 0, len(calls))
	for _, call := range calls {
		content = append(content, call)
	}
	return droids.AssistantMessage{Provider: "test", Model: "read", StopReason: droids.StopReasonToolUse, Content: content}
}

func toolCall(id, name, arguments string) droids.ToolCall {
	return droids.ToolCall{ID: droids.ToolCallID(id), Name: name, Arguments: json.RawMessage(arguments)}
}

type dangerArgs struct {
	Target string `json:"target"`
}

// countingTool runs by recording its target.
func countingTool(name string, runs *atomic.Int32, configure func(*droids.Tool[dangerArgs])) droids.AnyTool {
	tool := droids.Tool[dangerArgs]{Name: name, Execute: func(_ context.Context, _ droids.ToolContext, args dangerArgs, _ droids.ToolUpdate) (droids.ToolResult, error) {
		runs.Add(1)
		return droids.ToolText("ran on " + args.Target), nil
	}}
	if configure != nil {
		configure(&tool)
	}
	return droids.MustTool(tool)
}

func spawnInteractionDroid(t *testing.T, id droids.ConversationID, store droids.Store, providers *interactionProviders, tools ...droids.AnyTool) *droids.Droid {
	t.Helper()
	droid, err := droids.Spawn(t.Context(), id, droids.Config{Store: store, Model: resolvedTestModel(providers, "test/read"), Tools: tools})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	return droid
}

func waitUntil(t *testing.T, what string, condition func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !condition() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting until %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// waitPending waits for count pending interactions and returns them.
func waitPending(t *testing.T, droid *droids.Droid, count int) []droids.Interaction {
	t.Helper()
	var pending []droids.Interaction
	waitUntil(t, "interactions are pending", func() bool {
		var err error
		pending, err = droid.Interactions(t.Context())
		if err != nil {
			t.Fatal(err)
		}
		return len(pending) == count
	})
	return pending
}

func activeStatus(t *testing.T, droid *droids.Droid) droids.ExecutionStatus {
	t.Helper()
	snapshot, err := droid.Snapshot(t.Context(), droids.SnapshotOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if snapshot.Active == nil {
		return ""
	}
	return snapshot.Active.Status
}

func settle(t *testing.T, handle droids.ExecutionHandle) droids.Outcome {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil {
		t.Fatal(err)
	}
	return outcome
}

func yes() *bool { value := true; return &value }
func no() *bool  { value := false; return &value }

func TestRequiredConfirmationRunsTheToolOnlyAfterApproval(t *testing.T) {
	providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
	var runs atomic.Int32
	droid := spawnInteractionDroid(t, "confirm_approve", droids.NewMemoryStore(), providers,
		countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true }))
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	pending := waitPending(t, droid, 1)
	want := droids.Question{Kind: droids.QuestionConfirm, Title: "Allow danger?", Detail: "{\n  \"target\": \"prod\"\n}"}
	if got := pending[0]; got.Live || got.ToolCallID == "" || got.TurnID != handle.TurnID() || !reflectEqual(got.Question, want) {
		t.Fatalf("pending interaction = %+v; want the default confirmation for call_1", got)
	}
	waitUntil(t, "the turn waits", func() bool { return activeStatus(t, droid) == droids.ExecutionWaiting })
	if runs.Load() != 0 {
		t.Fatal("the tool ran before approval")
	}

	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: yes()}); err != nil {
		t.Fatal(err)
	}
	if outcome := settle(t, handle); outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %+v", outcome)
	}
	if runs.Load() != 1 || providers.results()["call_1"] != "ran on prod" {
		t.Fatalf("runs = %d, results = %v; want one run on prod", runs.Load(), providers.results())
	}
	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: yes()}); !errors.Is(err, droids.ErrInteractionNotFound) {
		t.Fatalf("answering again = %v, want not found", err)
	}
}

func TestDeniedConfirmationTellsTheModelWithoutRunningTheTool(t *testing.T) {
	for name, answer := range map[string]droids.Answer{"declined": {Declined: true}, "no": {Confirmed: no()}} {
		t.Run(name, func(t *testing.T) {
			providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
			var runs atomic.Int32
			droid := spawnInteractionDroid(t, droids.ConversationID("confirm_deny_"+name), droids.NewMemoryStore(), providers,
				countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true }))
			handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
			if err != nil {
				t.Fatal(err)
			}
			pending := waitPending(t, droid, 1)
			if err := droid.Respond(t.Context(), pending[0].ID, answer); err != nil {
				t.Fatal(err)
			}
			if outcome := settle(t, handle); outcome.Status != droids.ExecutionCompleted {
				t.Fatalf("outcome = %+v", outcome)
			}
			if runs.Load() != 0 || providers.results()["call_1"] != "Not run: the user declined." {
				t.Fatalf("runs = %d, results = %v", runs.Load(), providers.results())
			}
		})
	}
}

func TestADeclinedToolWritesItsOwnResult(t *testing.T) {
	cases := map[string]struct {
		answer droids.Answer
		want   string
	}{
		"no":       {droids.Answer{Confirmed: no()}, `kept prod (answered: the user declined)`},
		"declined": {droids.Answer{Declined: true}, `kept prod (declined: the user declined)`},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
			var runs atomic.Int32
			droid := spawnInteractionDroid(t, droids.ConversationID("confirm_declined_"+name), droids.NewMemoryStore(), providers,
				countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) {
					tool.RequireConfirmation = true
					tool.Declined = func(_ context.Context, _ droids.ToolContext, args dangerArgs, settlement droids.Settlement) droids.ToolResult {
						reason := settlement.Reason
						if reason == "" {
							reason = "the user declined"
						}
						return droids.ToolText("kept " + args.Target + " (" + string(settlement.Status) + ": " + reason + ")")
					}
				}))
			handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
			if err != nil {
				t.Fatal(err)
			}
			pending := waitPending(t, droid, 1)
			if err := droid.Respond(t.Context(), pending[0].ID, tc.answer); err != nil {
				t.Fatal(err)
			}
			if outcome := settle(t, handle); outcome.Status != droids.ExecutionCompleted {
				t.Fatalf("outcome = %+v", outcome)
			}
			if runs.Load() != 0 || providers.results()["call_1"] != tc.want {
				t.Fatalf("runs = %d, results = %v; want %q", runs.Load(), providers.results(), tc.want)
			}
		})
	}
}

func TestConfirmDecidesPerCallAndFillsDefaults(t *testing.T) {
	providers := newInteractionProviders(callTools(
		toolCall("call_safe", "danger", `{"target":"dev"}`),
		toolCall("call_risky", "danger", `{"target":"prod"}`),
		toolCall("call_refused", "danger", `{"target":"nowhere"}`),
	))
	var runs atomic.Int32
	droid := spawnInteractionDroid(t, "confirm_callback", droids.NewMemoryStore(), providers,
		countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) {
			tool.Confirm = func(_ context.Context, _ droids.ToolContext, args dangerArgs) (*droids.Confirmation, error) {
				switch args.Target {
				case "dev":
					return nil, nil
				case "prod":
					return &droids.Confirmation{Detail: "Production has 3 live sessions.", ConfirmLabel: "Deploy"}, nil
				default:
					return nil, errors.New("unknown target nowhere")
				}
			}
		}))
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	pending := waitPending(t, droid, 1)
	want := droids.Question{Kind: droids.QuestionConfirm, Title: "Allow danger?", Detail: "Production has 3 live sessions.", ConfirmLabel: "Deploy"}
	if !reflectEqual(pending[0].Question, want) {
		t.Fatalf("pending = %+v; want only call_risky's confirmation", pending[0])
	}
	waitUntil(t, "the safe call ran", func() bool { return runs.Load() == 1 })
	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: yes()}); err != nil {
		t.Fatal(err)
	}
	settle(t, handle)
	results := providers.results()
	if runs.Load() != 2 || results["call_safe"] != "ran on dev" || results["call_risky"] != "ran on prod" || results["call_refused"] != "unknown target nowhere" {
		t.Fatalf("runs = %d, results = %v", runs.Load(), results)
	}
}

func TestSequentialCallsAfterAnAwaitingCallWaitForIt(t *testing.T) {
	providers := newInteractionProviders(callTools(
		toolCall("call_first", "danger", `{"target":"first"}`),
		toolCall("call_second", "after", `{"target":"second"}`),
	))
	var dangerRuns, afterRuns atomic.Int32
	droid := spawnInteractionDroid(t, "confirm_sequential", droids.NewMemoryStore(), providers,
		countingTool("danger", &dangerRuns, func(tool *droids.Tool[dangerArgs]) {
			tool.RequireConfirmation = true
			tool.Mode = droids.ModeSequential
		}),
		countingTool("after", &afterRuns, nil))
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	pending := waitPending(t, droid, 1)
	waitUntil(t, "the turn waits", func() bool { return activeStatus(t, droid) == droids.ExecutionWaiting })
	if afterRuns.Load() != 0 {
		t.Fatal("a later sequential call ran before the earlier call was approved")
	}
	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: yes()}); err != nil {
		t.Fatal(err)
	}
	settle(t, handle)
	if dangerRuns.Load() != 1 || afterRuns.Load() != 1 {
		t.Fatalf("runs = %d, %d; want each call once", dangerRuns.Load(), afterRuns.Load())
	}
}

func TestAWaitingTurnSurvivesARestartAndContinuesWhenAnswered(t *testing.T) {
	providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
	store := droids.NewMemoryStore()
	var runs atomic.Int32
	tool := countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true })
	first := spawnInteractionDroid(t, "confirm_restart", store, providers, tool)
	handle, err := first.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	waitPending(t, first, 1)
	waitUntil(t, "the turn waits", func() bool { return activeStatus(t, first) == droids.ExecutionWaiting })
	if err := first.Shutdown(t.Context()); err != nil {
		t.Fatal(err)
	}

	second := spawnInteractionDroid(t, "confirm_restart", store, providers, tool)
	if status := activeStatus(t, second); status != droids.ExecutionWaiting {
		t.Fatalf("restored status = %q, want waiting", status)
	}
	pending := waitPending(t, second, 1)
	if pending[0].Live || pending[0].ToolCallID == "" {
		t.Fatalf("restored interaction = %+v", pending[0])
	}
	resumed, err := second.Execution(t.Context(), handle.TurnID())
	if err != nil {
		t.Fatal(err)
	}
	if err := second.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: yes()}); err != nil {
		t.Fatal(err)
	}
	if outcome := settle(t, resumed); outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %+v", outcome)
	}
	if runs.Load() != 1 || providers.results()["call_1"] != "ran on prod" {
		t.Fatalf("runs = %d, results = %v", runs.Load(), providers.results())
	}
}

func TestPromotingAQueuedPromptDeclinesTheTurnsPendingQuestions(t *testing.T) {
	providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
	var runs atomic.Int32
	droid := spawnInteractionDroid(t, "confirm_promote", droids.NewMemoryStore(), providers,
		countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true }))
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	waitPending(t, droid, 1)
	waitUntil(t, "the turn waits", func() bool { return activeStatus(t, droid) == droids.ExecutionWaiting })
	queued, err := droid.Enqueue(t.Context(), textInput("use staging instead"), droids.QueueOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := droid.Promote(t.Context(), queued.Prompt.ID); err != nil {
		t.Fatal(err)
	}
	if outcome := settle(t, handle); outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %+v", outcome)
	}
	if runs.Load() != 0 || providers.results()["call_1"] != "Not run: the user sent a message instead of answering." {
		t.Fatalf("runs = %d, results = %v", runs.Load(), providers.results())
	}
	if got := lastUserText(providers.requestsSeen()[len(providers.requestsSeen())-1]); got != "use staging instead" {
		t.Fatalf("last user message = %q, want the promoted prompt", got)
	}
}

func TestSteeringDeclinesTheTurnsPendingQuestions(t *testing.T) {
	providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
	var runs atomic.Int32
	droid := spawnInteractionDroid(t, "confirm_steer", droids.NewMemoryStore(), providers,
		countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true }))
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	waitPending(t, droid, 1)
	waitUntil(t, "the turn waits", func() bool { return activeStatus(t, droid) == droids.ExecutionWaiting })
	if _, err := droid.Prompt(t.Context(), textInput("use staging instead"), droids.PromptOptions{Steer: true}); err != nil {
		t.Fatal(err)
	}
	if outcome := settle(t, handle); outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %+v", outcome)
	}
	if runs.Load() != 0 || providers.results()["call_1"] != "Not run: the user sent a message instead of answering." {
		t.Fatalf("runs = %d, results = %v", runs.Load(), providers.results())
	}
	if got := lastUserText(providers.requestsSeen()[len(providers.requestsSeen())-1]); got != "use staging instead" {
		t.Fatalf("last user message = %q, want the steering", got)
	}
	if pending, _ := droid.Interactions(t.Context()); len(pending) != 0 {
		t.Fatalf("pending after steering = %+v", pending)
	}
}

func TestAbortingAWaitingTurnCancelsItsQuestions(t *testing.T) {
	providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
	var runs atomic.Int32
	droid := spawnInteractionDroid(t, "confirm_abort", droids.NewMemoryStore(), providers,
		countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true }))
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	pending := waitPending(t, droid, 1)
	waitUntil(t, "the turn waits", func() bool { return activeStatus(t, droid) == droids.ExecutionWaiting })
	if err := droid.Abort(t.Context()); err != nil {
		t.Fatal(err)
	}
	if outcome := settle(t, handle); outcome.Status != droids.ExecutionAborted {
		t.Fatalf("outcome = %+v", outcome)
	}
	if remaining, _ := droid.Interactions(t.Context()); len(remaining) != 0 || runs.Load() != 0 {
		t.Fatalf("after abort: pending = %+v, runs = %d", remaining, runs.Load())
	}
	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: yes()}); !errors.Is(err, droids.ErrInteractionNotFound) {
		t.Fatalf("answering a cancelled question = %v", err)
	}
}

func TestAToolAsksALiveQuestionWhileItRuns(t *testing.T) {
	providers := newInteractionProviders(callTools(toolCall("call_1", "login", `{}`)))
	login := droids.MustTool(droids.Tool[struct{}]{Name: "login", Execute: func(ctx context.Context, _ droids.ToolContext, _ struct{}, _ droids.ToolUpdate) (droids.ToolResult, error) {
		settlement, err := droids.Ask(ctx, droids.Question{Kind: droids.QuestionInput, Title: "Paste the code"}, json.RawMessage(`{"server":"remote"}`))
		if err != nil {
			return droids.ToolResult{}, err
		}
		if settlement.Status != droids.InteractionAnswered {
			return droids.ToolText("no code: " + settlement.Reason), nil
		}
		return droids.ToolText("code " + *settlement.Answer.Value), nil
	}})
	droid := spawnInteractionDroid(t, "live_ask", droids.NewMemoryStore(), providers, login)
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	pending := waitPending(t, droid, 1)
	if got := pending[0]; !got.Live || got.ToolCallID == "" || got.TurnID != handle.TurnID() || string(got.Metadata) != `{"server":"remote"}` {
		t.Fatalf("live interaction = %+v", got)
	}
	if status := activeStatus(t, droid); status != droids.ExecutionRunning {
		t.Fatalf("status while a tool asks = %q, want running", status)
	}
	code := "1234"
	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Value: &code}); err != nil {
		t.Fatal(err)
	}
	settle(t, handle)
	if got := providers.results()["call_1"]; got != "code 1234" {
		t.Fatalf("result = %q", got)
	}
}

func TestALiveQuestionOutsideATurnEndsUnavailableAcrossARestart(t *testing.T) {
	store := droids.NewMemoryStore()
	providers := newInteractionProviders()
	first := spawnInteractionDroid(t, "live_restart", store, providers)
	asked := make(chan droids.Settlement, 1)
	go func() {
		settlement, _ := first.Ask(context.Background(), droids.Question{Kind: droids.QuestionConfirm, Title: "Install the plugin?"}, droids.AskOptions{})
		asked <- settlement
	}()
	pending := waitPending(t, first, 1)
	if pending[0].TurnID != "" || !pending[0].Live {
		t.Fatalf("question outside a turn = %+v", pending[0])
	}
	if err := first.Shutdown(t.Context()); err != nil {
		t.Fatal(err)
	}
	select {
	case settlement := <-asked:
		if settlement.Status != droids.InteractionUnavailable {
			t.Fatalf("settlement at shutdown = %+v", settlement)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Ask did not return at shutdown")
	}
	second := spawnInteractionDroid(t, "live_restart", store, providers)
	if remaining, err := second.Interactions(t.Context()); err != nil || len(remaining) != 0 {
		t.Fatalf("pending after restart = %+v, %v", remaining, err)
	}
}

func TestRespondChecksTheAnswerAgainstTheQuestion(t *testing.T) {
	droid := spawnInteractionDroid(t, "respond_validation", droids.NewMemoryStore(), newInteractionProviders())
	asked := make(chan droids.Settlement, 1)
	question := droids.Question{Kind: droids.QuestionSelect, Title: "Which branch?", Options: []droids.Option{{ID: "a", Label: "main", Value: "main"}, {ID: "b", Label: "dev", Value: "dev"}}}
	go func() {
		settlement, _ := droid.Ask(context.Background(), question, droids.AskOptions{})
		asked <- settlement
	}()
	pending := waitPending(t, droid, 1)
	text := "main"
	for name, answer := range map[string]droids.Answer{
		"unknown option": {OptionID: "c"},
		"wrong kind":     {Value: &text},
		"nothing":        {},
		"declined+value": {Declined: true, OptionID: "a"},
	} {
		if err := droid.Respond(t.Context(), pending[0].ID, answer); !errors.Is(err, droids.ErrInvalidInteraction) {
			t.Fatalf("%s: Respond = %v, want invalid", name, err)
		}
	}
	if err := droid.Respond(t.Context(), "interaction_00000000000000000000000000000000", droids.Answer{OptionID: "a"}); !errors.Is(err, droids.ErrInteractionNotFound) {
		t.Fatalf("unknown interaction = %v", err)
	}
	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{OptionID: "b"}); err != nil {
		t.Fatal(err)
	}
	if settlement := <-asked; settlement.Status != droids.InteractionAnswered || settlement.Answer.OptionID != "b" {
		t.Fatalf("settlement = %+v", settlement)
	}
}

func (p *interactionProviders) requestsSeen() []droids.Request {
	p.mu.Lock()
	defer p.mu.Unlock()
	return slices.Clone(p.requests)
}

func reflectEqual(a, b droids.Question) bool {
	left, _ := json.Marshal(a)
	right, _ := json.Marshal(b)
	return string(left) == string(right)
}

func TestABeforeToolHookDecidesBeforeTheToolsConfirmationAndCanAsk(t *testing.T) {
	providers := newInteractionProviders(callTools(
		toolCall("call_blocked", "danger", `{"target":"blocked"}`),
		toolCall("call_allowed", "danger", `{"target":"allowed"}`),
	))
	var runs atomic.Int32
	hook := func(ctx context.Context, _ droids.ToolContext, call droids.ToolCall) (droids.BeforeToolResult, error) {
		var args dangerArgs
		_ = json.Unmarshal(call.Arguments, &args)
		if args.Target == "blocked" {
			return droids.BeforeToolResult{Reject: true, Reason: "The plugin blocked it."}, nil
		}
		settlement, err := droids.Ask(ctx, droids.Question{Kind: droids.QuestionConfirm, Title: "Plugin: allow?"}, nil)
		if err != nil || settlement.Status != droids.InteractionAnswered || !*settlement.Answer.Confirmed {
			return droids.BeforeToolResult{Reject: true, Reason: "The plugin's question was declined."}, err
		}
		return droids.BeforeToolResult{}, nil
	}
	droid, err := droids.Spawn(t.Context(), "confirm_hook", droids.Config{
		Store: droids.NewMemoryStore(), Model: resolvedTestModel(providers, "test/read"), BeforeToolCall: hook,
		Tools: []droids.AnyTool{countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) {
			tool.RequireConfirmation = true
			tool.Mode = droids.ModeSequential
		})},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	// The blocked call never asks; the allowed call's hook asks live first.
	pending := waitPending(t, droid, 1)
	if !pending[0].Live || pending[0].Question.Title != "Plugin: allow?" {
		t.Fatalf("first question = %+v; want the hook's live question", pending[0])
	}
	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: yes()}); err != nil {
		t.Fatal(err)
	}
	// Then the tool's own confirmation.
	waitUntil(t, "the tool's confirmation is asked", func() bool {
		pending, _ = droid.Interactions(t.Context())
		return len(pending) == 1 && !pending[0].Live
	})
	if pending[0].Question.Title != "Allow danger?" {
		t.Fatalf("second question = %+v", pending[0])
	}
	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: yes()}); err != nil {
		t.Fatal(err)
	}
	settle(t, handle)
	results := providers.results()
	if runs.Load() != 1 || results["call_blocked"] != "The plugin blocked it." || results["call_allowed"] != "ran on allowed" {
		t.Fatalf("runs = %d, results = %v", runs.Load(), results)
	}
}

func TestInteractionEventsCarryTheQuestionAndItsSettlement(t *testing.T) {
	providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
	var runs atomic.Int32
	droid := spawnInteractionDroid(t, "interaction_events", droids.NewMemoryStore(), providers,
		countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true }))
	subscription, err := droid.Subscribe(t.Context(), droids.SubscribeOptions{Buffer: 256})
	if err != nil {
		t.Fatal(err)
	}
	defer subscription.Close()
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	pending := waitPending(t, droid, 1)
	if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: no()}); err != nil {
		t.Fatal(err)
	}
	settle(t, handle)
	var requested *droids.InteractionRequested
	var settled *droids.InteractionSettled
	timeout := time.After(5 * time.Second)
	for requested == nil || settled == nil {
		select {
		case envelope := <-subscription.Events():
			switch event := envelope.Event.(type) {
			case droids.InteractionRequested:
				requested = &event
			case droids.InteractionSettled:
				settled = &event
			}
		case <-timeout:
			t.Fatal("interaction events did not arrive")
		}
	}
	if requested.Interaction.ID != pending[0].ID || requested.Interaction.Question.Title != "Allow danger?" || requested.Interaction.TurnID != handle.TurnID() {
		t.Fatalf("requested = %+v", requested.Interaction)
	}
	if settled.ID != pending[0].ID || settled.TurnID != handle.TurnID() || settled.ToolCallID != pending[0].ToolCallID ||
		settled.Settlement.Status != droids.InteractionAnswered || *settled.Settlement.Answer.Confirmed {
		t.Fatalf("settled = %+v", settled)
	}
}

func TestShuttingDownEndsTheWaitForAWaitingTurn(t *testing.T) {
	providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
	var runs atomic.Int32
	droid := spawnInteractionDroid(t, "confirm_shutdown", droids.NewMemoryStore(), providers,
		countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true }))
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	waitUntil(t, "the turn waits", func() bool { return activeStatus(t, droid) == droids.ExecutionWaiting })
	if err := droid.Shutdown(t.Context()); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if !errors.Is(err, droids.ErrClosed) || outcome.Status != droids.ExecutionWaiting {
		t.Fatalf("Wait after shutdown = %+v, %v; want the waiting state and ErrClosed", outcome, err)
	}
}

func TestAnAnsweredCallUnderANewPolicyIsCheckedAgainWithoutAskingAgain(t *testing.T) {
	for name, reject := range map[string]bool{"allowed": false, "rejected": true} {
		t.Run(name, func(t *testing.T) {
			providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
			var runs, hooks atomic.Int32
			var policy atomic.Value
			policy.Store("policy_one")
			var rejecting atomic.Bool
			droid, err := droids.Spawn(t.Context(), droids.ConversationID("policy_"+name), droids.Config{
				Store: droids.NewMemoryStore(), Model: resolvedTestModel(providers, "test/read"),
				Tools:                  []droids.AnyTool{countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true })},
				BeforeToolCallIdentity: func() string { return policy.Load().(string) },
				BeforeToolCall: func(_ context.Context, call droids.ToolContext, _ droids.ToolCall) (droids.BeforeToolResult, error) {
					hooks.Add(1)
					if call.BeforeHookIdentity != policy.Load().(string) {
						t.Errorf("hook ran under %q, want the current policy", call.BeforeHookIdentity)
					}
					return droids.BeforeToolResult{Reject: rejecting.Load(), Reason: "the new policy refuses"}, nil
				},
			})
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { _ = droid.Close() })
			handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
			if err != nil {
				t.Fatal(err)
			}
			pending := waitPending(t, droid, 1)
			// The policy changes while the person decides.
			policy.Store("policy_two")
			rejecting.Store(reject)
			if err := droid.Respond(t.Context(), pending[0].ID, droids.Answer{Confirmed: yes()}); err != nil {
				t.Fatal(err)
			}
			if outcome := settle(t, handle); outcome.Status != droids.ExecutionCompleted {
				t.Fatalf("outcome = %+v", outcome)
			}
			want, wantRuns := "ran on prod", int32(1)
			if reject {
				want, wantRuns = "the new policy refuses", 0
			}
			interactions, err := droid.Interactions(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			if hooks.Load() != 2 || runs.Load() != wantRuns || providers.results()["call_1"] != want || len(interactions) != 0 {
				t.Fatalf("hooks = %d, runs = %d, results = %v, pending = %v; want 2 hooks, %d runs, %q, none pending",
					hooks.Load(), runs.Load(), providers.results(), interactions, wantRuns, want)
			}
		})
	}
}

// A stored call that has not run may carry only an answer droids recorded,
// since a call with an answer runs without asking.
func TestAForgedAnswerOnACallThatHasNotRunIsRefused(t *testing.T) {
	cases := map[string]func(tool map[string]json.RawMessage){
		"a refusal recorded as ready": func(tool map[string]json.RawMessage) {
			tool["phase"] = json.RawMessage(`"ready"`)
			tool["settlement"] = json.RawMessage(`{"status":"declined","reason":"the user declined"}`)
		},
		"an approval without its question": func(tool map[string]json.RawMessage) {
			tool["phase"] = json.RawMessage(`"before_hook"`)
			delete(tool, "interaction_id")
			tool["settlement"] = json.RawMessage(`{"status":"answered","answer":{"confirmed":true}}`)
		},
		"an approval that also declines": func(tool map[string]json.RawMessage) {
			tool["phase"] = json.RawMessage(`"ready"`)
			tool["settlement"] = json.RawMessage(`{"status":"answered","answer":{"declined":true,"confirmed":true}}`)
		},
		"a decline recorded as an answer": func(tool map[string]json.RawMessage) {
			tool["phase"] = json.RawMessage(`"ready"`)
			tool["settlement"] = json.RawMessage(`{"status":"answered","answer":{"declined":true}}`)
		},
		"an approval carrying another answer": func(tool map[string]json.RawMessage) {
			tool["phase"] = json.RawMessage(`"ready"`)
			tool["settlement"] = json.RawMessage(`{"status":"answered","answer":{"confirmed":true,"value":"yes"}}`)
		},
		"an approval of another kind": func(tool map[string]json.RawMessage) {
			tool["phase"] = json.RawMessage(`"ready"`)
			tool["settlement"] = json.RawMessage(`{"status":"answered","answer":{"value":"yes"}}`)
		},
	}
	for name, forge := range cases {
		t.Run(name, func(t *testing.T) {
			store := droids.NewMemoryStore()
			providers := newInteractionProviders(callTools(toolCall("call_1", "danger", `{"target":"prod"}`)))
			var runs atomic.Int32
			tool := countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true })
			droid := spawnInteractionDroid(t, "confirm_forged", store, providers, tool)
			if _, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{}); err != nil {
				t.Fatal(err)
			}
			pending := waitPending(t, droid, 1)
			if err := droid.Shutdown(t.Context()); err != nil {
				t.Fatal(err)
			}

			record, err := store.Record(t.Context(), "runtime", "current")
			if err != nil {
				t.Fatal(err)
			}
			var runtime map[string]json.RawMessage
			var tools map[string]map[string]json.RawMessage
			if err := json.Unmarshal(record.Payload, &runtime); err != nil {
				t.Fatal(err)
			}
			if err := json.Unmarshal(runtime["tools"], &tools); err != nil {
				t.Fatal(err)
			}
			call := tools[string(pending[0].ToolCallID)]
			if call == nil {
				t.Fatalf("no stored call %s in %v", pending[0].ToolCallID, tools)
			}
			forge(call)
			// As if droids had settled the question and the process then
			// stopped.
			delete(runtime, "interactions")
			runtime["status"] = json.RawMessage(`"interrupted"`)
			if runtime["tools"], err = json.Marshal(tools); err != nil {
				t.Fatal(err)
			}
			payload, err := json.Marshal(runtime)
			if err != nil {
				t.Fatal(err)
			}
			state, err := store.State(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			if _, err := store.Commit(t.Context(), droids.CommitRequest{ExpectedRevision: state.Revision, Mutations: []droids.EncodedMutation{{
				Operation: droids.MutationPut, RecordKind: record.Kind, RecordID: record.ID, Scope: record.Scope, Version: record.Version, Payload: payload,
			}}}); err != nil {
				t.Fatal(err)
			}
			if reopened, err := droids.Spawn(t.Context(), "confirm_forged", droids.Config{Store: store, Model: resolvedTestModel(providers, "test/read"), Tools: []droids.AnyTool{tool}}); err == nil {
				_ = reopened.Close()
				t.Fatal("Spawn accepted the forged answer")
			}
			if runs.Load() != 0 {
				t.Fatalf("runs = %d", runs.Load())
			}
		})
	}
}

func TestScopedSteeringDeclinesOnlyTheShownRequest(t *testing.T) {
	providers := newInteractionProviders(callTools(
		toolCall("call_shown", "danger", `{"target":"prod"}`),
		toolCall("call_other", "danger", `{"target":"dev"}`),
	))
	store := &failSteeringStore{Store: droids.NewMemoryStore()}
	var runs atomic.Int32
	droid := spawnInteractionDroid(t, "scoped_steering", store, providers,
		countingTool("danger", &runs, func(tool *droids.Tool[dangerArgs]) { tool.RequireConfirmation = true }))
	handle, err := droid.Prompt(t.Context(), textInput("go"), droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	pending := waitPending(t, droid, 2)
	shown, other := pending[0], pending[1]
	queued, err := droid.Enqueue(t.Context(), textInput("ordinary follow-up"), droids.QueueOptions{})
	if err != nil {
		t.Fatal(err)
	}
	options := droids.PromptOptions{Steer: true, SteerInteraction: shown.ID}
	store.failNext.Store(true)
	if _, err := droid.Prompt(t.Context(), textInput("yes, change direction"), options); err == nil {
		t.Fatal("failure must not admit steering")
	}
	waitPending(t, droid, 2)
	if got, err := droid.Prompt(t.Context(), textInput("yes, change direction"), options); err != nil || got.TurnID() != handle.TurnID() {
		t.Fatalf("scoped steering = %v, %v", got, err)
	}
	if _, err := droid.Prompt(t.Context(), textInput("not admitted by scoped steering"), options); !errors.Is(err, droids.ErrInteractionNotFound) {
		t.Fatalf("stale steering = %v", err)
	}
	if remaining := waitPending(t, droid, 1); remaining[0].ID != other.ID {
		t.Fatalf("surviving request = %v, want %s", remaining, other.ID)
	}
	if queue, err := droid.Queue(t.Context()); err != nil || len(queue.Prompts) != 1 || queue.Prompts[0].ID != queued.Prompt.ID {
		t.Fatalf("queue = %+v, %v", queue, err)
	}
	if err := droid.Respond(t.Context(), other.ID, droids.Answer{Confirmed: yes()}); err != nil {
		t.Fatal(err)
	}
	settle(t, handle)
	results := providers.results()
	if runs.Load() != 1 || results["call_shown"] != "Not run: the user sent a message instead of answering." || results["call_other"] != "ran on dev" {
		t.Fatalf("runs = %d, results = %v", runs.Load(), results)
	}
	sent := 0
	for _, request := range providers.requestsSeen() {
		if lastUserText(request) == "yes, change direction" {
			sent++
		}
	}
	if sent != 1 {
		t.Fatalf("steering seen %d times, want exactly one", sent)
	}
}

type failSteeringStore struct {
	droids.Store
	failNext atomic.Bool
}

func (s *failSteeringStore) Commit(ctx context.Context, request droids.CommitRequest) (droids.CommitResult, error) {
	for _, event := range request.Events {
		if event.Kind == "steering.accepted" && s.failNext.CompareAndSwap(true, false) {
			return droids.CommitResult{}, errors.New("simulated steering persistence failure")
		}
	}
	return s.Store.Commit(ctx, request)
}

func TestStartingAMessageDeclinesOnlyItsStandaloneRequest(t *testing.T) {
	droid := spawnInteractionDroid(t, "standalone_steering", droids.NewMemoryStore(), newInteractionProviders())
	ask := func(title string) <-chan droids.Settlement {
		done := make(chan droids.Settlement, 1)
		go func() {
			settlement, _ := droid.Ask(t.Context(), droids.Question{Kind: droids.QuestionConfirm, Title: title}, droids.AskOptions{})
			done <- settlement
		}()
		return done
	}
	shown := ask("Shown")
	id := waitPending(t, droid, 1)[0].ID
	other := ask("Other")
	remaining := waitPending(t, droid, 2)[1].ID
	handle, err := droid.Prompt(t.Context(), textInput("new direction"), droids.PromptOptions{DeclineInteraction: id})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case result := <-shown:
		if result.Status != droids.InteractionDeclined {
			t.Fatalf("shown = %+v", result)
		}
	case <-time.After(time.Second):
		t.Fatal("shown request did not settle")
	}
	if pending := waitPending(t, droid, 1); pending[0].ID != remaining {
		t.Fatalf("pending = %v", pending)
	}
	if err := droid.Respond(t.Context(), remaining, droids.Answer{Confirmed: yes()}); err != nil {
		t.Fatal(err)
	}
	select {
	case result := <-other:
		if result.Status != droids.InteractionAnswered {
			t.Fatalf("other = %+v", result)
		}
	case <-time.After(time.Second):
		t.Fatal("explicit answer did not settle")
	}
	settle(t, handle)
}
