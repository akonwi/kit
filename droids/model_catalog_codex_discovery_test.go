package droids

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"
)

// codexModelsFixture lists a reviewed model under the service's name, a model
// the reviewed catalog lacks, a hidden model, and entries Droids can't use.
const codexModelsFixture = `{"models":[
	{"slug":"gpt-6-sol","display_name":"GPT-6-Sol","visibility":"list","priority":1,"context_window":272000,"max_context_window":872000,
	 "supported_reasoning_levels":[{"effort":"low","description":"x"},{"effort":"medium"},{"effort":"high"},{"effort":"xhigh"},{"effort":"max"},{"effort":"ultra"}],
	 "input_modalities":["text","image"],"base_instructions":"long template","unknown_field":{"nested":true}},
	{"slug":"gpt-7-nova","display_name":"GPT-7 Nova","visibility":"list","context_window":1000000,
	 "supported_reasoning_levels":[{"effort":"low"},{"effort":"persistent"}],"input_modalities":["text","audio"]},
	{"slug":"gpt-reserve","display_name":"GPT-Reserve","visibility":"hide","context_window":272000,
	 "supported_reasoning_levels":[{"effort":"medium"}]},
	{"slug":"gpt-6-sol","display_name":"Duplicate","visibility":"list","context_window":1000},
	{"slug":"gpt-bad-window","display_name":"Bad","visibility":"list","context_window":"272000"},
	{"slug":"gpt-no-window","display_name":"No window","visibility":"list"},
	{"slug":"gpt-audio","display_name":"Audio","visibility":"list","context_window":272000,"input_modalities":["audio"]},
	{"slug":"nested/model","display_name":"Nested","visibility":"list","context_window":272000},
	{"slug":"gpt-odd-name","display_name":"Odd\u001bname","visibility":"list","context_window":64000}
]}`

type codexModelsServer struct {
	*httptest.Server
	mu       sync.Mutex
	body     string
	status   int
	requests []*http.Request
}

func newCodexModelsServer(t *testing.T, body string) *codexModelsServer {
	t.Helper()
	server := &codexModelsServer{body: body, status: http.StatusOK}
	server.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, request *http.Request) {
		server.mu.Lock()
		server.requests = append(server.requests, request.Clone(context.Background()))
		body, status := server.body, server.status
		server.mu.Unlock()
		if request.Method != http.MethodGet || request.URL.Path != "/backend-api/codex/models" {
			t.Errorf("request = %s %s", request.Method, request.URL.Path)
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		w.WriteHeader(status)
		_, _ = fmt.Fprint(w, body)
	}))
	t.Cleanup(server.Close)
	return server
}

func (s *codexModelsServer) respond(status int, body string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.status, s.body = status, body
}

func (s *codexModelsServer) requestCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.requests)
}

type listingFailures struct {
	mu       sync.Mutex
	failures []string
}

func (f *listingFailures) report(_ context.Context, providerID string, err error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.failures = append(f.failures, providerID+": "+err.Error())
}

func (f *listingFailures) all() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.failures...)
}

func newCodexDiscoveryProviders(t *testing.T, server *codexModelsServer, config OpenAICodex, failures *listingFailures) Providers {
	t.Helper()
	config.HTTPClient = server.Client()
	config.responsesBaseURL = server.URL + "/backend-api/codex"
	if config.Originator == "" {
		config.Originator = "kit"
	}
	options := RegistryOptions{ModelCatalogURL: "://unused"}
	if failures != nil {
		options.ModelListingFailure = failures.report
	}
	providers, err := NewProvidersWithOptions(context.Background(), options, config)
	if err != nil {
		t.Fatal(err)
	}
	return providers
}

func describeCodexModel(model Model) string {
	return fmt.Sprintf("%s %q %d %s %s out=%d", model.ID, model.Name, model.ContextWindow,
		strings.Join(model.Input, "+"), strings.Join(model.ReasoningLevels, ","), model.MaxOutputTokens)
}

func listedCodexModels(providers Providers) string {
	var lines []string
	for _, model := range providers.Models() {
		lines = append(lines, describeCodexModel(model))
	}
	return strings.Join(lines, "\n")
}

