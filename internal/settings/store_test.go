package settings

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"

	"golang.org/x/sys/unix"
)

func newTestStore(t *testing.T, path string) *Store {
	t.Helper()
	store, err := NewStore(path)
	if err != nil {
		t.Fatalf("NewStore() error = %v", err)
	}
	return store
}

func TestLoadMissingSettingsUsesSystemTheme(t *testing.T) {
	t.Parallel()

	store := newTestStore(t, filepath.Join(t.TempDir(), "missing", "settings.json"))
	settings, warnings, err := store.Load()
	if err != nil {
		t.Fatalf("Load() error = %v", err)
	}
	if settings.Theme != "system" || len(warnings) != 0 {
		t.Fatalf("Load() = %#v, %v", settings, warnings)
	}
}

func TestLoadSelectedTheme(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"theme":"solarized"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	settings, warnings, err := newTestStore(t, path).Load()
	if err != nil || len(warnings) != 0 || settings.Theme != "solarized" {
		t.Fatalf("Load() = %#v, %v, %v", settings, warnings, err)
	}
}

func TestLoadInvalidThemeFallsBackWithWarning(t *testing.T) {
	t.Parallel()

	for name, document := range map[string]string{
		"wrong type": `{"theme":42}`,
		"unsafe":     `{"theme":"../escape"}`,
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			path := filepath.Join(t.TempDir(), "settings.json")
			if err := os.WriteFile(path, []byte(document), 0o600); err != nil {
				t.Fatal(err)
			}
			settings, warnings, err := newTestStore(t, path).Load()
			if err != nil {
				t.Fatalf("Load() error = %v", err)
			}
			if settings.Theme != "system" || len(warnings) != 1 || warnings[0].Field != "theme" {
				t.Fatalf("Load() = %#v, %#v", settings, warnings)
			}
		})
	}
}

func TestNewStoreRequiresAbsolutePath(t *testing.T) {
	t.Parallel()

	if _, err := NewStore("settings.json"); err == nil {
		t.Fatal("NewStore() unexpectedly accepted a relative path")
	}
}

func TestLoadRejectsOversizedFile(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, make([]byte, maxFileSize+1), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := newTestStore(t, path).Load(); err == nil || !strings.Contains(err.Error(), "file exceeds") {
		t.Fatalf("Load() error = %v", err)
	}
}

func TestLoadRejectsFIFO(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "settings.json")
	if err := unix.Mkfifo(path, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := newTestStore(t, path).Load(); err == nil || !strings.Contains(err.Error(), "not a regular file") {
		t.Fatalf("Load() error = %v", err)
	}
}

func TestLoadRejectsMalformedDocument(t *testing.T) {
	t.Parallel()

	for _, document := range [][]byte{
		[]byte(`[]`),
		[]byte(`{"theme":"a","theme":"b"}`),
		[]byte(`{} {}`),
		{0xff},
	} {
		path := filepath.Join(t.TempDir(), "settings.json")
		if err := os.WriteFile(path, document, 0o600); err != nil {
			t.Fatal(err)
		}
		if _, _, err := newTestStore(t, path).Load(); err == nil {
			t.Errorf("Load(%q) unexpectedly succeeded", document)
		}
	}
}

func TestUpdateThemePreservesUnknownSettings(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "settings.json")
	initial := `{
		"theme": "old",
		"pager": true,
		"workspace": {"paneRatio": 0.4},
		"future": [1, 2, 3]
	}`
	if err := os.WriteFile(path, []byte(initial), 0o600); err != nil {
		t.Fatal(err)
	}
	updated, err := newTestStore(t, path).UpdateTheme("new-theme")
	if err != nil {
		t.Fatalf("UpdateTheme() error = %v", err)
	}
	if updated.Theme != "new-theme" {
		t.Fatalf("Theme = %q", updated.Theme)
	}
	var document map[string]json.RawMessage
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(data, &document); err != nil {
		t.Fatalf("saved settings are malformed: %v", err)
	}
	for _, field := range []string{"pager", "workspace", "future"} {
		if _, ok := document[field]; !ok {
			t.Errorf("field %q was not preserved", field)
		}
	}
	var theme string
	if err := json.Unmarshal(document["theme"], &theme); err != nil || theme != "new-theme" {
		t.Fatalf("saved theme = %q, %v", theme, err)
	}
}

func TestUpdateThemeCreatesParentDirectory(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "nested", "settings.json")
	updated, err := newTestStore(t, path).UpdateTheme("cozy")
	if err != nil || updated.Theme != "cozy" {
		t.Fatalf("UpdateTheme() = %#v, %v", updated, err)
	}
	if _, err := os.Stat(path); err != nil {
		t.Fatalf("settings file was not created: %v", err)
	}
}

