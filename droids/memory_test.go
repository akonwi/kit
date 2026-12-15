package droids_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/sqlitestore"
)

const memorySentinel = "SENTINEL-7f3a"

// memoryFixtureOutput is a long tool output with the sentinel in its middle,
// so reading it back exactly takes several offset reads.
var memoryFixtureOutput = strings.Repeat("alpha beta gamma delta ", 600) + "the build failed with " + memorySentinel + " in pkg/ünïcode" + strings.Repeat(" epsilon zeta eta theta", 900)

type memoryStep func(droids.Request) droids.AssistantMessage

// memoryProviders answers each model request with the next scripted step,
// and compaction summary requests with a summary that omits tool output.
type memoryProviders struct {
	mu        sync.Mutex
	steps     []memoryStep
	requests  []droids.Request
	summaries []droids.Request
}

func (p *memoryProviders) script(steps ...memoryStep) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.steps = append(p.steps, steps...)
}

func (p *memoryProviders) modelRequests() []droids.Request {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]droids.Request(nil), p.requests...)
}

func (p *memoryProviders) ID() string             { return "test" }
func (p *memoryProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *memoryProviders) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}
func (p *memoryProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, errors.New("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (p *memoryProviders) Model(id string) (droids.Model, bool) {
	return p.model(), id == "test/memory" || id == "memory"
}
func (p *memoryProviders) RefreshModels(context.Context) error { return nil }
func (p *memoryProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	if strings.Contains(request.SystemPrompt, "Summarize the supplied conversation") {
		p.mu.Lock()
		p.summaries = append(p.summaries, request)
		p.mu.Unlock()
		return sdkStaticStream(droids.AssistantMessage{
			Provider: "test", Model: "memory", StopReason: droids.StopReasonStop,
			Content: []droids.AssistantContent{droids.TextContent{Text: "A fixture was loaded; its output is omitted."}},
		})
	}
	p.mu.Lock()
	p.requests = append(p.requests, request)
	var step memoryStep
	if len(p.steps) > 0 {
		step, p.steps = p.steps[0], p.steps[1:]
	}
	p.mu.Unlock()
	if step == nil {
		return sdkStaticStream(memoryReply("done"))
	}
	return sdkStaticStream(step(request))
}
func (*memoryProviders) model() droids.Model {
	return droids.Model{ID: "memory", Provider: "test", API: droids.ModelAPIOpenAIResponses, ContextWindow: 128_000, MaxOutputTokens: 8_192}
}

func memoryReply(text string) droids.AssistantMessage {
	return droids.AssistantMessage{
		Provider: "test", Model: "memory", StopReason: droids.StopReasonStop,
		Content: []droids.AssistantContent{droids.TextContent{Text: text}},
	}
}

func memoryCalls(calls ...droids.ToolCall) memoryStep {
	return func(droids.Request) droids.AssistantMessage {
		content := make([]droids.AssistantContent, 0, len(calls))
		for _, call := range calls {
			content = append(content, call)
		}
		return droids.AssistantMessage{Provider: "test", Model: "memory", StopReason: droids.StopReasonToolUse, Content: content}
	}
}

func memoryText(text string) memoryStep {
	return func(droids.Request) droids.AssistantMessage { return memoryReply(text) }
}

func fixtureTool(output string, details json.RawMessage, extra ...droids.ResultContent) droids.AnyTool {
	return droids.MustTool(droids.Tool[struct{}]{
		Name: "load_fixture", Description: "Load the fixture.",
		Parameters: map[string]any{"type": "object", "properties": map[string]any{}},
		Execute: func(context.Context, droids.ToolContext, struct{}, droids.ToolUpdate) (droids.ToolResult, error) {
			content := append([]droids.ResultContent{droids.TextContent{Text: output}}, extra...)
			return droids.ToolResult{Content: content, Details: details}, nil
		},
	})
}

func memoryTools(extra ...droids.AnyTool) []droids.AnyTool {
	return append([]droids.AnyTool{droids.SearchMemoryTool("search_memory"), droids.ReadMemoryTool("read_memory")}, extra...)
}

func spawnMemoryDroid(t *testing.T, id droids.ConversationID, store droids.Store, providers *memoryProviders, tools []droids.AnyTool) *droids.Droid {
	t.Helper()
	droid, err := droids.Spawn(t.Context(), id, droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/memory"), Tools: tools,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	return droid
}

func requestContains(request droids.Request, needle string) bool {
	for _, message := range request.Messages {
		var texts []string
		switch typed := message.(type) {
		case droids.UserMessage:
			for _, block := range typed.Content {
				if text, ok := block.(droids.TextInput); ok {
					texts = append(texts, text.Text)
				}
			}
		case droids.ContextMessage:
			for _, block := range typed.Content {
				if text, ok := block.(droids.TextInput); ok {
					texts = append(texts, text.Text)
				}
			}
		case droids.AssistantMessage:
			for _, block := range typed.Content {
				switch value := block.(type) {
				case droids.TextContent:
					texts = append(texts, value.Text)
				case droids.ToolCall:
					texts = append(texts, string(value.Arguments))
				}
			}
		case droids.ToolResultMessage:
			for _, block := range typed.Content {
				if text, ok := block.(droids.TextContent); ok {
					texts = append(texts, text.Text)
				}
			}
		}
		for _, text := range texts {
			if strings.Contains(text, needle) {
				return true
			}
		}
	}
	return false
}

func lastToolResultText(t *testing.T, request droids.Request, toolName string) string {
	t.Helper()
	for index := len(request.Messages) - 1; index >= 0; index-- {
		result, ok := request.Messages[index].(droids.ToolResultMessage)
		if !ok || result.ToolName != toolName {
			continue
		}
		var text strings.Builder
		for _, block := range result.Content {
			if value, ok := block.(droids.TextContent); ok {
				text.WriteString(value.Text)
			}
		}
		return text.String()
	}
	t.Fatalf("request has no %s result", toolName)
	return ""
}

func searchMemory(t *testing.T, droid *droids.Droid, query droids.MemoryQuery) droids.MemorySearch {
	t.Helper()
	search, err := droid.SearchMemory(t.Context(), query)
	if err != nil {
		t.Fatalf("SearchMemory(%+v): %v", query, err)
	}
	return search
}

// readWhole reads one remembered message completely, following NextOffset.
func readWhole(t *testing.T, droid *droids.Droid, ref droids.MemoryRef) (string, int) {
	t.Helper()
	var text strings.Builder
	reads, offset := 0, 0
	for {
		window, err := droid.ReadMemory(t.Context(), droids.MemoryRead{Ref: ref, Offset: offset})
		if err != nil {
			t.Fatalf("ReadMemory(%+v, offset %d): %v", ref, offset, err)
		}
		reads++
		if len(window.Entries) != 1 || window.Entries[0].Ref != ref {
			t.Fatalf("read window = %+v, want only %+v", window.Entries, ref)
		}
		text.WriteString(window.Entries[0].Text)
		if window.Entries[0].NextOffset == 0 {
			return text.String(), reads
		}
		if window.Entries[0].NextOffset <= offset {
			t.Fatalf("offset did not advance from %d", offset)
		}
		offset = window.Entries[0].NextOffset
	}
}

func TestCompactionLeavesOutTheMemoryNoticeWhenOnlyTheSummaryFits(t *testing.T) {
	store, err := sqlitestore.Open(t.Context(), sqlitestore.Options{Path: filepath.Join(t.TempDir(), "memory.sqlite")})
	if err != nil {
		t.Fatal(err)
	}
	providers := &memoryProviders{}
	droid := spawnMemoryDroid(t, "conversation_small", store, providers, memoryTools())
	providers.script(memoryText("One."), memoryText("Two."))
	waitForCompleted(t, droid, "First, at a length the summary can replace but not with a notice beside it.")
	waitForCompleted(t, droid, "Second.")
	compacted, err := droid.CompactContext(t.Context(), droids.CompactContextOptions{
		OperationID: "compact_small", Target: droids.ContextTarget{Model: resolvedTestModel(providers, "test/memory")}, Force: true,
	})
	if err != nil || !compacted.Compacted {
		t.Fatalf("CompactContext = %+v, %v", compacted, err)
	}
	providers.script(memoryText("Three."))
	before := len(providers.modelRequests())
	waitForCompleted(t, droid, "Third.")
	summary, ok := providers.modelRequests()[before].Messages[0].(droids.ContextMessage)
	if want := (droids.TextInput{Text: "[context summary]\nA fixture was loaded; its output is omitted."}); !ok || summary.Kind != "summary" || len(summary.Content) != 1 || summary.Content[0] != want {
		t.Fatalf("compacted context starts with %#v, want only the summary", providers.modelRequests()[before].Messages[0])
	}
}

func TestMemoryRecallsExactToolOutputAfterCompactionAndRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "memory.sqlite")
	store, err := sqlitestore.Open(t.Context(), sqlitestore.Options{Path: path})
	if err != nil {
		t.Fatal(err)
	}
	providers := &memoryProviders{}
	droid := spawnMemoryDroid(t, "conversation_memory", store, providers, memoryTools(fixtureTool(memoryFixtureOutput, nil)))
	providers.script(
		memoryCalls(droids.ToolCall{ID: "call_fixture", Name: "load_fixture", Arguments: []byte(`{}`)}),
		memoryText("The fixture is loaded."),
		memoryText("Second turn."),
		memoryText("Third turn."),
	)
	waitForCompleted(t, droid, "Load the fixture.")
	waitForCompleted(t, droid, "Continue.")
	waitForCompleted(t, droid, "Continue again.")
	compacted, err := droid.CompactContext(t.Context(), droids.CompactContextOptions{
		OperationID: "compact_memory", Target: droids.ContextTarget{Model: resolvedTestModel(providers, "test/memory")}, Force: true,
	})
	if err != nil || !compacted.Compacted {
		t.Fatalf("CompactContext = %+v, %v", compacted, err)
	}

	providers.script(
		memoryCalls(droids.ToolCall{ID: "call_search", Name: "search_memory", Arguments: []byte(`{"query":"` + memorySentinel + `"}`)}),
		memoryText("Found it."),
	)
	before := len(providers.modelRequests())
	waitForCompleted(t, droid, "What failed earlier?")
	requests := providers.modelRequests()[before:]
	if len(requests) != 2 {
		t.Fatalf("model requests after compaction = %d, want 2", len(requests))
	}
	if requestContains(requests[0], memorySentinel) {
		t.Fatal("compacted context still holds the tool output")
	}
	const notice = "[Earlier messages are summarized above and are no longer in context. Their exact text, including tool output the summary leaves out, is still available: search it with search_memory and read it with read_memory.]"
	summary, ok := requests[0].Messages[0].(droids.ContextMessage)
	if !ok || summary.Kind != "summary" || len(summary.Content) != 2 || summary.Content[1] != (droids.TextInput{Text: notice}) {
		t.Fatalf("compacted context starts with %#v, want the summary and the memory notice", requests[0].Messages[0])
	}
	recalled := lastToolResultText(t, requests[1], "search_memory")
	if !strings.Contains(recalled, memorySentinel) || !strings.Contains(recalled, "1 match for") {
		t.Fatalf("search_memory result = %q", recalled)
	}

	// A later compaction updates the summary without carrying the notice into it.
	if _, err := droid.CompactContext(t.Context(), droids.CompactContextOptions{
		OperationID: "compact_memory_again", Target: droids.ContextTarget{Model: resolvedTestModel(providers, "test/memory")}, Force: true,
	}); err != nil {
		t.Fatal(err)
	}
	providers.mu.Lock()
	summaryRequests := append([]droids.Request(nil), providers.summaries...)
	providers.mu.Unlock()
	last := summaryRequests[len(summaryRequests)-1]
	if !requestContains(last, "<previous-summary>\nA fixture was loaded; its output is omitted.\n</previous-summary>") || requestContains(last, "is still available: search it with") {
		t.Fatalf("the later summary request carries the memory notice or lacks the previous summary: %#v", last.Messages)
	}

	search := searchMemory(t, droid, droids.MemoryQuery{Text: memorySentinel})
	if len(search.Hits) != 1 || search.Stopped != droids.MemoryStopExhausted {
		t.Fatalf("search = %+v", search)
	}
	hit := search.Hits[0]
	if hit.Role != droids.RoleToolResult || hit.ToolName != "load_fixture" || hit.Matches != 1 ||
		!strings.Contains(hit.Snippet, "the build failed with "+memorySentinel+" in pkg/ünïcode") || len(hit.Snippet) > 300 {
		t.Fatalf("hit = %+v", hit)
	}
	// A tool's name finds its results, though reads return the result alone.
	byTool := searchMemory(t, droid, droids.MemoryQuery{Text: "load_fixture", Roles: []droids.Role{droids.RoleToolResult}})
	if len(byTool.Hits) != 1 || byTool.Hits[0].Ref != hit.Ref || !strings.HasPrefix(byTool.Hits[0].Snippet, "[Tool result: load_fixture] alpha beta") {
		t.Fatalf("search by tool name = %+v", byTool.Hits)
	}
	whole, reads := readWhole(t, droid, hit.Ref)
	if whole != memoryFixtureOutput {
		t.Fatalf("recalled %d bytes, want the exact %d-byte output", len(whole), len(memoryFixtureOutput))
	}
	if reads < 2 {
		t.Fatalf("reads = %d, want the output to take several", reads)
	}

	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	reopenedStore, err := sqlitestore.Open(t.Context(), sqlitestore.Options{Path: path})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = reopenedStore.Close() })
	reopened := spawnMemoryDroid(t, "conversation_memory", reopenedStore, providers, memoryTools(fixtureTool(memoryFixtureOutput, nil)))
	if state, err := reopenedStore.MemoryIndexState(t.Context()); err != nil || state.IndexedThrough < hit.Ref.Sequence {
		t.Fatalf("memory index after restart = %+v, %v; want it to cover seq %d", state, err, hit.Ref.Sequence)
	}
	after := searchMemory(t, reopened, droids.MemoryQuery{Text: memorySentinel})
	if len(after.Hits) != 1 || after.Hits[0].Ref != hit.Ref || after.Hits[0].Snippet != hit.Snippet {
		t.Fatalf("search after restart = %+v, want %+v", after.Hits, hit)
	}
	if whole, _ := readWhole(t, reopened, hit.Ref); whole != memoryFixtureOutput {
		t.Fatal("recall after restart is not exact")
	}
}

