//go:build live

package droids

import (
	"context"
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"
)

// Live Interactions API tests. They cost money, so each scenario sends one or
// two small requests.

func TestLiveGoogleInteractions(t *testing.T) {
	key := os.Getenv("GEMINI_API_KEY")
	if key == "" {
		t.Skip("GEMINI_API_KEY is not set")
	}
	modelID := os.Getenv("GEMINI_MODEL")
	if modelID == "" {
		modelID = "gemini-3.5-flash-lite"
	}
	providers, err := NewProviders(Google{APIKey: key})
	if err != nil {
		t.Fatal(err)
	}
	runLiveGeminiScenarios(t, providers, "google/"+modelID)
}

// runLiveGeminiScenarios exercises one Gemini model over the Interactions API:
// text, a parallel tool-call round trip replaying thought signatures, image
// input, a current turn whose function calls came from another provider, and
// a tool that printed nothing.
func runLiveGeminiScenarios(t *testing.T, providers Providers, selector string) {
	t.Helper()
	model, err := providers.Resolve(selector)
	if err != nil {
		t.Fatal(err)
	}
	complete := func(t *testing.T, request Request) AssistantMessage {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
		defer cancel()
		// OpenCode Go routes requests by session.
		request.SessionID = "live-" + strings.ReplaceAll(t.Name(), "/", "-")
		stream := providers.Stream(ctx, model, request)
		for range stream.Events() {
		}
		final := stream.Result()
		if final.StopReason == StopReasonError || final.StopReason == StopReasonContextWindow {
			explanation := final.ErrorMessage
			if final.Error != nil {
				explanation = final.Error.Explanation()
			}
			t.Fatalf("stream failed (%s): %s", final.ErrorKind, explanation)
		}
		return final
	}
	user := func(text string) UserMessage { return UserMessage{Content: []InputContent{TextInput{Text: text}}} }
	weather := ToolSchema{Name: "get_weather", Description: "Current weather for a city.", Parameters: map[string]any{
		"type": "object", "properties": map[string]any{"city": map[string]any{"type": "string"}}, "required": []any{"city"},
	}}

	t.Run("text", func(t *testing.T) {
		final := complete(t, Request{SystemPrompt: "Answer in one word.", Messages: []Message{user("What color is a clear daytime sky?")}})
		if final.StopReason != StopReasonStop || !strings.Contains(strings.ToLower(final.Text()), "blue") {
			t.Fatalf("final = %#v", final)
		}
		if final.Usage.Input == 0 || final.Usage.Output == 0 {
			t.Fatalf("usage = %#v", final.Usage)
		}
		t.Logf("usage %+v response model %q", final.Usage, final.ResponseModel)
	})

	t.Run("tool round trip", func(t *testing.T) {
		history := []Message{user("Use get_weather for Paris and for London in parallel, then summarize both in one sentence.")}
		first := complete(t, Request{Tools: []ToolSchema{weather}, Messages: history})
		var calls []ToolCall
		signed := false
		for _, block := range first.Content {
			switch value := block.(type) {
			case ToolCall:
				calls = append(calls, value)
			case ThinkingContent:
				signed = signed || value.Signature != ""
			}
		}
		if first.StopReason != StopReasonToolUse || len(calls) == 0 {
			t.Fatalf("first = %#v", first)
		}
		t.Logf("%d calls, thought signature %v", len(calls), signed)
		history = append(history, first)
		for _, call := range calls {
			var args struct{ City string }
			if err := json.Unmarshal(call.Arguments, &args); err != nil || args.City == "" {
				t.Fatalf("arguments = %s", call.Arguments)
			}
			history = append(history, ToolResultMessage{ToolCallID: call.ID, ProviderCallID: call.ProviderCallID, ToolName: call.Name,
				Content: []ResultContent{TextContent{Text: args.City + ": 18C and sunny"}}})
		}
		second := complete(t, Request{Tools: []ToolSchema{weather}, Messages: history})
		if second.StopReason != StopReasonStop || !strings.Contains(second.Text(), "18") {
			t.Fatalf("second = %#v", second)
		}
	})

	t.Run("image", func(t *testing.T) {
		if !containsString(model.Input, "image") {
			t.Skip("model is text-only")
		}
		final := complete(t, Request{Messages: []Message{UserMessage{Content: []InputContent{
			TextInput{Text: "What single color fills this image? Answer in one word."},
			FileInput{MediaType: "image/png", URL: "data:image/png;base64," + liveRedPNG(t)},
		}}}})
		if !strings.Contains(strings.ToLower(final.Text()), "red") {
			t.Fatalf("final = %#v", final)
		}
	})

	t.Run("foreign function calls", func(t *testing.T) {
		final := complete(t, Request{Tools: []ToolSchema{weather}, Messages: []Message{
			user("What's the weather in Oslo? Use the tool."),
			AssistantMessage{Provider: "anthropic", Model: "claude-opus-5", Content: []AssistantContent{
				ThinkingContent{Thinking: "Call the tool.", Signature: "foreign-signature"},
				ToolCall{ID: "toolu_01", ProviderCallID: "toolu_01", Name: "get_weather", Arguments: []byte(`{"city":"Oslo"}`)},
			}},
			ToolResultMessage{ToolCallID: "toolu_01", ProviderCallID: "toolu_01", ToolName: "get_weather", IsError: true,
				Content: []ResultContent{TextContent{Text: "Weather service unavailable. Last known: Oslo -3C and snowing"}}},
		}})
		if final.StopReason != StopReasonStop || !strings.Contains(final.Text(), "3") {
			t.Fatalf("final = %#v", final)
		}
	})

	t.Run("empty tool output", func(t *testing.T) {
		final := complete(t, Request{Tools: []ToolSchema{weather}, Messages: []Message{
			UserMessage{Content: []InputContent{TextInput{Text: "What's the weather in Oslo? Use the tool."}, TextInput{Text: ""}}},
			AssistantMessage{Provider: "anthropic", Model: "claude-opus-5", Content: []AssistantContent{
				ToolCall{ID: "toolu_01", ProviderCallID: "toolu_01", Name: "get_weather", Arguments: []byte(`{"city":"Oslo"}`)},
			}},
			ToolResultMessage{ToolCallID: "toolu_01", ProviderCallID: "toolu_01", ToolName: "get_weather",
				Content: []ResultContent{TextContent{Text: ""}}},
		}})
		if final.StopReason != StopReasonStop {
			t.Fatalf("final = %#v", final)
		}
	})
}

