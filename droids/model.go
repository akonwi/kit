package droids

import "fmt"

// model.go — model metadata and token accounting.

// ModelAPI identifies the provider wire protocol used by a model.
type ModelAPI string

const (
	ModelAPIOpenAIResponses      ModelAPI = "openai-responses"
	ModelAPIOpenAICodexResponses ModelAPI = "openai-codex-responses"
	ModelAPIOpenAIChat           ModelAPI = "openai-chat-completions"
	ModelAPIAnthropicMessages    ModelAPI = "anthropic-messages"
	ModelAPIGoogleInteractions   ModelAPI = "google-interactions"
)

// OutputLimitMode describes whether a provider accepts a per-request output
// token ceiling. The zero value means a request-level limit is supported.
type OutputLimitMode string

// ReasoningMode describes how a provider configures model reasoning.
type ReasoningMode string

const (
	// ReasoningModeRequired exposes effort choices without an off setting.
	ReasoningModeRequired ReasoningMode = "required"
	ReasoningModeBudget   ReasoningMode = "budget"
	ReasoningModeAdaptive ReasoningMode = "adaptive"
)

const (
	// OutputLimitProviderControlled means the provider controls the actual
	// output ceiling; Droids uses its default only for context reservation.
	OutputLimitProviderControlled OutputLimitMode = "provider-controlled"
)

// TemperaturePolicy describes temperature compatibility for provider requests.
// The zero value preserves forwarding behavior; it is not verified support.
type TemperaturePolicy string

const (
	// TemperatureUnrestricted preserves the supplied temperature.
	TemperatureUnrestricted TemperaturePolicy = ""
	// TemperatureUnsupported omits temperature on every request.
	TemperatureUnsupported TemperaturePolicy = "unsupported"
	// TemperatureReasoningOff permits temperature only with explicit effort none.
	TemperatureReasoningOff TemperaturePolicy = "reasoning-off"
)

// Model describes a single model exposed by a provider. The registry resolves
// a user-facing model id string to one of these, tagged with its owning
// provider.
type Model struct {
	ID       string
	Name     string
	Provider string // owning provider id
	API      ModelAPI
	BaseURL  string

	// provider is the capability snapshot that resolved this model. Keeping the
	// binding private prevents callers from pairing model metadata with a
	// different provider implementation.
	provider              Provider
	catalogContextWindow  int
	catalogMaxInputTokens int

	TemperaturePolicy             TemperaturePolicy
	Reasoning                     bool
	ReasoningMode                 ReasoningMode
	ReasoningLevels               []string // supported explicit Droids levels
	SupportsMidConversationEffort bool     // requires managed effort configuration in message history
	// SupportsReasoningConfigurationUpdates enables OpenAI standard Responses history updates.
	SupportsReasoningConfigurationUpdates bool
	Input                                 []string // "text", "image"
	ContextWindow                         int      // combined input and output capacity
	MaxInputTokens                        int      // optional stricter input-only capability
	MaxOutputTokens                       int      // provider capability, not the per-request allowance
	OutputLimitMode                       OutputLimitMode

	Cost Cost
}

// WithContextWindow returns a copy of m with the context-window override.
// A non-positive value restores the catalog limits. Provider capability
// validation remains authoritative when a request is made.
func (m Model) WithContextWindow(contextWindow int) Model {
	m = cloneModel(m)
	if contextWindow <= 0 {
		m.ContextWindow = m.catalogContextWindow
		m.MaxInputTokens = m.catalogMaxInputTokens
		return m
	}
	m.ContextWindow = contextWindow
	m.MaxInputTokens = contextWindow
	return m
}

func (m Model) boundProvider() Provider { return m.provider }

// ImagePolicy returns the image contract the bound provider declares for m.
// An unbound model accepts no images.
func (m Model) ImagePolicy() ImagePolicy {
	if m.provider == nil {
		return ImagePolicy{}
	}
	return m.provider.ImagePolicy(m.metadata())
}

// IsZero reports whether m is the zero model value.
func (m Model) IsZero() bool { return m.ID == "" && m.Provider == "" && m.provider == nil }

func (m Model) metadata() Model {
	m = cloneModel(m)
	m.provider = nil
	m.catalogContextWindow = 0
	m.catalogMaxInputTokens = 0
	return m
}

// BindModel returns model bound to its owning provider. It is intended for
// custom Providers implementations; NewProviders binds resolved models
// automatically. Binding validates identity and that the provider's image
// policy agrees with the model's advertised image input; it does not otherwise
// validate model capabilities.
func BindModel(provider Provider, model Model) (Model, error) {
	if provider == nil || model.Provider == "" || model.ID == "" {
		return Model{}, fmt.Errorf("droids: model binding requires provider and model identity")
	}
	if provider.ID() != model.Provider {
		return Model{}, fmt.Errorf("droids: provider %q does not match model provider %q", provider.ID(), model.Provider)
	}
	if err := validateModelImagePolicy(model, provider.ImagePolicy(model)); err != nil {
		return Model{}, err
	}
	model = cloneModel(model)
	model.provider = provider
	model.catalogContextWindow = model.ContextWindow
	model.catalogMaxInputTokens = model.MaxInputTokens
	return model, nil
}

const (
	// defaultRequestMaxTokens is the output allowance for requests that do not
	// set one, bounded by the model's output capability and context window.
	defaultRequestMaxTokens = 32_000
	// unknownModelRequestMaxTokens is used when a model does not advertise an
	// output capability, where a larger allowance could be rejected.
	unknownModelRequestMaxTokens = 4096
	// defaultOutputContextDivisor limits the default output reservation to a
	// fraction of the context window so small-window models keep usable input.
	defaultOutputContextDivisor = 8
)

