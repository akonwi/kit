package session_test

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/codingtools"
	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
)

const reloadToolSuccessText = "Reloaded this session's configuration. The next model request uses the reloaded system prompt and tools. Plugins restart in the background, and their tools return once they're ready."

// TestReloadSessionToolAppliesWithinTurnForNextRequest calls reload_session
// from a turn, followed in the same response by a tool of the configuration
// being replaced. The call completes without waiting on its own turn, the
// rest of the response runs on the captured configuration, and the turn's
// next provider request observes the replacement prompt and tools.
func TestReloadSessionToolAppliesWithinTurnForNextRequest(t *testing.T) {
	fixture := newReloadToolFixture(t, &generationBundleBuilder{delegate: staticRuntimeBundleBuilder("system")})
	fixture.providers.script = func(call int, _ droids.Request) droids.AssistantMessage {
		switch call {
		case 2:
			return reloadToolCalls(
				droids.ToolCall{ID: "call_reload", Name: session.ReloadSessionToolName, Arguments: []byte(`{}`)},
				droids.ToolCall{ID: "call_probe", Name: "probe_generation_1", Arguments: []byte(`{}`)},
			)
		default:
			return reloadToolText(fmt.Sprintf("reply %d", call))
		}
	}
	if _, err := fixture.manager.RunPrompt(t.Context(), fixture.record.ID, "first"); err != nil {
		t.Fatal(err)
	}
	before, err := fixture.manager.Snapshot(t.Context(), fixture.record.ID)
	if err != nil {
		t.Fatal(err)
	}
	result := fixture.runPrompt(t, "configure and reload")
	if result.Status != session.RunStatusCompleted || result.Text != "reply 3" {
		t.Fatalf("turn calling reload_session = %+v", result)
	}

	requests := fixture.providers.recorded()
	if len(requests) != 3 {
		t.Fatalf("provider requests = %d, want 3", len(requests))
	}
	for index, want := range []struct {
		generation string
		probes     []string
	}{{"configuration generation 1", []string{"probe_generation_1"}}, {"configuration generation 1", []string{"probe_generation_1"}}, {"configuration generation 2", []string{"probe_generation_2"}}} {
		request := requests[index]
		if generations := promptGenerations(request.SystemPrompt); !reflectStringsEqual(generations, []string{want.generation}) {
			t.Fatalf("request %d system prompt generations = %#v, want %q", index+1, generations, want.generation)
		}
		if probes := probeToolNames(request.Tools); !reflectStringsEqual(probes, want.probes) {
			t.Fatalf("request %d probe tools = %#v, want %#v", index+1, probes, want.probes)
		}
		if !hasToolSchema(request.Tools, session.ReloadSessionToolName) {
			t.Fatalf("request %d tools lack %s", index+1, session.ReloadSessionToolName)
		}
	}
	results := toolResults(requests[2])
	want := []toolResultSummary{
		{name: session.ReloadSessionToolName, text: reloadToolSuccessText},
		{name: "probe_generation_1", text: "ran generation 1"},
	}
	if !equalToolResults(results, want) {
		t.Fatalf("tool results = %#v, want %#v", results, want)
	}
	if builds := fixture.builder.count(); builds != 2 {
		t.Fatalf("bundle builds = %d, want 2", builds)
	}

	after, err := fixture.manager.Snapshot(t.Context(), fixture.record.ID)
	if err != nil {
		t.Fatal(err)
	}
	// A turn starts a new event stream in this harness whether or not it
	// reloads, so only history is compared across it; the reload's own
	// stream preservation is ReloadSession's, covered in reload_test.go.
	if ids := transcriptIDs(after); len(ids) <= len(transcriptIDs(before)) || !reflectStringsEqual(ids[:len(transcriptIDs(before))], transcriptIDs(before)) {
		t.Fatalf("history across reload_session: before=%#v after=%#v", transcriptIDs(before), ids)
	}

	// The reloaded runtime serves the next turn as well.
	fixture.providers.script = func(call int, _ droids.Request) droids.AssistantMessage {
		return reloadToolText(fmt.Sprintf("reply %d", call))
	}
	if result := fixture.runPrompt(t, "after"); result.Status != session.RunStatusCompleted || result.Text != "reply 4" {
		t.Fatalf("turn after reload_session = %+v", result)
	}
	if generations := promptGenerations(fixture.providers.recorded()[3].SystemPrompt); !reflectStringsEqual(generations, []string{"configuration generation 2"}) {
		t.Fatalf("next turn system prompt generations = %#v", generations)
	}
}

