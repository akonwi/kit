package droids

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
)

func TestSubQCatalogAndImageContract(t *testing.T) {
	t.Parallel()
	providers, err := NewProviders(SubQ{})
	if err != nil {
		t.Fatal(err)
	}
	if len(providers.Models()) != 3 {
		t.Fatalf("models = %#v", providers.Models())
	}
	model, err := providers.Resolve("subq/subq-savant-latest")
	if err != nil {
		t.Fatal(err)
	}
	if model.Provider != "subq" || model.API != ModelAPIOpenAIChat || model.BaseURL != defaultSubQBaseURL || model.ContextWindow != 4_000_000 || model.MaxOutputTokens != 4_000_000 || model.TemperaturePolicy != TemperatureUnsupported || !reflect.DeepEqual(model.ReasoningLevels, []string{"low", "high", "max"}) {
		t.Fatalf("model = %#v", model)
	}
	if _, ok := providers.Model("subq/subq-snap-latest"); ok {
		t.Fatal("Decisions-only model was registered")
	}
	policy := subQImagePolicy(model)
	if !reflect.DeepEqual(policy.Placements, []ImagePlacement{ImagePlacementUser}) || !reflect.DeepEqual(policy.Formats, []string{ImageJPEG, ImagePNG, ImageWebP}) || !reflect.DeepEqual(policy.Sources, []ImageSourceKind{ImageSourceData}) || policy.MaxRequestImageBytes != 24<<20 {
		t.Fatalf("image policy = %#v", policy)
	}
	model.ReasoningLevels[0] = "mutated"
	fresh, _ := SubQModel(model.ID)
	if fresh.ReasoningLevels[0] != "low" {
		t.Fatal("catalog was mutated")
	}
}

