package droids

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// provider_google_interactions.go — the Interactions API wire protocol
// (ModelAPIGoogleInteractions), shared by every provider that serves Gemini
// models over it.

// googleInteractions streams Interactions API requests for one provider.
type googleInteractions struct {
	// name labels the provider in error messages.
	name      string
	keySource APIKeySource
	client    *http.Client
	// baseURL, when set, is the API root for every model; otherwise each
	// model's BaseURL is.
	baseURL string
	// bearer also sends the key as an Authorization bearer token, for
	// gateways that authenticate that way.
	bearer        bool
	errorReporter ProviderErrorReporter
}

func (p *googleInteractions) validateReplay(_ context.Context, model Model, messages []Message) error {
	_, err := googleInteractionSteps(model, messages)
	return err
}

func (p *googleInteractions) stream(ctx context.Context, model Model, request Request, _ callOptions) Stream {
	s := newPipeStream()
	go p.run(ctx, model, request, s)
	return s
}

func (p *googleInteractions) run(ctx context.Context, model Model, request Request, s *pipeStream) {
	defer s.finish()
	emitOpenAIStreamStart(s, model)
	if model.API != ModelAPIGoogleInteractions {
		p.fail(ctx, model, s, ErrorProtocol, fmt.Sprintf("unsupported %s API %q", p.name, model.API))
		return
	}
	key := ""
	var err error
	if p.keySource != nil {
		key, err = p.keySource(ctx)
	}
	if err != nil || key == "" {
		p.fail(ctx, model, s, ErrorAuthentication, p.name+" credentials are unavailable")
		return
	}
	body, err := buildGoogleInteractionRequest(model, request)
	if err != nil {
		p.fail(ctx, model, s, ErrorProtocol, err.Error())
		return
	}
	encoded, err := json.Marshal(body)
	if err != nil {
		p.fail(ctx, model, s, ErrorProtocol, err.Error())
		return
	}
	baseURL := p.baseURL
	if baseURL == "" {
		baseURL = model.BaseURL
	}
	httpRequest, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(baseURL, "/")+"/interactions", bytes.NewReader(encoded))
	if err != nil {
		p.fail(ctx, model, s, ErrorTransport, err.Error())
		return
	}
	httpRequest.Header.Set("x-goog-api-key", key)
	if p.bearer {
		httpRequest.Header.Set("Authorization", "Bearer "+key)
	}
	httpRequest.Header.Set("Content-Type", "application/json")
	httpRequest.Header.Set("Accept", "text/event-stream")
	response, err := p.client.Do(httpRequest)
	if err != nil {
		p.report(ctx, model, err)
		p.fail(ctx, model, s, ErrorTransport, err.Error())
		return
	}
	defer response.Body.Close()
	if response.StatusCode/100 != 2 {
		data, _ := io.ReadAll(io.LimitReader(response.Body, maxProviderErrorBodyBytes))
		p.report(ctx, model, fmt.Errorf("%s returned HTTP %d: %s", p.name, response.StatusCode, boundedDiagnostic(strings.TrimSpace(string(data)))))
		p.reject(ctx, model, s, response, data)
		return
	}
	p.consume(ctx, model, response.Body, s)
}

// buildGoogleInteractionRequest projects a request into a stateless
// interaction.
func buildGoogleInteractionRequest(model Model, request Request) (map[string]any, error) {
	steps, err := googleInteractionSteps(model, request.Messages)
	if err != nil {
		return nil, err
	}
	maxTokens, err := resolveRequestMaxTokens(model, request.MaxTokens, request.Reasoning)
	if err != nil {
		return nil, err
	}
	config := map[string]any{"max_output_tokens": maxTokens}
	if model.Reasoning {
		config["thinking_summaries"] = "auto"
		if request.Reasoning != "" && request.Reasoning != "off" && request.Reasoning != "none" {
			config["thinking_level"] = request.Reasoning
		}
	}
	body := map[string]any{
		"model":             model.ID,
		"input":             steps,
		"stream":            true,
		"store":             false,
		"generation_config": config,
	}
	if request.SystemPrompt != "" {
		body["system_instruction"] = request.SystemPrompt
	}
	if len(request.Tools) > 0 {
		tools := make([]any, 0, len(request.Tools))
		for _, tool := range request.Tools {
			tools = append(tools, map[string]any{
				"type": "function", "name": tool.Name, "description": tool.Description,
				"parameters": googleToolParameters(tool.Parameters),
			})
		}
		body["tools"] = tools
	}
	return body, nil
}