func TestUpdateThemeRejectsInvalidNameWithoutWriting(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "settings.json")
	if _, err := newTestStore(t, path).UpdateTheme("../escape"); err == nil {
		t.Fatal("UpdateTheme() unexpectedly succeeded")
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("settings file exists after rejected update: %v", err)
	}
}

func TestUpdateThemeDoesNotOverwriteMalformedSettings(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"theme":`), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := newTestStore(t, path).UpdateTheme("cozy"); err == nil {
		t.Fatal("UpdateTheme() unexpectedly succeeded")
	}
	data, err := os.ReadFile(path)
	if err != nil || string(data) != `{"theme":` {
		t.Fatalf("malformed settings changed to %q, %v", data, err)
	}
}

func TestUpdateThemeReportsWriteFailure(t *testing.T) {
	t.Parallel()

	parentFile := filepath.Join(t.TempDir(), "not-a-directory")
	if err := os.WriteFile(parentFile, []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	_, err := newTestStore(t, filepath.Join(parentFile, "settings.json")).UpdateTheme("cozy")
	if err == nil || (!strings.Contains(err.Error(), "read settings") && !strings.Contains(err.Error(), "create settings directory")) {
		t.Fatalf("UpdateTheme() error = %v", err)
	}
}

func TestStoreSerializesConcurrentUpdates(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "settings.json")
	store := newTestStore(t, path)
	names := []string{"one", "two", "three", "four", "five", "six"}
	var wait sync.WaitGroup
	errors := make(chan error, len(names))
	for _, name := range names {
		wait.Add(1)
		go func() {
			defer wait.Done()
			_, err := store.UpdateTheme(name)
			errors <- err
		}()
	}
	wait.Wait()
	close(errors)
	for err := range errors {
		if err != nil {
			t.Fatalf("concurrent UpdateTheme() error = %v", err)
		}
	}
	loaded, warnings, err := store.Load()
	if err != nil || len(warnings) != 0 {
		t.Fatalf("Load() = %#v, %v, %v", loaded, warnings, err)
	}
	found := false
	for _, name := range names {
		found = found || loaded.Theme == name
	}
	if !found {
		t.Fatalf("final theme = %q", loaded.Theme)
	}
}

func TestLoadDefaultModel(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"defaultModel":"openai-codex/gpt-5.6-sol"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	store, err := NewStore(path)
	if err != nil {
		t.Fatal(err)
	}
	loaded, warnings, err := store.Load()
	if err != nil {
		t.Fatal(err)
	}
	if len(warnings) != 0 || loaded.DefaultModel != "openai-codex/gpt-5.6-sol" {
		t.Fatalf("settings = %+v, warnings = %+v", loaded, warnings)
	}
}

func TestLoadCompactionModel(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"compactionModel":"anthropic/claude-sonnet-4-6"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	loaded, warnings, err := newTestStore(t, path).Load()
	if err != nil {
		t.Fatal(err)
	}
	if len(warnings) != 0 || loaded.CompactionModel != "anthropic/claude-sonnet-4-6" {
		t.Fatalf("settings = %+v, warnings = %+v", loaded, warnings)
	}
}

func TestInvalidCompactionModelFallsBack(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"compactionModel":"claude-sonnet"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	loaded, warnings, err := newTestStore(t, path).Load()
	if err != nil {
		t.Fatal(err)
	}
	if loaded.CompactionModel != "" || len(warnings) != 1 || warnings[0].Field != "compactionModel" {
		t.Fatalf("settings = %+v, warnings = %+v", loaded, warnings)
	}
}

func TestLoadModelOverrides(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "settings.json")
	document := `{"modelOverrides":{"anthropic/claude-sonnet-4-6":{"contextWindow":16000},"invalid":{"contextWindow":42},"openai/gpt":{"contextWindow":0}}}`
	if err := os.WriteFile(path, []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	loaded, warnings, err := newTestStore(t, path).Load()
	if err != nil {
		t.Fatal(err)
	}
	if got := loaded.ModelOverrides["anthropic/claude-sonnet-4-6"].ContextWindow; got != 16000 {
		t.Fatalf("contextWindow = %d, want 16000", got)
	}
	if len(loaded.ModelOverrides) != 1 || len(warnings) != 2 {
		t.Fatalf("overrides = %#v, warnings = %#v", loaded.ModelOverrides, warnings)
	}
}

func TestUpdateSetsAndClearsModelContextWindows(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"theme":"system","future":{"kept":true}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	store := newTestStore(t, path)
	updated, err := store.Update(Patch{ContextWindows: map[string]int{"openai-codex/gpt-5.6-sol": 1_000_000}})
	if err != nil {
		t.Fatal(err)
	}
	if updated.ModelOverrides["openai-codex/gpt-5.6-sol"].ContextWindow != 1_000_000 {
		t.Fatalf("updated settings = %+v", updated)
	}
	if _, err := store.Update(Patch{ContextWindows: map[string]int{"openai-codex/gpt-5.6-sol": 0}}); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(raw) != "{\n  \"future\": {\n    \"kept\": true\n  },\n  \"theme\": \"system\"\n}\n" {
		t.Fatalf("settings document = %s", raw)
	}
	// A null object of overrides is edited as an empty one.
	if err := os.WriteFile(path, []byte(`{"modelOverrides":null}`), 0o600); err != nil {
		t.Fatal(err)
	}
	if updated, err := store.Update(Patch{ContextWindows: map[string]int{"openai/gpt-5.6-sol": 400_000}}); err != nil ||
		updated.ModelOverrides["openai/gpt-5.6-sol"].ContextWindow != 400_000 {
		t.Fatalf("Update(null overrides) = %+v, %v", updated, err)
	}
}

func TestUpdateAppliesAPatchAndKeepsWhatItDoesNotTouch(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	original := `{
  "theme": "cozy",
  "defaultModel": "openai/gpt-5.6-sol",
  "compactionModel": "anthropic/claude-sonnet-4-6",
  "modelOverrides": {
    "openai/gpt-5.6-sol": {"contextWindow": 400000, "future": 1},
    "not-a-selector": {"contextWindow": 5},
    "anthropic/claude-sonnet-4-6": {"contextWindow": 200000}
  },
  "server": {"listen": "127.0.0.1:7777"}
}`
	if err := os.WriteFile(path, []byte(original), 0o600); err != nil {
		t.Fatal(err)
	}
	empty, long, off := "", PromptCacheLong, false
	updated, err := newTestStore(t, path).Update(Patch{
		DefaultModel: &empty, PromptCacheRetention: &long, ReadClaudeConfigs: &off,
		ContextWindows: map[string]int{"openai/gpt-5.6-sol": 0, "anthropic/claude-sonnet-4-6": 1_000_000, "openai-codex/gpt-5.6-sol": 272_000},
	})
	if err != nil {
		t.Fatal(err)
	}
	if updated.DefaultModel != "" || updated.CompactionModel != "anthropic/claude-sonnet-4-6" ||
		updated.PromptCacheRetention != PromptCacheLong || updated.ReadClaudeConfigs || updated.Theme != "cozy" || updated.ServerListen != "127.0.0.1:7777" {
		t.Fatalf("updated = %+v", updated)
	}
	want := map[string]ModelOverride{"anthropic/claude-sonnet-4-6": {ContextWindow: 1_000_000}, "openai-codex/gpt-5.6-sol": {ContextWindow: 272_000}}
	if len(updated.ModelOverrides) != len(want) || updated.ModelOverrides["anthropic/claude-sonnet-4-6"] != want["anthropic/claude-sonnet-4-6"] ||
		updated.ModelOverrides["openai-codex/gpt-5.6-sol"] != want["openai-codex/gpt-5.6-sol"] {
		t.Fatalf("overrides = %+v", updated.ModelOverrides)
	}
	var document struct {
		ModelOverrides map[string]map[string]int `json:"modelOverrides"`
	}
	raw, _ := os.ReadFile(path)
	if err := json.Unmarshal(raw, &document); err != nil {
		t.Fatal(err)
	}
	// The removed override keeps its unrecognized key, which loads without a
	// warning, and the invalid selector the patch did not name is left alone.
	if document.ModelOverrides["openai/gpt-5.6-sol"]["future"] != 1 || document.ModelOverrides["openai/gpt-5.6-sol"]["contextWindow"] != 0 ||
		document.ModelOverrides["not-a-selector"]["contextWindow"] != 5 {
		t.Fatalf("stored overrides = %v", document.ModelOverrides)
	}
}

func TestUpdateKeepsASymlinkedSettingsFile(t *testing.T) {
	t.Parallel()
	directory := t.TempDir()
	target := filepath.Join(directory, "dotfiles", "kit-settings.json")
	if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(target, []byte(`{"theme":"cozy"}`), 0o640); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(directory, "settings.json")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	model := "openai/gpt-5.6-sol"
	if _, err := newTestStore(t, link).Update(Patch{DefaultModel: &model}); err != nil {
		t.Fatal(err)
	}
	if info, err := os.Lstat(link); err != nil || info.Mode()&os.ModeSymlink == 0 {
		t.Fatalf("settings path is no longer a symlink: %v, %v", info, err)
	}
	info, err := os.Stat(target)
	if err != nil || info.Mode().Perm() != 0o640 {
		t.Fatalf("target = %v, %v; want mode 0640", info, err)
	}
	if raw, _ := os.ReadFile(target); string(raw) != "{\n  \"defaultModel\": \"openai/gpt-5.6-sol\",\n  \"theme\": \"cozy\"\n}\n" {
		t.Fatalf("target document = %s", raw)
	}
	if entries, _ := os.ReadDir(filepath.Dir(target)); len(entries) != 1 {
		t.Fatalf("temporary files left behind: %v", entries)
	}
}

func TestAnEmptyPatchLeavesTheFileAlone(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	original := `{ "theme" : "cozy" }`
	if err := os.WriteFile(path, []byte(original), 0o600); err != nil {
		t.Fatal(err)
	}
	if updated, err := newTestStore(t, path).Update(Patch{}); err != nil || updated.Theme != "cozy" {
		t.Fatalf("Update() = %+v, %v", updated, err)
	}
	if raw, _ := os.ReadFile(path); string(raw) != original {
		t.Fatalf("settings document = %s", raw)
	}
}

func TestUpdateRejectsAnInvalidPatchWithoutWriting(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"modelOverrides":[]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	store := newTestStore(t, path)
	selector, retention := "no-slash", "forever"
	for _, patch := range []Patch{
		{DefaultModel: &selector},
		{CompactionModel: &selector},
		{PromptCacheRetention: &retention},
		{ContextWindows: map[string]int{"openai/gpt-5.6-sol": -1}},
		// The stored overrides are not an object, so they cannot be edited.
		{ContextWindows: map[string]int{"openai/gpt-5.6-sol": 1}},
	} {
		if _, err := store.Update(patch); err == nil {
			t.Errorf("Update(%+v) succeeded", patch)
		}
	}
	if raw, _ := os.ReadFile(path); string(raw) != `{"modelOverrides":[]}` {
		t.Fatalf("settings document = %s", raw)
	}
}

func TestUpdateDiffWrapLinesPersistsPreferenceAndUnknownFields(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"future":{"enabled":true}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	store := newTestStore(t, path)
	updated, err := store.UpdateDiffWrapLines(true)
	if err != nil {
		t.Fatal(err)
	}
	if !updated.DiffWrapLines {
		t.Fatal("updated wrapping preference is false")
	}
	loaded, warnings, err := store.Load()
	if err != nil || len(warnings) != 0 || !loaded.DiffWrapLines {
		t.Fatalf("Load() = %#v, %v, %v", loaded, warnings, err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"diffWrapLines": true`) || !strings.Contains(string(data), `"future"`) {
		t.Fatalf("settings = %s", data)
	}
}

