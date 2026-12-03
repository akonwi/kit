package droids

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

// The ChatGPT Codex models endpoint lists the models an account may use. It
// filters the list by the Codex client version a request names, so Droids
// names the reviewed version whose models it supports. Raise it deliberately,
// with the reviewed catalog, after checking the models it adds.
const openAICodexClientVersion = "0.173.0"

const (
	openAICodexModelsTimeout = 15 * time.Second
	// maxOpenAICodexModelsResponse bounds the response, which carries prompt
	// templates and is several hundred kilobytes for ten models.
	maxOpenAICodexModelsResponse = 16 << 20
	// maxOpenAICodexListedModels bounds the models one listing may add.
	maxOpenAICodexListedModels = 256
	// maxOpenAICodexRetainedModels bounds the unlisted models a cached
	// listing keeps serving.
	maxOpenAICodexRetainedModels = 256
	maxOpenAICodexContextWindow  = 10_000_000
	openAICodexModelCacheVersion = 1
)

// openAICodexListing is one account's Codex models: those the provider lists
// and those it serves without listing.
type openAICodexListing struct {
	scope    string
	listed   []Model
	unlisted []Model
}

// openAICodexModelSource fetches, merges and caches the account's listing. It
// owns the last listing it produced so it can keep serving models that drop
// out of later ones.
type openAICodexModelSource struct {
	provider *openAICodexProvider
	cache    ModelCatalogCache
	// peekScope reports the configured account's scope without refreshing
	// credentials, or "" when there is none.
	peekScope func(context.Context) string
	now       func() time.Time

	// mu guards previous, the listing last restored, committed or reset, and
	// generation, which numbers those changes so only the latest is cached.
	mu         sync.Mutex
	previous   openAICodexListing
	generation uint64
	// persisting is a one-slot semaphore serializing cache writes; a caller
	// stops waiting for it when its context ends.
	persisting chan struct{}
}

// restore loads the cached listing when it belongs to the configured account.
func (s *openAICodexModelSource) restore(ctx context.Context) (openAICodexListing, bool) {
	if s.cache == nil {
		return openAICodexListing{}, false
	}
	data, err := s.cache.Load(ctx)
	if err != nil {
		return openAICodexListing{}, false
	}
	listing, err := parseOpenAICodexModelCache(data)
	if err != nil || listing.scope == "" || listing.scope != s.peekScope(ctx) {
		return openAICodexListing{}, false
	}
	s.mu.Lock()
	s.previous = listing
	s.mu.Unlock()
	return listing, true
}

// refresh fetches the account's listing. It refuses a listing whose account
// stopped being the configured one while it was fetched. The returned commit
// merges the listing with the reviewed catalog and the listing last
// committed, records it, and returns it with a persist function that caches
// it; the registry commits only a refresh it accepts and persists after
// releasing its locks. Without credentials, a provider listing an account's
// models returns to the reviewed catalog.
func (s *openAICodexModelSource) refresh(ctx context.Context) (func() (openAICodexListing, func(context.Context)), error) {
	fetched, scope, err := s.provider.fetchModels(ctx)
	if errors.Is(err, errModelListingSkipped) {
		s.mu.Lock()
		applied := s.previous.scope
		s.mu.Unlock()
		if applied == "" {
			return nil, err
		}
		return func() (openAICodexListing, func(context.Context)) { return s.reset(), nil }, nil
	}
	if err != nil {
		return nil, err
	}
	if !slices.ContainsFunc(fetched, func(candidate openAICodexFetchedModel) bool { return candidate.listed }) {
		return nil, fmt.Errorf("OpenAI Codex listed no usable models")
	}
	if s.peekScope(ctx) != scope {
		return nil, errModelListingSkipped
	}
	return func() (openAICodexListing, func(context.Context)) {
		s.mu.Lock()
		previous := s.previous
		if previous.scope != scope {
			previous = openAICodexListing{}
		}
		listing := mergeOpenAICodexListing(scope, fetched, previous)
		s.previous = listing
		s.generation++
		generation := s.generation
		s.mu.Unlock()
		return listing, func(ctx context.Context) { s.persist(ctx, listing, generation) }
	}, nil
}

