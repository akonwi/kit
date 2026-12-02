package droids

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/color"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
	"time"
)

func googleTestPNG(t *testing.T) string {
	t.Helper()
	return googleSolidPNG(t, 2)
}

// googleSolidPNG returns a base64 size×size solid red PNG.
func googleSolidPNG(t *testing.T, size int) string {
	t.Helper()
	canvas := image.NewRGBA(image.Rect(0, 0, size, size))
	for y := range size {
		for x := range size {
			canvas.Set(x, y, color.RGBA{R: 255, A: 255})
		}
	}
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, canvas); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(encoded.Bytes())
}

func googleTestModel(t *testing.T, id string) Model {
	t.Helper()
	model, ok := GoogleModel(id)
	if !ok {
		t.Fatalf("catalog has no google/%s", id)
	}
	return model
}

func TestGoogleCatalogListsGeminiChatModels(t *testing.T) {
	t.Parallel()
	got := map[string][]string{}
	for _, model := range GoogleModels() {
		if model.Provider != "google" || model.API != ModelAPIGoogleInteractions || model.BaseURL != defaultGoogleBaseURL ||
			model.TemperaturePolicy != TemperatureUnsupported {
			t.Fatalf("model = %#v", model)
		}
		got[model.ID] = model.ReasoningLevels
	}
	want := map[string][]string{
		"gemini-2.5-flash-lite":              {"low", "medium", "high"},
		"gemini-3-flash-preview":             {"minimal", "low", "medium", "high"},
		"gemini-3.1-pro-preview":             {"low", "medium", "high"},
		"gemini-3.1-pro-preview-customtools": {"low", "medium", "high"},
		"gemini-3.5-flash-lite":              {"minimal", "low", "medium", "high"},
		"gemini-3.6-flash":                   {"minimal", "low", "medium", "high"},
		"gemini-3.8-flash":                   {"low", "medium", "high"},
		"gemini-4-argon":                     {"low", "medium", "high"},
		"gemini-4-carbon":                    {"low", "medium", "high"},
		"gemini-4-hydrogen":                  {"low", "medium", "high", "xhigh"},
		"gemini-4-neon":                      {"low", "medium", "high", "xhigh"},
		"gemini-flash-latest":                {"low", "medium", "high"},
		"gemini-flash-lite-latest":           {"minimal", "low", "medium", "high"},
		"gemini-pro-latest":                  {"low", "medium", "high"},
		"gemma-4-26b-a4b-it":                 nil,
		"gemma-4-31b-it":                     nil,
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("models = %#v\nwant %#v", got, want)
	}
	gemma := googleTestModel(t, "gemma-4-31b-it")
	if gemma.Reasoning || gemma.ContextWindow != 262144 || gemma.MaxOutputTokens != 32768 {
		t.Fatalf("gemma = %#v", gemma)
	}
}

func TestGoogleReasoningCannotBeTurnedOff(t *testing.T) {
	t.Parallel()
	hydrogen := googleTestModel(t, "gemini-4-hydrogen")
	for _, level := range []string{"off", "none", "minimal"} {
		if err := validateReasoning(hydrogen, level); err == nil {
			t.Fatalf("validateReasoning(%q) succeeded", level)
		}
	}
	for _, level := range []string{"", "low", "xhigh"} {
		if err := validateReasoning(hydrogen, level); err != nil {
			t.Fatalf("validateReasoning(%q) = %v", level, err)
		}
	}
	if err := validateReasoning(googleTestModel(t, "gemma-4-31b-it"), "off"); err != nil {
		t.Fatalf("gemma off = %v", err)
	}
}

func TestGoogleImagePolicy(t *testing.T) {
	t.Parallel()
	gemini := googleImagePolicy(googleTestModel(t, "gemini-4-hydrogen"))
	if !reflect.DeepEqual(gemini.Placements, []ImagePlacement{ImagePlacementUser, ImagePlacementContext, ImagePlacementToolResult}) ||
		!reflect.DeepEqual(gemini.Formats, []string{ImageJPEG, ImagePNG, ImageWebP}) ||
		!reflect.DeepEqual(gemini.Sources, []ImageSourceKind{ImageSourceData}) ||
		gemini.MaxRequestImageBytes != 15_000_000 {
		t.Fatalf("gemini policy = %#v", gemini)
	}
	if w, h := gemini.Fit(6000, 3000); w != 3072 || h != 1536 {
		t.Fatalf("fit = %dx%d", w, h)
	}
	for _, id := range []string{"gemma-4-31b-it", "gemini-2.5-flash-lite"} {
		policy := googleImagePolicy(googleTestModel(t, id))
		if !reflect.DeepEqual(policy.Placements, []ImagePlacement{ImagePlacementUser, ImagePlacementContext}) {
			t.Fatalf("%s placements = %#v", id, policy.Placements)
		}
	}
}