// googleToolParameters drops the JSON Schema dialect declaration, which only
// names the schema's version and is not part of Gemini's schema subset.
func googleToolParameters(parameters map[string]any) map[string]any {
	if parameters == nil {
		return map[string]any{"type": "object", "properties": map[string]any{}}
	}
	if _, ok := parameters["$schema"]; !ok {
		return parameters
	}
	out := make(map[string]any, len(parameters))
	for key, value := range parameters {
		if key != "$schema" {
			out[key] = value
		}
	}
	return out
}

// googleInteractionSteps projects canonical messages into Interactions input
// steps. Thought steps replay only on messages from the target's provider.
func googleInteractionSteps(model Model, messages []Message) ([]any, error) {
	steps := make([]any, 0, len(messages))
	for index, message := range messages {
		switch value := message.(type) {
		case UserMessage:
			content, err := googleInputContent(value.Content)
			if err != nil {
				return nil, fmt.Errorf("droids: Google user message %d: %w", index, err)
			}
			if len(content) > 0 {
				steps = append(steps, map[string]any{"type": "user_input", "content": content})
			}
		case ContextMessage:
			content, err := googleInputContent(value.Content)
			if err != nil {
				return nil, fmt.Errorf("droids: Google context message %d: %w", index, err)
			}
			if len(content) > 0 {
				steps = append(steps, map[string]any{"type": "user_input", "content": content})
			}
		case AssistantMessage:
			steps = append(steps, googleAssistantSteps(model, value)...)
		case ToolResultMessage:
			result, err := googleToolResult(value.Content)
			if err != nil {
				return nil, fmt.Errorf("droids: Google tool result %d: %w", index, err)
			}
			step := map[string]any{
				"type": "function_result", "call_id": providerCallID(value.ToolCallID, value.ProviderCallID),
				"result": result,
			}
			if value.ToolName != "" {
				step["name"] = value.ToolName
			}
			if value.IsError {
				step["is_error"] = true
			}
			steps = append(steps, step)
		default:
			return nil, fmt.Errorf("droids: Google cannot send message type %T at index %d", message, index)
		}
	}
	return steps, nil
}

// googleSkipThoughtSignature is Google's documented placeholder for function
// calls the model did not generate, such as calls from another provider.
// Gemini rejects a current turn whose function calls lack a thought signature.
const googleSkipThoughtSignature = "skip_thought_signature_validator"

func googleAssistantSteps(model Model, message AssistantMessage) []any {
	replayThoughts := message.Provider == model.Provider
	signed := false
	var steps []any
	for _, block := range message.Content {
		switch value := block.(type) {
		case ThinkingContent:
			if !replayThoughts || value.Signature == "" {
				continue
			}
			step := map[string]any{"type": "thought", "signature": value.Signature}
			if value.Thinking != "" {
				step["summary"] = []any{map[string]any{"type": "text", "text": value.Thinking}}
			}
			steps = append(steps, step)
			signed = true
		case TextContent:
			if value.Text == "" {
				continue
			}
			steps = append(steps, map[string]any{"type": "model_output",
				"content": []any{map[string]any{"type": "text", "text": value.Text}}})
		case ToolCall:
			if !signed {
				steps = append(steps, map[string]any{"type": "thought", "signature": googleSkipThoughtSignature})
				signed = true
			}
			arguments := json.RawMessage(value.Arguments)
			if len(bytes.TrimSpace(arguments)) == 0 || !json.Valid(arguments) {
				arguments = json.RawMessage("{}")
			}
			steps = append(steps, map[string]any{"type": "function_call",
				"id": providerCallID(value.ID, value.ProviderCallID), "name": value.Name, "arguments": arguments})
		}
	}
	return steps
}