func TestOpenAICodexRefreshListsTheAccountsModels(t *testing.T) {
	server := newCodexModelsServer(t, codexModelsFixture)
	cache := &memoryModelCatalogCache{}
	failures := &listingFailures{}
	providers := newCodexDiscoveryProviders(t, server, OpenAICodex{Credentials: staticCodexCredentials(), ModelCache: cache}, failures)

	if err := providers.RefreshModels(t.Context()); err != nil {
		t.Fatal(err)
	}
	if got := failures.all(); len(got) != 0 {
		t.Fatalf("listing failures = %q", got)
	}
	request := server.requests[0]
	if got := request.URL.RawQuery; got != "client_version=0.173.0" {
		t.Fatalf("query = %q", got)
	}
	if request.Header.Get("Authorization") != "Bearer access-token" || request.Header.Get("chatgpt-account-id") != "account-1" ||
		request.Header.Get("originator") != "kit" || request.Header.Get("X-OpenAI-Fedramp") != "" {
		t.Fatalf("headers = %#v", request.Header)
	}

	want := strings.Join([]string{
		`gpt-6-sol "GPT-6-Sol" 272000 text+image low,medium,high,xhigh,max out=128000`,
		`gpt-7-nova "GPT-7 Nova" 1000000 text low out=128000`,
		`gpt-odd-name "gpt-odd-name" 64000 text+image  out=64000`,
	}, "\n")
	if got := listedCodexModels(providers); got != want {
		t.Fatalf("listed:\n%s\nwant:\n%s", got, want)
	}
	nova, _ := providers.Model("openai-codex/gpt-7-nova")
	if nova.API != ModelAPIOpenAICodexResponses || nova.BaseURL != defaultOpenAICodexBaseURL || nova.OutputLimitMode != OutputLimitProviderControlled || !nova.Reasoning {
		t.Fatalf("discovered model = %#v", nova)
	}
	odd, _ := providers.Model("openai-codex/gpt-odd-name")
	if odd.Reasoning {
		t.Fatalf("model without reasoning levels reasons: %#v", odd)
	}

	// Hidden and previously listed models are served but not listed.
	for _, id := range []string{"gpt-reserve", "gpt-6.2-sol", "gpt-5.6-sol", "gpt-5.4"} {
		if _, listed := providers.Model("openai-codex/" + id); listed {
			t.Errorf("%s is listed", id)
		}
		if _, err := providers.Resolve("openai-codex/" + id); err != nil {
			t.Errorf("%s does not resolve: %v", id, err)
		}
	}
	reserve, _ := providers.Resolve("openai-codex/gpt-reserve")
	if got, want := describeCodexModel(reserve), `gpt-reserve "GPT-Reserve" 272000 text+image medium out=128000`; got != want {
		t.Fatalf("hidden model = %s, want %s", got, want)
	}

	var cached openAICodexModelCache
	if err := json.Unmarshal(cache.data, &cached); err != nil {
		t.Fatal(err)
	}
	if cached.Version != 1 || cached.Scope != openAICodexProviderScope("account-1") || cached.ClientVersion != "0.173.0" ||
		len(cached.Listed) != 3 || len(cached.Unlisted) != 1 || cached.Unlisted[0].ID != "gpt-reserve" {
		t.Fatalf("cache = %+v", cached)
	}
}

func TestOpenAICodexRestoresTheCachedListingForTheSameAccount(t *testing.T) {
	server := newCodexModelsServer(t, codexModelsFixture)
	cache := &memoryModelCatalogCache{}
	first := newCodexDiscoveryProviders(t, server, OpenAICodex{Credentials: staticCodexCredentials(), ModelCache: cache}, nil)
	if err := first.RefreshModels(t.Context()); err != nil {
		t.Fatal(err)
	}
	listed := listedCodexModels(first)

	restored := newCodexDiscoveryProviders(t, server, OpenAICodex{Credentials: staticCodexCredentials(), ModelCache: cache}, nil)
	if got := listedCodexModels(restored); got != listed {
		t.Fatalf("restored listing:\n%s\nwant:\n%s", got, listed)
	}
	if _, err := restored.Resolve("openai-codex/gpt-reserve"); err != nil {
		t.Fatalf("restored hidden model: %v", err)
	}
	if server.requestCount() != 1 {
		t.Fatalf("restoring fetched the listing: %d requests", server.requestCount())
	}

	other := staticCodexCredentials()
	other.AccountID = "account-2"
	reviewed := newCodexDiscoveryProviders(t, server, OpenAICodex{Credentials: other, ModelCache: cache}, nil)
	if got, want := len(reviewed.Models()), len(builtinOpenAICodexModels); got != want {
		t.Fatalf("another account restored %d models, want the %d reviewed ones", got, want)
	}
}