func TestGoogleInteractionRequestProjectsHistory(t *testing.T) {
	t.Parallel()
	pngData := googleTestPNG(t)
	imageURL := "data:image/png;base64," + pngData
	model := googleTestModel(t, "gemini-4-hydrogen")
	request := Request{
		SystemPrompt: "Be brief.",
		Reasoning:    "high",
		MaxTokens:    8192,
		Tools: []ToolSchema{{Name: "read", Description: "Read a file", Parameters: map[string]any{
			"$schema": "https://json-schema.org/draft/2020-12/schema", "type": "object",
			"properties": map[string]any{"path": map[string]any{"type": "string"}}, "required": []any{"path"},
		}}},
		Messages: []Message{
			UserMessage{Content: []InputContent{TextInput{Text: "Look"}, FileInput{MediaType: "image/png", URL: imageURL}}},
			AssistantMessage{Provider: "anthropic", Model: "claude-opus-5", Content: []AssistantContent{
				ThinkingContent{Thinking: "foreign", Signature: "anthropic-signature"},
				TextContent{Text: "Earlier answer"},
			}},
			ContextMessage{Content: []InputContent{TextInput{Text: "Context note"}}},
			AssistantMessage{Provider: "anthropic", Model: "claude-opus-5", Content: []AssistantContent{
				ThinkingContent{Thinking: "foreign", Signature: "anthropic-signature"},
				ToolCall{ID: "toolu_1", ProviderCallID: "toolu_1", Name: "read", Arguments: []byte(`{"path":"z"}`)},
			}},
			ToolResultMessage{ToolCallID: "toolu_1", ProviderCallID: "toolu_1", ToolName: "read", Content: []ResultContent{TextContent{Text: "Z"}}},
			AssistantMessage{Provider: "google", Model: "gemini-4-carbon", Content: []AssistantContent{
				ThinkingContent{Thinking: "Plan", Signature: "sig-1"},
				ToolCall{ID: "call-a", ProviderCallID: "call-a", Name: "read", Arguments: []byte(`{"path":"a"}`)},
				ToolCall{ID: "call-b", Name: "read", Arguments: []byte(`{"path":"b"}`)},
			}},
			ToolResultMessage{ToolCallID: "call-a", ProviderCallID: "call-a", ToolName: "read", Content: []ResultContent{
				TextContent{Text: "A"}, FileContent{MediaType: "image/png", URL: imageURL},
			}},
			ToolResultMessage{ToolCallID: "call-b", ToolName: "read", IsError: true, Content: []ResultContent{TextContent{Text: "missing"}}},
		},
	}
	body, err := buildGoogleInteractionRequest(model, request)
	if err != nil {
		t.Fatal(err)
	}
	encoded, err := json.Marshal(body)
	if err != nil {
		t.Fatal(err)
	}
	want := `{
		"generation_config": {"max_output_tokens": 8192, "thinking_level": "high", "thinking_summaries": "auto"},
		"input": [
			{"type": "user_input", "content": [{"type": "text", "text": "Look"}, {"type": "image", "mime_type": "image/png", "data": "` + pngData + `"}]},
			{"type": "model_output", "content": [{"type": "text", "text": "Earlier answer"}]},
			{"type": "user_input", "content": [{"type": "text", "text": "Context note"}]},
			{"type": "thought", "signature": "skip_thought_signature_validator"},
			{"type": "function_call", "id": "toolu_1", "name": "read", "arguments": {"path": "z"}},
			{"type": "function_result", "call_id": "toolu_1", "name": "read", "result": [{"type": "text", "text": "Z"}]},
			{"type": "thought", "signature": "sig-1", "summary": [{"type": "text", "text": "Plan"}]},
			{"type": "function_call", "id": "call-a", "name": "read", "arguments": {"path": "a"}},
			{"type": "function_call", "id": "call-b", "name": "read", "arguments": {"path": "b"}},
			{"type": "function_result", "call_id": "call-a", "name": "read", "result": [{"type": "text", "text": "A"}, {"type": "image", "mime_type": "image/png", "data": "` + pngData + `"}]},
			{"type": "function_result", "call_id": "call-b", "name": "read", "is_error": true, "result": [{"type": "text", "text": "missing"}]}
		],
		"model": "gemini-4-hydrogen",
		"store": false,
		"stream": true,
		"system_instruction": "Be brief.",
		"tools": [{"type": "function", "name": "read", "description": "Read a file", "parameters": {"type": "object", "properties": {"path": {"type": "string"}}, "required": ["path"]}}]
	}`
	assertJSONEqual(t, encoded, want)
}

