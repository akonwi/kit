package session_test

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/skills"
	"github.com/akonwi/kit/internal/subagent"
)

const sessionMemorySentinel = "SENTINEL-c41e"

var memoryHitHeading = regexp.MustCompile(`seq (\d+) · (message_[0-9a-f]+) · toolResult read`)

func memoryToolCall(id, name string, arguments any) droids.AssistantMessage {
	raw, _ := json.Marshal(arguments)
	return droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonToolUse,
		Content: []droids.AssistantContent{droids.ToolCall{ID: droids.ToolCallID(id), Name: name, Arguments: raw}}}
}

func toolResultText(request droids.Request, toolName string) string {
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
	return ""
}

func requestHolds(request droids.Request, needle string) bool {
	raw, _ := json.Marshal(request.Messages)
	return strings.Contains(string(raw), needle)
}

func TestSessionRecallsItsOwnMemoryAfterCompactionAndRestart(t *testing.T) {
	h := newPeerHarness(t)
	recalling := h.create("Recalling")
	other := h.create("Other")
	fixture := strings.Repeat("ordinary build output line\n", 120) + "FAIL TestDeploy: " + sessionMemorySentinel + "\n" + strings.Repeat("trailing output line\n", 120)
	if err := os.WriteFile(filepath.Join(recalling.CWD, "build.log"), []byte(fixture), 0o600); err != nil {
		t.Fatal(err)
	}
	var readResult string
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, request droids.Request) droids.AssistantMessage {
		if strings.Contains(request.SystemPrompt, "Summarize the supplied conversation") {
			return text("A build log was read; its output is omitted.")
		}
		switch {
		case sessionID == recalling.ID && call == 1:
			return memoryToolCall("call_read_log", "read", map[string]any{"path": "build.log"})
		case sessionID == recalling.ID && call == 2:
			readResult = toolResultText(request, "read")
		case sessionID == recalling.ID && call == 5, sessionID == other.ID && call == 1:
			return memoryToolCall("call_search", session.SearchMemoryToolName, map[string]any{"query": sessionMemorySentinel})
		case sessionID == recalling.ID && call == 6:
			found := memoryHitHeading.FindStringSubmatch(toolResultText(request, session.SearchMemoryToolName))
			if found == nil {
				return text("no hit")
			}
			return memoryToolCall("call_read_memory", session.ReadMemoryToolName, map[string]any{"seq": json.Number(found[1]), "id": found[2], "before": 0, "after": 0})
		}
		return text("done")
	})
	for _, prompt := range []string{"Read build.log.", "Continue.", "Continue again."} {
		if _, err := h.manager.RunPrompt(t.Context(), recalling.ID, prompt); err != nil {
			t.Fatal(err)
		}
	}
	if !strings.Contains(readResult, sessionMemorySentinel) {
		t.Fatalf("read result = %q", readResult)
	}
	compacted, err := h.manager.CompactSession(t.Context(), recalling.ID, "compact_memory")
	if err != nil || !compacted.Compacted {
		t.Fatalf("CompactSession = %+v, %v", compacted, err)
	}
	h.restart()

	if _, err := h.manager.RunPrompt(t.Context(), recalling.ID, "What failed earlier?"); err != nil {
		t.Fatal(err)
	}
	requests := h.providers.sessionRequests(recalling.ID)
	if len(requests) != 7 {
		t.Fatalf("model calls = %d, want 7", len(requests))
	}
	if requestHolds(requests[4], sessionMemorySentinel) {
		t.Fatal("compacted context still holds the read output")
	}
	if names := requestToolNames(requests[4]); !containsString(names, session.SearchMemoryToolName) || !containsString(names, session.ReadMemoryToolName) {
		t.Fatalf("session tools = %v", names)
	}
	recalled := toolResultText(requests[6], session.ReadMemoryToolName)
	if !strings.Contains(recalled, readResult) {
		t.Fatalf("read_memory result (%d bytes) does not hold the exact %d-byte read output", len(recalled), len(readResult))
	}

	if _, err := h.manager.RunPrompt(t.Context(), other.ID, "Did a deploy fail?"); err != nil {
		t.Fatal(err)
	}
	otherRequests := h.providers.sessionRequests(other.ID)
	if got := toolResultText(otherRequests[len(otherRequests)-1], session.SearchMemoryToolName); !strings.HasPrefix(got, "No matches for") {
		t.Fatalf("another session's search = %q", got)
	}

	// Recall writes nothing beside each session's own droid store, so
	// deleting a session leaves nothing behind.
	if err := h.manager.Delete(t.Context(), recalling.ID); err != nil {
		t.Fatal(err)
	}
	entries, err := os.ReadDir(filepath.Join(h.root, "droids"))
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range entries {
		if !strings.HasPrefix(entry.Name(), other.ID+".db") {
			t.Fatalf("droid directory holds %q after delete", entry.Name())
		}
	}
}

