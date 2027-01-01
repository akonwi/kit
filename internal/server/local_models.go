package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"regexp"
	"slices"

	"github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
)

var localEndpointID = regexp.MustCompile(`^local-[a-z0-9][a-z0-9-]{0,62}$`)
var localTokenEnv = regexp.MustCompile(`^[A-Z_][A-Z0-9_]*$`)

type localEndpointConfig struct {
	ID       string `json:"id"`
	BaseURL  string `json:"baseURL"`
	TokenEnv string `json:"tokenEnv,omitempty"`
	Models   []struct {
		ID              string `json:"id"`
		Name            string `json:"name,omitempty"`
		ContextWindow   int    `json:"contextWindow"`
		MaxOutputTokens int    `json:"maxOutputTokens"`
		ReplayReasoning bool   `json:"replayReasoning,omitempty"`
	} `json:"models"`
}

// loadLocalProviderConfigs returns additional provider configs, or none if
// the server home has no local model configuration file.
func loadLocalProviderConfigs(ctx context.Context, path string) ([]droids.ProviderConfig, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	f, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("open local model configuration: %w", err)
	}
	defer f.Close()
	var doc struct {
		Endpoints []localEndpointConfig `json:"endpoints"`
	}
	const maxConfigSize = 1 << 20
	data, err := io.ReadAll(io.LimitReader(f, maxConfigSize+1))
	if err != nil || len(data) > maxConfigSize {
		return nil, fmt.Errorf("cannot read local model configuration (limit 1 MiB)")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&doc); err != nil {
		return nil, fmt.Errorf("decode local model configuration: %w", err)
	}
	if err := dec.Decode(new(any)); err != io.EOF {
		return nil, fmt.Errorf("expected one local model configuration document")
	}
	if len(doc.Endpoints) == 0 {
		return nil, fmt.Errorf("local model configuration requires at least one endpoint")
	}
	var configs []droids.ProviderConfig
	count := 0
	for _, endpoint := range doc.Endpoints {
		if !localEndpointID.MatchString(endpoint.ID) {
			return nil, fmt.Errorf("endpoint ID must start with local- and use lowercase letters, digits, or hyphens")
		}
		count += len(endpoint.Models)
		if count > contract.MaxModelCatalogModels {
			return nil, fmt.Errorf("too many configured local models")
		}
		cfg := droids.LocalChat{ID: endpoint.ID, BaseURL: endpoint.BaseURL}
		if endpoint.TokenEnv != "" {
			if !localTokenEnv.MatchString(endpoint.TokenEnv) {
				return nil, fmt.Errorf("endpoint %s has an invalid token environment variable name", endpoint.ID)
			}
			key := os.Getenv(endpoint.TokenEnv)
			if key == "" {
				return nil, fmt.Errorf("endpoint %s is missing its configured token environment variable", endpoint.ID)
			}
			cfg.APIKeySource = func(context.Context) (string, error) { return key, nil }
		}
		for _, model := range endpoint.Models {
			name := model.Name
			if name == "" {
				name = model.ID
			}
			capability := contract.ModelCapability{ID: endpoint.ID + "/" + model.ID, Provider: endpoint.ID, Name: name,
				API: string(droids.ModelAPIOpenAIChat), ContextWindow: model.ContextWindow, MaxOutputTokens: model.MaxOutputTokens,
				ThinkingLevels: []contract.ThinkingLevel{contract.ThinkingOff}, Inputs: []contract.ModelInputKind{contract.ModelInputText}}
			if err := capability.Validate(); err != nil {
				return nil, fmt.Errorf("invalid model configuration for endpoint %s: %w", endpoint.ID, err)
			}
			cfg.Models = append(cfg.Models, droids.LocalChatModel{ID: model.ID, Name: model.Name, ContextWindow: model.ContextWindow, MaxOutputTokens: model.MaxOutputTokens, ReplayReasoning: model.ReplayReasoning})
		}
		configs = append(configs, cfg)
	}
	return configs, nil
}

// Local provider IDs have a reserved prefix. Their availability is based on
// explicit configuration, not whether a cloud credential has been stored.
func withLocalProviderIDs(available []string, providers droids.Providers) []string {
	for _, id := range droids.ProviderIDs(providers) {
		if localEndpointID.MatchString(id) {
			available = append(available, id)
		}
	}
	slices.Sort(available)
	return available
}