func TestSubQStreamsAndReplaysEncryptedReasoningAndTools(t *testing.T) {
	t.Parallel()
	requests := make(chan map[string]any, 2)
	headers := make(chan string, 2)
	events := []string{
		`{"id":"chat_1","model":"subq-savant-1.4","choices":[{"delta":{"reasoning":"rt1.synthetic-opaque","tool_calls":[{"index":0,"id":"call_1","function":{"name":"lookup","arguments":"{\"q\":"}}]}}]}`,
		`{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"test\"}"}}]},"finish_reason":"tool_calls"}]}`,
		`{"choices":[],"usage":{"prompt_tokens":100,"prompt_tokens_details":{"cached_tokens":20},"completion_tokens":40,"completion_tokens_details":{"reasoning_tokens":30},"total_tokens":140}}`,
		"[DONE]",
	}

	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "POST" || r.URL.Path != "/v1/chat/completions" {
			t.Errorf("route = %s %s", r.Method, r.URL.Path)
		}
		if r.Header.Get("x-session-id") != "synthetic-session" {
			t.Errorf("cache-affinity header = %q", r.Header.Get("x-session-id"))
		}
		headers <- r.Header.Get("Authorization")
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
		}
		requests <- body
		w.Header().Set("Content-Type", "text/event-stream")
		for _, event := range events {
			fmt.Fprintf(w, "data: %s\n\n", event)
		}
	}))
	defer server.Close()
	key := "synthetic-first"
	providers, err := NewProviders(SubQ{APIKeySource: func(context.Context) (string, error) { return key, nil }, BaseURL: server.URL + "/v1/"})
	if err != nil {
		t.Fatal(err)
	}
	model, _ := providers.Model("subq/subq-savant-latest")
	temp := 0.2
	request := Request{SessionID: "synthetic-session", SystemPrompt: "Use tools.", Reasoning: "max", Temperature: &temp, MaxTokens: 32000, Messages: []Message{UserMessage{Content: []InputContent{TextInput{Text: "lookup"}}}}, Tools: []ToolSchema{{Name: "lookup", Description: "Lookup", Parameters: map[string]any{"type": "object"}}}}
	stream := providers.Stream(t.Context(), model, request)
	var deltas []string
	for event := range stream.Events() {
		if _, visibleThinking := event.(StreamThinkingDelta); visibleThinking {
			t.Fatal("encrypted reasoning was emitted as visible thinking")
		}
		if delta, ok := event.(StreamToolCallDelta); ok {
			deltas = append(deltas, delta.Delta)
		}
	}
	final := stream.Result()
	if final.StopReason != StopReasonToolUse || final.Provider != "subq" || final.ResponseModel != "subq-savant-1.4" || final.Usage.Input != 80 || final.Usage.CacheRead != 20 || final.Usage.Reasoning != 30 || strings.Join(deltas, "") != `{"q":"test"}` {
		t.Fatalf("result=%#v deltas=%v", final, deltas)
	}
	body := <-requests
	if got := <-headers; got != "Bearer synthetic-first" {
		t.Fatalf("auth=%q", got)
	}
	if body["model"] != model.ID || body["stream"] != true || body["max_tokens"] != float64(32000) {
		t.Fatalf("request=%#v", body)
	}
	if body["reasoning_effort"] != "max" {
		t.Fatalf("reasoning=%#v", body)
	}
	messages := body["messages"].([]any)
	if messages[0].(map[string]any)["role"] != "system" || messages[0].(map[string]any)["content"] != "Use tools." {
		t.Fatalf("messages=%#v", messages)
	}
	if _, ok := body["temperature"]; ok {
		t.Fatal("fixed-temperature model sent temperature")
	}
	tool := body["tools"].([]any)[0].(map[string]any)
	if tool["type"] != "function" || tool["function"].(map[string]any)["name"] != "lookup" {
		t.Fatalf("tool=%#v", tool)
	}
	key = "synthetic-rotated"
	request.Messages = append(request.Messages, final, ToolResultMessage{ProviderCallID: "call_1", ToolCallID: "call_1", ToolName: "lookup", Content: []ResultContent{TextContent{Text: "found"}}})
	stream = providers.Stream(t.Context(), model, request)
	for range stream.Events() {
	}
	if got := <-headers; got != "Bearer synthetic-rotated" {
		t.Fatalf("rotated auth=%q", got)
	}
	replay := (<-requests)["messages"].([]any)
	encoded, _ := json.Marshal(replay)
	if !strings.Contains(string(encoded), `"reasoning":"rt1.synthetic-opaque"`) || !strings.Contains(string(encoded), `"role":"tool"`) || !strings.Contains(string(encoded), `"tool_call_id":"call_1"`) {
		t.Fatalf("replay=%s", encoded)
	}
}

func TestSubQRejectsUnsupportedReasoningAndMissingCredentials(t *testing.T) {
	t.Setenv("OPENAI_API_KEY", "must-not-leak")
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Error("invalid request reached HTTP")
		w.WriteHeader(500)
	}))
	defer server.Close()
	if _, err := NewProviders(SubQ{APIKey: "static", APIKeySource: func(context.Context) (string, error) { return "dynamic", nil }}); err == nil {
		t.Fatal("both key sources accepted")
	}
	for _, level := range []string{"none", "off", "medium", ""} {
		providers, err := NewProviders(SubQ{BaseURL: server.URL})
		if err != nil {
			t.Fatal(err)
		}
		model, _ := providers.Model("subq-savant-latest")
		stream := providers.Stream(t.Context(), model, Request{Reasoning: level})
		for range stream.Events() {
		}
		final := stream.Result()
		if final.StopReason != StopReasonError {
			t.Fatalf("%q: %#v", level, final)
		}
		switch level {
		case "":
			if final.ErrorKind != ErrorAuthentication {
				t.Fatalf("missing credentials: %#v", final)
			}
		case "none", "off":
			if final.ErrorMessage != `droids: model "subq-savant-latest" does not support disabling reasoning` {
				t.Fatalf("%q: %#v", level, final)
			}
		default:
			if final.ErrorMessage != `droids: model "subq-savant-latest" does not support reasoning level "medium"` {
				t.Fatalf("%q: %#v", level, final)
			}
		}
	}
}