// googleTextContent projects text as a text block, or nil for empty text.
// Gemini rejects an empty text block: in a user step as "Missing text in
// content of type text", and in a function result as "file data and URI are
// both empty".
func googleTextContent(text string) map[string]any {
	if text == "" {
		return nil
	}
	return map[string]any{"type": "text", "text": text}
}

// googleInputContent projects user or context content, omitting empty text.
func googleInputContent(content []InputContent) ([]any, error) {
	out := make([]any, 0, len(content))
	for index, block := range content {
		text := ""
		switch value := block.(type) {
		case TextInput:
			text = value.Text
		case AnnotationInput:
			text = value.Text
		case PromptCommandInput:
			text = value.Text
		case FileInput:
			media, err := googleMediaContent(FileContent{Filename: value.Filename, MediaType: value.MediaType, URL: value.URL})
			if err != nil {
				return nil, fmt.Errorf("content %d: %w", index, err)
			}
			out = append(out, media)
			continue
		default:
			return nil, fmt.Errorf("content %d has unsupported type %T", index, block)
		}
		if text := googleTextContent(text); text != nil {
			out = append(out, text)
		}
	}
	return out, nil
}

// googleToolResult projects a function result, omitting empty text. A result
// with no remaining content, such as a command that printed nothing, is sent
// as an empty string.
func googleToolResult(content []ResultContent) (any, error) {
	out := make([]any, 0, len(content))
	for index, block := range content {
		switch value := block.(type) {
		case TextContent:
			if text := googleTextContent(value.Text); text != nil {
				out = append(out, text)
			}
		case FileContent:
			media, err := googleMediaContent(value)
			if err != nil {
				return nil, fmt.Errorf("content %d: %w", index, err)
			}
			out = append(out, media)
		default:
			return nil, fmt.Errorf("content %d has unsupported type %T", index, block)
		}
	}
	if len(out) == 0 {
		return "", nil
	}
	return out, nil
}

// googleMediaContent projects an image or PDF as an inline or URI block.
func googleMediaContent(file FileContent) (map[string]any, error) {
	mediaType := strings.ToLower(strings.TrimSpace(file.MediaType))
	kind := ""
	switch {
	case isImageMediaType(mediaType):
		if err := validateImageContent(file); err != nil {
			return nil, err
		}
		kind = "image"
	case mediaType == "application/pdf":
		if err := validateContentSource(file.URL, file.MediaType); err != nil {
			return nil, err
		}
		kind = "document"
	default:
		return nil, fmt.Errorf("Gemini does not accept %s files", file.MediaType)
	}
	block := map[string]any{"type": kind, "mime_type": mediaType}
	if strings.HasPrefix(file.URL, "data:") {
		separator := strings.IndexByte(file.URL, ',')
		if separator < 0 || !strings.HasSuffix(strings.ToLower(file.URL[:separator]), ";base64") {
			return nil, fmt.Errorf("file data URL must be base64-encoded")
		}
		block["data"] = file.URL[separator+1:]
	} else {
		block["uri"] = file.URL
	}
	return block, nil
}

// googleEvent is one Interactions stream event.
type googleEvent struct {
	EventType   string             `json:"event_type"`
	Index       int                `json:"index"`
	Step        *googleStep        `json:"step"`
	Delta       *googleDelta       `json:"delta"`
	Interaction *googleInteraction `json:"interaction"`
	Status      string             `json:"status"`
	Error       *googleStreamError `json:"error"`
}

type googleStep struct {
	Type      string          `json:"type"`
	ID        string          `json:"id"`
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
	Signature string          `json:"signature"`
	Summary   []googleContent `json:"summary"`
	Content   []googleContent `json:"content"`
}

