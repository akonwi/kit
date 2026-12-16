package session

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/systemprompt"
)

func TestReloadToolSuccessTextListsBoundedDiagnostics(t *testing.T) {
	diagnostics := []systemprompt.Diagnostic{
		{
			Severity: systemprompt.DiagnosticWarning, Code: "skill.invalid",
			Message: "line one\nline\u202etwo",
			Source:  systemprompt.Source{ID: "skill:demo", Path: "/home/me/.kit/skills/demo/SKILL.md"},
		},
		{
			Severity: systemprompt.DiagnosticWarning, Code: "mcp.invalid",
			Message: strings.Repeat("é", 400),
			Source:  systemprompt.Source{ID: "kit.mcp"},
		},
	}
	for index := range 20 {
		diagnostics = append(diagnostics, systemprompt.Diagnostic{
			Severity: systemprompt.DiagnosticInfo, Code: "context.omitted", Message: fmt.Sprintf("omitted %d", index),
		})
	}
	var want strings.Builder
	want.WriteString("Reloaded this session's configuration. The next model request uses the reloaded system prompt and tools. Plugins restart in the background, and their tools return once they're ready.\n\nDiagnostics (22):")
	want.WriteString("\n- warning skill.invalid (/home/me/.kit/skills/demo/SKILL.md): line one line two")
	// 512 bytes: the prefix, then whole two-byte runes and the ellipsis.
	prefix := "warning mcp.invalid (kit.mcp): "
	want.WriteString("\n- " + prefix + strings.Repeat("é", (512-len("…")-len(prefix))/2) + "…")
	for index := range 18 {
		fmt.Fprintf(&want, "\n- info context.omitted: omitted %d", index)
	}
	want.WriteString("\n- 2 more not shown")
	if got := reloadToolSuccessText(diagnostics); got != want.String() {
		t.Fatalf("reload_session result =\n%s\nwant\n%s", got, want.String())
	}
}

// TestLockRuntimeContextGivesUpWhenContextEnds covers a reload inside one of
// the session's turns while shutdown holds the runtime's lock and waits for
// that turn: cancelling the turn's context must end the reload's wait.
func TestLockRuntimeContextGivesUpWhenContextEnds(t *testing.T) {
	loaded := &runtime{}
	loaded.mu.Lock()
	ctx, cancel := context.WithCancel(t.Context())
	locked := make(chan error, 1)
	go func() { locked <- lockRuntimeContext(ctx, loaded) }()
	cancel()
	select {
	case err := <-locked:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("lockRuntimeContext() = %v, want context canceled", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("lockRuntimeContext() kept waiting after its context ended")
	}

	go func() { locked <- lockRuntimeContext(t.Context(), loaded) }()
	loaded.mu.Unlock()
	select {
	case err := <-locked:
		if err != nil {
			t.Fatalf("lockRuntimeContext() = %v once the lock was free", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("lockRuntimeContext() did not acquire the released lock")
	}
	if loaded.mu.TryLock() {
		t.Fatal("lockRuntimeContext() returned without holding the lock")
	}
	loaded.mu.Unlock()

	// A context that has ended gets no lock, even a free one.
	if err := lockRuntimeContext(ctx, loaded); !errors.Is(err, context.Canceled) {
		t.Fatalf("lockRuntimeContext() with an ended context = %v, want context canceled", err)
	}
	if !loaded.mu.TryLock() {
		t.Fatal("lockRuntimeContext() kept the lock after its context ended")
	}
}