func TestGoogleInteractionRequestOmitsThinkingForFixedReasoningModels(t *testing.T) {
	t.Parallel()
	body, err := buildGoogleInteractionRequest(googleTestModel(t, "gemma-4-31b-it"), Request{
		Reasoning: "off", Messages: []Message{UserMessage{Content: []InputContent{TextInput{Text: "hi"}}}},
	})
	if err != nil {
		t.Fatal(err)
	}
	if got := body["generation_config"]; !reflect.DeepEqual(got, map[string]any{"max_output_tokens": 32000}) {
		t.Fatalf("generation_config = %#v", got)
	}
}

func assertJSONEqual(t *testing.T, got []byte, want string) {
	t.Helper()
	var gotValue, wantValue any
	if err := json.Unmarshal(got, &gotValue); err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal([]byte(want), &wantValue); err != nil {
		t.Fatalf("want: %v", err)
	}
	if !reflect.DeepEqual(gotValue, wantValue) {
		t.Fatalf("JSON = %s\nwant %s", got, want)
	}
}

func googleSSE(events ...string) string {
	var out strings.Builder
	for _, event := range events {
		var kind struct {
			EventType string `json:"event_type"`
		}
		_ = json.Unmarshal([]byte(event), &kind)
		out.WriteString("event: " + kind.EventType + "\ndata: " + event + "\n\n")
	}
	out.WriteString("event: done\ndata: [DONE]\n\n")
	return out.String()
}

func googleTestServer(t *testing.T, check func(*http.Request, map[string]any), status int, header http.Header, body string) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		data, _ := io.ReadAll(request.Body)
		var decoded map[string]any
		_ = json.Unmarshal(data, &decoded)
		if check != nil {
			check(request, decoded)
		}
		for name, values := range header {
			writer.Header()[name] = values
		}
		if status == http.StatusOK {
			writer.Header().Set("Content-Type", "text/event-stream")
		}
		writer.WriteHeader(status)
		_, _ = io.WriteString(writer, body)
	}))
	t.Cleanup(server.Close)
	return server
}

func streamGoogle(t *testing.T, server *httptest.Server, modelID string, request Request) ([]StreamEvent, AssistantMessage) {
	t.Helper()
	providers, err := NewProviders(Google{APIKey: "test-key", BaseURL: server.URL + "/v1"})
	if err != nil {
		t.Fatal(err)
	}
	model, err := providers.Resolve("google/" + modelID)
	if err != nil {
		t.Fatal(err)
	}
	if len(request.Messages) == 0 {
		request.Messages = []Message{UserMessage{Content: []InputContent{TextInput{Text: "hi"}}}}
	}
	stream := providers.Stream(context.Background(), model, request)
	var events []StreamEvent
	for event := range stream.Events() {
		events = append(events, event)
	}
	return events, stream.Result()
}