type googleContent struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

type googleDelta struct {
	Type      string         `json:"type"`
	Text      string         `json:"text"`
	Signature string         `json:"signature"`
	Arguments string         `json:"arguments"`
	Content   *googleContent `json:"content"`
}

type googleInteraction struct {
	ID     string       `json:"id"`
	Model  string       `json:"model"`
	Status string       `json:"status"`
	Usage  *googleUsage `json:"usage"`
}

type googleUsage struct {
	Input   int `json:"total_input_tokens"`
	Cached  int `json:"total_cached_tokens"`
	Output  int `json:"total_output_tokens"`
	Thought int `json:"total_thought_tokens"`
	ToolUse int `json:"total_tool_use_tokens"`
	Total   int `json:"total_tokens"`
}

type googleStreamError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

// googleOpenStep tracks a streaming step by its event index.
type googleOpenStep struct {
	kind         string
	contentIndex int
	// arguments accumulates argument deltas; initial holds arguments given
	// whole on the step's start.
	arguments strings.Builder
	initial   json.RawMessage
}

func (p *googleInteractions) consume(ctx context.Context, model Model, body io.Reader, s *pipeStream) {
	final := AssistantMessage{Provider: model.Provider, Model: model.ID, Timestamp: time.Now().UnixMilli()}
	open := map[int]*googleOpenStep{}
	status := ""
	var streamError *googleStreamError
	scanner := bufio.NewScanner(body)
	scanner.Buffer(make([]byte, 64<<10), 16<<20)
	for scanner.Scan() {
		line := scanner.Text()
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if data == "[DONE]" {
			// The terminal marker ends the stream even if the connection stays open.
			break
		}
		if data == "" {
			continue
		}
		var event googleEvent
		if err := json.Unmarshal([]byte(data), &event); err != nil {
			p.fail(ctx, model, s, ErrorProtocol, "invalid "+p.name+" stream event")
			return
		}
		switch event.EventType {
		case "interaction.created", "interaction.completed":
			if event.Interaction == nil {
				continue
			}
			if event.Interaction.ID != "" {
				final.ResponseID = event.Interaction.ID
			}
			if event.Interaction.Model != "" && event.Interaction.Model != model.ID {
				final.ResponseModel = event.Interaction.Model
			}
			if event.EventType == "interaction.completed" {
				status = event.Interaction.Status
				if usage := event.Interaction.Usage; usage != nil {
					final.Usage = Usage{
						Input:       max(usage.Input-usage.Cached, 0) + usage.ToolUse,
						CacheRead:   usage.Cached,
						Output:      usage.Output + usage.Thought,
						Reasoning:   usage.Thought,
						TotalTokens: usage.Total,
					}
				}
			}
		case "step.start":
			if event.Step == nil {
				continue
			}
			step := &googleOpenStep{kind: event.Step.Type, contentIndex: len(final.Content)}
			switch event.Step.Type {
			case "thought":
				final.Content = append(final.Content, ThinkingContent{Signature: event.Step.Signature})
				for _, summary := range event.Step.Summary {
					appendGoogleThinking(&final, step.contentIndex, summary, s)
				}
			case "model_output":
				final.Content = append(final.Content, TextContent{})
				s.emit(StreamTextStart{ContentIndex: step.contentIndex})
				for _, content := range event.Step.Content {
					appendGoogleText(&final, step.contentIndex, content.Text, s)
				}
			case "function_call":
				id := event.Step.ID
				if id == "" {
					generated, err := newID("call_")
					if err != nil {
						p.fail(ctx, model, s, ErrorProtocol, err.Error())
						return
					}
					id = generated
				}
				final.Content = append(final.Content, ToolCall{ID: ToolCallID(id), ProviderCallID: id, Name: event.Step.Name})
				s.emit(StreamToolCallStart{ContentIndex: step.contentIndex, ID: id, Name: event.Step.Name})
				if trimmed := bytes.TrimSpace(event.Step.Arguments); len(trimmed) > 0 && !bytes.Equal(trimmed, []byte("{}")) && !bytes.Equal(trimmed, []byte("null")) {
					step.initial = append(json.RawMessage(nil), trimmed...)
				}
			default:
				// Built-in tool steps are never requested.
				continue
			}
			open[event.Index] = step
		case "step.delta":
			step := open[event.Index]
			if step == nil || event.Delta == nil {
				continue
			}
			switch event.Delta.Type {
			case "text":
				if step.kind == "model_output" {
					appendGoogleText(&final, step.contentIndex, event.Delta.Text, s)
				}
			case "thought_summary":
				if step.kind == "thought" && event.Delta.Content != nil {
					appendGoogleThinking(&final, step.contentIndex, *event.Delta.Content, s)
				}
			case "thought_signature":
				if step.kind == "thought" {
					thinking := final.Content[step.contentIndex].(ThinkingContent)
					thinking.Signature += event.Delta.Signature
					final.Content[step.contentIndex] = thinking
				}
			case "arguments_delta":
				if step.kind == "function_call" && event.Delta.Arguments != "" {
					step.arguments.WriteString(event.Delta.Arguments)
					s.emit(StreamToolCallDelta{ContentIndex: step.contentIndex, Delta: event.Delta.Arguments})
				}
			}
		case "step.stop":
			step := open[event.Index]
			if step == nil {
				continue
			}
			delete(open, event.Index)
			p.closeStep(&final, step, s)
		case "error":
			streamError = event.Error
			if streamError == nil {
				streamError = &googleStreamError{}
			}
		}
	}
	if err := scanner.Err(); err != nil {
		p.report(ctx, model, err)
		p.fail(ctx, model, s, ErrorTransport, err.Error())
		return
	}
	for index, step := range open {
		delete(open, index)
		p.closeStep(&final, step, s)
	}
	if streamError != nil {
		p.report(ctx, model, fmt.Errorf("%s stream error %s: %s", p.name, streamError.Code, boundedDiagnostic(streamError.Message)))
		p.streamFailure(ctx, model, s, streamError.Code, streamError.Message)
		return
	}
	hasToolCall := false
	for _, block := range final.Content {
		if _, ok := block.(ToolCall); ok {
			hasToolCall = true
		}
	}
	switch status {
	case "requires_action":
		if !hasToolCall {
			p.fail(ctx, model, s, ErrorProtocol, p.name+" requested action without a function call")
			return
		}
		final.StopReason = StopReasonToolUse
	case "completed":
		final.StopReason = StopReasonStop
		if hasToolCall {
			final.StopReason = StopReasonToolUse
		}
	case "incomplete", "requires_continuation":
		final.StopReason = StopReasonLength
	case "cancelled":
		p.fail(ctx, model, s, ErrorTransport, p.name+" cancelled the interaction")
		return
	case "failed":
		p.streamFailure(ctx, model, s, "", p.name+" reported a failed interaction")
		return
	default:
		if ctx.Err() != nil {
			p.fail(ctx, model, s, ErrorTransport, ctx.Err().Error())
			return
		}
		p.fail(ctx, model, s, ErrorProtocol, p.name+" stream ended before the interaction completed")
		return
	}
	calculateCost(model, &final.Usage)
	s.final = final
	s.emit(StreamDone{Message: final})
}