func TestOpenAICodexKeepsServingModelsALaterListingDrops(t *testing.T) {
	server := newCodexModelsServer(t, codexModelsFixture)
	cache := &memoryModelCatalogCache{}
	providers := newCodexDiscoveryProviders(t, server, OpenAICodex{Credentials: staticCodexCredentials(), ModelCache: cache}, nil)
	if err := providers.RefreshModels(t.Context()); err != nil {
		t.Fatal(err)
	}
	server.respond(http.StatusOK, `{"models":[{"slug":"gpt-6-sol","display_name":"GPT-6-Sol","visibility":"list","context_window":272000,"supported_reasoning_levels":[{"effort":"low"}]}]}`)
	if err := providers.RefreshModels(t.Context()); err != nil {
		t.Fatal(err)
	}
	if got, want := listedCodexModels(providers), `gpt-6-sol "GPT-6-Sol" 272000 text+image low out=128000`; got != want {
		t.Fatalf("listed = %s, want %s", got, want)
	}
	for _, id := range []string{"gpt-7-nova", "gpt-reserve"} {
		if _, err := providers.Resolve("openai-codex/" + id); err != nil {
			t.Errorf("dropped %s does not resolve: %v", id, err)
		}
	}

	// A restart restores the dropped models from the cache.
	restarted := newCodexDiscoveryProviders(t, server, OpenAICodex{Credentials: staticCodexCredentials(), ModelCache: cache}, nil)
	nova, err := restarted.Resolve("openai-codex/gpt-7-nova")
	if err != nil {
		t.Fatal(err)
	}
	if got, want := describeCodexModel(nova), `gpt-7-nova "GPT-7 Nova" 1000000 text low out=128000`; got != want {
		t.Fatalf("restored dropped model = %s, want %s", got, want)
	}
	if _, listed := restarted.Model("openai-codex/gpt-7-nova"); listed {
		t.Fatal("dropped model is listed after a restart")
	}
}

func TestOpenAICodexListingFailureKeepsTheModels(t *testing.T) {
	for _, test := range []struct {
		name, body, want string
		status           int
	}{
		{"expired login", `{"detail":"Unauthorized"}`, "openai-codex: fetch OpenAI Codex models: HTTP 401", http.StatusUnauthorized},
		{"malformed listing", `{"models":`, "openai-codex: decode OpenAI Codex models: unexpected end of JSON input", http.StatusOK},
		{"no usable models", `{"models":[{"slug":"gpt-hidden","visibility":"hide","context_window":1000}]}`, "openai-codex: OpenAI Codex listed no usable models", http.StatusOK},
	} {
		t.Run(test.name, func(t *testing.T) {
			server := newCodexModelsServer(t, test.body)
			server.respond(test.status, test.body)
			cache := &memoryModelCatalogCache{}
			failures := &listingFailures{}
			providers := newCodexDiscoveryProviders(t, server, OpenAICodex{Credentials: staticCodexCredentials(), ModelCache: cache}, failures)
			before := listedCodexModels(providers)
			if err := providers.RefreshModels(t.Context()); err != nil {
				t.Fatalf("RefreshModels() = %v; a listing failure must not fail the refresh", err)
			}
			if got := failures.all(); len(got) != 1 || got[0] != test.want {
				t.Fatalf("failures = %q, want [%q]", got, test.want)
			}
			if got := listedCodexModels(providers); got != before {
				t.Fatalf("listing changed after a failure:\n%s", got)
			}
			if cache.data != nil {
				t.Fatalf("failure wrote the cache: %s", cache.data)
			}
		})
	}
}

func TestOpenAICodexListingWithoutCredentialsIsSkipped(t *testing.T) {
	server := newCodexModelsServer(t, codexModelsFixture)
	failures := &listingFailures{}
	providers := newCodexDiscoveryProviders(t, server, OpenAICodex{CredentialStore: &fakeOpenAICodexCredentialStore{}}, failures)
	if err := providers.RefreshModels(t.Context()); err != nil {
		t.Fatal(err)
	}
	if server.requestCount() != 0 || len(failures.all()) != 0 {
		t.Fatalf("requests = %d, failures = %q", server.requestCount(), failures.all())
	}
	if got, want := len(providers.Models()), len(builtinOpenAICodexModels); got != want {
		t.Fatalf("listed %d models, want the %d reviewed ones", got, want)
	}
}

