package droids

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// provider.go — the multiprovider registry. NewProviders composes one or more
// Provider configs into a single Providers registry that routes each request to
// the provider that owns the model. This mirrors pi-ai's Models registry.

// ModelResolver resolves selectors into provider-bound model snapshots.
type ModelResolver interface {
	Resolve(selector string) (Model, error)
}

// Providers is the model-abstraction layer: a registry over one or more
// Provider configs. It lists models and streams a request against whichever
// registered provider owns the target model.
type Providers interface {
	ModelResolver
	// Models returns every listed model across all registered providers.
	Models() []Model
	// Model resolves a user-facing id to a listed model. The id may be bare
	// ("gpt-5.6") or namespaced ("openai/gpt-5.6") to disambiguate.
	Model(id string) (Model, bool)
	// RefreshModels fetches the latest models.dev catalog, and the model
	// listing of each provider that lists its account's own models, such as
	// OpenAI Codex. Each built-in provider the catalog lists models for then
	// lists exactly those models, and each provider listing its own models
	// lists exactly the models its listing does; models no longer listed stay
	// resolvable by their namespaced selector, so runtimes already using them
	// keep working. The current models remain when a fetch fails. The error
	// reports a models.dev failure; provider listing failures go to
	// RegistryOptions.ModelListingFailure.
	RefreshModels(ctx context.Context) error
	// Stream runs a request against the provider that owns model, after
	// preparing its images through the model's image policy.
	Stream(ctx context.Context, model Model, req Request) Stream
}

// APIKeySource resolves the current API key for one provider request. It lets
// applications rotate durable credentials without rebuilding the provider
// registry or interrupting unrelated sessions.
type APIKeySource func(context.Context) (string, error)

// Provider is one resolved provider capability.
type Provider interface {
	ID() string
	Models() []Model
	Stream(context.Context, Model, Request) (AssistantStream, error)
	ValidateReplay(context.Context, Model, []Message) error
	// ImagePolicy returns the model's image contract. Text-only models return
	// the zero policy.
	ImagePolicy(Model) ImagePolicy
}

// RequestReplayValidator optionally assesses replay safety against the exact
// request projection, including reasoning configuration updates, instead of
// canonical messages alone. Providers that expand a request into additional
// provider input items should implement it.
type RequestReplayValidator interface {
	ValidateRequestReplay(context.Context, Model, Request) error
}

// replayRequest builds the same provider-facing fields for replay assessment
// that dispatch uses. Context candidates may have a different model and epoch.
func replayRequest(sessionID string, model Model, configuration *runtimeRequestConfiguration, messages []Message, reasoning string, maxTokens int, history *ReasoningHistory) Request {
	if model.OutputLimitMode == OutputLimitProviderControlled {
		maxTokens = 0
	}
	return Request{
		SessionID: sessionID, SystemPrompt: configuration.systemPrompt, Messages: messages,
		Tools:     append([]ToolSchema(nil), configuration.toolSchemas...),
		Reasoning: effectiveRequestReasoning(history, reasoning),
		MaxTokens: maxTokens, ReasoningHistory: history,
	}
}

// validateRequestReplay assesses a replay through the richest contract the
// provider implements, after applying the model's image policy so it assesses
// exactly what dispatch would send.
func validateRequestReplay(ctx context.Context, provider Provider, model Model, request Request) error {
	return validatePreparedRequestReplay(ctx, provider, model, prepareRequest(provider, model, request))
}

// prepareRequest applies the provider's image policy for model to request.
func prepareRequest(provider Provider, model Model, request Request) Request {
	request.Messages = prepareRequestImages(provider.ImagePolicy(model), modelMessages(request.Messages))
	return request
}

// validatePreparedRequestReplay assesses a request whose images were already
// prepared by prepareRequest.
func validatePreparedRequestReplay(ctx context.Context, provider Provider, model Model, request Request) error {
	if validator, ok := provider.(RequestReplayValidator); ok {
		return validator.ValidateRequestReplay(ctx, model, request)
	}
	return provider.ValidateReplay(ctx, model, request.Messages)
}

// ContextMeasurer optionally provides exact provider-specific context usage.
type ContextMeasurer interface {
	MeasureContext(context.Context, Model, Request) (ContextUsage, error)
}

type adaptedProvider struct {
	id          string
	models      []Model
	stream      func(context.Context, Model, Request) Stream
	imagePolicy func(Model) ImagePolicy
}