func TestGoogleStreamsThoughtsTextAndParallelToolCalls(t *testing.T) {
	t.Parallel()
	body := googleSSE(
		`{"event_type":"interaction.created","interaction":{"id":"v1_abc","status":"in_progress","model":"gemini-4-hydrogen"}}`,
		`{"event_type":"step.start","index":0,"step":{"type":"thought","summary":[{"type":"text","text":"Planning"}]}}`,
		`{"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":"Reading both"}}}`,
		`{"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":"sig-xyz"}}`,
		`{"event_type":"step.stop","index":0}`,
		`{"event_type":"step.start","index":1,"step":{"type":"model_output"}}`,
		`{"event_type":"step.delta","index":1,"delta":{"type":"text","text":"Reading "}}`,
		`{"event_type":"step.delta","index":1,"delta":{"type":"text","text":"files."}}`,
		`{"event_type":"step.stop","index":1}`,
		`{"event_type":"step.start","index":2,"step":{"type":"function_call","id":"fc1","name":"read","arguments":{}}}`,
		`{"event_type":"step.delta","index":2,"delta":{"type":"arguments_delta","arguments":"{\"path\":"}}`,
		`{"event_type":"step.delta","index":2,"delta":{"type":"arguments_delta","arguments":"\"a\"}"}}`,
		`{"event_type":"step.stop","index":2}`,
		`{"event_type":"step.start","index":3,"step":{"type":"function_call","id":"fc2","name":"read","arguments":{"path":"b"}}}`,
		`{"event_type":"step.stop","index":3}`,
		`{"event_type":"interaction.completed","interaction":{"id":"v1_abc","status":"requires_action","usage":{"total_tokens":2600,"total_input_tokens":2000,"total_cached_tokens":1500,"total_output_tokens":100,"total_thought_tokens":500,"total_tool_use_tokens":0}}}`,
	)
	server := googleTestServer(t, func(request *http.Request, decoded map[string]any) {
		if request.URL.Path != "/v1/interactions" || request.Header.Get("x-goog-api-key") != "test-key" ||
			request.Header.Get("Accept") != "text/event-stream" {
			t.Errorf("request = %s %#v", request.URL.Path, request.Header)
		}
		if decoded["model"] != "gemini-4-hydrogen" || decoded["store"] != false || decoded["stream"] != true {
			t.Errorf("body = %#v", decoded)
		}
	}, http.StatusOK, nil, body)

	events, final := streamGoogle(t, server, "gemini-4-hydrogen", Request{})
	model := googleTestModel(t, "gemini-4-hydrogen")
	wantUsage := Usage{Input: 500, CacheRead: 1500, Output: 600, Reasoning: 500, TotalTokens: 2600}
	calculateCost(model, &wantUsage)
	want := AssistantMessage{
		Provider: "google", Model: "gemini-4-hydrogen", ResponseID: "v1_abc", StopReason: StopReasonToolUse,
		Content: []AssistantContent{
			ThinkingContent{Thinking: "Planning\n\nReading both", Signature: "sig-xyz"},
			TextContent{Text: "Reading files."},
			ToolCall{ID: "fc1", ProviderCallID: "fc1", Name: "read", Arguments: []byte(`{"path":"a"}`)},
			ToolCall{ID: "fc2", ProviderCallID: "fc2", Name: "read", Arguments: []byte(`{"path":"b"}`)},
		},
		Usage: wantUsage,
	}
	final.Timestamp = 0
	if !reflect.DeepEqual(final, want) {
		t.Fatalf("final = %#v\nwant %#v", final, want)
	}
	var kinds []string
	for _, event := range events {
		kinds = append(kinds, strings.TrimPrefix(reflect.TypeOf(event).Name(), "Stream"))
	}
	wantKinds := []string{"Start", "ThinkingDelta", "ThinkingDelta", "ThinkingDelta", "TextStart", "TextDelta", "TextDelta", "TextEnd",
		"ToolCallStart", "ToolCallDelta", "ToolCallDelta", "ToolCallEnd", "ToolCallStart", "ToolCallEnd", "Done"}
	if !reflect.DeepEqual(kinds, wantKinds) {
		t.Fatalf("events = %v\nwant %v", kinds, wantKinds)
	}
}

func TestGoogleStreamStatuses(t *testing.T) {
	t.Parallel()
	text := `{"event_type":"step.start","index":0,"step":{"type":"model_output","content":[{"type":"text","text":"partial"}]}}`
	for _, test := range []struct {
		name   string
		events []string
		reason StopReason
		kind   ErrorKind
	}{
		{"completed", []string{text, `{"event_type":"interaction.completed","interaction":{"status":"completed"}}`}, StopReasonStop, ""},
		{"incomplete", []string{text, `{"event_type":"interaction.completed","interaction":{"status":"incomplete"}}`}, StopReasonLength, ""},
		{"continuation", []string{text, `{"event_type":"interaction.completed","interaction":{"status":"requires_continuation"}}`}, StopReasonLength, ""},
		{"truncated", []string{text}, StopReasonError, ErrorProtocol},
		{"action without calls", []string{text, `{"event_type":"interaction.completed","interaction":{"status":"requires_action"}}`}, StopReasonError, ErrorProtocol},
		{"failed", []string{`{"event_type":"interaction.completed","interaction":{"status":"failed"}}`}, StopReasonError, ProviderInternal},
		{"safety", []string{text, `{"event_type":"error","error":{"code":"blocked_by_safety","message":"Response was blocked"}}`}, StopReasonError, ProviderInvalidRequest},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			server := googleTestServer(t, nil, http.StatusOK, nil, googleSSE(test.events...))
			_, final := streamGoogle(t, server, "gemini-3.8-flash", Request{})
			if final.StopReason != test.reason || final.ErrorKind != test.kind {
				t.Fatalf("final = %#v", final)
			}
			if test.name == "safety" && (final.Error == nil || final.Error.Retryable || final.Error.Code != "blocked_by_safety" ||
				final.Error.Detail != "Response was blocked") {
				t.Fatalf("error = %#v", final.Error)
			}
		})
	}
}