func TestUpdateDiffLayoutPersistsPreferenceAndUnknownFields(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"future":{"enabled":true}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	store := newTestStore(t, path)
	updated, err := store.UpdateDiffLayout(DiffLayoutSplit)
	if err != nil || updated.DiffLayout != DiffLayoutSplit {
		t.Fatalf("UpdateDiffLayout() = %#v, %v", updated, err)
	}
	loaded, warnings, err := store.Load()
	if err != nil || len(warnings) != 0 || loaded.DiffLayout != DiffLayoutSplit {
		t.Fatalf("Load() = %#v, %v, %v", loaded, warnings, err)
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(data), `"diffLayout": "split"`) || !strings.Contains(string(data), `"future"`) {
		t.Fatalf("settings = %s", data)
	}
}

func TestUpdateDiffLayoutRejectsUnknownLayoutWithoutWriting(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if _, err := newTestStore(t, path).UpdateDiffLayout("columns"); err == nil {
		t.Fatal("UpdateDiffLayout() unexpectedly succeeded")
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("settings file exists after rejected update: %v", err)
	}
}

func TestLoadDiffLayout(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		document string
		layout   string
		warned   bool
	}{
		{`{}`, DiffLayoutUnified, false},
		{`{"diffLayout":"unified"}`, DiffLayoutUnified, false},
		{`{"diffLayout":"split"}`, DiffLayoutSplit, false},
		{`{"diffLayout":"columns"}`, DiffLayoutUnified, true},
		{`{"diffLayout":true}`, DiffLayoutUnified, true},
	} {
		path := filepath.Join(t.TempDir(), "settings.json")
		if err := os.WriteFile(path, []byte(test.document), 0o600); err != nil {
			t.Fatal(err)
		}
		loaded, warnings, err := newTestStore(t, path).Load()
		if err != nil || loaded.DiffLayout != test.layout || (len(warnings) == 1 && warnings[0].Field == "diffLayout") != test.warned {
			t.Errorf("Load(%s) = %q, %v, %v; want %q, warned %v", test.document, loaded.DiffLayout, warnings, err, test.layout, test.warned)
		}
	}
	missing, _, err := newTestStore(t, filepath.Join(t.TempDir(), "settings.json")).Load()
	if err != nil || missing.DiffLayout != DiffLayoutUnified {
		t.Fatalf("Load(missing) = %q, %v", missing.DiffLayout, err)
	}
}