// TestReloadSessionToolFailureKeepsConfiguration fails reload_session while
// building and while applying its replacement. Each failure is the tool's
// result, and the turn continues on the configuration it had.
func TestReloadSessionToolFailureKeepsConfiguration(t *testing.T) {
	for _, test := range []struct {
		name    string
		builder *generationBundleBuilder
		text    func(sessionID string) string
	}{
		{
			name:    "build",
			builder: &generationBundleBuilder{delegate: staticRuntimeBundleBuilder("system"), failAt: 2},
			text: func(sessionID string) string {
				return fmt.Sprintf("Error: the reload didn't apply. The previous configuration stays active. build replacement runtime bundle for session %q: simulated bundle failure", sessionID)
			},
		},
		{
			name:    "apply",
			builder: &generationBundleBuilder{delegate: staticRuntimeBundleBuilder("system"), duplicateAt: 2},
			text: func(sessionID string) string {
				return fmt.Sprintf("Error: the reload didn't apply. The previous configuration stays active. apply replacement runtime bundle for session %q: droids: duplicate tool name \"probe_generation_2\"", sessionID)
			},
		},
	} {
		t.Run(test.name, func(t *testing.T) {
			fixture := newReloadToolFixture(t, test.builder)
			fixture.providers.script = func(call int, _ droids.Request) droids.AssistantMessage {
				if call == 1 {
					return reloadToolCalls(droids.ToolCall{ID: "call_reload", Name: session.ReloadSessionToolName, Arguments: []byte(`{}`)})
				}
				return reloadToolText("done")
			}
			before, err := fixture.manager.Snapshot(t.Context(), fixture.record.ID)
			if err != nil {
				t.Fatal(err)
			}
			if result := fixture.runPrompt(t, "reload"); result.Status != session.RunStatusCompleted || result.Text != "done" {
				t.Fatalf("turn after failed reload_session = %+v", result)
			}
			requests := fixture.providers.recorded()
			if len(requests) != 2 {
				t.Fatalf("provider requests = %d, want 2", len(requests))
			}
			if generations := promptGenerations(requests[1].SystemPrompt); requests[1].SystemPrompt != requests[0].SystemPrompt || !reflectStringsEqual(generations, []string{"configuration generation 1"}) {
				t.Fatalf("system prompt after failed reload has generations %#v and changed: %v", generations, requests[1].SystemPrompt != requests[0].SystemPrompt)
			}
			if probes := probeToolNames(requests[1].Tools); !reflectStringsEqual(probes, []string{"probe_generation_1"}) {
				t.Fatalf("probe tools after failed reload = %#v", probes)
			}
			want := []toolResultSummary{{name: session.ReloadSessionToolName, text: test.text(fixture.record.ID), isError: true}}
			if results := toolResults(requests[1]); !equalToolResults(results, want) {
				t.Fatalf("tool results = %#v, want %#v", results, want)
			}
			after, err := fixture.manager.Snapshot(t.Context(), fixture.record.ID)
			if err != nil {
				t.Fatal(err)
			}
			if ids := transcriptIDs(after); len(ids) <= len(transcriptIDs(before)) || !reflectStringsEqual(ids[:len(transcriptIDs(before))], transcriptIDs(before)) {
				t.Fatalf("history across failed reload: before=%#v after=%#v", transcriptIDs(before), ids)
			}
		})
	}
}