func requestToolNames(request droids.Request) []string {
	names := make([]string, 0, len(request.Tools))
	for _, tool := range request.Tools {
		names = append(names, tool.Name)
	}
	return names
}

func TestTemporarySessionAndSubagentRecallTheirOwnMemory(t *testing.T) {
	h := newPeerHarness(t)
	main := h.create("Main")
	temporary, err := h.manager.Create(t.Context(), session.CreateInput{
		ID: "session_dddddddddddddddddddddddddddddddd", CWD: t.TempDir(), Model: "test/echo", Temporary: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, request droids.Request) droids.AssistantMessage {
		switch {
		case sessionID == temporary.ID && call == 2, sessionID == "" && call == 1:
			return memoryToolCall("call_search", session.SearchMemoryToolName, map[string]any{"query": "kumquat"})
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), temporary.ID, "Remember the kumquat."); err != nil {
		t.Fatal(err)
	}
	if _, err := h.manager.RunPrompt(t.Context(), temporary.ID, "What fruit?"); err != nil {
		t.Fatal(err)
	}
	temporaryRequests := h.providers.sessionRequests(temporary.ID)
	if got := toolResultText(temporaryRequests[len(temporaryRequests)-1], session.SearchMemoryToolName); !strings.Contains(got, "1 match for") || !strings.Contains(got, "Remember the kumquat.") {
		t.Fatalf("temporary session search = %q", got)
	}

	supervisor := newMemoryChildSupervisor(t, h)
	child, _, err := h.store.Admit(t.Context(), subagent.Admission{
		OwnerSessionID: main.ID, Definition: subagent.Definition{Name: "scout", Description: "Read", Instructions: "Read the note", Source: subagent.Source{Kind: subagent.SourceUser, Path: "/scout.md"}},
		CWD: h.root, Model: "test/echo", Message: "The kumquat is in the left drawer.",
	}, subagent.DefaultLimits())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if _, err := supervisor.WaitConversation(ctx, child.ID); err != nil {
		t.Fatal(err)
	}
	childRequests := h.providers.sessionRequests("")
	if len(childRequests) < 2 {
		t.Fatalf("child model calls = %d", len(childRequests))
	}
	if got := toolResultText(childRequests[1], session.SearchMemoryToolName); !strings.Contains(got, "1 match for") || !strings.Contains(got, "left drawer") {
		t.Fatalf("subagent search = %q", got)
	}
}

func newMemoryChildSupervisor(t *testing.T, h *peerHarness) *subagent.Supervisor {
	t.Helper()
	registry, err := skills.NewRegistry()
	if err != nil {
		t.Fatal(err)
	}
	bundles, err := session.NewRuntimeBundleBuilder(session.RuntimeBundleOptions{Core: "core", Registry: registry})
	if err != nil {
		t.Fatal(err)
	}
	factory, err := session.NewChildRuntimeFactory(h.providers, bundles, filepath.Join(h.root, "children"), nil)
	if err != nil {
		t.Fatal(err)
	}
	supervisor, err := subagent.NewSupervisor(h.store, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	return supervisor
}