func TestGoogleClassifiesHTTPErrors(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name       string
		status     int
		header     http.Header
		body       string
		kind       ErrorKind
		reason     StopReason
		code       string
		retryable  bool
		retryAfter time.Duration
	}{
		{"invalid key", 400, nil,
			`{"error":{"code":400,"message":"API key not valid.","status":"INVALID_ARGUMENT","details":[{"@type":"type.googleapis.com/google.rpc.ErrorInfo","reason":"API_KEY_INVALID"}]}}`,
			ProviderAuthentication, StopReasonError, "API_KEY_INVALID", false, 0},
		{"permission", 403, nil, `{"error":{"code":403,"message":"Permission denied on the service.","status":"PERMISSION_DENIED"}}`,
			ProviderAuthentication, StopReasonError, "PERMISSION_DENIED", false, 0},
		{"rate limit", 429, nil,
			`{"error":{"code":429,"message":"Quota exceeded.","status":"RESOURCE_EXHAUSTED","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"GenerateRequestsPerMinutePerProjectPerModel"}]},{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"33s"}]}}`,
			ProviderRateLimit, StopReasonError, "RESOURCE_EXHAUSTED", true, 33 * time.Second},
		{"daily quota", 429, nil,
			`{"error":{"code":429,"message":"Quota exceeded.","status":"RESOURCE_EXHAUSTED","details":[{"@type":"type.googleapis.com/google.rpc.QuotaFailure","violations":[{"quotaId":"GenerateRequestsPerDayPerProjectPerModel-FreeTier"}]}]}}`,
			ProviderUsageLimit, StopReasonError, "RESOURCE_EXHAUSTED", false, 0},
		{"retry header", 503, http.Header{"Retry-After": {"7"}}, `{"error":{"code":503,"message":"The model is overloaded.","status":"UNAVAILABLE"}}`,
			ProviderInternal, StopReasonError, "UNAVAILABLE", true, 7 * time.Second},
		{"context window", 400, nil,
			`{"error":{"code":400,"message":"The input token count exceeds the maximum number of tokens allowed (1048576).","status":"INVALID_ARGUMENT"}}`,
			ProviderContextWindow, StopReasonContextWindow, "INVALID_ARGUMENT", false, 0},
		{"timeout", 408, http.Header{"Retry-After": {"Wed, 21 Oct 2015 07:28:00 GMT"}}, `{"error":{"code":408,"message":"Request timed out.","status":"DEADLINE_EXCEEDED"}}`,
			ProviderInternal, StopReasonError, "DEADLINE_EXCEEDED", true, 0},
		{"free tier without quota", 429, nil,
			`{"error":{"message":"Rate limit exceeded for model gemini-4-neon (limit: 0 input tokens per minute on Free Tier). Please upgrade your tier at https://ai.dev/rate-limit.","code":"too_many_requests"}}`,
			ProviderEntitlement, StopReasonError, "too_many_requests", false, 0},
		{"interactions daily quota", 429, nil,
			`{"error":{"message":"Rate limit exceeded for model gemini-3.5-flash-lite (limit: 500 requests per day on Free Tier).","code":"too_many_requests"}}`,
			ProviderUsageLimit, StopReasonError, "too_many_requests", false, 0},
		{"interactions rate limit", 429, http.Header{"Retry-After": {"20"}},
			`{"error":{"message":"Rate limit exceeded for model gemini-3.5-flash-lite (limit: 15 requests per minute on Free Tier).","code":"too_many_requests"}}`,
			ProviderRateLimit, StopReasonError, "too_many_requests", true, 20 * time.Second},
		{"overloaded", 503, nil,
			`{"error":{"message":"gemini-4-hydrogen is currently experiencing high demand, spikes in demand are usually temporary. Please try again later.","code":"service_unavailable"}}`,
			ProviderInternal, StopReasonError, "service_unavailable", true, 0},
		{"gateway", 401, nil, `{"type":"error","error":{"type":"AuthError","message":"Missing API key."}}`,
			ProviderAuthentication, StopReasonError, "AuthError", false, 0},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			server := googleTestServer(t, nil, test.status, test.header, test.body)
			_, final := streamGoogle(t, server, "gemini-4-neon", Request{})
			if final.StopReason != test.reason || final.ErrorKind != test.kind || final.Error == nil {
				t.Fatalf("final = %#v", final)
			}
			if final.Error.Code != test.code || final.Error.Status != test.status || final.Error.Retryable != test.retryable ||
				final.Error.RetryAfter != test.retryAfter {
				t.Fatalf("error = %#v", final.Error)
			}
		})
	}
}