// AdaptProvider adapts a provider-neutral Stream function to the full Provider
// lifecycle. It is useful for local providers and tests. The adapted provider
// is text-only; binding a model that advertises image input fails. Use
// AdaptProviderWithImagePolicy to declare image support.
func AdaptProvider(id string, models []Model, stream func(context.Context, Model, Request) Stream) Provider {
	return AdaptProviderWithImagePolicy(id, models, stream, nil)
}

// AdaptProviderWithImagePolicy is AdaptProvider with an explicit per-model
// image policy. A nil policy declares every model text-only.
func AdaptProviderWithImagePolicy(id string, models []Model, stream func(context.Context, Model, Request) Stream, policy func(Model) ImagePolicy) Provider {
	cloned := make([]Model, len(models))
	for index, model := range models {
		cloned[index] = cloneModel(model)
	}
	return &adaptedProvider{id: id, models: cloned, stream: stream, imagePolicy: policy}
}

func (p *adaptedProvider) ID() string { return p.id }
func (p *adaptedProvider) Models() []Model {
	models := make([]Model, len(p.models))
	for index, model := range p.models {
		models[index] = cloneModel(model)
	}
	return models
}
func (p *adaptedProvider) Stream(ctx context.Context, model Model, request Request) (AssistantStream, error) {
	if p.stream == nil {
		return nil, fmt.Errorf("droids: provider %q has no stream function", p.id)
	}
	streamCtx, cancel := context.WithCancel(ctx)
	stream := p.stream(streamCtx, model, request)
	if stream == nil {
		cancel()
		return nil, fmt.Errorf("droids: provider %q returned a nil stream", p.id)
	}
	return &assistantStreamAdapter{stream: stream, cancel: cancel}, nil
}
func (p *adaptedProvider) ValidateReplay(context.Context, Model, []Message) error {
	return nil
}

func (p *adaptedProvider) ImagePolicy(model Model) ImagePolicy {
	if p.imagePolicy == nil {
		return ImagePolicy{}
	}
	return p.imagePolicy(model).clone()
}

// ProviderErrorReporter receives the original provider or transport error before
// it is normalized for durable state and user-facing presentation.
type ProviderErrorReporter func(context.Context, Model, error)

// ProviderConfig constructs one provider capability for NewProviders.
type ProviderConfig interface {
	build() (providerEntry, error)
}

// providerEntry is the internal, resolved form of a Provider.
type providerEntry struct {
	id        string
	catalogID string
	baseURL   string
	models    map[string]Model
	// retired holds models a catalog update stopped listing. They are not
	// listed, but Resolve and Stream still serve them by namespaced selector.
	retired map[string]Model
	// listing optionally fetches the provider's own model listing.
	listing providerModelListing
	// allowEmptyListing permits an authoritative account listing with no agent models.
	allowEmptyListing bool
	canonicalModels   bool
	stream            streamFn
	validateReplay    func(context.Context, Model, []Message) error
	// validateRequestReplay optionally supersedes validateReplay with the exact
	// request projection.
	validateRequestReplay func(context.Context, Model, Request) error
	// imagePolicy is required: every provider declares the image contract of
	// each model it serves, including text-only models.
	imagePolicy func(Model) ImagePolicy
	call        callOptions
}

// providerModelListing is a provider's source of its own model listing: the
// models it lists and those it serves without listing.
type providerModelListing interface {
	// restoreModels returns a cached listing, if one applies.
	restoreModels(context.Context) (listed, unlisted []Model, ok bool)
	// refreshModels fetches the current listing. It returns
	// errModelListingSkipped when there is nothing to apply. The registry
	// calls commit, while it holds the commit lock, only for a refresh it
	// accepts; commit records the listing as the provider's latest without
	// blocking and returns the models to list and to serve unlisted, and an
	// optional persist function the registry calls after releasing its locks.
	refreshModels(context.Context) (commit func() (listed, unlisted []Model, persist func(context.Context)), err error)
	// resetModels forgets the account's listing and returns the models the
	// provider lists without one.
	resetModels() []Model
}

// errModelListingSkipped reports that a provider fetched no listing because it
// has no credentials. It is not a failure.
var errModelListingSkipped = errors.New("droids: model listing skipped")