func TestLoadWorkspacePanes(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		document string
		panes    string
		warned   bool
	}{
		{`{}`, WorkspacePanesRex, false},
		{`{"workspacePanes":"rex"}`, WorkspacePanesRex, false},
		{`{"workspacePanes":"tabs"}`, WorkspacePanesTabs, false},
		{`{"workspacePanes":"tmux"}`, WorkspacePanesRex, true},
		{`{"workspacePanes":false}`, WorkspacePanesRex, true},
	} {
		path := filepath.Join(t.TempDir(), "settings.json")
		if err := os.WriteFile(path, []byte(test.document), 0o600); err != nil {
			t.Fatal(err)
		}
		loaded, warnings, err := newTestStore(t, path).Load()
		if err != nil || loaded.WorkspacePanes != test.panes || (len(warnings) == 1 && warnings[0].Field == "workspacePanes") != test.warned {
			t.Errorf("Load(%s) = %q, %v, %v; want %q, warned %v", test.document, loaded.WorkspacePanes, warnings, err, test.panes, test.warned)
		}
	}
}

func TestLoadPromptCacheRetention(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name     string
		document string
		want     string
		warning  string
	}{
		{name: "default", document: `{}`, want: PromptCacheShort},
		{name: "short", document: `{"promptCacheRetention":"short"}`, want: PromptCacheShort},
		{name: "long", document: `{"promptCacheRetention":"long"}`, want: PromptCacheLong},
		{name: "unknown value", document: `{"promptCacheRetention":"1h"}`, want: PromptCacheShort, warning: `settings field "promptCacheRetention": must be "short" or "long"; using short`},
		{name: "wrong type", document: `{"promptCacheRetention":true}`, want: PromptCacheShort, warning: `settings field "promptCacheRetention": must be "short" or "long"; using short`},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			path := filepath.Join(t.TempDir(), "settings.json")
			if err := os.WriteFile(path, []byte(test.document), 0o600); err != nil {
				t.Fatal(err)
			}
			settings, warnings, err := newTestStore(t, path).Load()
			if err != nil {
				t.Fatalf("Load() error = %v", err)
			}
			var gotWarning string
			if len(warnings) == 1 {
				gotWarning = warnings[0].Error()
			}
			if settings.PromptCacheRetention != test.want || gotWarning != test.warning || len(warnings) > 1 {
				t.Fatalf("Load() retention = %q, warnings = %v; want %q, %q", settings.PromptCacheRetention, warnings, test.want, test.warning)
			}
		})
	}
}

