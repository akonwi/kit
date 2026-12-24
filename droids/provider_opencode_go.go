package droids

import (
	"context"
	"fmt"
	"net/http"
	"strings"

	anthropicoption "github.com/anthropics/anthropic-sdk-go/option"
	openaioption "github.com/openai/openai-go/v3/option"
)

const defaultOpenCodeGoBaseURL = "https://opencode.ai/zen/go/v1"

// OpenCode's routes for Gemini models over the Interactions API. They are not
// beneath the advertised base URLs.
const (
	defaultOpenCodeGoogleBaseURL   = "https://opencode.ai/inference/google/v1beta"
	defaultOpenCodeGoGoogleBaseURL = "https://opencode.ai/inference/go/google/v1beta"
)

// OpenCodeGo configures the OpenCode Go subscription provider.
type OpenCodeGo struct {
	APIKey       string
	APIKeySource APIKeySource
	BaseURL      string
	HTTPClient   *http.Client
	// ErrorReporter receives raw provider transport and stream failures.
	ErrorReporter ProviderErrorReporter
}

func (c OpenCodeGo) build() (providerEntry, error) {
	return buildOpenCodeProvider("opencode-go", "opencode-go", "OpenCode Go", defaultOpenCodeGoBaseURL, defaultOpenCodeGoGoogleBaseURL,
		c.APIKey, c.APIKeySource, c.BaseURL, c.HTTPClient, c.ErrorReporter, openCodeGoImagePolicy)
}

func buildOpenCodeProvider(id, catalogID, name, defaultBaseURL, defaultGoogleBaseURL, apiKey string, apiKeySource APIKeySource, configuredBaseURL string, httpClient *http.Client, errorReporter ProviderErrorReporter, imagePolicy func(Model) ImagePolicy) (providerEntry, error) {
	if apiKey != "" && apiKeySource != nil {
		return providerEntry{}, fmt.Errorf("droids: %s requires at most one API key source", name)
	}
	baseURL := strings.TrimRight(configuredBaseURL, "/")
	if baseURL == "" {
		baseURL = defaultBaseURL
	}
	source := apiKeySource
	if apiKey != "" {
		source = func(context.Context) (string, error) { return apiKey, nil }
	}
	headers := map[string]string{"User-Agent": "kit/1.0"}
	if httpClient == nil {
		httpClient = http.DefaultClient
	}
	wrappedClient := *httpClient
	transport := httpClient.Transport
	if transport == nil {
		transport = http.DefaultTransport
	}
	wrappedClient.Transport = openCodeSessionTransport{base: transport}
	openAIEntry, err := (OpenAI{APIKeySource: source, BaseURL: baseURL, ID: id, Headers: headers,
		Options: []openaioption.RequestOption{openaioption.WithHTTPClient(&wrappedClient)}, ErrorReporter: errorReporter}).build()
	if err != nil {
		return providerEntry{}, err
	}
	// The Anthropic SDK appends v1/messages while the other protocols append
	// directly beneath the advertised /v1 base URL.
	anthropicBaseURL := strings.TrimSuffix(baseURL, "/v1")
	// Upstream vendors behind the gateway do not all accept cache_control.
	anthropicEntry, err := (Anthropic{APIKeySource: source, BaseURL: anthropicBaseURL, ID: id, Headers: headers,
		Options:              []anthropicoption.RequestOption{anthropicoption.WithoutEnvironmentDefaults(), anthropicoption.WithHTTPClient(&wrappedClient)},
		DisablePromptCaching: true}).build()
	if err != nil {
		return providerEntry{}, err
	}
	models := map[string]Model{}
	for _, model := range catalogModels(builtinModelCatalog, catalogID, id) {
		model.BaseURL = baseURL
		models[model.ID] = model
	}
	// Gemini models use OpenCode's Google route, which is not beneath the
	// advertised base URL. A configured base URL serves every protocol.
	googleBaseURL := baseURL
	if strings.TrimRight(configuredBaseURL, "/") == "" {
		googleBaseURL = defaultGoogleBaseURL
	}
	interactions := &googleInteractions{name: name, keySource: source, client: &wrappedClient, baseURL: googleBaseURL,
		bearer: true, errorReporter: errorReporter}
	impl := &openCodeGoProvider{openAIChatProvider: &openAIChatProvider{name: name, baseURL: baseURL, keySource: source, client: &wrappedClient, errorReporter: errorReporter, sessionHeader: "x-opencode-session"},
		responses: openAIEntry.stream, messages: anthropicEntry.stream, interactions: interactions}
	if impl.client == nil {
		impl.client = http.DefaultClient
	}
	return providerEntry{id: id, catalogID: catalogID, baseURL: baseURL, models: models,
		stream: impl.stream, validateReplay: impl.validateReplay, imagePolicy: imagePolicy}, nil
}

// OpenCode Go image envelope (ADR 0037). The gateway forwards requests to one
// of several unpublished upstream providers per model and enforces no image
// limits itself, so the envelope fits every upstream vendor's documented
// limits: JPEG and PNG only (xAI, Z.ai), 5 MB per image (Z.ai), and a long
// edge of 2048 px, which also satisfies DeepSeek's 4096 px many-image limit.
const (
	openCodeGoMaxImageEdge         = 2048
	openCodeGoMaxImageBytes        = 5_000_000
	openCodeGoMaxRequestImageBytes = 32_000_000
)