// persist caches listing unless a later commit or reset has replaced it.
func (s *openAICodexModelSource) persist(ctx context.Context, listing openAICodexListing, generation uint64) {
	if s.cache == nil {
		return
	}
	select {
	case s.persisting <- struct{}{}:
		defer func() { <-s.persisting }()
	case <-ctx.Done():
		return
	}
	s.mu.Lock()
	latest := s.generation == generation
	s.mu.Unlock()
	if !latest {
		return
	}
	if data, err := encodeOpenAICodexModelCache(listing, s.now()); err == nil {
		// The listing is applied even when it can't be cached.
		_ = s.cache.Store(ctx, data)
	}
}

// reset forgets the account's listing and returns the reviewed one. The cache
// stays, since it is only restored for its own account.
func (s *openAICodexModelSource) reset() openAICodexListing {
	s.mu.Lock()
	s.previous = openAICodexListing{}
	s.generation++
	s.mu.Unlock()
	return openAICodexListing{listed: OpenAICodexModels()}
}

func (s *openAICodexModelSource) restoreModels(ctx context.Context) ([]Model, []Model, bool) {
	listing, ok := s.restore(ctx)
	return listing.listed, listing.unlisted, ok
}

func (s *openAICodexModelSource) refreshModels(ctx context.Context) (func() ([]Model, []Model, func(context.Context)), error) {
	commit, err := s.refresh(ctx)
	if err != nil {
		return nil, err
	}
	return func() ([]Model, []Model, func(context.Context)) {
		listing, persist := commit()
		return listing.listed, listing.unlisted, persist
	}, nil
}

func (s *openAICodexModelSource) resetModels() []Model { return s.reset().listed }

// openAICodexFetchedModel is one projected model from the endpoint.
type openAICodexFetchedModel struct {
	model  Model
	listed bool
}

// fetchModels requests the account's model listing.
func (p *openAICodexProvider) fetchModels(ctx context.Context) ([]openAICodexFetchedModel, string, error) {
	credentials, err := p.credentials.resolve(ctx)
	if err != nil {
		var credentialErr *OpenAICodexCredentialError
		if errors.As(err, &credentialErr) && credentialErr.PublicMessage == openAICodexCredentialsNotConfigured {
			return nil, "", errModelListingSkipped
		}
		return nil, "", err
	}
	if err := validateOpenAICodexAccess(credentials, p.now()); err != nil {
		return nil, "", err
	}
	ctx, cancel := context.WithTimeout(ctx, openAICodexModelsTimeout)
	defer cancel()
	endpoint := p.baseURL + "/models?client_version=" + url.QueryEscape(openAICodexClientVersion)
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, "", fmt.Errorf("create OpenAI Codex models request: %w", err)
	}
	request.Header.Set("Authorization", "Bearer "+credentials.AccessToken)
	request.Header.Set("chatgpt-account-id", credentials.AccountID)
	request.Header.Set("originator", p.originator)
	request.Header.Set("User-Agent", "droids/openai-codex")
	request.Header.Set("Accept", "application/json")
	if openAICodexFedRAMP(credentials) {
		request.Header.Set("X-OpenAI-Fedramp", "true")
	}
	response, err := p.httpClient.Do(request)
	if err != nil {
		if ctx.Err() != nil {
			return nil, "", fmt.Errorf("fetch OpenAI Codex models: %w", ctx.Err())
		}
		return nil, "", errors.New("fetch OpenAI Codex models: request failed")
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 4096))
		return nil, "", fmt.Errorf("fetch OpenAI Codex models: HTTP %d", response.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, maxOpenAICodexModelsResponse+1))
	if err != nil {
		return nil, "", fmt.Errorf("read OpenAI Codex models: %w", err)
	}
	if len(data) > maxOpenAICodexModelsResponse {
		return nil, "", fmt.Errorf("OpenAI Codex models response exceeds 16 MiB")
	}
	fetched, err := parseOpenAICodexModels(data)
	if err != nil {
		return nil, "", err
	}
	return fetched, openAICodexProviderScope(credentials.AccountID), nil
}

// openAICodexModelInfo is the subset of the endpoint's model description
// Droids reads. Other fields are ignored.
type openAICodexModelInfo struct {
	Slug                     string  `json:"slug"`
	DisplayName              string  `json:"display_name"`
	Visibility               string  `json:"visibility"`
	ContextWindow            float64 `json:"context_window"`
	SupportedReasoningLevels []struct {
		Effort string `json:"effort"`
	} `json:"supported_reasoning_levels"`
	InputModalities *[]string `json:"input_modalities"`
}