func TestMemoryLeavesOutPrivateContentAndItsOwnActivity(t *testing.T) {
	var picture bytes.Buffer
	img := image.NewRGBA(image.Rect(0, 0, 2, 2))
	img.Set(0, 0, color.RGBA{R: 255, A: 255})
	if err := png.Encode(&picture, img); err != nil {
		t.Fatal(err)
	}
	encoded := droids.NewImageData("image/png", picture.Bytes())
	encoded.Filename = "chart.png"
	base64Fragment := encoded.URL[len(encoded.URL)-24:]

	store := droids.NewMemoryStore()
	providers := &memoryProviders{}
	details := json.RawMessage(`{"secret":"DETAILS-SECRET"}`)
	droid := spawnMemoryDroid(t, "conversation_private", store, providers, memoryTools(fixtureTool("fixture text", details, encoded)))
	providers.script(
		func(droids.Request) droids.AssistantMessage {
			return droids.AssistantMessage{
				Provider: "test", Model: "memory", StopReason: droids.StopReasonToolUse,
				Content: []droids.AssistantContent{
					droids.ThinkingContent{Thinking: "THINKING-SECRET", Signature: "SIGNATURE-SECRET"},
					droids.TextContent{Text: "visible answer", Signature: "TEXT-SIGNATURE-SECRET"},
					droids.ToolCall{ID: "call_fixture", Name: "load_fixture", Arguments: []byte(`{}`), Signature: "CALL-SIGNATURE-SECRET"},
				},
			}
		},
		memoryText("Loaded."),
		// Two parallel searches in one response, for terms nothing else has.
		memoryCalls(
			droids.ToolCall{ID: "call_search_one", Name: "search_memory", Arguments: []byte(`{"query":"zebra quokka"}`)},
			droids.ToolCall{ID: "call_search_two", Name: "search_memory", Arguments: []byte(`{"query":"quokka"}`)},
		),
		memoryCalls(droids.ToolCall{ID: "call_read", Name: "read_memory", Arguments: []byte(`{"seq":1,"after":10}`)}),
		memoryText("Nothing about zebras."),
	)
	waitForCompleted(t, droid, "Load the fixture.")
	waitForCompleted(t, droid, "Have we discussed zebras?")

	for _, hidden := range []string{"THINKING-SECRET", "SIGNATURE-SECRET", "TEXT-SIGNATURE-SECRET", "CALL-SIGNATURE-SECRET", "DETAILS-SECRET", base64Fragment, "droids_memory"} {
		if search := searchMemory(t, droid, droids.MemoryQuery{Text: `"` + hidden + `"`}); len(search.Hits) != 0 {
			t.Fatalf("memory exposed %q: %+v", hidden, search.Hits)
		}
	}
	visible := searchMemory(t, droid, droids.MemoryQuery{Text: "visible answer"})
	if len(visible.Hits) != 1 || visible.Hits[0].Role != droids.RoleAssistant {
		t.Fatalf("visible answer hits = %+v", visible.Hits)
	}
	attachment := searchMemory(t, droid, droids.MemoryQuery{Text: `"[Attachment: chart.png (image/png)]"`})
	if len(attachment.Hits) != 1 || attachment.Hits[0].ToolName != "load_fixture" {
		t.Fatalf("attachment placeholder hits = %+v", attachment.Hits)
	}
	if search := searchMemory(t, droid, droids.MemoryQuery{Text: "quokka"}); len(search.Hits) != 0 {
		t.Fatalf("memory found its own activity: %+v", search.Hits)
	}
	window, err := droid.ReadMemory(t.Context(), droids.MemoryRead{Ref: droids.MemoryRef{Sequence: visible.Hits[0].Ref.Sequence}, After: 10})
	if err != nil {
		t.Fatal(err)
	}
	var omitted int
	for _, entry := range window.Entries {
		if entry.Omitted {
			omitted++
			if entry.Text != "" {
				t.Fatalf("omitted entry has text %q", entry.Text)
			}
		}
	}
	// The parallel searches' call message, their two results, the read's call
	// message, and its result.
	if omitted != 5 {
		t.Fatalf("omitted entries = %d, want 5: %+v", omitted, window.Entries)
	}

	// A droid opened without memory tools still leaves the earlier memory
	// results out by their details, and their calls with them.
	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}
	plain := spawnMemoryDroid(t, "conversation_private", store, providers, []droids.AnyTool{fixtureTool("fixture text", details, encoded)})
	if search := searchMemory(t, plain, droids.MemoryQuery{Text: "quokka"}); len(search.Hits) != 0 {
		t.Fatalf("memory without its tools found their activity: %+v", search.Hits)
	}
}