// openCodeGoImageException adjusts the envelope for one model. It applies only
// while the model is served over the wire API it was reviewed for.
type openCodeGoImageException struct {
	api ModelAPI
	// openAI selects the OpenAI policy for OpenAI models.
	openAI bool
	// placements replaces the envelope's user-only placement.
	placements []ImagePlacement
	// maxRequestImageBytes replaces the envelope's request image budget.
	maxRequestImageBytes int64
}

// openCodeGoImageExceptions is reviewed against each vendor's documentation.
// Models absent from it receive the envelope with user-only placement.
var openCodeGoImageExceptions = map[string]openCodeGoImageException{
	// MiniMax documents images in tool results over Anthropic Messages.
	"minimax-m3": {api: ModelAPIAnthropicMessages, placements: []ImagePlacement{
		ImagePlacementUser, ImagePlacementContext, ImagePlacementToolResult,
	}},
	// Alibaba limits Anthropic-compatible request bodies to 6 MB.
	"qwen3.8-flash": {api: ModelAPIAnthropicMessages, maxRequestImageBytes: 4_000_000},
	"gpt-6-luna":    {api: ModelAPIOpenAIResponses, openAI: true},
	"gpt-5.6-luna":  {api: ModelAPIOpenAIResponses, openAI: true},
}

// openCodeGoImagePolicy returns the envelope, adjusted by any exception that
// matches the model's wire API.
func openCodeGoImagePolicy(model Model) ImagePolicy {
	if !containsString(model.Input, "image") {
		return ImagePolicy{}
	}
	if model.API == ModelAPIGoogleInteractions {
		// OpenCode forwards Gemini requests to Google unchanged.
		return googleImagePolicy(model)
	}
	policy := ImagePolicy{
		Placements:           []ImagePlacement{ImagePlacementUser},
		Formats:              []string{ImageJPEG, ImagePNG},
		Sources:              []ImageSourceKind{ImageSourceData},
		Fit:                  longEdgeImageFit(openCodeGoMaxImageEdge),
		MaxEncodedBytes:      openCodeGoMaxImageBytes,
		MaxRequestImageBytes: openCodeGoMaxRequestImageBytes,
	}
	exception, ok := openCodeGoImageExceptions[model.ID]
	if !ok || exception.api != model.API {
		return policy
	}
	if exception.openAI {
		return openAIImagePolicy(model)
	}
	if exception.placements != nil {
		policy.Placements = append([]ImagePlacement(nil), exception.placements...)
	}
	if exception.maxRequestImageBytes > 0 {
		policy.MaxRequestImageBytes = exception.maxRequestImageBytes
	}
	return policy
}

type openCodeGoProvider struct {
	*openAIChatProvider
	responses    streamFn
	messages     streamFn
	interactions *googleInteractions
}

func (p *openCodeGoProvider) validateReplay(ctx context.Context, model Model, messages []Message) error {
	switch model.API {
	case ModelAPIOpenAIResponses:
		_, err := toOpenAIInputForModel(messages, model)
		return err
	case ModelAPIAnthropicMessages:
		return validateAnthropicContent(model, messages)
	case ModelAPIOpenAIChat:
		_, err := openCodeChatMessagesForProvider(p.name, "", messages)
		return err
	case ModelAPIGoogleInteractions:
		return p.interactions.validateReplay(ctx, model, messages)
	default:
		return fmt.Errorf("droids: unsupported %s API %q", p.name, model.API)
	}
}

type openCodeSessionContextKey struct{}

type openCodeSessionTransport struct{ base http.RoundTripper }

func (t openCodeSessionTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	if session, _ := request.Context().Value(openCodeSessionContextKey{}).(string); session != "" {
		cloned := request.Clone(request.Context())
		cloned.Header.Set("x-opencode-session", session)
		request = cloned
	}
	return t.base.RoundTrip(request)
}

func (p *openCodeGoProvider) stream(ctx context.Context, model Model, req Request, opts callOptions) Stream {
	ctx = context.WithValue(ctx, openCodeSessionContextKey{}, req.SessionID)
	switch model.API {
	case ModelAPIOpenAIResponses:
		return p.responses(ctx, model, req, opts)
	case ModelAPIAnthropicMessages:
		return p.messages(ctx, model, req, opts)
	case ModelAPIGoogleInteractions:
		return p.interactions.stream(ctx, model, req, opts)
	case ModelAPIOpenAIChat:
		s := newPipeStream()
		go p.runChat(ctx, model, req, s)
		return s
	default:
		s := newPipeStream()
		go func() {
			defer s.finish()
			final := responseErrorMessage(model, ctx, fmt.Sprintf("unsupported %s API %q", p.name, model.API))
			final.ErrorKind = ErrorProtocol
			s.final = final
			s.emit(StreamError{Message: final})
		}()
		return s
	}
}

func openCodeChatMessages(system string, messages []Message) ([]any, error) {
	return openCodeChatMessagesForProvider("OpenCode Go", system, messages)
}
func openCodeChatMessagesForProvider(name, system string, messages []Message) ([]any, error) {
	return openAIChatMessages(name, system, messages, "")
}