// validateEntryImagePolicies requires an image policy declaration and checks
// it against every model the entry serves.
func validateEntryImagePolicies(entry providerEntry) error {
	if entry.imagePolicy == nil {
		return fmt.Errorf("droids: provider %q does not declare an image policy", entry.id)
	}
	for _, served := range []map[string]Model{entry.models, entry.retired} {
		for _, model := range served {
			if err := validateModelImagePolicy(model, entry.imagePolicy(model)); err != nil {
				return err
			}
		}
	}
	return nil
}

// ModelCatalogCache persists the latest validated models.dev catalog.
// Implementations must make Store atomic for concurrent readers.
type ModelCatalogCache interface {
	Load(context.Context) ([]byte, error)
	Store(context.Context, []byte) error
}

// RegistryOptions configures optional model-registry behavior.
type RegistryOptions struct {
	// ModelCatalogCache is loaded during construction and updated after a
	// successful model-catalog refresh. A cached catalog replaces the listed
	// models of each built-in provider it covers, as RefreshModels does.
	// Cache load failures never prevent startup.
	ModelCatalogCache ModelCatalogCache
	// ModelCatalogURL is the models.dev-format catalog RefreshModels fetches.
	// Empty selects https://models.dev/api.json.
	ModelCatalogURL string
	// ModelListingFailure optionally receives the failure of a provider's own
	// model listing during RefreshModels, such as OpenAI Codex being
	// unreachable. The provider keeps the models it had. Errors carry no
	// credentials.
	ModelListingFailure func(ctx context.Context, providerID string, err error)
}

type modelCatalogTarget struct {
	providerID  string
	catalogID   string
	baseURL     string
	imagePolicy func(Model) ImagePolicy
}

type registry struct {
	mu      sync.RWMutex
	commit  chan struct{}
	entries map[string]providerEntry // by provider id
	order   []string                 // provider registration order
	cache   ModelCatalogCache
	// catalogURL is the catalog RefreshModels fetches.
	catalogURL string
	// listingFailure receives provider listing failures; it may be nil.
	listingFailure func(context.Context, string, error)
	// refreshes numbers refreshes in the order they start. committed is the
	// number of the latest refresh to commit a catalog, and listingCommitted
	// the latest to commit each provider's listing, both guarded by commit, so
	// a slow refresh cannot replace models fetched after it.
	refreshes        atomic.Uint64
	committed        uint64
	listingCommitted map[string]uint64
	// index maps a bare model id to its owning provider id. Ambiguous ids
	// (served by multiple providers) are omitted; callers must namespace.
	index     map[string]string
	ambiguous map[string]bool
}

// NewProviders composes provider configs into a single routing Providers registry.
func NewProviders(configs ...ProviderConfig) (Providers, error) {
	return NewProvidersWithOptions(context.Background(), RegistryOptions{}, configs...)
}

// NewProvidersWithOptions composes provider configs with optional registry behavior.
func NewProvidersWithOptions(ctx context.Context, options RegistryOptions, configs ...ProviderConfig) (Providers, error) {
	if len(configs) == 0 {
		return nil, fmt.Errorf("droids: NewProviders requires at least one Provider")
	}
	r := &registry{
		commit:           make(chan struct{}, 1),
		listingCommitted: map[string]uint64{},
		entries:          map[string]providerEntry{},
		index:            map[string]string{},
		ambiguous:        map[string]bool{},
		cache:            options.ModelCatalogCache,
	}
	r.catalogURL = options.ModelCatalogURL
	r.listingFailure = options.ModelListingFailure
	if r.catalogURL == "" {
		r.catalogURL = modelsDevCatalogURL
	}
	for _, cfg := range configs {
		entry, err := cfg.build()
		if err != nil {
			return nil, err
		}
		if err := validateEntryImagePolicies(entry); err != nil {
			return nil, err
		}
		if _, dup := r.entries[entry.id]; dup {
			return nil, fmt.Errorf("droids: duplicate provider id %q", entry.id)
		}
		r.entries[entry.id] = entry
		r.order = append(r.order, entry.id)
	}
	if r.cache != nil {
		if data, err := r.cache.Load(ctx); err == nil {
			if catalog, err := parseModelCatalog(data); err == nil {
				r.applyCatalogUpdates(buildCatalogUpdates(catalog, r.catalogTargets()))
			}
		}
	}
	for _, providerID := range r.order {
		entry := r.entries[providerID]
		if entry.listing == nil {
			continue
		}
		if listed, unlisted, ok := entry.listing.restoreModels(ctx); ok {
			r.applyListing(providerID, listed, unlisted)
		}
	}
	r.rebuildIndex()
	return r, nil
}