func TestGoogleStreamPreparesImagesThroughPolicy(t *testing.T) {
	t.Parallel()
	var mu = make(chan map[string]any, 1)
	server := googleTestServer(t, func(_ *http.Request, decoded map[string]any) { mu <- decoded }, http.StatusOK, nil,
		googleSSE(`{"event_type":"interaction.completed","interaction":{"status":"completed"}}`))
	_, final := streamGoogle(t, server, "gemma-4-31b-it", Request{Messages: []Message{
		UserMessage{Content: []InputContent{TextInput{Text: "hi"}}},
		AssistantMessage{Provider: "google", Model: "gemma-4-31b-it", Content: []AssistantContent{
			ToolCall{ID: "c1", ProviderCallID: "c1", Name: "shot", Arguments: []byte(`{}`)},
		}},
		ToolResultMessage{ToolCallID: "c1", ProviderCallID: "c1", ToolName: "shot", Content: []ResultContent{
			FileContent{MediaType: "image/png", URL: "data:image/png;base64," + googleTestPNG(t)},
		}},
	}})
	if final.StopReason != StopReasonStop {
		t.Fatalf("final = %#v", final)
	}
	decoded := <-mu
	steps := decoded["input"].([]any)
	result := steps[3].(map[string]any)["result"].([]any)
	if len(result) != 1 || result[0].(map[string]any)["type"] != "text" {
		t.Fatalf("tool result = %#v", result)
	}
}

type googleRecordingTransport struct{ requests chan *http.Request }

func (t googleRecordingTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	t.requests <- request
	return &http.Response{StatusCode: http.StatusOK, Header: http.Header{"Content-Type": {"text/event-stream"}}, Request: request,
		Body: io.NopCloser(strings.NewReader(googleSSE(`{"event_type":"interaction.completed","interaction":{"status":"completed"}}`)))}, nil
}

func TestOpenCodeServesGeminiOverInteractions(t *testing.T) {
	t.Parallel()
	var gemini []string
	for _, model := range OpenCodeModels() {
		if model.API == ModelAPIGoogleInteractions {
			gemini = append(gemini, model.ID)
			if model.TemperaturePolicy != TemperatureUnsupported {
				t.Fatalf("model = %#v", model)
			}
		}
	}
	want := []string{"gemini-3-flash", "gemini-3.1-pro", "gemini-3.5-flash", "gemini-3.5-flash-lite", "gemini-3.6-flash", "gemini-3.7-flash", "gemini-3.8-flash", "gemini-4-argon"}
	if !reflect.DeepEqual(gemini, want) {
		t.Fatalf("gemini models = %v, want %v", gemini, want)
	}
	flashPolicy := openCodeGoImagePolicy(Model{ID: "gemini-3.8-flash", API: ModelAPIGoogleInteractions, Input: []string{"text", "image"}})
	if !reflect.DeepEqual(flashPolicy.Placements, []ImagePlacement{ImagePlacementUser, ImagePlacementContext, ImagePlacementToolResult}) ||
		!reflect.DeepEqual(flashPolicy.Formats, []string{ImageJPEG, ImagePNG, ImageWebP}) ||
		flashPolicy.MaxRequestImageBytes != googleMaxRequestImageBytes {
		t.Fatalf("policy = %#v", flashPolicy)
	}

	requests := make(chan *http.Request, 1)
	providers, err := NewProviders(OpenCode{APIKey: "zen-key", HTTPClient: &http.Client{Transport: googleRecordingTransport{requests}}})
	if err != nil {
		t.Fatal(err)
	}
	model, err := providers.Resolve("opencode/gemini-3.8-flash")
	if err != nil {
		t.Fatal(err)
	}
	stream := providers.Stream(context.Background(), model, Request{SessionID: "zen-session", Messages: []Message{
		UserMessage{Content: []InputContent{TextInput{Text: "hi"}}},
	}})
	for range stream.Events() {
	}
	if final := stream.Result(); final.StopReason != StopReasonStop {
		t.Fatalf("final = %#v", final)
	}
	request := <-requests
	if request.URL.String() != "https://opencode.ai/inference/google/v1beta/interactions" ||
		request.Header.Get("x-goog-api-key") != "zen-key" || request.Header.Get("Authorization") != "Bearer zen-key" ||
		request.Header.Get("x-opencode-session") != "zen-session" {
		t.Fatalf("request = %s %#v", request.URL, request.Header)
	}
}