// parseOpenAICodexModels decodes the endpoint's response. Each model is
// decoded and checked on its own, so one the endpoint describes in a way
// Droids can't use is left out rather than failing the listing.
func parseOpenAICodexModels(data []byte) ([]openAICodexFetchedModel, error) {
	var response struct {
		Models []json.RawMessage `json:"models"`
	}
	if err := json.Unmarshal(data, &response); err != nil {
		return nil, fmt.Errorf("decode OpenAI Codex models: %w", err)
	}
	seen := make(map[string]bool, len(response.Models))
	var fetched []openAICodexFetchedModel
	for _, raw := range response.Models {
		var info openAICodexModelInfo
		if json.Unmarshal(raw, &info) != nil {
			continue
		}
		model, ok := projectOpenAICodexModel(info)
		if !ok || seen[model.ID] {
			continue
		}
		seen[model.ID] = true
		fetched = append(fetched, openAICodexFetchedModel{model: model, listed: info.Visibility == "list"})
		if len(fetched) == maxOpenAICodexListedModels {
			break
		}
	}
	return fetched, nil
}

// projectOpenAICodexModel maps one endpoint model onto Droids metadata.
func projectOpenAICodexModel(info openAICodexModelInfo) (Model, bool) {
	input := []string{"text", "image"}
	if info.InputModalities != nil {
		input = nil
		for _, kind := range []string{"text", "image"} {
			if containsString(*info.InputModalities, kind) {
				input = append(input, kind)
			}
		}
	}
	var levels []string
	for _, level := range []string{"none", "minimal", "low", "medium", "high", "xhigh", "max"} {
		for _, supported := range info.SupportedReasoningLevels {
			if supported.Effort == level {
				levels = append(levels, level)
				break
			}
		}
	}
	if info.ContextWindow != float64(int(info.ContextWindow)) {
		return Model{}, false
	}
	model := openAICodexModel(info.Slug, info.DisplayName, int(info.ContextWindow), levels, containsString(input, "image"))
	model.Input = input
	return validOpenAICodexModel(model)
}

// validOpenAICodexModel checks metadata that came from outside the reviewed
// catalog, replacing a display name it can't use with the model's ID.
func validOpenAICodexModel(model Model) (Model, bool) {
	if !openAICodexModelText(model.ID, 256) || strings.ContainsAny(model.ID, "/\\") || strings.IndexFunc(model.ID, unicode.IsSpace) >= 0 {
		return Model{}, false
	}
	if !openAICodexModelText(model.Name, 256) {
		model.Name = model.ID
	}
	if model.ContextWindow <= 0 || model.ContextWindow > maxOpenAICodexContextWindow {
		return Model{}, false
	}
	if len(model.Input) == 0 || model.Input[0] != "text" {
		return Model{}, false
	}
	model.Reasoning = len(model.ReasoningLevels) > 0
	model.MaxOutputTokens = min(model.MaxOutputTokens, model.ContextWindow)
	return model, true
}

func openAICodexModelText(value string, maximum int) bool {
	if value == "" || len(value) > maximum || !utf8.ValidString(value) || strings.TrimSpace(value) != value {
		return false
	}
	for _, character := range value {
		if unicode.IsControl(character) || unicode.Is(unicode.Cf, character) {
			return false
		}
	}
	return true
}

// mergeOpenAICodexListing makes the account's listed models exactly those the
// endpoint lists. It keeps serving, unlisted, the models the endpoint hides
// and those the previous listing had that this one doesn't, up to a bound.
// Reviewed models that aren't listed are always served, so they need no
// retention.
func mergeOpenAICodexListing(scope string, fetched []openAICodexFetchedModel, previous openAICodexListing) openAICodexListing {
	listing := openAICodexListing{scope: scope}
	listed := make(map[string]bool)
	for _, candidate := range fetched {
		if candidate.listed {
			listing.listed = append(listing.listed, candidate.model)
			listed[candidate.model.ID] = true
		}
	}
	retained := make(map[string]bool)
	retain := func(model Model) {
		if listed[model.ID] || retained[model.ID] || len(listing.unlisted) == maxOpenAICodexRetainedModels {
			return
		}
		if _, reviewed := reviewedOpenAICodexModel(model.ID); reviewed {
			return
		}
		retained[model.ID] = true
		listing.unlisted = append(listing.unlisted, model)
	}
	for _, candidate := range fetched {
		if !candidate.listed {
			retain(candidate.model)
		}
	}
	for _, model := range previous.listed {
		retain(model)
	}
	for _, model := range previous.unlisted {
		retain(model)
	}
	return listing
}