// TestReloadSessionToolReportsBusyWithoutWaiting calls reload_session while
// another reload of the session is in progress. The tool reports it at once
// instead of waiting for the other transition, and the turn carries on.
func TestReloadSessionToolReportsBusyWithoutWaiting(t *testing.T) {
	builder := &generationBundleBuilder{
		delegate: staticRuntimeBundleBuilder("system"),
		blockAt:  2, blockStarted: make(chan struct{}), release: make(chan struct{}),
	}
	fixture := newReloadToolFixture(t, builder)
	var releaseOnce sync.Once
	release := func() { releaseOnce.Do(func() { close(builder.release) }) }
	// Registered after the fixture, so it runs before the manager closes.
	t.Cleanup(release)
	reloadDone := make(chan error, 1)
	go func() {
		_, err := fixture.manager.ReloadSession(context.Background(), fixture.record.ID)
		reloadDone <- err
	}()
	waitForSignal(t, builder.blockStarted, "concurrent reload to start building")

	fixture.providers.script = func(call int, _ droids.Request) droids.AssistantMessage {
		if call == 1 {
			return reloadToolCalls(droids.ToolCall{ID: "call_reload", Name: session.ReloadSessionToolName, Arguments: []byte(`{}`)})
		}
		return reloadToolText("done")
	}
	turnDone := make(chan session.PromptResult, 1)
	go func() {
		result, err := fixture.manager.RunPrompt(context.Background(), fixture.record.ID, "reload")
		if err != nil {
			result.ErrorMessage = err.Error()
		}
		turnDone <- result
	}()
	// The turn's second request carries the tool's result while the other
	// reload still holds the session's transition.
	request := fixture.providers.waitFor(t, 2)
	want := []toolResultSummary{{
		name:    session.ReloadSessionToolName,
		text:    "Error: another change to this session is in progress, so the reload didn't apply. The previous configuration stays active. Try again once it finishes.",
		isError: true,
	}}
	if results := toolResults(request); !equalToolResults(results, want) {
		t.Fatalf("tool results = %#v, want %#v", results, want)
	}
	if generations := promptGenerations(request.SystemPrompt); !reflectStringsEqual(generations, []string{"configuration generation 1"}) {
		t.Fatalf("system prompt generations while reload is busy = %#v", generations)
	}

	release()
	select {
	case err := <-reloadDone:
		if err != nil {
			t.Fatalf("concurrent ReloadSession() error = %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("concurrent reload did not finish after its build was released")
	}
	select {
	case result := <-turnDone:
		if result.Status != session.RunStatusCompleted || result.Text != "done" {
			t.Fatalf("turn after busy reload_session = %+v", result)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("turn did not finish after the concurrent reload released")
	}
	if builds := builder.count(); builds != 2 {
		t.Fatalf("bundle builds = %d, want 2", builds)
	}
}

// TestShutdownEndsReloadSessionToolInProgress shuts the manager down while
// reload_session is building its replacement inside a turn. Shutdown stops
// the turn, which ends the reload. The reload's wait for the runtime lock,
// which shutdown holds while it stops the turn, is covered by
// TestLockRuntimeContextGivesUpWhenContextEnds.
func TestShutdownEndsReloadSessionToolInProgress(t *testing.T) {
	builder := &generationBundleBuilder{
		delegate: staticRuntimeBundleBuilder("system"),
		blockAt:  2, blockStarted: make(chan struct{}), release: make(chan struct{}),
	}
	fixture := newReloadToolFixture(t, builder)
	// Registered after the fixture, so it runs before the manager closes.
	t.Cleanup(func() { close(builder.release) })
	fixture.providers.script = func(call int, _ droids.Request) droids.AssistantMessage {
		if call == 1 {
			return reloadToolCalls(droids.ToolCall{ID: "call_reload", Name: session.ReloadSessionToolName, Arguments: []byte(`{}`)})
		}
		return reloadToolText("done")
	}
	turnDone := make(chan error, 1)
	go func() {
		_, err := fixture.manager.RunPrompt(context.Background(), fixture.record.ID, "reload")
		turnDone <- err
	}()
	waitForSignal(t, builder.blockStarted, "reload_session to start building")

	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	if err := fixture.manager.Shutdown(ctx); err != nil {
		t.Fatalf("Shutdown() during reload_session = %v", err)
	}
	select {
	case <-turnDone:
	case <-time.After(10 * time.Second):
		t.Fatal("turn calling reload_session did not end after shutdown")
	}
	if requests := fixture.providers.recorded(); len(requests) != 1 {
		t.Fatalf("provider requests = %d, want only the one that called reload_session", len(requests))
	}
}

type reloadToolFixture struct {
	manager   *session.Manager
	record    session.SessionRecord
	providers *reloadToolProviders
	builder   *generationBundleBuilder
}

func newReloadToolFixture(t *testing.T, builder *generationBundleBuilder) reloadToolFixture {
	t.Helper()
	base := t.TempDir()
	store, err := storage.Open(t.Context(), filepath.Join(base, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	providers := &reloadToolProviders{requested: make(chan struct{}, 1)}
	manager, err := session.NewManager(store, providers, builder, session.WithDroidStoreDirectory(filepath.Join(base, "droids")))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)
	record, err := manager.Create(t.Context(), session.CreateInput{CWD: base, Model: "test/echo", Temporary: true})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := manager.Snapshot(t.Context(), record.ID); err != nil {
		t.Fatal(err)
	}
	return reloadToolFixture{manager: manager, record: record, providers: providers, builder: builder}
}

// runPrompt runs one turn, failing the test if it doesn't settle, which would
// mean the tool waited on the turn that called it.
func (f reloadToolFixture) runPrompt(t *testing.T, prompt string) session.PromptResult {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	result, err := f.manager.RunPrompt(ctx, f.record.ID, prompt)
	if err != nil {
		t.Fatalf("RunPrompt(%q) error = %v", prompt, err)
	}
	return result
}

// generationBundleBuilder numbers each build: its core prompt ends with
// "configuration generation N" and it adds a probe_generation_N tool that
// reports the generation it was built in.
type generationBundleBuilder struct {
	mu           sync.Mutex
	builds       int
	delegate     session.RuntimeBundleBuilder
	failAt       int
	duplicateAt  int
	blockAt      int
	blockStarted chan struct{}
	release      chan struct{}
}

func (b *generationBundleBuilder) Build(ctx context.Context, record session.SessionRecord, currentCWD codingtools.CWDProvider) (session.RuntimeBundle, error) {
	b.mu.Lock()
	b.builds++
	build := b.builds
	b.mu.Unlock()
	if build == b.blockAt {
		close(b.blockStarted)
		select {
		case <-b.release:
		case <-ctx.Done():
			return session.RuntimeBundle{}, ctx.Err()
		}
	}
	if build == b.failAt {
		return session.RuntimeBundle{}, errors.New("simulated bundle failure")
	}
	bundle, err := b.delegate.Build(ctx, record, currentCWD)
	if err != nil {
		return session.RuntimeBundle{}, err
	}
	bundle.Prompt.Prompt += fmt.Sprintf("\n\nconfiguration generation %d", build)
	probe := generationProbeTool(build)
	bundle.Tools = append(bundle.Tools, probe)
	if build == b.duplicateAt {
		bundle.Tools = append(bundle.Tools, probe)
	}
	return bundle, nil
}

func (b *generationBundleBuilder) count() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.builds
}

func generationProbeTool(generation int) droids.AnyTool {
	return droids.MustTool(droids.Tool[struct{}]{
		Name:        fmt.Sprintf("probe_generation_%d", generation),
		Description: "Report the configuration generation this tool belongs to.",
		Parameters:  map[string]any{"type": "object", "additionalProperties": false, "properties": map[string]any{}},
		Execute: func(context.Context, droids.ToolContext, struct{}, droids.ToolUpdate) (droids.ToolResult, error) {
			return droids.ToolResult{Content: []droids.ResultContent{droids.TextContent{Text: fmt.Sprintf("ran generation %d", generation)}}}, nil
		},
	})
}

// reloadToolProviders answers each request with script's message for the
// request's 1-based number and records the requests.
type reloadToolProviders struct {
	mu        sync.Mutex
	requests  []droids.Request
	script    func(int, droids.Request) droids.AssistantMessage
	requested chan struct{}
}

func (p *reloadToolProviders) ID() string             { return "test" }
func (p *reloadToolProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *reloadToolProviders) Model(id string) (droids.Model, bool) {
	return p.model(), id == "echo" || id == "test/echo"
}
func (p *reloadToolProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, fmt.Errorf("unknown model %q", id)
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (*reloadToolProviders) RefreshModels(context.Context) error { return nil }
func (*reloadToolProviders) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}
func (p *reloadToolProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	p.mu.Lock()
	p.requests = append(p.requests, request)
	call := len(p.requests)
	script := p.script
	p.mu.Unlock()
	select {
	case p.requested <- struct{}{}:
	default:
	}
	message := reloadToolText("done")
	if script != nil {
		message = script(call, request)
	}
	return &authorityStream{message: message}
}
func (*reloadToolProviders) model() droids.Model {
	return droids.Model{ID: "echo", Provider: "test", API: droids.ModelAPIOpenAIResponses, ContextWindow: 128_000, MaxOutputTokens: 8_192}
}

func (p *reloadToolProviders) recorded() []droids.Request {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]droids.Request(nil), p.requests...)
}

// waitFor returns the provider's request number call once it arrives.
func (p *reloadToolProviders) waitFor(t *testing.T, call int) droids.Request {
	t.Helper()
	deadline := time.NewTimer(10 * time.Second)
	defer deadline.Stop()
	for {
		if requests := p.recorded(); len(requests) >= call {
			return requests[call-1]
		}
		select {
		case <-p.requested:
		case <-deadline.C:
			t.Fatalf("provider request %d did not arrive; got %d", call, len(p.recorded()))
		}
	}
}

func waitForSignal(t *testing.T, signal <-chan struct{}, what string) {
	t.Helper()
	select {
	case <-signal:
	case <-time.After(10 * time.Second):
		t.Fatalf("timed out waiting for %s", what)
	}
}

func reloadToolCalls(calls ...droids.ToolCall) droids.AssistantMessage {
	content := make([]droids.AssistantContent, 0, len(calls))
	for _, call := range calls {
		content = append(content, call)
	}
	return droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonToolUse, Content: content}
}