func TestGoogleStreamEndsAtDoneWhileTheConnectionStaysOpen(t *testing.T) {
	t.Parallel()
	release := make(chan struct{})
	t.Cleanup(func() { close(release) })
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		writer.Header().Set("Content-Type", "text/event-stream")
		_, _ = io.WriteString(writer, googleSSE(
			`{"event_type":"step.start","index":0,"step":{"type":"model_output","content":[{"type":"text","text":"done"}]}}`,
			`{"event_type":"step.stop","index":0}`,
			`{"event_type":"interaction.completed","interaction":{"status":"completed"}}`,
		))
		writer.(http.Flusher).Flush()
		select {
		case <-release:
		case <-request.Context().Done():
		}
	}))
	t.Cleanup(server.Close)
	result := make(chan AssistantMessage, 1)
	go func() {
		_, final := streamGoogle(t, server, "gemini-3.8-flash", Request{})
		result <- final
	}()
	select {
	case final := <-result:
		if final.StopReason != StopReasonStop || final.Text() != "done" {
			t.Fatalf("final = %#v", final)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("stream did not end at [DONE]")
	}
}

func TestGoogleRetryAfterHeader(t *testing.T) {
	t.Parallel()
	if got := parseRetryAfterHeader("12"); got != 12*time.Second {
		t.Fatalf("seconds = %v", got)
	}
	future := time.Now().Add(90 * time.Second).UTC().Format(http.TimeFormat)
	if got := parseRetryAfterHeader(future); got < 80*time.Second || got > 90*time.Second {
		t.Fatalf("date = %v", got)
	}
	if got := parseRetryAfterHeader("soon"); got != 0 {
		t.Fatalf("invalid = %v", got)
	}
}

func TestGoogleErrorTextIsSanitized(t *testing.T) {
	t.Parallel()
	server := googleTestServer(t, nil, http.StatusOK, nil, googleSSE(
		`{"event_type":"error","error":{"code":"internal","message":"bad\u202e\nthing `+strings.Repeat("x", 400)+`"}}`))
	_, final := streamGoogle(t, server, "gemini-3.8-flash", Request{})
	if len(final.ErrorMessage) > maxProviderDetailBytes || strings.ContainsAny(final.ErrorMessage, "\n\u202e") ||
		!strings.HasPrefix(final.ErrorMessage, "bad thing xxx") {
		t.Fatalf("error message = %q", final.ErrorMessage)
	}
}

func TestOpenCodeGoServesGeminiOnItsOwnGoogleRoute(t *testing.T) {
	t.Parallel()
	requests := make(chan *http.Request, 1)
	entry, err := OpenCodeGo{APIKey: "go-key", HTTPClient: &http.Client{Transport: googleRecordingTransport{requests}}}.build()
	if err != nil {
		t.Fatal(err)
	}
	model := Model{ID: "gemini-4-argon", Provider: "opencode-go", API: ModelAPIGoogleInteractions, BaseURL: defaultOpenCodeGoBaseURL,
		ContextWindow: 1_048_576, MaxOutputTokens: 65_536, Input: []string{"text"}}
	stream := entry.stream(context.Background(), model, Request{SessionID: "go-session", Messages: []Message{
		UserMessage{Content: []InputContent{TextInput{Text: "hi"}}},
	}}, callOptions{})
	for range stream.Events() {
	}
	if final := stream.Result(); final.StopReason != StopReasonStop {
		t.Fatalf("final = %#v", final)
	}
	request := <-requests
	if request.URL.String() != "https://opencode.ai/inference/go/google/v1beta/interactions" ||
		request.Header.Get("x-opencode-session") != "go-session" {
		t.Fatalf("request = %s %#v", request.URL, request.Header)
	}
}

