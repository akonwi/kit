package droids

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

func localChatFixture(base string) LocalChat {
	return LocalChat{ID: "local-test", BaseURL: base + "/v1", Models: []LocalChatModel{
		{ID: "org/model", ContextWindow: 8192, MaxOutputTokens: 1024, ReplayReasoning: true},
	}}
}

func TestLocalChatStreamsAndReplaysToolResult(t *testing.T) {
	requests := make(chan []map[string]any, 2)
	endpoint := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "POST" || r.URL.Path != "/v1/chat/completions" || r.Header.Get("Authorization") != "" {
			t.Errorf("unexpected method, path, or authentication: %s %s", r.Method, r.URL.Path)
		}
		var req struct {
			Model    string
			Messages []map[string]any
			Tools    []json.RawMessage
			Stream   bool
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			t.Error(err)
			w.WriteHeader(400)
			return
		}
		if req.Model != "org/model" || !req.Stream || len(req.Tools) != 1 {
			t.Errorf("invalid request: %+v", req)
		}
		requests <- req.Messages
		w.Header().Set("Content-Type", "text/event-stream")
		if len(req.Messages) == 2 {
			fmt.Fprint(w, `data: {"choices":[{"delta":{"reasoning_content":"Think."}}]}`+"\n\n"+
				`data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"tool-1","function":{"name":"re","arguments":"{\"file\":"}}]}}]}`+"\n\n"+
				`data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"ad","arguments":"\"note\"}"}}]},"finish_reason":"tool_calls"}]}`+"\n\ndata: [DONE]\n\n")
			return
		}
		fmt.Fprint(w, `data: {"choices":[{"delta":{"content":"ready"},"finish_reason":"stop"}]}`+"\n\ndata: [DONE]\n\n")
	}))
	defer endpoint.Close()
	t.Setenv("OPENAI_API_KEY", "must-not-be-forwarded")
	providers, err := NewProviders(localChatFixture(endpoint.URL))
	if err != nil {
		t.Fatal(err)
	}
	model, err := providers.Resolve("local-test/org/model")
	if err != nil {
		t.Fatal(err)
	}
	req := Request{SystemPrompt: "system instructions", Messages: []Message{UserMessage{Content: []InputContent{TextInput{Text: "read a note"}}}}, Tools: []ToolSchema{{Name: "read"}}}
	first := providers.Stream(t.Context(), model, req).Result()
	calls := first.ToolCalls()
	if first.StopReason != StopReasonToolUse || len(calls) != 1 || calls[0].Name != "read" || string(calls[0].Arguments) != `{"file":"note"}` {
		t.Fatalf("tool response = %+v", first)
	}
	initial := <-requests
	if initial[1]["content"] != "read a note" {
		t.Fatalf("user projection = %+v", initial)
	}
	req.Messages = append(req.Messages, first, ToolResultMessage{ProviderCallID: calls[0].ProviderCallID, Content: []ResultContent{TextContent{Text: "contents"}}})
	if second := providers.Stream(t.Context(), model, req).Result(); second.StopReason != StopReasonStop {
		t.Fatalf("response after tool = %+v", second)
	}
	replay := <-requests
	if len(replay) != 4 || replay[2]["reasoning_content"] != "Think." || replay[3]["tool_call_id"] != "tool-1" || replay[3]["content"] != "contents" {
		t.Fatalf("tool replay = %+v", replay)
	}
}

func TestLocalChatRejectsRedirectAndIncompleteStream(t *testing.T) {
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { t.Error("redirect was followed") }))
	defer target.Close()
	for _, tc := range []struct {
		name    string
		handler http.HandlerFunc
	}{
		{"redirect", func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, target.URL, http.StatusTemporaryRedirect)
		}},
		{"truncated", func(w http.ResponseWriter, _ *http.Request) {
			fmt.Fprint(w, `data: {"choices":[{"delta":{"content":"partial"}}]}`+"\n\n")
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(tc.handler)
			defer server.Close()
			providers, err := NewProviders(localChatFixture(server.URL))
			if err != nil {
				t.Fatal(err)
			}
			model, err := providers.Resolve("local-test/org/model")
			if err != nil {
				t.Fatal(err)
			}
			if final := providers.Stream(t.Context(), model, Request{}).Result(); final.StopReason != StopReasonError {
				t.Fatalf("wanted failure: %+v", final)
			}
		})
	}
}

func TestLocalChatRefusesNonLoopbackAndURLCredentials(t *testing.T) {
	for _, base := range []string{"http://localhost:1234", "https://192.0.2.1:443", "http://user:secret@127.0.0.1:1234"} {
		if _, err := NewProviders(localChatFixture(base)); err == nil {
			t.Fatal("accepted invalid base URL")
		}
	}
}