func reloadToolText(text string) droids.AssistantMessage {
	return droids.AssistantMessage{
		Provider: "test", Model: "echo", StopReason: droids.StopReasonStop,
		Content: []droids.AssistantContent{droids.TextContent{Text: text}},
	}
}

type toolResultSummary struct {
	name    string
	text    string
	isError bool
}

// toolResults summarizes the tool results request carries, in order.
func toolResults(request droids.Request) []toolResultSummary {
	var results []toolResultSummary
	for _, message := range request.Messages {
		result, ok := message.(droids.ToolResultMessage)
		if !ok {
			continue
		}
		var text strings.Builder
		for _, content := range result.Content {
			if value, ok := content.(droids.TextContent); ok {
				text.WriteString(value.Text)
			}
		}
		results = append(results, toolResultSummary{name: result.ToolName, text: text.String(), isError: result.IsError})
	}
	return results
}

func equalToolResults(left, right []toolResultSummary) bool {
	if len(left) != len(right) {
		return false
	}
	for index := range left {
		if left[index] != right[index] {
			return false
		}
	}
	return true
}

func probeToolNames(tools []droids.ToolSchema) []string {
	var names []string
	for _, tool := range tools {
		if strings.HasPrefix(tool.Name, "probe_generation_") {
			names = append(names, tool.Name)
		}
	}
	return names
}

func hasToolSchema(tools []droids.ToolSchema, name string) bool {
	for _, tool := range tools {
		if tool.Name == name {
			return true
		}
	}
	return false
}

var promptGenerationPattern = regexp.MustCompile(`configuration generation \d+`)

// promptGenerations returns the generation markers in a system prompt.
func promptGenerations(prompt string) []string {
	return promptGenerationPattern.FindAllString(prompt, -1)
}