func TestLoadMissingSettingsUsesShortPromptCacheRetention(t *testing.T) {
	t.Parallel()

	settings, _, err := newTestStore(t, filepath.Join(t.TempDir(), "settings.json")).Load()
	if err != nil || settings.PromptCacheRetention != PromptCacheShort {
		t.Fatalf("Load() retention = %q, %v; want %q", settings.PromptCacheRetention, err, PromptCacheShort)
	}
}

func TestLoadReadClaudeConfigs(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name     string
		document string
		want     bool
		warning  string
	}{
		{name: "default", document: `{}`, want: true},
		{name: "enabled", document: `{"readClaudeConfigs":true}`, want: true},
		{name: "disabled", document: `{"readClaudeConfigs":false}`, want: false},
		{name: "wrong type", document: `{"readClaudeConfigs":"no"}`, want: true, warning: `settings field "readClaudeConfigs": must be a boolean; using true`},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			path := filepath.Join(t.TempDir(), "settings.json")
			if err := os.WriteFile(path, []byte(test.document), 0o600); err != nil {
				t.Fatal(err)
			}
			settings, warnings, err := newTestStore(t, path).Load()
			if err != nil {
				t.Fatalf("Load() error = %v", err)
			}
			var gotWarning string
			if len(warnings) == 1 {
				gotWarning = warnings[0].Error()
			}
			if settings.ReadClaudeConfigs != test.want || gotWarning != test.warning || len(warnings) > 1 {
				t.Fatalf("Load() readClaudeConfigs = %v, warnings = %v; want %v, %q", settings.ReadClaudeConfigs, warnings, test.want, test.warning)
			}
		})
	}
}