func appendGoogleText(final *AssistantMessage, index int, text string, s *pipeStream) {
	if text == "" {
		return
	}
	content := final.Content[index].(TextContent)
	content.Text += text
	final.Content[index] = content
	s.emit(StreamTextDelta{ContentIndex: index, Delta: text})
}

func appendGoogleThinking(final *AssistantMessage, index int, summary googleContent, s *pipeStream) {
	if summary.Text == "" || (summary.Type != "" && summary.Type != "text") {
		return
	}
	thinking := final.Content[index].(ThinkingContent)
	if thinking.Thinking != "" && !strings.HasSuffix(thinking.Thinking, "\n") {
		// Each summary item is a separate paragraph.
		thinking.Thinking += "\n\n"
		s.emit(StreamThinkingDelta{ContentIndex: index, Delta: "\n\n"})
	}
	thinking.Thinking += summary.Text
	final.Content[index] = thinking
	s.emit(StreamThinkingDelta{ContentIndex: index, Delta: summary.Text})
}

func (p *googleInteractions) closeStep(final *AssistantMessage, step *googleOpenStep, s *pipeStream) {
	switch step.kind {
	case "model_output":
		s.emit(StreamTextEnd{ContentIndex: step.contentIndex, Text: final.Content[step.contentIndex].(TextContent).Text})
	case "function_call":
		call := final.Content[step.contentIndex].(ToolCall)
		switch {
		case step.arguments.Len() > 0:
			call.Arguments = []byte(step.arguments.String())
		case len(step.initial) > 0:
			call.Arguments = []byte(step.initial)
		default:
			call.Arguments = []byte("{}")
		}
		final.Content[step.contentIndex] = call
		s.emit(StreamToolCallEnd{ContentIndex: step.contentIndex, ToolCall: call})
	}
}

