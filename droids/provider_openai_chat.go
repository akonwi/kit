package droids

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

// openAIChatProvider is the shared stateless Chat Completions transport.
// Protocol differences are explicit capabilities, not vendor-name checks.
type openAIChatProvider struct {
	name               string
	baseURL            string
	keySource          APIKeySource
	client             *http.Client
	errorReporter      ProviderErrorReporter
	sessionHeader      string
	encryptedReasoning bool
	id                 string
	localTextOnly      bool
	replayReasoning    map[string]bool
}

type chatReasoningSignature struct {
	Provider string `json:"provider"`
	Value    string `json:"value"`
}

func (p *openAIChatProvider) reasoningProvider() string {
	if p.encryptedReasoning {
		return p.id
	}
	return ""
}

func (p *openAIChatProvider) stream(ctx context.Context, model Model, req Request, _ callOptions) Stream {
	s := newPipeStream()
	go p.runChat(ctx, model, req, s)
	return s
}

func (p *openAIChatProvider) runChat(ctx context.Context, model Model, request Request, s *pipeStream) {
	defer s.finish()
	emitOpenAIStreamStart(s, model)
	if err := validateReasoning(model, request.Reasoning); err != nil {
		p.chatError(ctx, model, s, ErrorProtocol, err.Error())
		return
	}
	key := ""
	var err error
	if p.keySource != nil {
		key, err = p.keySource(ctx)
	}
	if err != nil || (key == "" && !p.localTextOnly) {
		p.chatError(ctx, model, s, ErrorAuthentication, p.name+" credentials are unavailable")
		return
	}
	messages, err := p.messages(model, request.SystemPrompt, request.Messages)
	if err != nil {
		p.chatError(ctx, model, s, ErrorProtocol, err.Error())
		return
	}
	maxTokens, err := resolveRequestMaxTokens(model, request.MaxTokens, request.Reasoning)
	if err != nil {
		p.chatError(ctx, model, s, ErrorProtocol, err.Error())
		return
	}
	body := map[string]any{"model": model.ID, "messages": messages, "stream": true,
		"max_tokens": maxTokens}
	if !p.localTextOnly {
		body["stream_options"] = map[string]any{"include_usage": true}
	}
	if request.Temperature != nil && model.TemperaturePolicy != TemperatureUnsupported {
		body["temperature"] = *request.Temperature
	}
	if !p.localTextOnly && request.Reasoning != "" {
		body["reasoning_effort"] = strings.ReplaceAll(request.Reasoning, "off", "none")
	}
	if len(request.Tools) > 0 {
		tools := make([]any, 0, len(request.Tools))
		for _, tool := range request.Tools {
			tools = append(tools, map[string]any{"type": "function", "function": map[string]any{"name": tool.Name, "description": tool.Description, "parameters": tool.Parameters}})
		}
		body["tools"] = tools
	}
	encoded, err := json.Marshal(body)
	if err != nil {
		p.chatError(ctx, model, s, ErrorProtocol, "invalid Chat Completions request")
		return
	}
	httpRequest, err := http.NewRequestWithContext(ctx, http.MethodPost, p.baseURL+"/chat/completions", bytes.NewReader(encoded))
	if err != nil {
		p.chatError(ctx, model, s, ErrorTransport, err.Error())
		return
	}
	if key != "" {
		httpRequest.Header.Set("Authorization", "Bearer "+key)
	}
	httpRequest.Header.Set("Content-Type", "application/json")
	httpRequest.Header.Set("Accept", "text/event-stream")
	httpRequest.Header.Set("User-Agent", "kit/1.0")
	if request.SessionID != "" && p.sessionHeader != "" {
		httpRequest.Header.Set(p.sessionHeader, request.SessionID)
	}
	response, err := p.client.Do(httpRequest)
	if err != nil {
		p.reportError(ctx, model, err)
		p.chatError(ctx, model, s, ErrorTransport, err.Error())
		return
	}
	defer response.Body.Close()
	if response.StatusCode/100 != 2 {
		data, _ := io.ReadAll(io.LimitReader(response.Body, 1<<20))
		message := strings.TrimSpace(string(data))
		p.reportError(ctx, model, fmt.Errorf("%s returned HTTP %d: %s", p.name, response.StatusCode, boundedDiagnostic(message)))
		code, detail := providerErrorFromBody(data)
		p.chatRejection(ctx, model, s, response.StatusCode, code, detail)
		return
	}
	p.consumeChat(ctx, model, response.Body, s)
}

