package server

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/systemprompt"
)

// A reload reports the diagnostics of every discovery kind with a complete
// source. Regression for akonwi/kit#300: an MCP configuration diagnostic had
// no source, so the applied reload failed its own validation and answered 500.
func TestReloadReportsDiscoveryDiagnostics(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	running := startTestDaemon(t, paths, &daemonEchoProviders{})
	defer stopTestDaemon(t, paths, running)
	client := localTransport(paths)
	ctx := t.Context()

	cwd := t.TempDir()
	if err := os.MkdirAll(filepath.Join(cwd, ".agents"), 0o700); err != nil {
		t.Fatal(err)
	}
	// A directory named AGENTS.md and a directory named SKILL.md each yield
	// a discovery diagnostic, so the reload reports every kind at once.
	if err := os.MkdirAll(filepath.Join(cwd, "AGENTS.md"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(cwd, ".agents", "skills", "broken", "SKILL.md"), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cwd, ".mcp.json"), []byte(`{"mcpServers":{"storybook":{"type":"stdio","command":"bin/storybook-mcp","args":["portal"]}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cwd, ".agents", "mcp.json"), []byte(`{"mcpServers":{"storybook":{"type":"http","url":"http://127.0.0.1:9/mcp"}}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	sessionID, err := identifier.New("session_")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := client.CreateSession(ctx, protocol.CreateSessionInput{
		ID: sessionID, CWD: cwd, Model: "test/echo", ThinkingLevel: "off", Name: "MCP diagnostics",
	}); err != nil {
		t.Fatal(err)
	}

	result, err := client.ReloadSession(ctx, sessionID)
	if err != nil {
		t.Fatalf("ReloadSession(): %v", err)
	}
	type reported struct {
		code, section string
		kind          protocol.PromptSectionKind
		path          string
	}
	got := make([]reported, 0, len(result.Diagnostics))
	for _, diagnostic := range result.Diagnostics {
		path, err := filepath.EvalSymlinks(diagnostic.Source.Path)
		if err != nil {
			t.Fatalf("diagnostic %s path: %v", diagnostic.Code, err)
		}
		got = append(got, reported{diagnostic.Code, diagnostic.Source.SectionID, diagnostic.Source.Kind, path})
	}
	root, err := filepath.EvalSymlinks(cwd)
	if err != nil {
		t.Fatal(err)
	}
	want := []reported{
		{"skills.non_regular", "kit.skills.catalog", protocol.PromptSectionSkillCatalog, filepath.Join(root, ".agents", "skills", "broken", "SKILL.md")},
		{"context.non_regular", "kit.context", protocol.PromptSectionContext, filepath.Join(root, "AGENTS.md")},
		{"mcp.configuration", "kit.mcp", protocol.PromptSectionFeature, filepath.Join(root, ".agents", "mcp.json")},
	}
	if !slices.Equal(got, want) {
		t.Fatalf("diagnostics = %+v, want %+v", got, want)
	}
	mcp := result.Diagnostics[2]
	if wantMessage := filepath.Join(cwd, ".agents", "mcp.json") + `: server "storybook": defines both command and url; using the http transport`; mcp.Message != wantMessage {
		t.Fatalf("MCP diagnostic message = %q, want %q", mcp.Message, wantMessage)
	}
}

// A diagnostic that can't be reported is counted in one summary rather than
// failing an applied reload.
func TestReloadDiagnosticsOmitInvalidAndExcessEntries(t *testing.T) {
	core := protocol.PromptSource{SectionID: "kit.core", ID: "kit.core", Kind: protocol.PromptSectionCore}
	valid := systemprompt.Diagnostic{
		Severity: systemprompt.DiagnosticWarning, Code: "context.non_regular", Message: "Context candidate is not a regular file",
		Source: systemprompt.Source{SectionID: "kit.context", ID: "context-file:a", Kind: systemprompt.SectionContext, Path: "/project/AGENTS.md"},
	}
	sourceless := systemprompt.Diagnostic{Severity: systemprompt.DiagnosticWarning, Code: "mcp.configuration", Message: "no source"}
	projectedValid := protocol.PromptDiagnostic{
		Severity: "warning", Code: "context.non_regular", Message: "Context candidate is not a regular file",
		Source: protocol.PromptSource{SectionID: "kit.context", ID: "context-file:a", Kind: protocol.PromptSectionContext, Path: "/project/AGENTS.md"},
	}
	summary := func(omitted int) protocol.PromptDiagnostic {
		return protocol.PromptDiagnostic{
			Severity: "warning", Code: "reload.diagnostics_omitted",
			Message: fmt.Sprintf("%d more diagnostics could not be reported. See the server log for details.", omitted), Source: core,
		}
	}
	service := runtimeSessionService{}

	got := service.projectReloadDiagnostics("session_test", []systemprompt.Diagnostic{valid, sourceless})
	if want := []protocol.PromptDiagnostic{projectedValid, summary(1)}; !slices.Equal(got, want) {
		t.Fatalf("diagnostics = %+v, want %+v", got, want)
	}

	excess := make([]systemprompt.Diagnostic, maxReloadDiagnostics+2)
	for index := range excess {
		excess[index] = valid
	}
	got = service.projectReloadDiagnostics("session_test", excess)
	want := make([]protocol.PromptDiagnostic, 0, maxReloadDiagnostics)
	for range maxReloadDiagnostics - 1 {
		want = append(want, projectedValid)
	}
	want = append(want, summary(3))
	if !slices.Equal(got, want) {
		t.Fatalf("excess diagnostics = %d entries ending %+v, want %d ending %+v", len(got), got[len(got)-1], len(want), want[len(want)-1])
	}
	if err := (protocol.ReloadSessionResult{SessionID: "session_" + strings.Repeat("a", 32), EventStreamID: "stream_" + strings.Repeat("b", 32), Sources: []protocol.PromptSource{core}, Diagnostics: got}).Validate(); err != nil {
		t.Fatalf("bounded result fails validation: %v", err)
	}
}