func TestSubQModelDiscoveryFiltersCapabilitiesAndKeepsFallback(t *testing.T) {
	t.Parallel()
	response := `{"object":"list","data":[{"id":"subq-savant-1.4"},{"id":"subq-snap-1.3"},{"id":"subq-savant-unknown"}]}`
	status := http.StatusOK
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer synthetic" || r.URL.Path != "/v1/models" {
			t.Errorf("request=%s headers=%v", r.URL, r.Header)
		}
		w.WriteHeader(status)
		fmt.Fprint(w, response)
	}))
	defer server.Close()
	entry, err := (SubQ{APIKey: "synthetic", BaseURL: server.URL + "/v1"}).build()
	if err != nil {
		t.Fatal(err)
	}
	commit, err := entry.listing.refreshModels(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	models, _, _ := commit()
	if len(models) != 1 || models[0].ID != "subq-savant-1.4" || models[0].BaseURL != server.URL+"/v1" {
		t.Fatalf("models=%#v", models)
	}
	for _, bad := range []string{`invalid`} {
		response = bad
		if _, err := entry.listing.refreshModels(t.Context()); err == nil {
			t.Fatalf("accepted %s", bad)
		}
	}
	response = `{"object":"list","data":[]}`
	status = 401
	if _, err := entry.listing.refreshModels(t.Context()); err == nil {
		t.Fatal("accepted unauthenticated listing")
	}
	if len(entry.listing.resetModels()) != 3 {
		t.Fatal("fallback catalog lost")
	}
}

func TestSubQPreservesProviderRejections(t *testing.T) {
	t.Parallel()
	for _, tt := range []struct {
		status int
		kind   ErrorKind
	}{{401, ProviderAuthentication}, {403, ProviderEntitlement}, {429, ProviderRateLimit}, {500, ProviderInternal}} {
		t.Run(fmt.Sprint(tt.status), func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tt.status)
				fmt.Fprint(w, `{"error":{"code":"synthetic_error","message":"provider explanation"}}`)
			}))
			defer server.Close()
			providers, err := NewProviders(SubQ{APIKey: "synthetic", BaseURL: server.URL})
			if err != nil {
				t.Fatal(err)
			}
			model, _ := providers.Model("subq-savant-latest")
			stream := providers.Stream(t.Context(), model, Request{})
			for range stream.Events() {
			}
			final := stream.Result()
			if final.ErrorKind != tt.kind || !strings.Contains(final.ErrorMessage, "provider explanation") {
				t.Fatalf("error=%#v", final)
			}
		})
	}
}

func TestSubQAuthoritativeEmptyModelListingAndReset(t *testing.T) {
	t.Parallel()
	status := http.StatusOK
	response := `{"object":"list","data":[{"id":"subq-snap-1.3"}]}`
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(status); fmt.Fprint(w, response) }))
	defer server.Close()
	providers, err := NewProviders(SubQ{APIKey: "synthetic", BaseURL: server.URL})
	if err != nil {
		t.Fatal(err)
	}
	if err := providers.RefreshModels(t.Context()); err != nil {
		t.Fatal(err)
	}
	if got := providers.Models(); len(got) != 0 {
		t.Fatalf("Snap-only account advertises models: %#v", got)
	}
	if _, err := providers.Resolve("subq/subq-savant-latest"); err != nil {
		t.Fatalf("retired snapshot no longer resolves: %v", err)
	}
	response = `{"object":"list","data":[{"id":"subq-savant-1.5"}]}`
	if err := providers.RefreshModels(t.Context()); err != nil {
		t.Fatal(err)
	}
	if models := providers.Models(); len(models) != 1 || models[0].ID != "subq-savant-1.5" {
		t.Fatalf("models=%#v", models)
	}
	status = 500
	if err := providers.RefreshModels(t.Context()); err != nil {
		t.Fatal(err)
	}
	if models := providers.Models(); len(models) != 1 || models[0].ID != "subq-savant-1.5" {
		t.Fatalf("failed listing discarded current models=%#v", models)
	}
	ResetProviderModels(providers, "subq")
	if len(providers.Models()) != 3 {
		t.Fatal("reset did not restore reviewed fallback")
	}
}