func (p *googleInteractions) report(ctx context.Context, model Model, err error) {
	if p.errorReporter != nil {
		p.errorReporter(ctx, model, err)
	}
}

func (p *googleInteractions) fail(ctx context.Context, model Model, s *pipeStream, kind ErrorKind, message string) {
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

// streamFailure reports an error the provider sent inside a successful stream.
func (p *googleInteractions) streamFailure(ctx context.Context, model Model, s *pipeStream, code, message string) {
	message = sanitizeProviderDetail(message)
	if message == "" {
		message = p.name + " reported an error"
	}
	final := responseErrorMessageWithCode(model, ctx, code, message)
	if final.StopReason != StopReasonAborted {
		final.ErrorKind = classifyGoogleStreamError(code, message)
	}
	attachProviderResponse(&final, 0, code, message)
	s.final = final
	s.emit(StreamError{Message: final})
}

// reject reports an HTTP error response.
func (p *googleInteractions) reject(ctx context.Context, model Model, s *pipeStream, response *http.Response, body []byte) {
	failure := parseGoogleHTTPError(body)
	message := sanitizeProviderDetail(failure.detail)
	if message == "" {
		message = fmt.Sprintf("%s returned HTTP %d", p.name, response.StatusCode)
	}
	final := responseErrorMessageWithCode(model, ctx, failure.code, message)
	if final.StopReason != StopReasonAborted {
		final.ErrorKind = classifyGoogleStatus(response.StatusCode, failure, message)
	}
	attachProviderResponse(&final, response.StatusCode, failure.code, failure.detail)
	if final.Error != nil && final.Error.Retryable {
		retryAfter := failure.retryDelay
		if retryAfter <= 0 {
			retryAfter = parseRetryAfterHeader(response.Header.Get("Retry-After"))
		}
		if retryAfter > 0 {
			final.Error.RetryAfter = retryAfter
		}
	}
	s.final = final
	s.emit(StreamError{Message: final})
}

// googleHTTPError is what an HTTP error body says, in Google's google.rpc.Status
// envelope or a gateway's envelope.
type googleHTTPError struct {
	// code is the most specific identifier: an ErrorInfo reason such as
	// API_KEY_INVALID, the RPC status such as RESOURCE_EXHAUSTED, or a
	// gateway's code.
	code       string
	status     string
	detail     string
	retryDelay time.Duration
	dailyQuota bool
}

func parseGoogleHTTPError(body []byte) googleHTTPError {
	var envelope struct {
		Error struct {
			Status  string            `json:"status"`
			Message string            `json:"message"`
			Details []json.RawMessage `json:"details"`
		} `json:"error"`
	}
	if json.Unmarshal(bytes.TrimSpace(body), &envelope) == nil && envelope.Error.Status != "" {
		failure := googleHTTPError{code: envelope.Error.Status, status: envelope.Error.Status, detail: envelope.Error.Message}
		for _, raw := range envelope.Error.Details {
			var detail struct {
				Type       string `json:"@type"`
				Reason     string `json:"reason"`
				RetryDelay string `json:"retryDelay"`
				Violations []struct {
					QuotaID string `json:"quotaId"`
				} `json:"violations"`
			}
			if json.Unmarshal(raw, &detail) != nil {
				continue
			}
			switch {
			case strings.HasSuffix(detail.Type, "google.rpc.ErrorInfo") && detail.Reason != "":
				failure.code = detail.Reason
			case strings.HasSuffix(detail.Type, "google.rpc.RetryInfo"):
				if delay, err := time.ParseDuration(detail.RetryDelay); err == nil && delay > 0 {
					failure.retryDelay = delay
				}
			case strings.HasSuffix(detail.Type, "google.rpc.QuotaFailure"):
				for _, violation := range detail.Violations {
					if strings.Contains(strings.ToLower(violation.QuotaID), "perday") {
						failure.dailyQuota = true
					}
				}
			}
		}
		return failure
	}
	code, detail := providerErrorFromBody(body)
	return googleHTTPError{code: code, detail: detail}
}

// parseRetryAfterHeader reads a Retry-After header in seconds or as an HTTP
// date.
func parseRetryAfterHeader(value string) time.Duration {
	value = strings.TrimSpace(value)
	if seconds, err := strconv.Atoi(value); err == nil {
		return max(time.Duration(seconds)*time.Second, 0)
	}
	if at, err := http.ParseTime(value); err == nil {
		return max(time.Until(at), 0)
	}
	return 0
}

// classifyGoogleStatus classifies an HTTP error response by its status and
// Google's reason. The body is consulted only to tell a key or context-window
// problem from another invalid request.
func classifyGoogleStatus(status int, failure googleHTTPError, message string) ProviderErrorKind {
	switch {
	case status == http.StatusUnauthorized, status == http.StatusForbidden,
		failure.code == "API_KEY_INVALID", failure.status == "UNAUTHENTICATED":
		return ProviderAuthentication
	case status == http.StatusTooManyRequests && googleQuotaIsZero(message):
		// The model has no quota on the key's tier, so waiting never helps.
		return ProviderEntitlement
	case status == http.StatusTooManyRequests && (failure.dailyQuota || googleDailyQuota(message)):
		return ProviderUsageLimit
	case status == http.StatusTooManyRequests:
		return ProviderRateLimit
	case status >= 500, status == http.StatusRequestTimeout:
		return ProviderInternal
	case isContextWindowError(failure.code, message):
		return ProviderContextWindow
	default:
		return ProviderInvalidRequest
	}
}

// The Interactions API describes quota failures only in its message, as in
// "Rate limit exceeded for model gemini-4-neon (limit: 0 requests per day on
// Free Tier)".
func googleQuotaIsZero(message string) bool {
	return strings.Contains(strings.ToLower(message), "limit: 0 ")
}

func googleDailyQuota(message string) bool {
	return strings.Contains(strings.ToLower(message), " per day")
}

// classifyGoogleStreamError classifies an error event inside a stream.
func classifyGoogleStreamError(code, message string) ProviderErrorKind {
	text := strings.ToLower(code + " " + message)
	switch {
	case isContextWindowError(code, message):
		return ProviderContextWindow
	case strings.Contains(text, "resource_exhausted") || strings.Contains(text, "rate limit") || strings.Contains(text, "quota"):
		return ProviderRateLimit
	case strings.Contains(text, "safety") || strings.Contains(text, "blocked") || strings.Contains(text, "prohibited") ||
		strings.Contains(text, "recitation") || strings.Contains(text, "invalid_argument") || strings.Contains(text, "invalid_request"):
		return ProviderInvalidRequest
	default:
		return ProviderInternal
	}
}