// ProviderIDs returns provider IDs in registration order for a native registry.
// Custom Providers may expose ProviderIDs themselves; otherwise their Models
// order determines the first occurrence of each provider.
func ProviderIDs(providers Providers) []string {
	if ordered, ok := providers.(interface{ ProviderIDs() []string }); ok {
		return append([]string(nil), ordered.ProviderIDs()...)
	}
	var ids []string
	seen := make(map[string]bool)
	for _, model := range providers.Models() {
		if !seen[model.Provider] {
			ids = append(ids, model.Provider)
			seen[model.Provider] = true
		}
	}
	return ids
}

func (r *registry) ProviderIDs() []string {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return append([]string(nil), r.order...)
}

func (r *registry) Models() []Model {
	r.mu.RLock()
	defer r.mu.RUnlock()
	var out []Model
	for _, e := range r.entries {
		for _, m := range e.models {
			out = append(out, cloneModel(m))
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Provider == out[j].Provider {
			return out[i].ID < out[j].ID
		}
		return out[i].Provider < out[j].Provider
	})
	return out
}

func (r *registry) Resolve(selector string) (Model, error) {
	r.mu.RLock()
	defer r.mu.RUnlock()

	providerID, modelID := "", selector
	if candidateProvider, candidateModel, namespaced := strings.Cut(selector, "/"); namespaced {
		if entry, exists := r.entries[candidateProvider]; exists {
			if _, exists := entry.servedModel(candidateModel); exists {
				providerID, modelID = candidateProvider, candidateModel
			}
		}
	}
	if providerID == "" {
		if r.ambiguous[selector] {
			return Model{}, fmt.Errorf("droids: unknown model %q", selector)
		}
		providerID = r.index[selector]
	}
	entry, ok := r.entries[providerID]
	if !ok {
		return Model{}, fmt.Errorf("droids: unknown model %q", selector)
	}
	model, ok := entry.servedModel(modelID)
	if !ok {
		return Model{}, fmt.Errorf("droids: unknown model %q", selector)
	}
	// The bound provider serves every model the registry serves for it, so a
	// retired model keeps streaming.
	models := make(map[string]Model, len(entry.models)+len(entry.retired))
	for id, candidate := range entry.retired {
		models[id] = cloneModel(candidate)
	}
	for id, candidate := range entry.models {
		models[id] = cloneModel(candidate)
	}
	entry.models = models
	entry.retired = nil
	provider := &resolvedProvider{entry: entry}
	return BindModel(provider, model)
}

func (r *registry) Model(id string) (Model, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	// Namespaced form: "provider/model".
	if provID, modelID, ok := strings.Cut(id, "/"); ok {
		if e, exists := r.entries[provID]; exists {
			if m, exists := e.models[modelID]; exists {
				return cloneModel(m), true
			}
		}
		// fall through: maybe the id legitimately contains a slash
	}
	if r.ambiguous[id] {
		return Model{}, false // caller must namespace
	}
	if provID, ok := r.index[id]; ok {
		m := r.entries[provID].models[id]
		return cloneModel(m), true
	}
	return Model{}, false
}

func (r *registry) RefreshModels(ctx context.Context) error {
	return r.refreshModels(ctx, r.catalogURL)
}

func (r *registry) refreshModels(ctx context.Context, catalogURL string) error {
	targets := r.catalogTargets()
	listings := r.listingTargets()
	if len(targets) == 0 && len(listings) == 0 {
		return nil
	}

	refresh := r.refreshes.Add(1)
	var (
		wait       sync.WaitGroup
		catalog    modelsDevCatalog
		catalogErr error
		results    = make([]listingResult, len(listings))
	)
	if len(targets) > 0 {
		wait.Go(func() { catalog, catalogErr = fetchModelCatalog(ctx, catalogURL) })
	}
	for index, target := range listings {
		wait.Go(func() {
			commit, err := target.listing.refreshModels(ctx)
			results[index] = listingResult{providerID: target.providerID, commit: commit, err: err}
		})
	}
	wait.Wait()
	for _, result := range results {
		if result.err != nil && !errors.Is(result.err, errModelListingSkipped) && r.listingFailure != nil && ctx.Err() == nil {
			r.listingFailure(ctx, result.providerID, result.err)
		}
	}
	var updates map[string][]Model
	if len(targets) > 0 && catalogErr == nil {
		updates = buildCatalogUpdates(catalog, targets)
	}
	persists, err := r.commitRefresh(ctx, refresh, catalog, targets, updates, catalogErr, results)
	if err != nil {
		return err
	}
	// Listings are persisted after the locks are released, so a slow cache
	// never holds up another refresh, a reset, or a reader.
	for _, persist := range persists {
		persist(ctx)
	}
	return catalogErr
}