func TestLoadMCPCodeMode(t *testing.T) {
	t.Parallel()

	for _, test := range []struct {
		name     string
		document string
		want     bool
		warning  string
	}{
		{name: "default", document: `{}`, want: true},
		{name: "no code mode field", document: `{"mcp":{}}`, want: true},
		{name: "enabled", document: `{"mcp":{"codeMode":true}}`, want: true},
		{name: "disabled", document: `{"mcp":{"codeMode":false}}`, want: false},
		{name: "wrong type", document: `{"mcp":{"codeMode":"no"}}`, want: true, warning: `settings field "mcp.codeMode": must be a boolean; using true`},
		{name: "not an object", document: `{"mcp":false}`, want: true, warning: `settings field "mcp": must be an object; ignoring`},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			path := filepath.Join(t.TempDir(), "settings.json")
			if err := os.WriteFile(path, []byte(test.document), 0o600); err != nil {
				t.Fatal(err)
			}
			settings, warnings, err := newTestStore(t, path).Load()
			if err != nil {
				t.Fatalf("Load() error = %v", err)
			}
			var gotWarning string
			if len(warnings) == 1 {
				gotWarning = warnings[0].Error()
			}
			if settings.MCPCodeMode != test.want || gotWarning != test.warning || len(warnings) > 1 {
				t.Fatalf("Load() MCPCodeMode = %v, warnings = %v; want %v, %q", settings.MCPCodeMode, warnings, test.want, test.warning)
			}
		})
	}
}

func TestLoadMissingSettingsReadsClaudeConfigs(t *testing.T) {
	t.Parallel()

	settings, _, err := newTestStore(t, filepath.Join(t.TempDir(), "settings.json")).Load()
	if err != nil || !settings.ReadClaudeConfigs {
		t.Fatalf("Load() readClaudeConfigs = %v, %v; want true", settings.ReadClaudeConfigs, err)
	}
}

func TestLoadServerListen(t *testing.T) {
	t.Parallel()
	cases := []struct {
		document string
		listen   string
		warning  string
	}{
		{document: `{}`},
		{document: `{"server":{"listen":"127.0.0.1:7777"}}`, listen: "127.0.0.1:7777"},
		{document: `{"server":{"listen":"0.0.0.0:7777"}}`, listen: "0.0.0.0:7777"},
		{document: `{"server":{"listen":"192.168.1.10:7777"}}`, warning: "server.listen"},
		{document: `{"server":{"listen":7777}}`, warning: "server.listen"},
		{document: `{"server":"127.0.0.1:7777"}`, warning: "server"},
	}
	for _, test := range cases {
		path := filepath.Join(t.TempDir(), "settings.json")
		if err := os.WriteFile(path, []byte(test.document), 0o600); err != nil {
			t.Fatal(err)
		}
		loaded, warnings, err := newTestStore(t, path).Load()
		if err != nil {
			t.Fatalf("%s: Load() error = %v", test.document, err)
		}
		if loaded.ServerListen != test.listen {
			t.Errorf("%s: ServerListen = %q, want %q", test.document, loaded.ServerListen, test.listen)
		}
		if test.warning == "" && len(warnings) != 0 || test.warning != "" && (len(warnings) != 1 || warnings[0].Field != test.warning) {
			t.Errorf("%s: warnings = %+v, want field %q", test.document, warnings, test.warning)
		}
	}
}

