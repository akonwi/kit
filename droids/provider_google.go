package droids

import (
	"context"
	"fmt"
	"net/http"
	"strings"
)

// provider_google.go — Google's Gemini models over the Interactions API
// (ADR 0077). Every request is a streamed, stateless interaction: the full
// canonical history is sent as steps with store=false, and thought signatures
// replay on thought steps.

const defaultGoogleBaseURL = "https://generativelanguage.googleapis.com/v1"

// Google configures Google's Gemini API provider, authenticated with a Gemini
// API key from Google AI Studio.
type Google struct {
	// APIKey authenticates requests (sent as x-goog-api-key). Configure at most
	// one of APIKey and APIKeySource.
	APIKey string
	// APIKeySource resolves a current key for each request.
	APIKeySource APIKeySource
	// BaseURL overrides the API root that /interactions is appended to.
	// Default: https://generativelanguage.googleapis.com/v1.
	BaseURL string
	// ID overrides the provider id. Default: "google".
	ID string
	// HTTPClient sends requests. Default: http.DefaultClient. Gemini 4 calls
	// can run for many minutes, so the client should not set a total timeout.
	HTTPClient *http.Client
	// ErrorReporter receives raw provider transport and stream failures.
	ErrorReporter ProviderErrorReporter
}

func (c Google) build() (providerEntry, error) {
	if c.APIKey != "" && c.APIKeySource != nil {
		return providerEntry{}, fmt.Errorf("droids: Google requires at most one of APIKey or APIKeySource")
	}
	id := c.ID
	if id == "" {
		id = "google"
	}
	baseURL := strings.TrimRight(c.BaseURL, "/")
	if baseURL == "" {
		baseURL = defaultGoogleBaseURL
	}
	source := c.APIKeySource
	if c.APIKey != "" {
		key := c.APIKey
		source = func(context.Context) (string, error) { return key, nil }
	}
	client := c.HTTPClient
	if client == nil {
		client = http.DefaultClient
	}
	impl := &googleInteractions{name: "Google", keySource: source, client: client, errorReporter: c.ErrorReporter}
	models := map[string]Model{}
	for _, model := range catalogModels(builtinModelCatalog, "google", id) {
		model.BaseURL = baseURL
		models[model.ID] = model
	}
	return providerEntry{id: id, catalogID: "google", baseURL: baseURL, models: models,
		stream: impl.stream, validateReplay: impl.validateReplay, imagePolicy: googleImagePolicy}, nil
}

// GoogleModels returns a fresh copy of the built-in Gemini API model catalog.
func GoogleModels() []Model {
	models := catalogModels(builtinModelCatalog, "google", "google")
	setModelBaseURL(models, defaultGoogleBaseURL)
	return models
}

// GoogleModel returns one model from the built-in Gemini API catalog.
func GoogleModel(id string) (Model, bool) {
	model, ok := catalogModel(builtinModelCatalog, "google", "google", id)
	model.BaseURL = defaultGoogleBaseURL
	return model, ok
}

// Gemini image limits. Inline data counts toward a 20 MB request limit, so
// images keep headroom for the text of a long conversation. Gemini tiles
// images at 768 px; a 3072 px long edge keeps screenshots legible.
const (
	googleMaxImageEdge         = 3072
	googleMaxRequestImageBytes = 15_000_000
)

// googleImagePolicy declares Gemini's image contract (ADR 0077). Gemini 3 and
// later accept images in function results; Gemini 2.5 and Gemma are not
// documented to.
func googleImagePolicy(model Model) ImagePolicy {
	if !containsString(model.Input, "image") {
		return ImagePolicy{}
	}
	placements := []ImagePlacement{ImagePlacementUser, ImagePlacementContext}
	if googleAcceptsToolResultImages(model.ID) {
		placements = append(placements, ImagePlacementToolResult)
	}
	return ImagePolicy{
		Placements:           placements,
		Formats:              []string{ImageJPEG, ImagePNG, ImageWebP},
		Sources:              []ImageSourceKind{ImageSourceData},
		Fit:                  longEdgeImageFit(googleMaxImageEdge),
		MaxRequestImageBytes: googleMaxRequestImageBytes,
	}
}

func googleAcceptsToolResultImages(modelID string) bool {
	return strings.HasPrefix(modelID, "gemini-") && !strings.HasPrefix(modelID, "gemini-2")
}