type openAIChatChunk struct {
	ID      string `json:"id"`
	Model   string `json:"model"`
	Choices []struct {
		Delta struct {
			Content            string `json:"content"`
			Reasoning          string `json:"reasoning_content"`
			EncryptedReasoning string `json:"reasoning"`
			ToolCalls          []struct {
				Index    int    `json:"index"`
				ID       string `json:"id"`
				Function struct {
					Name      string `json:"name"`
					Arguments string `json:"arguments"`
				} `json:"function"`
			} `json:"tool_calls"`
		} `json:"delta"`
		Finish string `json:"finish_reason"`
	} `json:"choices"`
	Usage *struct {
		Prompt        int `json:"prompt_tokens"`
		Completion    int `json:"completion_tokens"`
		Total         int `json:"total_tokens"`
		PromptDetails struct {
			Cached int `json:"cached_tokens"`
		} `json:"prompt_tokens_details"`
		CompletionDetails struct {
			Reasoning int `json:"reasoning_tokens"`
		} `json:"completion_tokens_details"`
	} `json:"usage"`
}

func (p *openAIChatProvider) consumeChat(ctx context.Context, model Model, body io.Reader, s *pipeStream) {
	final := AssistantMessage{Provider: model.Provider, Model: model.ID, Timestamp: time.Now().UnixMilli(), StopReason: StopReasonStop}
	textIndex, thinkingIndex := -1, -1
	toolIndexes := map[int]int{}
	toolCalls := map[int]ToolCall{}
	done, finished := false, false
	scanner := bufio.NewScanner(body)
	scanner.Buffer(make([]byte, 64<<10), 4<<20)
	for scanner.Scan() {
		line := scanner.Text()
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if data == "[DONE]" {
			done = true
			break
		}
		if data == "" {
			continue
		}
		var envelope struct {
			Error json.RawMessage `json:"error"`
		}
		if json.Unmarshal([]byte(data), &envelope) == nil && len(envelope.Error) > 0 && string(envelope.Error) != "null" {
			code, detail := providerErrorFromBody([]byte(data))
			p.chatRejection(ctx, model, s, http.StatusInternalServerError, code, detail)
			return
		}
		var chunk openAIChatChunk
		if err := json.Unmarshal([]byte(data), &chunk); err != nil {
			p.chatError(ctx, model, s, ErrorProtocol, "invalid "+p.name+" stream event")
			return
		}
		if chunk.ID != "" {
			final.ResponseID = chunk.ID
		}
		if chunk.Model != "" {
			final.ResponseModel = chunk.Model
		}
		if chunk.Usage != nil {
			// Cached tokens are a subset of prompt_tokens, not additional input.
			final.Usage = Usage{Input: chunk.Usage.Prompt - chunk.Usage.PromptDetails.Cached, Output: chunk.Usage.Completion, TotalTokens: chunk.Usage.Total, CacheRead: chunk.Usage.PromptDetails.Cached, Reasoning: chunk.Usage.CompletionDetails.Reasoning}
		}
		for _, choice := range chunk.Choices {
			if p.localTextOnly && choice.Delta.Reasoning == "" {
				choice.Delta.Reasoning = choice.Delta.EncryptedReasoning
			}
			if p.encryptedReasoning && choice.Delta.EncryptedReasoning != "" {
				signature, _ := json.Marshal(chatReasoningSignature{Provider: model.Provider, Value: choice.Delta.EncryptedReasoning})
				final.Content = append(final.Content, ThinkingContent{Signature: string(signature)})
			}
			if choice.Delta.Reasoning != "" {
				if thinkingIndex < 0 {
					thinkingIndex = len(final.Content)
					final.Content = append(final.Content, ThinkingContent{})
				}
				tc := final.Content[thinkingIndex].(ThinkingContent)
				tc.Thinking += choice.Delta.Reasoning
				final.Content[thinkingIndex] = tc
				s.emit(StreamThinkingDelta{ContentIndex: thinkingIndex, Delta: choice.Delta.Reasoning})
			}
			if choice.Delta.Content != "" {
				if textIndex < 0 {
					textIndex = len(final.Content)
					final.Content = append(final.Content, TextContent{})
					s.emit(StreamTextStart{ContentIndex: textIndex})
				}
				tc := final.Content[textIndex].(TextContent)
				tc.Text += choice.Delta.Content
				final.Content[textIndex] = tc
				s.emit(StreamTextDelta{ContentIndex: textIndex, Delta: choice.Delta.Content})
			}
			for _, delta := range choice.Delta.ToolCalls {
				index, ok := toolIndexes[delta.Index]
				if !ok {
					index = len(final.Content)
					toolIndexes[delta.Index] = index
					call := ToolCall{ID: ToolCallID(delta.ID), ProviderCallID: delta.ID, Name: delta.Function.Name}
					toolCalls[delta.Index] = call
					final.Content = append(final.Content, call)
					s.emit(StreamToolCallStart{ContentIndex: index, ID: delta.ID, Name: delta.Function.Name})
				}
				call := toolCalls[delta.Index]
				if delta.ID != "" {
					call.ID = ToolCallID(delta.ID)
					call.ProviderCallID = delta.ID
				}
				if delta.Function.Name != "" && ok {
					if p.localTextOnly {
						call.Name += delta.Function.Name
					} else {
						call.Name = delta.Function.Name
					}
				}
				call.Arguments = append(call.Arguments, delta.Function.Arguments...)
				toolCalls[delta.Index] = call
				final.Content[index] = call
				if delta.Function.Arguments != "" {
					s.emit(StreamToolCallDelta{ContentIndex: index, Delta: delta.Function.Arguments})
				}
			}
			if choice.Finish != "" {
				if p.localTextOnly && choice.Finish != "stop" && choice.Finish != "length" && choice.Finish != "tool_calls" {
					p.chatError(ctx, model, s, ErrorProtocol, "unsupported Chat Completions finish reason")
					return
				}
				finished = true
			}
			if choice.Finish == "length" {
				final.StopReason = StopReasonLength
			} else if choice.Finish == "tool_calls" {
				final.StopReason = StopReasonToolUse
			}
		}
	}
	if err := scanner.Err(); err != nil {
		p.reportError(ctx, model, err)
		p.chatError(ctx, model, s, ErrorTransport, err.Error())
		return
	}
	if (!done && !p.localTextOnly) || !finished {
		p.chatError(ctx, model, s, ErrorProtocol, "incomplete "+p.name+" stream")
		return
	}
	if p.localTextOnly {
		if (final.StopReason == StopReasonToolUse) != (len(toolCalls) > 0) {
			p.chatError(ctx, model, s, ErrorProtocol, "invalid Chat Completions tool finish")
			return
		}
		ids := make(map[string]bool, len(toolCalls))
		for _, call := range toolCalls {
			if call.ProviderCallID == "" || ids[call.ProviderCallID] || call.Name == "" {
				p.chatError(ctx, model, s, ErrorProtocol, "invalid Chat Completions tool call identity")
				return
			}
			ids[call.ProviderCallID] = true
		}
	}
	if textIndex >= 0 {
		s.emit(StreamTextEnd{ContentIndex: textIndex, Text: final.Content[textIndex].(TextContent).Text})
	}
	for deltaIndex, index := range toolIndexes {
		s.emit(StreamToolCallEnd{ContentIndex: index, ToolCall: toolCalls[deltaIndex]})
	}
	calculateCost(model, &final.Usage)
	s.final = final
	s.emit(StreamDone{Message: final})
}