// reviewedOpenAICodexModel returns a listed or unlisted reviewed model.
func reviewedOpenAICodexModel(id string) (Model, bool) {
	for _, models := range [][]Model{builtinOpenAICodexModels, unlistedOpenAICodexModels} {
		for _, model := range models {
			if model.ID == id {
				return cloneModel(model), true
			}
		}
	}
	return Model{}, false
}

// openAICodexCachedModel is one model in the cached listing.
type openAICodexCachedModel struct {
	ID              string   `json:"id"`
	Name            string   `json:"name"`
	ContextWindow   int      `json:"contextWindow"`
	ReasoningLevels []string `json:"reasoningLevels"`
	Input           []string `json:"input"`
}

type openAICodexModelCache struct {
	Version       int                      `json:"version"`
	Scope         string                   `json:"scope"`
	ClientVersion string                   `json:"clientVersion"`
	FetchedAt     time.Time                `json:"fetchedAt"`
	Listed        []openAICodexCachedModel `json:"listed"`
	Unlisted      []openAICodexCachedModel `json:"unlisted"`
}

func encodeOpenAICodexModelCache(listing openAICodexListing, now time.Time) ([]byte, error) {
	document := openAICodexModelCache{
		Version: openAICodexModelCacheVersion, Scope: listing.scope,
		ClientVersion: openAICodexClientVersion, FetchedAt: now.UTC(),
		Listed: cacheOpenAICodexModels(listing.listed), Unlisted: cacheOpenAICodexModels(listing.unlisted),
	}
	return json.Marshal(document)
}

func cacheOpenAICodexModels(models []Model) []openAICodexCachedModel {
	cached := make([]openAICodexCachedModel, len(models))
	for i, model := range models {
		cached[i] = openAICodexCachedModel{
			ID: model.ID, Name: model.Name, ContextWindow: model.ContextWindow,
			ReasoningLevels: append([]string{}, model.ReasoningLevels...), Input: append([]string{}, model.Input...),
		}
	}
	return cached
}

// parseOpenAICodexModelCache reads a cached listing, checking each model as
// it would a fetched one.
func parseOpenAICodexModelCache(data []byte) (openAICodexListing, error) {
	if len(data) > maxOpenAICodexModelsResponse {
		return openAICodexListing{}, fmt.Errorf("OpenAI Codex model cache exceeds 16 MiB")
	}
	var document openAICodexModelCache
	if err := json.Unmarshal(data, &document); err != nil {
		return openAICodexListing{}, fmt.Errorf("decode OpenAI Codex model cache: %w", err)
	}
	if document.Version != openAICodexModelCacheVersion {
		return openAICodexListing{}, fmt.Errorf("OpenAI Codex model cache version %d is unsupported", document.Version)
	}
	listing := openAICodexListing{scope: document.Scope}
	seen := make(map[string]bool)
	restore := func(cached []openAICodexCachedModel, limit int) []Model {
		var models []Model
		for _, entry := range cached {
			if len(models) == limit {
				break
			}
			var levels []string
			for _, level := range []string{"none", "minimal", "low", "medium", "high", "xhigh", "max"} {
				if containsString(entry.ReasoningLevels, level) {
					levels = append(levels, level)
				}
			}
			info := openAICodexModelInfo{Slug: entry.ID, DisplayName: entry.Name, ContextWindow: float64(entry.ContextWindow), InputModalities: &entry.Input}
			for _, level := range levels {
				info.SupportedReasoningLevels = append(info.SupportedReasoningLevels, struct {
					Effort string `json:"effort"`
				}{level})
			}
			model, ok := projectOpenAICodexModel(info)
			if !ok || seen[model.ID] {
				continue
			}
			seen[model.ID] = true
			models = append(models, model)
		}
		return models
	}
	listing.listed = restore(document.Listed, maxOpenAICodexListedModels)
	listing.unlisted = restore(document.Unlisted, maxOpenAICodexRetainedModels)
	if len(listing.listed) == 0 {
		return openAICodexListing{}, fmt.Errorf("OpenAI Codex model cache lists no models")
	}
	return listing, nil
}
