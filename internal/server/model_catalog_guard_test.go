package server

import (
	"bytes"
	"fmt"
	"log/slog"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
	kitsession "github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/skills"
	"github.com/akonwi/kit/internal/storage"
)

// One model the contract can't carry must not cost clients the whole catalog:
// it is left out and logged, and the other models still list.
func TestModelCatalogOmitsModelsTheContractRejects(t *testing.T) {
	valid := droids.Model{Provider: "test", ID: "valid", Name: "Valid", API: droids.ModelAPIOpenAIResponses, ContextWindow: 100_000}
	noThinking := droids.Model{Provider: "test", ID: "no-thinking", Name: "No thinking", API: droids.ModelAPIOpenAIResponses,
		Reasoning: true, ContextWindow: 100_000}
	noContext := droids.Model{Provider: "test", ID: "no-context", Name: "No context", API: droids.ModelAPIOpenAIResponses}
	unsafeName := droids.Model{Provider: "test", ID: "unsafe-name", Name: "Unsafe\x1bname", API: droids.ModelAPIOpenAIResponses, ContextWindow: 100_000}
	catalog := catalogProviders{models: []droids.Model{noThinking, valid, noContext, unsafeName}}

	manager := newCatalogManager(t, catalog)
	var logs bytes.Buffer
	service := runtimeSessionService{manager: manager, logger: catalogLogger(&logs)}

	result, err := service.Models(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if err := result.Validate(); err != nil {
		t.Fatalf("catalog clients receive is invalid: %v", err)
	}
	want := protocol.ModelCatalog{Models: []protocol.ModelCapability{{
		ID: "test/valid", Name: "Valid", Provider: "test", API: "openai-responses", ContextWindow: 100_000,
		ThinkingLevels: []protocol.ThinkingLevel{protocol.ThinkingOff}, Inputs: []protocol.ModelInputKind{protocol.ModelInputText}, Available: true,
	}}}
	if !reflect.DeepEqual(result, want) {
		t.Fatalf("catalog = %+v, want %+v", result, want)
	}
	wantLogs := strings.Join([]string{
		`level=WARN msg="model omitted from catalog" model=test/no-context reason="model token limits are invalid"`,
		`level=WARN msg="model omitted from catalog" model=test/no-thinking reason="model thinking capabilities are invalid"`,
		`level=WARN msg="model omitted from catalog" model=test/unsafe-name reason="model identity, name, or provider is invalid"`,
	}, "\n") + "\n"
	if logs.String() != wantLogs {
		t.Fatalf("logs:\n%s\nwant:\n%s", logs.String(), wantLogs)
	}
}

// A provider listing more models than a catalog may carry loses the excess,
// not the catalog.
func TestModelCatalogKeepsWithinTheContractLimit(t *testing.T) {
	models := make([]droids.Model, protocol.MaxModelCatalogModels+1)
	for i := range models {
		models[i] = droids.Model{Provider: "test", ID: fmt.Sprintf("model-%04d", i), Name: "Model", API: droids.ModelAPIOpenAIResponses, ContextWindow: 100_000}
	}
	var logs bytes.Buffer
	service := runtimeSessionService{manager: newCatalogManager(t, catalogProviders{models: models}), logger: catalogLogger(&logs)}
	result, err := service.Models(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if err := result.Validate(); err != nil {
		t.Fatalf("catalog clients receive is invalid: %v", err)
	}
	if len(result.Models) != protocol.MaxModelCatalogModels || result.Models[len(result.Models)-1].ID != "test/model-2047" {
		t.Fatalf("catalog holds %d models ending at %q", len(result.Models), result.Models[len(result.Models)-1].ID)
	}
	if want := `level=WARN msg="model omitted from catalog" model=test/model-2048 reason="model catalog is full"` + "\n"; logs.String() != want {
		t.Fatalf("logs = %q, want %q", logs.String(), want)
	}
}

func newCatalogManager(t *testing.T, providers droids.Providers) *kitsession.Manager {
	t.Helper()
	store, err := storage.Open(t.Context(), filepath.Join(t.TempDir(), "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	registry, err := skills.NewRegistry()
	if err != nil {
		t.Fatal(err)
	}
	builder, err := kitsession.NewRuntimeBundleBuilder(kitsession.RuntimeBundleOptions{Core: "system", Registry: registry})
	if err != nil {
		t.Fatal(err)
	}
	manager, err := kitsession.NewManager(store, providers, builder)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(manager.Close)
	return manager
}

func catalogLogger(logs *bytes.Buffer) *slog.Logger {
	return slog.New(slog.NewTextHandler(logs, &slog.HandlerOptions{
		ReplaceAttr: func(_ []string, attr slog.Attr) slog.Attr {
			if attr.Key == slog.TimeKey {
				return slog.Attr{}
			}
			return attr
		},
	}))
}