func (p *openAIChatProvider) reportError(ctx context.Context, model Model, err error) {
	if p.errorReporter != nil {
		p.errorReporter(ctx, model, err)
	}
}

func (p *openAIChatProvider) chatError(ctx context.Context, model Model, s *pipeStream, kind ErrorKind, message string) {
	if message == "" {
		message = p.name + " request failed"
	}
	final := responseErrorMessage(model, ctx, message)
	if final.StopReason != StopReasonAborted {
		final.ErrorKind = kind
	}
	s.final = final
	s.emit(StreamError{Message: final})
}

// chatRejection reports an HTTP error response with the status, code, and
// explanation the provider gave.
func (p *openAIChatProvider) chatRejection(ctx context.Context, model Model, s *pipeStream, status int, code, detail string) {
	message := detail
	if message == "" {
		message = fmt.Sprintf("%s returned HTTP %d", p.name, status)
	}
	final := responseErrorMessageWithCode(model, ctx, code, message)
	if final.StopReason != StopReasonAborted {
		final.ErrorKind = classifyOpenAIChatStatus(status, code, message)
	}
	attachProviderResponse(&final, status, code, detail)
	s.final = final
	s.emit(StreamError{Message: final})
}

// classifyOpenAIChatStatus classifies an HTTP error response by its
// status. The untrusted body is consulted only to tell a context-window
// rejection from another invalid request.
func classifyOpenAIChatStatus(status int, code, message string) ProviderErrorKind {
	switch {
	case status == http.StatusUnauthorized:
		return ProviderAuthentication
	case status == http.StatusForbidden:
		return ProviderEntitlement
	case status == http.StatusTooManyRequests:
		return ProviderRateLimit
	case status >= 500:
		return ProviderInternal
	case status >= 400 && isContextWindowError(code, message):
		return ProviderContextWindow
	case status >= 400:
		return ProviderInvalidRequest
	default:
		return ProviderInternal
	}
}