// commitRefresh applies the accepted parts of one refresh under the commit
// lock and returns the listing persist functions to run after it.
func (r *registry) commitRefresh(ctx context.Context, refresh uint64, catalog modelsDevCatalog, targets []modelCatalogTarget, updates map[string][]Model, catalogErr error, results []listingResult) ([]func(context.Context), error) {
	select {
	case r.commit <- struct{}{}:
		defer func() { <-r.commit }()
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	// A refresh that started later and already committed newer models wins.
	if catalogErr == nil && len(targets) > 0 {
		if refresh < r.committed {
			updates = nil
		} else {
			r.committed = refresh
		}
	}
	type acceptedListing struct {
		providerID       string
		listed, unlisted []Model
	}
	var (
		accepted []acceptedListing
		persists []func(context.Context)
	)
	for _, result := range results {
		if result.err != nil || refresh < r.listingCommitted[result.providerID] {
			continue
		}
		r.listingCommitted[result.providerID] = refresh
		listed, unlisted, persist := result.commit()
		accepted = append(accepted, acceptedListing{providerID: result.providerID, listed: listed, unlisted: unlisted})
		if persist != nil {
			persists = append(persists, persist)
		}
	}
	if r.cache != nil && hasCatalogUpdates(updates) {
		if data, err := json.Marshal(catalog); err == nil {
			// Persistence is best-effort: a cache failure must not discard a
			// successfully fetched and validated catalog.
			_ = r.cache.Store(ctx, data)
		}
	}

	r.mu.Lock()
	defer r.mu.Unlock()
	r.applyCatalogUpdates(updates)
	for _, listing := range accepted {
		r.applyListing(listing.providerID, listing.listed, listing.unlisted)
	}
	r.rebuildIndex()
	return persists, nil
}

// ResetProviderModels makes a provider that lists its account's own models,
// such as OpenAI Codex, list the models it lists without an account, and
// discards any of its refreshes already in flight. Models it listed stay
// served unlisted. Call it when the provider's credentials change, such as at
// logout or before refreshing after a login, so no listing of another account
// stays listed. It waits only for a refresh that is applying its results,
// never for a fetch, and does nothing for other providers or registries.
func ResetProviderModels(providers Providers, providerID string) {
	if resetter, ok := providers.(*registry); ok && resetter != nil {
		resetter.resetListing(providerID)
	}
}

func (r *registry) resetListing(providerID string) {
	r.mu.RLock()
	entry, ok := r.entries[providerID]
	r.mu.RUnlock()
	if !ok || entry.listing == nil {
		return
	}
	refresh := r.refreshes.Add(1)
	r.commit <- struct{}{}
	defer func() { <-r.commit }()
	r.listingCommitted[providerID] = refresh
	listed := entry.listing.resetModels()
	r.mu.Lock()
	defer r.mu.Unlock()
	r.applyListing(providerID, listed, nil)
	r.rebuildIndex()
}

type listingTarget struct {
	providerID string
	listing    providerModelListing
}

type listingResult struct {
	providerID string
	commit     func() (listed, unlisted []Model, persist func(context.Context))
	err        error
}

func (r *registry) listingTargets() []listingTarget {
	r.mu.RLock()
	defer r.mu.RUnlock()
	var targets []listingTarget
	for _, providerID := range r.order {
		if listing := r.entries[providerID].listing; listing != nil {
			targets = append(targets, listingTarget{providerID: providerID, listing: listing})
		}
	}
	return targets
}

// applyListing makes a provider list exactly the listed models and serve,
// unlisted, every model it served before and the listing's unlisted models.
// Models whose metadata the provider's image policy rejects are left out, and
// a listing with no usable models changes nothing unless the entry explicitly
// accepts authoritative empty listings. Like applyCatalogUpdates,
// it replaces the entry's maps rather than mutating them.
func (r *registry) applyListing(providerID string, listedModels, unlistedModels []Model) {
	entry, ok := r.entries[providerID]
	if !ok {
		return
	}
	usable := func(model Model) bool {
		return model.Provider == providerID && validateModelImagePolicy(model, entry.imagePolicy(model)) == nil
	}
	listed := make(map[string]Model, len(listedModels))
	for _, model := range listedModels {
		if usable(model) {
			listed[model.ID] = cloneModel(model)
		}
	}
	if len(listed) == 0 && !entry.allowEmptyListing {
		return
	}
	retired := make(map[string]Model, len(entry.retired)+len(entry.models)+len(unlistedModels))
	for _, served := range []map[string]Model{entry.retired, entry.models} {
		for id, model := range served {
			if _, relisted := listed[id]; !relisted {
				retired[id] = model
			}
		}
	}
	for _, model := range unlistedModels {
		if _, relisted := listed[model.ID]; !relisted && usable(model) {
			retired[model.ID] = cloneModel(model)
		}
	}
	entry.models = listed
	entry.retired = retired
	r.entries[providerID] = entry
}

func (r *registry) catalogTargets() []modelCatalogTarget {
	r.mu.RLock()
	defer r.mu.RUnlock()
	targets := make([]modelCatalogTarget, 0, len(r.entries))
	for _, entry := range r.entries {
		if entry.catalogID != "" {
			targets = append(targets, modelCatalogTarget{
				providerID:  entry.id,
				catalogID:   entry.catalogID,
				baseURL:     entry.baseURL,
				imagePolicy: entry.imagePolicy,
			})
		}
	}
	return targets
}

func buildCatalogUpdates(catalog modelsDevCatalog, targets []modelCatalogTarget) map[string][]Model {
	updates := make(map[string][]Model, len(targets))
	for _, target := range targets {
		models := catalogModels(catalog, target.catalogID, target.providerID)
		setModelBaseURL(models, target.baseURL)
		valid := models[:0]
		for _, model := range models {
			if validateModelImagePolicy(model, target.imagePolicy(model)) == nil {
				valid = append(valid, model)
			}
		}
		updates[target.providerID] = valid
	}
	return updates
}

func hasCatalogUpdates(updates map[string][]Model) bool {
	for _, models := range updates {
		if len(models) > 0 {
			return true
		}
	}
	return false
}

// applyCatalogUpdates makes each updated provider list exactly its catalog
// models, retiring models the catalog no longer lists. A provider without
// valid catalog models keeps its current models, so a partial or empty catalog
// cannot empty a provider. It replaces the entry's maps rather than mutating
// them, because bound providers and snapshots may share the previous maps.
func (r *registry) applyCatalogUpdates(updates map[string][]Model) {
	for providerID, models := range updates {
		entry, ok := r.entries[providerID]
		if !ok || len(models) == 0 {
			continue
		}
		listed := make(map[string]Model, len(models))
		for _, model := range models {
			listed[model.ID] = model
		}
		retired := make(map[string]Model, len(entry.retired))
		for id, model := range entry.retired {
			if _, relisted := listed[id]; !relisted {
				retired[id] = model
			}
		}
		for id, model := range entry.models {
			if _, kept := listed[id]; !kept {
				retired[id] = model
			}
		}
		entry.models = listed
		entry.retired = retired
		r.entries[providerID] = entry
	}
}

func (r *registry) rebuildIndex() {
	r.index = map[string]string{}
	r.ambiguous = map[string]bool{}
	for providerID, entry := range r.entries {
		for modelID := range entry.models {
			if previous, exists := r.index[modelID]; exists && previous != providerID {
				delete(r.index, modelID)
				r.ambiguous[modelID] = true
				continue
			}
			if !r.ambiguous[modelID] {
				r.index[modelID] = providerID
			}
		}
	}
}

// servedModel returns the model id, whether listed or retired.
func (e providerEntry) servedModel(id string) (Model, bool) {
	if model, ok := e.models[id]; ok {
		return model, true
	}
	model, ok := e.retired[id]
	return model, ok
}

type resolvedProvider struct{ entry providerEntry }

func (p *resolvedProvider) ID() string { return p.entry.id }
func (p *resolvedProvider) Models() []Model {
	models := make([]Model, 0, len(p.entry.models))
	for _, model := range p.entry.models {
		models = append(models, cloneModel(model))
	}
	sort.Slice(models, func(i, j int) bool { return models[i].ID < models[j].ID })
	return models
}
func (p *resolvedProvider) Stream(ctx context.Context, model Model, req Request) (AssistantStream, error) {
	canonical, ok := p.entry.models[model.ID]
	if !ok || model.Provider != p.entry.id {
		return nil, fmt.Errorf("droids: provider %q does not own model %q", p.entry.id, model.ID)
	}
	if p.entry.canonicalModels {
		model = canonical
	}
	if _, err := resolveRequestMaxTokens(model, req.MaxTokens, req.Reasoning); err != nil {
		return nil, err
	}
	streamCtx, cancel := context.WithCancel(ctx)
	stream := p.entry.stream(streamCtx, model, req, p.entry.call)
	if stream == nil {
		cancel()
		return nil, fmt.Errorf("droids: provider %q returned a nil stream", p.entry.id)
	}
	return &assistantStreamAdapter{stream: stream, cancel: cancel}, nil
}
func (p *resolvedProvider) ImagePolicy(model Model) ImagePolicy {
	if model.Provider != p.entry.id {
		return ImagePolicy{}
	}
	if canonical, ok := p.entry.models[model.ID]; ok {
		model = canonical
	}
	return p.entry.imagePolicy(model).clone()
}

func (p *resolvedProvider) ValidateReplay(ctx context.Context, model Model, messages []Message) error {
	if model.Provider != p.entry.id {
		return fmt.Errorf("droids: provider %q does not own model %q", p.entry.id, model.ID)
	}
	if p.entry.validateReplay != nil {
		return p.entry.validateReplay(ctx, model, messages)
	}
	return nil
}

// ValidateRequestReplay assesses the exact request projection when the
// provider implements it, and otherwise falls back to canonical messages.
func (p *resolvedProvider) ValidateRequestReplay(ctx context.Context, model Model, request Request) error {
	if model.Provider != p.entry.id {
		return fmt.Errorf("droids: provider %q does not own model %q", p.entry.id, model.ID)
	}
	if p.entry.validateRequestReplay != nil {
		return p.entry.validateRequestReplay(ctx, model, request)
	}
	return p.ValidateReplay(ctx, model, request.Messages)
}

func (r *registry) Stream(ctx context.Context, model Model, req Request) Stream {
	requested := model
	r.mu.RLock()
	e, providerExists := r.entries[requested.Provider]
	canonical, modelExists := e.servedModel(requested.ID)
	r.mu.RUnlock()
	if !providerExists {
		return erroredStream(requested, fmt.Sprintf("unknown provider %q", requested.Provider))
	}
	if !modelExists {
		return erroredStream(requested, fmt.Sprintf("provider %q does not own model %q", requested.Provider, requested.ID))
	}
	// Providers with immutable, non-refreshable catalogs may opt into exact
	// canonical metadata. Refreshable providers retain the caller's registry
	// snapshot so existing Droids do not mix old and newly refreshed limits.
	if e.canonicalModels {
		requested = canonical
	}
	if _, err := resolveRequestMaxTokens(requested, req.MaxTokens, req.Reasoning); err != nil {
		return erroredStream(requested, err.Error())
	}
	// Direct callers receive the same image preparation as runtime dispatch,
	// which prepares before calling the bound Provider.
	req.Messages = prepareRequestImages(e.imagePolicy(requested), modelMessages(req.Messages))
	return e.stream(ctx, requested, req, e.call)
}

// erroredStream returns a Stream that immediately fails. Used for
// configuration errors so failures flow through the normal stream protocol.
func erroredStream(model Model, msg string) Stream {
	final := AssistantMessage{
		Provider:     model.Provider,
		Model:        model.ID,
		StopReason:   StopReasonError,
		ErrorMessage: msg,
		Timestamp:    time.Now().UnixMilli(),
	}
	ch := make(chan StreamEvent, 1)
	ch <- StreamError{Message: final}
	close(ch)
	return &staticStream{events: ch, final: final}
}

// staticStream is a trivial Stream backed by a prebuilt channel + final message.
type staticStream struct {
	events <-chan StreamEvent
	final  AssistantMessage
}

func (s *staticStream) Events() <-chan StreamEvent { return s.events }
func (s *staticStream) Result() AssistantMessage   { return s.final }
