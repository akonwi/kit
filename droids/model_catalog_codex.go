package droids

// OpenAI Codex is served through ChatGPT rather than the public OpenAI API.
// Its model availability is account-dependent and is not represented by the
// models.dev OpenAI API catalog. The provider lists the account's own models
// once Providers.RefreshModels fetches them or a cached listing is restored;
// until then it lists this reviewed snapshot, which follows the ChatGPT Codex
// models endpoint for the pinned Codex client version: reasoning levels are
// the efforts the endpoint lists that Droids supports, and context windows are
// the endpoint's defaults.

const defaultOpenAICodexBaseURL = "https://chatgpt.com/backend-api"

var (
	openAICodexEfforts      = []string{"low", "medium", "high", "xhigh", "max"}
	openAICodexLegacyEffort = []string{"low", "medium", "high", "xhigh"}
)

// builtinOpenAICodexModels are the models the provider lists.
var builtinOpenAICodexModels = []Model{
	openAICodexModel("gpt-6.2-sol", "GPT-6.2 Sol", 500_000, openAICodexEfforts, true),
	openAICodexModel("gpt-6.2-astra", "GPT-6.2 Astra", 272_000, openAICodexEfforts, true),
	openAICodexModel("gpt-6.1-terra", "GPT-6.1 Terra", 500_000, openAICodexEfforts, true),
	openAICodexModel("gpt-6.1-sol", "GPT-6.1 Sol", 500_000, openAICodexEfforts, true),
	openAICodexModel("gpt-6-astra", "GPT-6 Astra", 272_000, openAICodexEfforts, true),
	openAICodexModel("gpt-6-sol", "GPT-6 Sol", 272_000, openAICodexEfforts, true),
	openAICodexModel("gpt-6-luna", "GPT-6 Luna", 272_000, openAICodexEfforts, true),
	openAICodexModel("gpt-5.6-luna", "GPT-5.6 Luna", 272_000, openAICodexEfforts, true),
}

// unlistedOpenAICodexModels are served but not listed: models the endpoint
// hides, and models it no longer offers that sessions may still use. They
// keep resolving and streaming under their namespaced selector, but new
// choices accept only listed models.
var unlistedOpenAICodexModels = []Model{
	openAICodexModel("gpt-5.6-sol", "GPT-5.6 Sol", 272_000, openAICodexEfforts, true),
	openAICodexModel("gpt-5.6-terra", "GPT-5.6 Terra", 272_000, openAICodexEfforts, true),
	openAICodexModel("gpt-5.5", "GPT-5.5", 272_000, openAICodexLegacyEffort, true),
	openAICodexModel("gpt-5.4", "GPT-5.4", 272_000, openAICodexLegacyEffort, true),
	openAICodexModel("gpt-5.4-mini", "GPT-5.4 mini", 272_000, openAICodexLegacyEffort, true),
	openAICodexModel("gpt-5.3-codex-spark", "GPT-5.3 Codex Spark", 128_000, openAICodexLegacyEffort, false),
}

func openAICodexModel(id, name string, contextWindow int, efforts []string, images bool) Model {
	input := []string{"text"}
	if images {
		input = append(input, "image")
	}
	return Model{
		ID: id, Name: name,
		Provider: "openai-codex", API: ModelAPIOpenAICodexResponses, BaseURL: defaultOpenAICodexBaseURL,
		Reasoning: true, ReasoningLevels: append([]string(nil), efforts...),
		Input: input, ContextWindow: contextWindow, MaxOutputTokens: 128_000, OutputLimitMode: OutputLimitProviderControlled,
	}
}

// OpenAICodexModels returns a fresh copy of the reviewed OpenAI Codex models
// the provider lists before it has the account's own listing.
func OpenAICodexModels() []Model {
	models := make([]Model, len(builtinOpenAICodexModels))
	for i, model := range builtinOpenAICodexModels {
		models[i] = cloneModel(model)
	}
	return models
}

// OpenAICodexModel returns one listed model from the reviewed OpenAI Codex
// catalog.
func OpenAICodexModel(id string) (Model, bool) {
	for _, model := range builtinOpenAICodexModels {
		if model.ID == id {
			return cloneModel(model), true
		}
	}
	return Model{}, false
}