func liveRedPNG(t *testing.T) string {
	t.Helper()
	// A 64×64 solid red PNG.
	return googleSolidPNG(t, 64)
}

func TestLiveOpenCodeGoGemini(t *testing.T) {
	key := os.Getenv("OPENCODE_API_KEY")
	if key == "" {
		t.Skip("OPENCODE_API_KEY is not set")
	}
	modelID := os.Getenv("OPENCODE_GO_GEMINI_MODEL")
	if modelID == "" {
		modelID = "gemini-4-argon"
	}
	providers, err := NewProviders(OpenCodeGo{APIKey: key})
	if err != nil {
		t.Fatal(err)
	}
	// The embedded catalog may predate OpenCode Go's Gemini models.
	if err := providers.RefreshModels(context.Background()); err != nil {
		t.Fatal(err)
	}
	runLiveGeminiScenarios(t, providers, "opencode-go/"+modelID)
}

func TestLiveOpenCodeGemini(t *testing.T) {
	key := os.Getenv("OPENCODE_API_KEY")
	if key == "" {
		t.Skip("OPENCODE_API_KEY is not set")
	}
	modelID := os.Getenv("OPENCODE_GEMINI_MODEL")
	if modelID == "" {
		modelID = "gemini-3.5-flash-lite"
	}
	providers, err := NewProviders(OpenCode{APIKey: key})
	if err != nil {
		t.Fatal(err)
	}
	runLiveGeminiScenarios(t, providers, "opencode/"+modelID)
}