// defaultMaxTokens is the output allowance, and therefore the context
// reservation, for a request that does not choose one. It never falls below the
// former 4K default unless the model's own output capability is smaller.
func defaultMaxTokens(model Model) int {
	if model.MaxOutputTokens <= 0 {
		return unknownModelRequestMaxTokens
	}
	floor := min(unknownModelRequestMaxTokens, model.MaxOutputTokens)
	allowance := min(defaultRequestMaxTokens, model.MaxOutputTokens)
	if model.ContextWindow > 0 {
		allowance = min(allowance, model.ContextWindow/defaultOutputContextDivisor)
	}
	return max(allowance, floor)
}

func resolveRequestMaxTokens(model Model, requested int, reasoning string) (int, error) {
	if err := validateReasoning(model, reasoning); err != nil {
		return 0, err
	}
	if requested < 0 {
		return 0, fmt.Errorf("droids: MaxTokens must not be negative")
	}
	if requested > 0 && model.OutputLimitMode == OutputLimitProviderControlled {
		return 0, fmt.Errorf("droids: model %q does not support a per-request MaxTokens limit", model.ID)
	}
	minimum := 1
	if model.API == ModelAPIAnthropicMessages && model.Reasoning && model.ReasoningMode != ReasoningModeAdaptive {
		if budget := int(reasoningTokenBudget(reasoning)); budget > 0 {
			minimum = budget + 1024
		}
	}
	if requested == 0 {
		requested = defaultMaxTokens(model)
		// A default allowance must admit the selected thinking budget whenever the
		// model can; explicit caller allowances are never raised.
		if requested < minimum && (model.MaxOutputTokens <= 0 || minimum <= model.MaxOutputTokens) {
			requested = minimum
		}
	}
	if requested < minimum {
		return 0, fmt.Errorf(
			"droids: MaxTokens (%d) must exceed the %q reasoning budget (%d)",
			requested, reasoning, minimum-1024,
		)
	}
	if model.MaxOutputTokens > 0 && requested > model.MaxOutputTokens {
		return 0, fmt.Errorf(
			"droids: MaxTokens (%d) exceeds model %q output limit (%d)",
			requested, model.ID, model.MaxOutputTokens,
		)
	}
	return requested, nil
}

func validateReasoning(model Model, level string) error {
	if level == "" {
		return nil
	}
	if level == "none" || level == "off" {
		if (!reasoningOffRequiresNoneLevel(model.API) && model.ReasoningMode != ReasoningModeRequired) || !model.Reasoning || containsString(model.ReasoningLevels, "none") {
			return nil
		}
		return fmt.Errorf("droids: model %q does not support disabling reasoning", model.ID)
	}
	if !model.Reasoning {
		return fmt.Errorf("droids: model %q does not support reasoning", model.ID)
	}
	for _, supported := range model.ReasoningLevels {
		if supported == level {
			return nil
		}
	}
	return fmt.Errorf("droids: model %q does not support reasoning level %q", model.ID, level)
}

// reasoningOffRequiresNoneLevel reports whether api disables reasoning
// only for models that list "none" as a level. Other APIs treat "off" as
// omitting the reasoning configuration.
func reasoningOffRequiresNoneLevel(api ModelAPI) bool {
	return api == ModelAPIOpenAIResponses || api == ModelAPIOpenAICodexResponses || api == ModelAPIGoogleInteractions
}

// Cost is the per-million-token pricing for a model.
type Cost struct {
	Input      float64 // $/million input tokens
	Output     float64 // $/million output tokens
	CacheRead  float64
	CacheWrite float64
}

// Usage is token and cost accounting for one canonical provider response.
type Usage struct {
	Input      int
	Output     int
	CacheRead  int
	CacheWrite int
	// CacheWrite1h is the subset of CacheWrite written with a one-hour
	// lifetime, which Anthropic prices at twice the input rate.
	CacheWrite1h int
	Reasoning    int // subset of Output, when the provider reports it
	TotalTokens  int
	Cost         UsageCost
}

// UsageCost is the computed dollar cost of a turn, derived from Usage + Model.Cost.
type UsageCost struct {
	Input      float64
	Output     float64
	CacheRead  float64
	CacheWrite float64
	Total      float64
}

// calculateCost fills in u.Cost from the model pricing. Mirrors pi's
// calculateCost: model cache-write prices are for the default lifetime, and
// one-hour writes cost twice the input rate.
func calculateCost(m Model, u *Usage) {
	longWrite := min(max(u.CacheWrite1h, 0), u.CacheWrite)
	shortWrite := u.CacheWrite - longWrite
	u.Cost.Input = m.Cost.Input / 1_000_000 * float64(u.Input)
	u.Cost.Output = m.Cost.Output / 1_000_000 * float64(u.Output)
	u.Cost.CacheRead = m.Cost.CacheRead / 1_000_000 * float64(u.CacheRead)
	u.Cost.CacheWrite = (m.Cost.CacheWrite*float64(shortWrite) + 2*m.Cost.Input*float64(longWrite)) / 1_000_000
	u.Cost.Total = u.Cost.Input + u.Cost.Output + u.Cost.CacheRead + u.Cost.CacheWrite
}

// reasoningTokenBudget maps Droids' provider-neutral reasoning levels to the
// minimum explicit budget required by providers that allocate thinking tokens
// separately from ordinary output. Zero disables an explicit budget.
func reasoningTokenBudget(level string) int64 {
	switch level {
	case "minimal":
		return 1024
	case "low":
		return 4096
	case "medium":
		return 8192
	case "high", "xhigh", "max":
		return 16384
	default:
		return 0
	}
}
