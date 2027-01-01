package server

import (
	"context"
	"os"
	"slices"
	"testing"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/settings"
)

func TestLocalModelsAlongsideRemoteProviders(t *testing.T) {
	paths := apphome.FromHome(t.TempDir())
	if configs, err := loadLocalProviderConfigs(t.Context(), paths.LocalModels); len(configs) != 0 || err != nil {
		t.Fatalf("missing config = %v, %v", configs, err)
	}
	const config = `{"endpoints":[{"id":"local-ollama","baseURL":"http://127.0.0.1:11434/v1","models":[{"id":"glm-4.7-flash:q4_K_M","name":"GLM","contextWindow":8192,"maxOutputTokens":1024}]}]}`
	if err := os.WriteFile(paths.LocalModels, []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("OPENAI_API_KEY", "test-key")
	t.Setenv("OPENAI_CODEX_ACCESS_TOKEN", "")
	t.Setenv("OPENAI_CODEX_REFRESH_TOKEN", "")
	providers, sources, err := providersFromEnvironment(t.Context(), paths, nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	const localModel = "local-ollama/glm-4.7-flash:q4_K_M"
	const remoteModel = "openai/gpt-5.6-sol"
	for _, selector := range []string{localModel, remoteModel} {
		if _, err := providers.Resolve(selector); err != nil {
			t.Fatalf("resolve %s: %v", selector, err)
		}
	}
	availability := func(ctx context.Context) []string {
		return withLocalProviderIDs(availableProviderIDs(ctx, paths, sources), providers)
	}
	available := availability(t.Context())
	if !slices.Contains(available, "local-ollama") || !slices.Contains(available, "openai") {
		t.Fatalf("available providers = %v", available)
	}
	for _, selector := range []string{remoteModel, localModel} {
		defaults := sessionDefaults{providers: providers, availableProviders: availability, settings: func() (settings.Settings, error) {
			return settings.Settings{DefaultModel: selector}, nil
		}}
		if got, err := defaults.model(t.Context()); err != nil || got != selector {
			t.Fatalf("default = %q, %v; want %q", got, err, selector)
		}
	}
}