func TestOpenAICodexConcurrentRefreshesSettleOnTheListing(t *testing.T) {
	server := newCodexModelsServer(t, codexModelsFixture)
	providers := newCodexDiscoveryProviders(t, server, OpenAICodex{Credentials: staticCodexCredentials(), ModelCache: &lockedModelCatalogCache{}}, nil)
	var wait sync.WaitGroup
	for range 4 {
		wait.Go(func() {
			if err := providers.RefreshModels(t.Context()); err != nil {
				t.Error(err)
			}
		})
		wait.Go(func() {
			_ = providers.Models()
			_, _ = providers.Resolve("openai-codex/gpt-6-sol")
		})
	}
	wait.Wait()
	want := strings.Join([]string{
		`gpt-6-sol "GPT-6-Sol" 272000 text+image low,medium,high,xhigh,max out=128000`,
		`gpt-7-nova "GPT-7 Nova" 1000000 text low out=128000`,
		`gpt-odd-name "gpt-odd-name" 64000 text+image  out=64000`,
	}, "\n")
	if got := listedCodexModels(providers); got != want {
		t.Fatalf("listed:\n%s\nwant:\n%s", got, want)
	}
}

// A refresh that finishes after a later one has committed changes neither the
// listing nor the cache, so a restart restores the models the registry lists.
func TestOpenAICodexStaleRefreshChangesNeitherListingNorCache(t *testing.T) {
	const (
		older = `{"models":[{"slug":"gpt-7-nova","display_name":"GPT-7 Nova","visibility":"list","context_window":1000000,"supported_reasoning_levels":[{"effort":"low"}]}]}`
		newer = `{"models":[{"slug":"gpt-6-sol","display_name":"GPT-6-Sol","visibility":"list","context_window":272000,"supported_reasoning_levels":[{"effort":"low"}]}]}`
	)
	firstArrived := make(chan struct{})
	releaseFirst := make(chan struct{})
	var (
		mu       sync.Mutex
		requests int
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		mu.Lock()
		requests++
		count := requests
		mu.Unlock()
		if count == 1 {
			close(firstArrived)
			<-releaseFirst
			_, _ = fmt.Fprint(w, older)
			return
		}
		_, _ = fmt.Fprint(w, newer)
	}))
	t.Cleanup(server.Close)
	cache := &lockedModelCatalogCache{}
	config := OpenAICodex{
		Credentials: staticCodexCredentials(), ModelCache: cache, HTTPClient: server.Client(),
		responsesBaseURL: server.URL + "/backend-api/codex",
	}
	providers, err := NewProvidersWithOptions(context.Background(), RegistryOptions{}, config)
	if err != nil {
		t.Fatal(err)
	}

	firstDone := make(chan error, 1)
	go func() { firstDone <- providers.RefreshModels(context.Background()) }()
	<-firstArrived
	if err := providers.RefreshModels(t.Context()); err != nil {
		t.Fatal(err)
	}
	close(releaseFirst)
	if err := <-firstDone; err != nil {
		t.Fatal(err)
	}

	want := `gpt-6-sol "GPT-6-Sol" 272000 text+image low out=128000`
	if got := listedCodexModels(providers); got != want {
		t.Fatalf("listed after a stale refresh = %s, want %s", got, want)
	}
	restarted, err := NewProvidersWithOptions(context.Background(), RegistryOptions{}, config)
	if err != nil {
		t.Fatal(err)
	}
	if got := listedCodexModels(restarted); got != want {
		t.Fatalf("restored after a stale refresh = %s, want %s", got, want)
	}
}

// switchableCodexStore is a credential store whose account a test changes, as
// a login, account switch or logout does.
type switchableCodexStore struct {
	mu          sync.Mutex
	credentials OpenAICodexCredentials
	revision    int
}

func (s *switchableCodexStore) signIn(accountID string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.credentials = staticCodexCredentials()
	s.credentials.AccountID = accountID
	s.revision++
}

func (s *switchableCodexStore) signOut() {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.credentials = OpenAICodexCredentials{}
	s.revision++
}

func (s *switchableCodexStore) LoadOpenAICodexCredentials(context.Context) (OpenAICodexCredentialRecord, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !openAICodexCredentialsConfigured(s.credentials) {
		return OpenAICodexCredentialRecord{}, nil
	}
	return OpenAICodexCredentialRecord{Credentials: s.credentials, Revision: fmt.Sprint(s.revision)}, nil
}

func (s *switchableCodexStore) SaveOpenAICodexCredentials(context.Context, string, OpenAICodexCredentials) (string, error) {
	return "", ErrOpenAICodexCredentialsChanged
}