func TestMemoryForkKeepsReferencesAndDiverges(t *testing.T) {
	providers := &memoryProviders{}
	source := spawnMemoryDroid(t, "conversation_memory_source", droids.NewMemoryStore(), providers, memoryTools(fixtureTool(memoryFixtureOutput, nil)))
	providers.script(
		memoryCalls(droids.ToolCall{ID: "call_fixture", Name: "load_fixture", Arguments: []byte(`{}`)}),
		memoryText("Loaded."),
	)
	waitForCompleted(t, source, "Load the fixture.")
	before := searchMemory(t, source, droids.MemoryQuery{Text: memorySentinel})
	forked, err := source.Fork(t.Context(), "conversation_memory_child", droids.ForkOptions{Store: droids.NewMemoryStore()})
	if err != nil {
		t.Fatal(err)
	}
	child := forked.Droid
	t.Cleanup(func() { _ = child.Close() })
	inherited := searchMemory(t, child, droids.MemoryQuery{Text: memorySentinel})
	if len(before.Hits) != 1 || len(inherited.Hits) != 1 || inherited.Hits[0].Ref != before.Hits[0].Ref {
		t.Fatalf("fork memory = %+v, want %+v", inherited.Hits, before.Hits)
	}
	if whole, _ := readWhole(t, child, inherited.Hits[0].Ref); whole != memoryFixtureOutput {
		t.Fatal("fork recall is not exact")
	}

	waitForCompleted(t, source, "parent-only alpha-parent")
	waitForCompleted(t, child, "child-only beta-child")
	for _, test := range []struct {
		droid         *droids.Droid
		own, other    string
		conversations string
	}{
		{droid: source, own: "alpha-parent", other: "beta-child", conversations: "source"},
		{droid: child, own: "beta-child", other: "alpha-parent", conversations: "child"},
	} {
		if search := searchMemory(t, test.droid, droids.MemoryQuery{Text: test.own}); len(search.Hits) != 1 {
			t.Fatalf("%s found its own %q %d times", test.conversations, test.own, len(search.Hits))
		}
		if search := searchMemory(t, test.droid, droids.MemoryQuery{Text: test.other}); len(search.Hits) != 0 {
			t.Fatalf("%s found the other side's %q: %+v", test.conversations, test.other, search.Hits)
		}
	}
}

