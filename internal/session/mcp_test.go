//go:build darwin || linux

package session

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/mcpconfig"
	"github.com/akonwi/kit/internal/mcpruntime"
	"github.com/akonwi/kit/internal/skills"
	"github.com/akonwi/kit/internal/systemprompt"
)

// mcpProject writes one MCP configuration file into a session cwd.
func mcpProject(t *testing.T, contents string) string {
	t.Helper()
	cwd := t.TempDir()
	path := filepath.Join(cwd, ".mcp.json")
	if err := os.WriteFile(path, []byte(contents), 0o644); err != nil {
		t.Fatal(err)
	}
	return cwd
}

func mcpBundleBuilder(t *testing.T, cwd string) RuntimeBundleBuilder {
	t.Helper()
	return mcpBundleBuilderWith(t, nil)
}

func mcpBundleBuilderWith(t *testing.T, codeMode func() bool) RuntimeBundleBuilder {
	t.Helper()
	registry, err := skills.NewRegistry()
	if err != nil {
		t.Fatal(err)
	}
	loader, err := mcpconfig.NewLoader(testPaths(t))
	if err != nil {
		t.Fatal(err)
	}
	launcher, err := mcpruntime.NewLauncher(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	builder, err := NewRuntimeBundleBuilder(RuntimeBundleOptions{
		Core:        "core prompt",
		Registry:    registry,
		MCPLoader:   loader,
		MCPLauncher: launcher,
		MCPCodeMode: codeMode,
	})
	if err != nil {
		t.Fatal(err)
	}
	return builder
}

func buildMCPBundle(t *testing.T, cwd string) RuntimeBundle {
	t.Helper()
	return buildMCPBundleWith(t, cwd, nil)
}

func buildMCPBundleWith(t *testing.T, cwd string, codeMode func() bool) RuntimeBundle {
	t.Helper()
	builder := mcpBundleBuilderWith(t, codeMode)
	bundle, err := builder.Build(t.Context(), SessionRecord{ID: "session_1", CWD: cwd}, func() string { return cwd })
	if err != nil {
		t.Fatalf("build bundle: %v", err)
	}
	t.Cleanup(func() {
		if bundle.MCP != nil {
			_ = mcpruntime.CloseManager(context.Background(), bundle.MCP)
		}
	})
	return bundle
}

// baselineToolCount builds the same session without MCP configured, so a test
// can assert exactly how many tools the MCP namespaces contributed.
func baselineToolCount(t *testing.T, cwd string) int {
	t.Helper()
	registry, err := skills.NewRegistry()
	if err != nil {
		t.Fatal(err)
	}
	builder, err := NewRuntimeBundleBuilder(RuntimeBundleOptions{Core: "core prompt", Registry: registry})
	if err != nil {
		t.Fatal(err)
	}
	bundle, err := builder.Build(t.Context(), SessionRecord{ID: "session_1", CWD: cwd}, func() string { return cwd })
	if err != nil {
		t.Fatal(err)
	}
	return len(bundle.Tools)
}

func testPaths(t *testing.T) apphome.Paths {
	t.Helper()
	return apphome.FromHome(t.TempDir())
}

func TestRuntimeBundleExposesConfiguredMCPNamespaceAsATool(t *testing.T) {
	cwd := mcpProject(t, `{"mcpServers":{"docs":{"command":"docs-server"}}}`)

	bundle := buildMCPBundle(t, cwd)

	if bundle.MCP == nil {
		t.Fatal("bundle has no MCP manager")
	}
	if got := len(bundle.MCP.Tools()); got != 1 {
		t.Fatalf("namespace tools = %d, want 1", got)
	}
	baseline := baselineToolCount(t, cwd)
	if got := len(bundle.Tools); got != baseline+1 {
		t.Fatalf("bundle tools = %d, want %d including the docs namespace", got, baseline+1)
	}
}

// With code mode on, a session with MCP namespaces also gets codemode, after
// the namespace tools; with it off, it doesn't. The setting is read when the
// bundle is built.
func TestRuntimeBundleOffersMCPRunWithCodeMode(t *testing.T) {
	cwd := mcpProject(t, `{"mcpServers":{"docs":{"command":"docs-server"},"team-directory":{"command":"teams-server"}}}`)
	codeMode := false
	setting := func() bool { return codeMode }

	off := buildMCPBundleWith(t, cwd, setting)
	if off.MCPRun != nil {
		t.Fatal("code mode off offered codemode")
	}
	codeMode = true
	on := buildMCPBundleWith(t, cwd, setting)
	if on.MCPRun == nil || on.MCPRun.Name() != "codemode" {
		t.Fatalf("code mode on offered %v", on.MCPRun)
	}
	names := make([]string, 0, 3)
	for _, tool := range on.Tools[len(on.Tools)-3:] {
		names = append(names, tool.Name())
	}
	if strings.Join(names, ",") != "docs,team-directory,codemode" {
		t.Fatalf("last tools = %v, want the namespaces then codemode", names)
	}
	if got := len(on.Tools); got != len(off.Tools)+1 {
		t.Fatalf("tools with code mode = %d, want %d", got, len(off.Tools)+1)
	}

	// A session without namespaces gets no codemode, whatever the setting.
	none := buildMCPBundleWith(t, mcpProject(t, `{"mcpServers":{}}`), setting)
	if none.MCPRun != nil {
		t.Fatal("a session without MCP namespaces offered codemode")
	}
}

func TestRuntimeBundleOmitsMCPWhenNoServersAreEnabled(t *testing.T) {
	cwd := mcpProject(t, `{"mcpServers":{"docs":{"command":"docs-server","disabled":true}}}`)

	bundle := buildMCPBundle(t, cwd)

	if bundle.MCP != nil {
		t.Fatal("bundle created a manager with no enabled servers")
	}
}

// A malformed configuration file must degrade to a diagnostic rather than
// making the session unusable.
func TestRuntimeBundleReportsMCPConfigurationDiagnostics(t *testing.T) {
	cwd := mcpProject(t, `{"mcpServers":{"broken":{"description":"no transport"}}}`)

	bundle := buildMCPBundle(t, cwd)

	if bundle.MCP != nil {
		t.Fatal("an unusable server produced a manager")
	}
	var found *systemprompt.Diagnostic
	for index, diagnostic := range bundle.Prompt.Diagnostics {
		if diagnostic.Code == "mcp.configuration" {
			found = &bundle.Prompt.Diagnostics[index]
		}
	}
	if found == nil {
		t.Fatalf("diagnostics = %#v, want an mcp.configuration diagnostic", bundle.Prompt.Diagnostics)
	}
	if found.Severity != systemprompt.DiagnosticWarning {
		t.Errorf("severity = %v, want a warning", found.Severity)
	}
	if !strings.Contains(found.Message, `set "command" for a stdio server`) {
		t.Errorf("message = %q, want the loader's actionable text", found.Message)
	}
	// MCP diagnostics join the prompt's after composition, so they must
	// carry their whole source themselves (akonwi/kit#300).
	path := filepath.Join(cwd, ".mcp.json")
	digest := sha256.Sum256([]byte(path))
	want := systemprompt.Source{SectionID: "kit.mcp", ID: "mcp-config:" + hex.EncodeToString(digest[:]), Kind: systemprompt.SectionFeature, Path: path}
	if found.Source != want {
		t.Errorf("source = %+v, want %+v", found.Source, want)
	}
}

// A setup failure has no configuration file, so it is attributed to the MCP
// feature, with its message made safe for the wire.
func TestMCPDiagnosticWithoutAFileNamesTheFeature(t *testing.T) {
	got := mcpDiagnostic("  launch failed\x00\n", "")
	want := systemprompt.Diagnostic{
		Severity: systemprompt.DiagnosticWarning, Code: "mcp.configuration", Message: "launch failed\uFFFD",
		Source: systemprompt.Source{SectionID: "kit.mcp", ID: "kit.mcp", Kind: systemprompt.SectionFeature},
	}
	if got != want {
		t.Fatalf("diagnostic = %+v, want %+v", got, want)
	}
}

func TestRuntimeBundleWithoutMCPConfigurationBuildsNoManager(t *testing.T) {
	registry, err := skills.NewRegistry()
	if err != nil {
		t.Fatal(err)
	}
	builder, err := NewRuntimeBundleBuilder(RuntimeBundleOptions{Core: "core prompt", Registry: registry})
	if err != nil {
		t.Fatal(err)
	}
	cwd := t.TempDir()
	bundle, err := builder.Build(t.Context(), SessionRecord{ID: "session_1", CWD: cwd}, func() string { return cwd })
	if err != nil {
		t.Fatal(err)
	}
	if bundle.MCP != nil {
		t.Fatal("an unconfigured builder created a manager")
	}
}

func TestRuntimeBundleOptionsRequireLoaderAndLauncherTogether(t *testing.T) {
	registry, err := skills.NewRegistry()
	if err != nil {
		t.Fatal(err)
	}
	loader, err := mcpconfig.NewLoader(testPaths(t))
	if err != nil {
		t.Fatal(err)
	}
	_, err = NewRuntimeBundleBuilder(RuntimeBundleOptions{Core: "core", Registry: registry, MCPLoader: loader})
	if err == nil || !strings.Contains(err.Error(), "must be configured together") {
		t.Fatalf("err = %v, want a paired-configuration error", err)
	}
}

// The manager owns processes, so a cloned bundle must reference the same
// manager rather than a copy that a second runtime would close independently.
func TestCloneRuntimeBundleSharesTheMCPManager(t *testing.T) {
	cwd := mcpProject(t, `{"mcpServers":{"docs":{"command":"docs-server"}}}`)
	bundle := buildMCPBundle(t, cwd)

	cloned := cloneRuntimeBundle(bundle)

	if cloned.MCP != bundle.MCP {
		t.Fatal("clone produced a different manager reference")
	}
}

func TestRuntimeBundleOmitsCodeModeWhenNamespaceTakesItsName(t *testing.T) {
	cwd := mcpProject(t, `{"mcpServers":{"codemode":{"command":"docs-server"}}}`)
	bundle := buildMCPBundleWith(t, cwd, func() bool { return true })
	if bundle.MCPRun != nil {
		t.Fatal("code mode offered alongside a namespace with its name")
	}
	seen := map[string]bool{}
	for _, tool := range bundle.Tools {
		if seen[tool.Name()] {
			t.Fatalf("duplicate tool name %q", tool.Name())
		}
		seen[tool.Name()] = true
	}
}