const accountOnlyListing = `{"models":[{"slug":"gpt-7-nova","display_name":"GPT-7 Nova","visibility":"list","context_window":1000000,"supported_reasoning_levels":[{"effort":"low"}]}]}`

func reviewedCodexListing() string {
	var lines []string
	for _, model := range OpenAICodexModels() {
		lines = append(lines, describeCodexModel(model))
	}
	// Providers.Models sorts by ID.
	slices.SortFunc(lines, strings.Compare)
	return strings.Join(lines, "\n")
}

// Signing out or switching accounts never leaves the previous account's own
// listing listed: a reset, a refresh, and a restart all return to the
// reviewed catalog or the new account's listing.
func TestOpenAICodexNeverListsAPreviousAccountsModels(t *testing.T) {
	novaListed := `gpt-7-nova "GPT-7 Nova" 1000000 text+image low out=128000`
	signedIn := func(t *testing.T) (*codexModelsServer, *switchableCodexStore, *lockedModelCatalogCache, Providers) {
		t.Helper()
		server := newCodexModelsServer(t, accountOnlyListing)
		store := &switchableCodexStore{}
		store.signIn("account-1")
		cache := &lockedModelCatalogCache{}
		providers := newCodexDiscoveryProviders(t, server, OpenAICodex{CredentialStore: store, ModelCache: cache}, nil)
		if err := providers.RefreshModels(t.Context()); err != nil {
			t.Fatal(err)
		}
		if got := listedCodexModels(providers); got != novaListed {
			t.Fatalf("signed-in listing = %s", got)
		}
		return server, store, cache, providers
	}

	t.Run("logout resets the listing", func(t *testing.T) {
		_, store, _, providers := signedIn(t)
		store.signOut()
		ResetProviderModels(providers, "openai-codex")
		if got := listedCodexModels(providers); got != reviewedCodexListing() {
			t.Fatalf("listed after logout:\n%s", got)
		}
		if _, err := providers.Resolve("openai-codex/gpt-7-nova"); err != nil {
			t.Fatalf("a session's model stopped resolving: %v", err)
		}
	})

	t.Run("a refresh without credentials returns to the reviewed listing", func(t *testing.T) {
		_, store, _, providers := signedIn(t)
		store.signOut()
		if err := providers.RefreshModels(t.Context()); err != nil {
			t.Fatal(err)
		}
		if got := listedCodexModels(providers); got != reviewedCodexListing() {
			t.Fatalf("listed after a signed-out refresh:\n%s", got)
		}
	})

	t.Run("another account's refresh replaces the listing", func(t *testing.T) {
		server, store, _, providers := signedIn(t)
		store.signIn("account-2")
		server.respond(http.StatusOK, `{"models":[{"slug":"gpt-6-sol","display_name":"GPT-6-Sol","visibility":"list","context_window":272000,"supported_reasoning_levels":[{"effort":"low"}]}]}`)
		if err := providers.RefreshModels(t.Context()); err != nil {
			t.Fatal(err)
		}
		if got, want := listedCodexModels(providers), `gpt-6-sol "GPT-6-Sol" 272000 text+image low out=128000`; got != want {
			t.Fatalf("listed after switching = %s, want %s", got, want)
		}
		if got := server.requests[len(server.requests)-1].Header.Get("chatgpt-account-id"); got != "account-2" {
			t.Fatalf("refresh used account %q", got)
		}
	})

	t.Run("a listing fetched for the previous account is refused", func(t *testing.T) {
		firstArrived := make(chan struct{})
		release := make(chan struct{})
		var once sync.Once
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			once.Do(func() { close(firstArrived) })
			<-release
			_, _ = fmt.Fprint(w, accountOnlyListing)
		}))
		t.Cleanup(server.Close)
		store := &switchableCodexStore{}
		store.signIn("account-1")
		cache := &lockedModelCatalogCache{}
		providers, err := NewProvidersWithOptions(context.Background(), RegistryOptions{}, OpenAICodex{
			CredentialStore: store, ModelCache: cache, HTTPClient: server.Client(),
			responsesBaseURL: server.URL + "/backend-api/codex",
		})
		if err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { done <- providers.RefreshModels(context.Background()) }()
		<-firstArrived
		store.signIn("account-2")
		close(release)
		if err := <-done; err != nil {
			t.Fatal(err)
		}
		if got := listedCodexModels(providers); got != reviewedCodexListing() {
			t.Fatalf("listed the previous account's models:\n%s", got)
		}
		if data, _ := cache.Load(t.Context()); len(data) != 0 {
			t.Fatalf("cached the previous account's listing: %s", data)
		}
	})

	t.Run("a refresh in flight at logout is discarded", func(t *testing.T) {
		firstArrived := make(chan struct{})
		release := make(chan struct{})
		var once sync.Once
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			once.Do(func() { close(firstArrived) })
			<-release
			_, _ = fmt.Fprint(w, accountOnlyListing)
		}))
		t.Cleanup(server.Close)
		store := &switchableCodexStore{}
		store.signIn("account-1")
		providers, err := NewProvidersWithOptions(context.Background(), RegistryOptions{}, OpenAICodex{
			CredentialStore: store, HTTPClient: server.Client(), responsesBaseURL: server.URL + "/backend-api/codex",
		})
		if err != nil {
			t.Fatal(err)
		}
		done := make(chan error, 1)
		go func() { done <- providers.RefreshModels(context.Background()) }()
		<-firstArrived
		ResetProviderModels(providers, "openai-codex")
		close(release)
		if err := <-done; err != nil {
			t.Fatal(err)
		}
		if got := listedCodexModels(providers); got != reviewedCodexListing() {
			t.Fatalf("a refresh from before the logout listed:\n%s", got)
		}
	})

	t.Run("a restart for another account ignores the cache", func(t *testing.T) {
		server, store, cache, _ := signedIn(t)
		store.signIn("account-2")
		restarted := newCodexDiscoveryProviders(t, server, OpenAICodex{CredentialStore: store, ModelCache: cache}, nil)
		if got := listedCodexModels(restarted); got != reviewedCodexListing() {
			t.Fatalf("restart for another account listed:\n%s", got)
		}
		store.signOut()
		signedOut := newCodexDiscoveryProviders(t, server, OpenAICodex{CredentialStore: store, ModelCache: cache}, nil)
		if got := listedCodexModels(signedOut); got != reviewedCodexListing() {
			t.Fatalf("restart signed out listed:\n%s", got)
		}
	})
}