// Gemini rejects an empty text block, in a function result as "file data and
// URI are both empty" and in a user step as "Missing text in content of type
// text", so a command that printed nothing must not fail every later turn.
func TestGoogleInteractionRequestOmitsEmptyText(t *testing.T) {
	t.Parallel()
	requests := make(chan *http.Request, 1)
	entry, err := OpenCodeGo{APIKey: "go-key", HTTPClient: &http.Client{Transport: googleRecordingTransport{requests}}}.build()
	if err != nil {
		t.Fatal(err)
	}
	model := Model{ID: "gemini-4-argon", Provider: "opencode-go", API: ModelAPIGoogleInteractions, BaseURL: defaultOpenCodeGoBaseURL,
		ContextWindow: 1_048_576, MaxOutputTokens: 65_536, Input: []string{"text"}}
	call := func(id string) AssistantMessage {
		return AssistantMessage{Provider: "opencode-go", Model: "gemini-4-argon", Content: []AssistantContent{
			ThinkingContent{Signature: "sig-" + id},
			ToolCall{ID: ToolCallID(id), ProviderCallID: id, Name: "bash", Arguments: []byte(`{}`)},
		}}
	}
	stream := entry.stream(context.Background(), model, Request{Messages: []Message{
		UserMessage{Content: []InputContent{TextInput{Text: "Run it"}, TextInput{Text: ""}, PromptCommandInput{Text: ""}}},
		ContextMessage{Content: []InputContent{AnnotationInput{Text: ""}}},
		UserMessage{Content: []InputContent{TextInput{Text: ""}}},
		AssistantMessage{Provider: "opencode-go", Model: "gemini-4-argon", Content: []AssistantContent{
			ThinkingContent{Thinking: "", Signature: "sig-plan"}, TextContent{Text: ""},
		}},
		call("c1"),
		ToolResultMessage{ToolCallID: "c1", ProviderCallID: "c1", ToolName: "bash", Content: []ResultContent{TextContent{Text: ""}}},
		call("c2"),
		ToolResultMessage{ToolCallID: "c2", ProviderCallID: "c2", ToolName: "bash"},
		call("c3"),
		ToolResultMessage{ToolCallID: "c3", ProviderCallID: "c3", ToolName: "bash", Content: []ResultContent{TextContent{Text: "a"}, TextContent{Text: ""}}},
		call("c4"),
		ToolResultMessage{ToolCallID: "c4", ProviderCallID: "c4", ToolName: "bash", IsError: true, Content: []ResultContent{TextContent{Text: ""}}},
	}}, callOptions{})
	for range stream.Events() {
	}
	if final := stream.Result(); final.StopReason != StopReasonStop {
		t.Fatalf("final = %#v", final)
	}
	request := <-requests
	body, err := io.ReadAll(request.Body)
	if err != nil {
		t.Fatal(err)
	}
	var decoded map[string]any
	if err := json.Unmarshal(body, &decoded); err != nil {
		t.Fatal(err)
	}
	input, err := json.Marshal(decoded["input"])
	if err != nil {
		t.Fatal(err)
	}
	assertJSONEqual(t, input, `[
		{"type": "user_input", "content": [{"type": "text", "text": "Run it"}]},
		{"type": "thought", "signature": "sig-plan"},
		{"type": "thought", "signature": "sig-c1"},
		{"type": "function_call", "id": "c1", "name": "bash", "arguments": {}},
		{"type": "function_result", "call_id": "c1", "name": "bash", "result": ""},
		{"type": "thought", "signature": "sig-c2"},
		{"type": "function_call", "id": "c2", "name": "bash", "arguments": {}},
		{"type": "function_result", "call_id": "c2", "name": "bash", "result": ""},
		{"type": "thought", "signature": "sig-c3"},
		{"type": "function_call", "id": "c3", "name": "bash", "arguments": {}},
		{"type": "function_result", "call_id": "c3", "name": "bash", "result": [{"type": "text", "text": "a"}]},
		{"type": "thought", "signature": "sig-c4"},
		{"type": "function_call", "id": "c4", "name": "bash", "arguments": {}},
		{"type": "function_result", "call_id": "c4", "name": "bash", "is_error": true, "result": ""}
	]`)
}

// A media block without data or a URI never reaches Gemini; the request fails
// before it is sent.
func TestGoogleInteractionRequestRejectsEmptyMedia(t *testing.T) {
	t.Parallel()
	model := googleTestModel(t, "gemini-4-hydrogen")
	for _, file := range []FileContent{
		{MediaType: "image/png", URL: "data:image/png;base64,"},
		{MediaType: "image/png", URL: ""},
		{Filename: "a.pdf", MediaType: "application/pdf", URL: "data:application/pdf;base64,"},
		{Filename: "a.pdf", MediaType: "application/pdf", URL: ""},
	} {
		_, err := buildGoogleInteractionRequest(model, Request{Messages: []Message{
			UserMessage{Content: []InputContent{TextInput{Text: "hi"}}},
			AssistantMessage{Provider: "google", Content: []AssistantContent{ToolCall{ID: "c1", Name: "read", Arguments: []byte(`{}`)}}},
			ToolResultMessage{ToolCallID: "c1", ToolName: "read", Content: []ResultContent{file}},
		}})
		if err == nil {
			t.Fatalf("%q was projected", file.URL)
		}
		_, err = buildGoogleInteractionRequest(model, Request{Messages: []Message{
			UserMessage{Content: []InputContent{FileInput{Filename: file.Filename, MediaType: file.MediaType, URL: file.URL}}},
		}})
		if err == nil {
			t.Fatalf("user %q was projected", file.URL)
		}
	}
}