func TestSubQStreamingTextAndTerminalFailures(t *testing.T) {
	t.Parallel()
	for _, tt := range []struct {
		name, body string
		success    bool
		stop       StopReason
	}{
		{"text", "data: {\"choices\":[{\"delta\":{\"content\":\"hello\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n", true, StopReasonStop},
		{"length", "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n", true, StopReasonLength},
		{"truncated", "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n", false, StopReasonError},
		{"invalid", "data: not-json\n\n", false, StopReasonError},
		{"upstream-error", "data: {\"error\":{\"code\":\"internal_error\",\"message\":\"synthetic failure\"}}\n\n", false, StopReasonError},
	} {
		t.Run(tt.name, func(t *testing.T) {
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("Content-Type", "text/event-stream")
				fmt.Fprint(w, tt.body)
			}))
			defer server.Close()
			providers, err := NewProviders(SubQ{APIKey: "synthetic", BaseURL: server.URL})
			if err != nil {
				t.Fatal(err)
			}
			model, _ := providers.Model("subq-savant-latest")
			stream := providers.Stream(t.Context(), model, Request{})
			for range stream.Events() {
			}
			final := stream.Result()
			if final.StopReason != tt.stop {
				t.Fatalf("result=%#v", final)
			}
			if tt.success {
				text, ok := final.Content[0].(TextContent)
				if !ok || text.Text == "" {
					t.Fatalf("content=%#v", final.Content)
				}
			}
		})
	}
}

func TestSubQInlineImageWireContract(t *testing.T) {
	t.Parallel()
	imageURL := testPNGDataURL(t, 2, 2)
	requests := make(chan map[string]any, 1)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
		}
		requests <- body
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"an image\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n")
	}))
	defer server.Close()
	providers, err := NewProviders(SubQ{APIKey: "synthetic", BaseURL: server.URL})
	if err != nil {
		t.Fatal(err)
	}
	model, _ := providers.Model("subq-savant-latest")
	stream := providers.Stream(t.Context(), model, Request{Messages: []Message{UserMessage{Content: []InputContent{TextInput{Text: "describe"}, FileInput{MediaType: ImagePNG, URL: imageURL}}}}})
	for range stream.Events() {
	}
	if final := stream.Result(); final.StopReason != StopReasonStop {
		t.Fatalf("result=%#v", final)
	}
	parts := (<-requests)["messages"].([]any)[0].(map[string]any)["content"].([]any)
	expected := []any{map[string]any{"type": "text", "text": "describe"}, map[string]any{"type": "image_url", "image_url": map[string]any{"url": imageURL}}}
	if !reflect.DeepEqual(parts, expected) {
		t.Fatalf("image request=%#v", parts)
	}
}

func TestSubQReasoningReplayIsProviderScoped(t *testing.T) {
	t.Parallel()
	for _, tt := range []struct {
		owner, target string
		wantReasoning bool
	}{
		{"subq", "subq", true}, {"subq", "", false}, {"other", "subq", false},
	} {
		signature, err := json.Marshal(chatReasoningSignature{Provider: "subq", Value: "rt1.synthetic"})
		if err != nil {
			t.Fatal(err)
		}
		messages, err := openAIChatMessages("test", "", []Message{AssistantMessage{Provider: tt.owner, Content: []AssistantContent{ThinkingContent{Signature: string(signature)}, TextContent{Text: "answer"}}}}, tt.target)
		if err != nil {
			t.Fatal(err)
		}
		expected := map[string]any{"role": "assistant", "content": "answer"}
		if tt.wantReasoning {
			expected["reasoning"] = "rt1.synthetic"
		}
		if !reflect.DeepEqual(messages, []any{expected}) {
			t.Fatalf("owner=%s target=%s messages=%#v", tt.owner, tt.target, messages)
		}
	}
}