func openAIChatMessages(providerName, system string, messages []Message, encryptedReasoningProvider string) ([]any, error) {
	return projectOpenAIChatMessages(providerName, system, messages, encryptedReasoningProvider, false, Model{})
}

func (p *openAIChatProvider) messages(model Model, system string, messages []Message) ([]any, error) {
	replay := Model{}
	if p.replayReasoning[model.ID] {
		replay = model
	}
	return projectOpenAIChatMessages(p.name, system, messages, p.reasoningProvider(), p.localTextOnly, replay)
}

func projectOpenAIChatMessages(providerName, system string, messages []Message, encryptedReasoningProvider string, textOnly bool, replay Model) ([]any, error) {
	result := []any{}
	if system != "" {
		result = append(result, map[string]any{"role": "system", "content": system})
	}
	for _, message := range messages {
		switch value := message.(type) {
		case UserMessage:
			parts := []map[string]any{}
			for _, content := range value.Content {
				switch item := content.(type) {
				case TextInput:
					parts = append(parts, map[string]any{"type": "text", "text": item.Text})
				case AnnotationInput:
					parts = append(parts, map[string]any{"type": "text", "text": item.Text})
				case PromptCommandInput:
					parts = append(parts, map[string]any{"type": "text", "text": item.Text})
				case FileInput:
					if textOnly {
						return nil, fmt.Errorf("droids: %s Chat Completions accepts text only", providerName)
					}
					if !strings.HasPrefix(strings.ToLower(item.MediaType), "image/") {
						return nil, fmt.Errorf("droids: %s Chat Completions supports only text and image input", providerName)
					}
					parts = append(parts, map[string]any{"type": "image_url", "image_url": map[string]any{"url": item.URL}})
				}
			}
			if textOnly {
				text := make([]string, 0, len(parts))
				for _, part := range parts {
					text = append(text, part["text"].(string))
				}
				result = append(result, map[string]any{"role": "user", "content": strings.Join(text, "\n")})
			} else {
				result = append(result, map[string]any{"role": "user", "content": parts})
			}
		case ContextMessage:
			var text []string
			for _, content := range value.Content {
				switch item := content.(type) {
				case TextInput:
					text = append(text, item.Text)
				case FileInput:
					// Image preparation replaces context images with a placeholder.
					return nil, fmt.Errorf("droids: %s Chat Completions cannot send %s files in context messages", providerName, item.MediaType)
				}
			}
			result = append(result, map[string]any{"role": "user", "content": strings.Join(text, "\n")})
		case AssistantMessage:
			entry := map[string]any{"role": "assistant"}
			var text []string
			var calls []any
			var thinking strings.Builder
			for _, content := range value.Content {
				switch item := content.(type) {
				case TextContent:
					text = append(text, item.Text)
				case ThinkingContent:
					if replay.ID != "" && replay.ID == value.Model && replay.Provider == value.Provider {
						thinking.WriteString(item.Thinking)
					}
					if encryptedReasoningProvider != "" {
						var signature chatReasoningSignature
						if json.Unmarshal([]byte(item.Signature), &signature) == nil && signature.Provider == value.Provider && signature.Provider == encryptedReasoningProvider && signature.Value != "" {
							entry["reasoning"] = signature.Value
						}
					}
				case ToolCall:
					calls = append(calls, map[string]any{"id": item.ProviderCallID, "type": "function", "function": map[string]any{"name": item.Name, "arguments": string(item.Arguments)}})
				}
			}
			entry["content"] = strings.Join(text, "\n")
			if thinking.Len() > 0 {
				entry["reasoning_content"] = thinking.String()
			}
			if len(calls) > 0 {
				entry["tool_calls"] = calls
			}
			result = append(result, entry)
		case ToolResultMessage:
			var text []string
			for _, content := range value.Content {
				switch item := content.(type) {
				case TextContent:
					text = append(text, item.Text)
				case FileContent:
					// Image preparation replaces tool-result images with a placeholder.
					return nil, fmt.Errorf("droids: %s Chat Completions cannot send %s files in tool results", providerName, item.MediaType)
				}
			}
			result = append(result, map[string]any{"role": "tool", "tool_call_id": value.ProviderCallID, "content": strings.Join(text, "\n")})
		}
	}
	return result, nil
}