func TestMemoryIsIsolatedBetweenDroids(t *testing.T) {
	providers := &memoryProviders{}
	first := spawnMemoryDroid(t, "conversation_memory_first", droids.NewMemoryStore(), providers, memoryTools())
	second := spawnMemoryDroid(t, "conversation_memory_second", droids.NewMemoryStore(), providers, memoryTools())
	waitForCompleted(t, first, "only-in-first")
	waitForCompleted(t, second, "only-in-second")
	if search := searchMemory(t, first, droids.MemoryQuery{Text: "only-in-second"}); len(search.Hits) != 0 {
		t.Fatalf("first droid found second's memory: %+v", search.Hits)
	}
	if search := searchMemory(t, second, droids.MemoryQuery{Text: "only-in-first"}); len(search.Hits) != 0 {
		t.Fatalf("second droid found first's memory: %+v", search.Hits)
	}
}

func TestMemoryPagesNewestFirst(t *testing.T) {
	providers := &memoryProviders{}
	droid := spawnMemoryDroid(t, "conversation_memory_pages", droids.NewMemoryStore(), providers, nil)
	for index := range 12 {
		waitForCompleted(t, droid, fmt.Sprintf("needle number %d", index))
	}
	var found []string
	query := droids.MemoryQuery{Text: "needle", Roles: []droids.Role{droids.RoleUser}, Limit: 5}
	for {
		search := searchMemory(t, droid, query)
		for _, hit := range search.Hits {
			found = append(found, hit.Snippet)
		}
		if search.Stopped == droids.MemoryStopExhausted {
			break
		}
		if search.Stopped != droids.MemoryStopLimit || search.Next == 0 {
			t.Fatalf("search stopped = %+v", search)
		}
		query.Before = search.Next
	}
	if len(found) != 12 {
		t.Fatalf("found %d needles, want 12: %q", len(found), found)
	}
	for index, snippet := range found {
		if want := fmt.Sprintf("needle number %d", 11-index); snippet != want {
			t.Fatalf("match %d = %q, want %q", index, snippet, want)
		}
	}
}