func TestLoadServerAllowedHostsAndOrigins(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	document := `{"server":{
		"allowedHosts":["Studio.Tail3f2a.TS.net","studio.tail3f2a.ts.net","bad_host","192.168.1.10"],
		"allowedOrigins":["https://Studio.Tail3f2a.ts.net","https://studio.tail3f2a.ts.net/path"]
	}}`
	if err := os.WriteFile(path, []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	loaded, warnings, err := newTestStore(t, path).Load()
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(loaded.ServerAllowedHosts, ","); got != "studio.tail3f2a.ts.net,192.168.1.10" {
		t.Errorf("ServerAllowedHosts = %q", got)
	}
	if got := strings.Join(loaded.ServerAllowedOrigins, ","); got != "https://studio.tail3f2a.ts.net" {
		t.Errorf("ServerAllowedOrigins = %q", got)
	}
	if len(warnings) != 2 || warnings[0].Field != "server.allowedHosts" || warnings[1].Field != "server.allowedOrigins" {
		t.Errorf("warnings = %+v, want one each for the invalid host and origin", warnings)
	}

	if err := os.WriteFile(path, []byte(`{"server":{"allowedHosts":"studio.ts.net"}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	loaded, warnings, err = newTestStore(t, path).Load()
	if err != nil {
		t.Fatal(err)
	}
	if loaded.ServerAllowedHosts != nil || len(warnings) != 1 || warnings[0].Field != "server.allowedHosts" {
		t.Errorf("non-list allowedHosts: hosts = %q, warnings = %+v", loaded.ServerAllowedHosts, warnings)
	}
}

func TestUpdateServerAccessKeepsOtherSettings(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	document := `{"theme":"dusk","server":{"allowedHosts":["kit.example.com","bad host"],"allowedOrigins":["https://app.example.com"],"futureField":1}}`
	if err := os.WriteFile(path, []byte(document), 0o600); err != nil {
		t.Fatal(err)
	}
	store := newTestStore(t, path)
	updated, err := store.UpdateServerAccess(ServerAccessChange{
		SetListen: true, Listen: "127.0.0.1:7777",
		AddHosts: []string{"Studio.Tail3f2a.ts.net", "studio.tail3f2a.ts.net", "KIT.example.com"},
	})
	if err != nil {
		t.Fatalf("UpdateServerAccess() error = %v", err)
	}
	if updated.ServerListen != "127.0.0.1:7777" || !slices.Equal(updated.ServerAllowedHosts, []string{"kit.example.com", "studio.tail3f2a.ts.net"}) {
		t.Fatalf("updated = %+v", updated)
	}
	data, _ := os.ReadFile(path)
	want := `{
  "server": {
    "allowedHosts": [
      "kit.example.com",
      "bad host",
      "studio.tail3f2a.ts.net"
    ],
    "allowedOrigins": [
      "https://app.example.com"
    ],
    "futureField": 1,
    "listen": "127.0.0.1:7777"
  },
  "theme": "dusk"
}
`
	if string(data) != want {
		t.Fatalf("file =\n%s\nwant\n%s", data, want)
	}

	// Removing a host keeps the entries it does not name, including invalid
	// ones; leaving listen unset keeps it.
	if _, err := store.UpdateServerAccess(ServerAccessChange{RemoveHosts: []string{"STUDIO.tail3f2a.ts.net"}}); err != nil {
		t.Fatal(err)
	}
	data, _ = os.ReadFile(path)
	want = `{
  "server": {
    "allowedHosts": [
      "kit.example.com",
      "bad host"
    ],
    "allowedOrigins": [
      "https://app.example.com"
    ],
    "futureField": 1,
    "listen": "127.0.0.1:7777"
  },
  "theme": "dusk"
}
`
	if string(data) != want {
		t.Fatalf("file after removal =\n%s\nwant\n%s", data, want)
	}
	for _, invalid := range []ServerAccessChange{
		{SetListen: true, Listen: "192.168.1.10:7777"},
		{AddHosts: []string{"bad host"}},
	} {
		if _, err := store.UpdateServerAccess(invalid); err == nil {
			t.Errorf("UpdateServerAccess(%+v) succeeded", invalid)
		}
	}
}

func TestUpdateServerAccessRemovesEmptiedSettings(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	store := newTestStore(t, path)
	if _, err := store.UpdateServerAccess(ServerAccessChange{SetListen: true, Listen: "127.0.0.1:7777", AddHosts: []string{"kit.example.com"}}); err != nil {
		t.Fatal(err)
	}
	if _, err := store.UpdateServerAccess(ServerAccessChange{SetListen: true, RemoveHosts: []string{"kit.example.com"}}); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(path); string(data) != "{}\n" {
		t.Fatalf("file = %q", data)
	}
}

func TestUpdateServerAccessRefusesAMalformedHostList(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"server":{"allowedHosts":"kit.example.com"}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	_, err := newTestStore(t, path).UpdateServerAccess(ServerAccessChange{AddHosts: []string{"studio.tail3f2a.ts.net"}})
	if err == nil || err.Error() != `update server access: settings field "server.allowedHosts" is not an array` {
		t.Fatalf("error = %v", err)
	}
}

func TestUpdateMCPCodeModeKeepsTheRestOfTheMCPObject(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"theme":"cozy","mcp":{"future":1}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	store := newTestStore(t, path)
	on, off := true, false
	for _, test := range []struct {
		patch *bool
		file  string
	}{
		{&off, `{"mcp":{"codeMode":false,"future":1},"theme":"cozy"}`},
		{&on, `{"mcp":{"future":1},"theme":"cozy"}`},
	} {
		updated, err := store.Update(Patch{MCPCodeMode: test.patch})
		if err != nil || updated.MCPCodeMode != *test.patch {
			t.Fatalf("Update(%t) = %+v, %v", *test.patch, updated, err)
		}
		raw, _ := os.ReadFile(path)
		var got, want any
		if json.Unmarshal(raw, &got) != nil || json.Unmarshal([]byte(test.file), &want) != nil || !reflect.DeepEqual(got, want) {
			t.Fatalf("file after Update(%t) = %s; want %s", *test.patch, raw, test.file)
		}
	}
}

func TestUpdateMCPCodeModeRemovesAnEmptiedMCPObject(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"mcp":{"codeMode":false}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	on := true
	if _, err := newTestStore(t, path).Update(Patch{MCPCodeMode: &on}); err != nil {
		t.Fatal(err)
	}
	if raw, _ := os.ReadFile(path); strings.TrimSpace(string(raw)) != "{}" {
		t.Fatalf("file = %s; want {}", raw)
	}
}

func TestUpdateMCPCodeModeRefusesAMalformedMCPObject(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"mcp":true}`), 0o600); err != nil {
		t.Fatal(err)
	}
	on := true
	_, err := newTestStore(t, path).Update(Patch{MCPCodeMode: &on})
	if !errors.Is(err, ErrMalformed) || err.Error() != `update settings: settings field "mcp" is not an object` {
		t.Fatalf("error = %v", err)
	}
	if raw, _ := os.ReadFile(path); string(raw) != `{"mcp":true}` {
		t.Fatalf("file = %s; want it unchanged", raw)
	}
}

func TestUpdateWorkspacePanesPersistsPreferenceAndUnknownFields(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if err := os.WriteFile(path, []byte(`{"future":{"enabled":true}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	store := newTestStore(t, path)
	for _, panes := range []string{WorkspacePanesTabs, WorkspacePanesRex} {
		updated, err := store.UpdateWorkspacePanes(panes)
		if err != nil || updated.WorkspacePanes != panes {
			t.Fatalf("UpdateWorkspacePanes(%q) = %#v, %v", panes, updated, err)
		}
		loaded, warnings, err := store.Load()
		if err != nil || len(warnings) != 0 || loaded.WorkspacePanes != panes {
			t.Fatalf("Load() after %q = %#v, %v, %v", panes, loaded, warnings, err)
		}
		data, err := os.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(data), `"workspacePanes": "`+panes+`"`) || !strings.Contains(string(data), `"future"`) {
			t.Fatalf("settings = %s", data)
		}
	}
}

func TestUpdateWorkspacePanesRejectsUnknownValuesWithoutWriting(t *testing.T) {
	t.Parallel()
	path := filepath.Join(t.TempDir(), "settings.json")
	if _, err := newTestStore(t, path).UpdateWorkspacePanes("tmux"); err == nil {
		t.Fatal("UpdateWorkspacePanes() unexpectedly succeeded")
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatalf("settings file exists after rejected update: %v", err)
	}
}

func TestMCPResourceReactionsSetting(t *testing.T) {
	t.Parallel()
	store := newTestStore(t, filepath.Join(t.TempDir(), "settings.json"))
	check := func(enabled bool, warning string) {
		t.Helper()
		current, warnings, err := store.Load()
		if err != nil || current.MCPResourceReactions != enabled {
			t.Fatalf("resource reactions = %v, want %v; load error = %v", current.MCPResourceReactions, enabled, err)
		}
		if warning == "" && len(warnings) != 0 || warning != "" && (len(warnings) != 1 || warnings[0].Field != warning) {
			t.Fatalf("warnings = %v, want %q", warnings, warning)
		}
	}
	check(true, "")
	for _, tc := range []struct {
		json string
		want bool
		warn string
	}{
		{`{}`, true, ""},
		{`{"mcp":{"codeMode":false}}`, true, ""},
		{`{"mcp":{"resourceReactions":true}}`, true, ""},
		{`{"mcp":{"resourceReactions":false}}`, false, ""},
		{`{"mcp":{"resourceReactions":null}}`, false, "mcp.resourceReactions"},
		{`{"mcp":{"resourceReactions":"false"}}`, false, "mcp.resourceReactions"},
	} {
		if err := os.WriteFile(store.path, []byte(tc.json), 0o600); err != nil {
			t.Fatal(err)
		}
		check(tc.want, tc.warn)
	}
	if err := os.WriteFile(store.path, []byte(`{"mcp":{"resourceReactions":false}}`), 0o600); err != nil {
		t.Fatal(err)
	}
	codeMode := false
	updated, err := store.Update(Patch{MCPCodeMode: &codeMode})
	if err != nil || updated.MCPResourceReactions || updated.MCPCodeMode {
		t.Fatalf("unrelated MCP patch did not preserve the opt-out: %+v (%v)", updated, err)
	}
	check(false, "")
}