// blockingModelCatalogCache holds every Store until released.
type blockingModelCatalogCache struct {
	entered chan struct{}
	release chan struct{}
	once    sync.Once
}

func (c *blockingModelCatalogCache) Load(context.Context) ([]byte, error) { return nil, nil }

func (c *blockingModelCatalogCache) Store(context.Context, []byte) error {
	c.once.Do(func() { close(c.entered) })
	<-c.release
	return nil
}

// Caching a listing happens after the registry releases its locks, so a slow
// cache holds up neither readers nor a logout's reset.
func TestOpenAICodexSlowCacheBlocksNeitherReadersNorReset(t *testing.T) {
	server := newCodexModelsServer(t, accountOnlyListing)
	cache := &blockingModelCatalogCache{entered: make(chan struct{}), release: make(chan struct{})}
	providers := newCodexDiscoveryProviders(t, server, OpenAICodex{Credentials: staticCodexCredentials(), ModelCache: cache}, nil)
	done := make(chan error, 1)
	go func() { done <- providers.RefreshModels(context.Background()) }()
	<-cache.entered
	if got, want := listedCodexModels(providers), `gpt-7-nova "GPT-7 Nova" 1000000 text+image low out=128000`; got != want {
		t.Fatalf("listed while caching = %s, want %s", got, want)
	}
	reset := make(chan struct{})
	go func() {
		ResetProviderModels(providers, "openai-codex")
		close(reset)
	}()
	select {
	case <-reset:
	case <-time.After(5 * time.Second):
		t.Fatal("a reset waited for the cache")
	}
	if got := listedCodexModels(providers); got != reviewedCodexListing() {
		t.Fatalf("listed after the reset:\n%s", got)
	}

	// A second refresh waiting to cache stops when its context ends.
	ctx, cancel := context.WithCancel(context.Background())
	second := make(chan error, 1)
	go func() { second <- providers.RefreshModels(ctx) }()
	eventuallyTrue(t, func() bool { return server.requestCount() == 2 })
	cancel()
	select {
	case <-second:
	case <-time.After(5 * time.Second):
		t.Fatal("a canceled refresh waited for another refresh's cache write")
	}

	close(cache.release)
	if err := <-done; err != nil {
		t.Fatal(err)
	}
}

func eventuallyTrue(t *testing.T, condition func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !condition() {
		if time.Now().After(deadline) {
			t.Fatal("condition was not met")
		}
		time.Sleep(time.Millisecond)
	}
}
