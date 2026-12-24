package droids

import (
	"context"
	_ "embed"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

const defaultSubQBaseURL = "https://api.subq.ai/v1"

// SubQ configures SubQ Savant through its OpenAI-compatible Chat Completions API.
// Snap uses the separate Decisions API and is not an agent model.
type SubQ struct {
	APIKey        string
	APIKeySource  APIKeySource
	BaseURL       string
	HTTPClient    *http.Client
	ErrorReporter ProviderErrorReporter
}

// SubQ's reviewed catalog lives separately so refreshing models.dev cannot
// replace its protocol contracts. Sources: docs.subq.ai/using-the-api/models/
// and docs.subq.ai/endpoints/chat-completions-api/.
//
//go:embed model_catalog_subq.json
var subQModelCatalog []byte

// SubQModels returns fresh copies of the documented Savant models. The output
// bound is the shared 4M input/output context ceiling, not a separate output cap.
// Prices are omitted: published rates are a temporary promotion and image and
// text input have different prices that the canonical Cost cannot represent.
func SubQModels() []Model {
	models := catalogModels(mustParseModelCatalog(subQModelCatalog), "subq", "subq")
	setModelBaseURL(models, defaultSubQBaseURL)
	return models
}

// SubQModel returns one documented SubQ Savant model.
func SubQModel(id string) (Model, bool) {
	for _, model := range SubQModels() {
		if model.ID == id {
			return model, true
		}
	}
	return Model{}, false
}

func (c SubQ) build() (providerEntry, error) {
	if c.APIKey != "" && c.APIKeySource != nil {
		return providerEntry{}, fmt.Errorf("droids: SubQ requires at most one API key source")
	}
	source := c.APIKeySource
	if c.APIKey != "" {
		source = func(context.Context) (string, error) { return c.APIKey, nil }
	}
	// Always use a provider-scoped source. Missing credentials must not fall
	// back to another provider's environment.
	if source == nil {
		source = func(context.Context) (string, error) { return "", nil }
	}
	baseURL := strings.TrimRight(c.BaseURL, "/")
	if baseURL == "" {
		baseURL = defaultSubQBaseURL
	}
	client := c.HTTPClient
	if client == nil {
		client = &http.Client{Timeout: 10 * time.Minute}
	}
	impl := &openAIChatProvider{name: "SubQ", id: "subq", keySource: source, baseURL: baseURL, client: client,
		errorReporter: c.ErrorReporter, encryptedReasoning: true, sessionHeader: "x-session-id"}
	entry := providerEntry{id: "subq", baseURL: baseURL, models: map[string]Model{}, stream: impl.stream, imagePolicy: subQImagePolicy,
		allowEmptyListing: true,
		validateReplay: func(_ context.Context, _ Model, messages []Message) error {
			_, err := openAIChatMessages("SubQ", "", messages, "subq")
			return err
		},
	}
	for _, model := range SubQModels() {
		model.BaseURL = baseURL
		entry.models[model.ID] = model
	}
	entry.listing = &subQModelSource{key: source, baseURL: baseURL, client: client}
	return entry, nil
}

func subQImagePolicy(model Model) ImagePolicy {
	if !containsString(model.Input, "image") {
		return ImagePolicy{}
	}
	return ImagePolicy{
		Placements: []ImagePlacement{ImagePlacementUser},
		Formats:    []string{ImageJPEG, ImagePNG, ImageWebP}, Sources: []ImageSourceKind{ImageSourceData},
		// SubQ's entire inline request limit is 25 MiB, including base64. Reserve
		// 1 MiB for envelopes; text also consumes the request budget.
		MaxRequestImageBytes: 24 << 20,
	}
}

type subQModelSource struct {
	key     APIKeySource
	baseURL string
	client  *http.Client
}

func (s *subQModelSource) restoreModels(context.Context) ([]Model, []Model, bool) {
	return nil, nil, false
}
func (s *subQModelSource) resetModels() []Model {
	models := SubQModels()
	setModelBaseURL(models, s.baseURL)
	return models
}
func (s *subQModelSource) refreshModels(ctx context.Context) (func() ([]Model, []Model, func(context.Context)), error) {
	key, err := s.key(ctx)
	if err != nil {
		return nil, err
	}
	if key == "" {
		return nil, errModelListingSkipped
	}
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.baseURL+"/models", nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+key)
	resp, err := s.client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("droids: SubQ model listing returned HTTP %d", resp.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, (1<<20)+1))
	if err != nil {
		return nil, err
	}
	if len(data) > 1<<20 {
		return nil, fmt.Errorf("droids: SubQ model listing exceeds 1 MiB")
	}
	var listing struct {
		Object string `json:"object"`
		Data   []struct {
			ID string `json:"id"`
		} `json:"data"`
	}
	if err := json.Unmarshal(data, &listing); err != nil {
		return nil, fmt.Errorf("droids: invalid SubQ model listing: %w", err)
	}
	if listing.Object != "list" || listing.Data == nil {
		return nil, fmt.Errorf("droids: invalid SubQ model listing envelope")
	}
	known := map[string]Model{}
	for _, model := range s.resetModels() {
		known[model.ID] = model
	}
	var models []Model
	for _, item := range listing.Data {
		// Unknown models need a reviewed capability contract; never infer that
		// Snap or a future model supports chat, tools, or Savant's limits.
		if model, ok := known[item.ID]; ok {
			models = append(models, model)
		}
	}
	return func() ([]Model, []Model, func(context.Context)) { return models, nil, nil }, nil
}