func TestMemoryRejectsRequestsOutsideItsBounds(t *testing.T) {
	providers := &memoryProviders{}
	droid := spawnMemoryDroid(t, "conversation_memory_bounds", droids.NewMemoryStore(), providers, memoryTools())
	providers.script(
		memoryCalls(droids.ToolCall{ID: "call_short", Name: "search_memory", Arguments: []byte(`{"query":"a"}`)}),
		memoryText("done"),
	)
	waitForCompleted(t, droid, "something to remember")
	if failure := lastToolResultText(t, providers.modelRequests()[1], "search_memory"); failure != `Error: invalid memory request: query term "a" is shorter than 2 characters` {
		t.Fatalf("invalid search result = %q", failure)
	}
	for _, query := range []droids.MemoryQuery{
		{Text: ""},
		{Text: "   "},
		{Text: "a"},
		{Text: "one two three four five six seven eight nine"},
		{Text: strings.Repeat("x", 201)},
		{Text: "remember", Limit: 21},
		{Text: "remember", Limit: -1},
		{Text: "remember", Roles: []droids.Role{"system"}},
		{Text: "remember", Tool: strings.Repeat("t", 257)},
	} {
		if _, err := droid.SearchMemory(t.Context(), query); !errors.Is(err, droids.ErrInvalidMemoryRequest) {
			t.Fatalf("SearchMemory(%+v) error = %v, want ErrInvalidMemoryRequest", query, err)
		}
	}
	search := searchMemory(t, droid, droids.MemoryQuery{Text: "remember"})
	if len(search.Hits) != 1 {
		t.Fatalf("search = %+v", search)
	}
	ref := search.Hits[0].Ref
	for _, read := range []droids.MemoryRead{
		{},
		{Ref: ref, Before: 11},
		{Ref: ref, After: -1},
		{Ref: ref, Offset: -1},
		{Ref: ref, Offset: 2, After: 1},
		{Ref: ref, Offset: 1_000},
	} {
		if _, err := droid.ReadMemory(t.Context(), read); !errors.Is(err, droids.ErrInvalidMemoryRequest) {
			t.Fatalf("ReadMemory(%+v) error = %v, want ErrInvalidMemoryRequest", read, err)
		}
	}
	for _, read := range []droids.MemoryRead{
		{Ref: droids.MemoryRef{Sequence: 9_999}},
		{Ref: droids.MemoryRef{Sequence: ref.Sequence, MessageID: "message_other"}},
	} {
		if _, err := droid.ReadMemory(t.Context(), read); !errors.Is(err, droids.ErrMemoryNotFound) {
			t.Fatalf("ReadMemory(%+v) error = %v, want ErrMemoryNotFound", read, err)
		}
	}
	window, err := droid.ReadMemory(t.Context(), droids.MemoryRead{Ref: ref, After: 1})
	if err != nil {
		t.Fatal(err)
	}
	if len(window.Entries) != 2 || window.Entries[0].Text != "something to remember" || !window.Entries[1].Omitted {
		t.Fatalf("window = %+v", window.Entries)
	}
	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := droid.SearchMemory(t.Context(), droids.MemoryQuery{Text: "remember"}); !errors.Is(err, droids.ErrClosed) {
		t.Fatalf("SearchMemory after Close error = %v, want ErrClosed", err)
	}
}

// unindexedStore hides a Store's MemoryIndex, so searches read every message.
type unindexedStore struct{ droids.Store }

// The SQLite index returns a superset of candidates; searches through it find
// exactly what a search of every message finds.
func TestSQLiteIndexedSearchFindsWhatAScanFinds(t *testing.T) {
	corpus := []string{
		"The build FAILED with SENTINEL-7f3a in pkg/ünïcode",
		"failed again, without a sentinel",
		`say "hello" twice`,
		"Straße ÜBER Brücke",
		"ab ab ab",
		"Ⱥⱥ mixed-width letters ⱥȺ",
		"tabs\tand\nnewlines inside",
		"needle in a haystack of needles",
		"lien deed (needle split across words)",
	}
	queries := []string{
		"failed", "sentinel failed", `"failed with"`, "SENTINEL-7F3A", `"hello"`, "über brücke", "straße",
		"ab", "ⱥⱥ", "needle haystack", `"needles"`, "absent", "in", "pkg/ü", "needle", `"and newlines"`,
	}
	store, err := sqlitestore.Open(t.Context(), sqlitestore.Options{Path: filepath.Join(t.TempDir(), "indexed.sqlite")})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	providers := &memoryProviders{}
	indexed := spawnMemoryDroid(t, "conversation_indexed", store, providers, nil)
	unindexed := spawnMemoryDroid(t, "conversation_unindexed", unindexedStore{droids.NewMemoryStore()}, providers, nil)
	for _, text := range corpus {
		waitForCompleted(t, indexed, text)
		waitForCompleted(t, unindexed, text)
	}
	for _, query := range queries {
		for _, limit := range []int{1, 3, 20} {
			var results [2][]string
			for side, droid := range []*droids.Droid{indexed, unindexed} {
				request := droids.MemoryQuery{Text: query, Limit: limit}
				for {
					search := searchMemory(t, droid, request)
					for _, hit := range search.Hits {
						results[side] = append(results[side], fmt.Sprintf("%d %s %s %d", hit.Ref.Sequence, hit.Role, hit.Snippet, hit.Matches))
					}
					if search.Stopped == droids.MemoryStopExhausted {
						break
					}
					request.Before = search.Next
				}
			}
			if strings.Join(results[0], "|") != strings.Join(results[1], "|") {
				t.Fatalf("query %q, limit %d: indexed %q, scanned %q", query, limit, results[0], results[1])
			}
		}
	}
	if state, err := store.MemoryIndexState(t.Context()); err != nil || state.IndexedThrough == 0 {
		t.Fatalf("index state = %+v, %v; want searches to have used the index", state, err)
	}
}
