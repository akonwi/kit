// Package acptest supports the tests of `kit acp`: it runs a Kit server for
// an isolated home in the test's process with a scripted model provider, and
// checks the messages `kit acp` writes against the Agent Client Protocol v1
// schema. Release builds don't import it.
package acptest

import (
	"bytes"
	"context"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/daemonctl"
	kitserver "github.com/akonwi/kit/internal/server"
	"github.com/santhosh-tekuri/jsonschema/v6"
)

// schemaDocument is schema/v1/schema.json from
// https://github.com/agentclientprotocol/agent-client-protocol at commit
// 7441d106a853682cce61d2dd7db54123e4b9a477 (schema crate 1.29.1,
// 2026-11-07), copied unchanged. It is licensed under the Apache License 2.0
// by its authors. Replace it with a newer copy of the same file to check Kit
// against a later v1 schema.
//
//go:embed acp-v1-schema.json
var schemaDocument []byte

// Server is a Kit server running in this process with the scripted
// provider. Stop it when the test ends.
type Server struct {
	cancel context.CancelFunc
	result chan error
}

// Start runs home's server with the scripted provider and returns once it
// accepts connections.
//
// The provider's replies follow the last user message:
//
//   - "read PATH" calls read on PATH; "edit PATH" replaces "old" with "new"
//     in PATH; "write PATH" writes "hello" to PATH; "confirm" and "choose"
//     ask the user; each then reports the tool result.
//   - "think" thinks before replying; "slow" waits until it is cancelled;
//     "fail auth" fails with an authentication error.
//   - anything else is answered with "Hello, world." in two parts.
func Start(home string) (*Server, error) {
	paths := apphome.FromHome(home)
	ctx, cancel := context.WithCancel(context.Background())
	server := &Server{cancel: cancel, result: make(chan error, 1)}
	go func() {
		server.result <- kitserver.Run(ctx, kitserver.RunOptions{
			Paths: paths, Providers: &scriptProvider{}, Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		})
	}()
	manager := daemonctl.NewManager(paths)
	deadline := time.Now().Add(15 * time.Second)
	for {
		if _, _, err := manager.Status(context.Background()); err == nil {
			return server, nil
		}
		select {
		case err := <-server.result:
			cancel()
			if err == nil {
				err = errors.New("server stopped before it was ready")
			}
			return nil, err
		default:
		}
		if time.Now().After(deadline) {
			return nil, errors.Join(errors.New("server did not become ready"), server.Stop())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// Stop stops the server and waits up to five seconds for it to finish.
func (s *Server) Stop() error {
	s.cancel()
	select {
	case err := <-s.result:
		if errors.Is(err, context.Canceled) {
			return nil
		}
		return err
	case <-time.After(5 * time.Second):
		return errors.New("server did not stop")
	}
}

var (
	schemaOnce   sync.Once
	agentSchema  *jsonschema.Schema
	schemaFailed error
)

// Validate checks one line `kit acp` wrote, with its newline: it must be a
// single JSON message that the ACP v1 schema's agent envelope accepts.
func Validate(line string) error {
	schemaOnce.Do(func() {
		document, err := jsonschema.UnmarshalJSON(bytes.NewReader(schemaDocument))
		if err != nil {
			schemaFailed = err
			return
		}
		compiler := jsonschema.NewCompiler()
		const location = "https://agentclientprotocol.com/schema/v1.json"
		if err := compiler.AddResource(location, document); err != nil {
			schemaFailed = err
			return
		}
		agentSchema, schemaFailed = compiler.Compile(location + "#/anyOf/0")
	})
	if schemaFailed != nil {
		return fmt.Errorf("load ACP schema: %w", schemaFailed)
	}
	if strings.Count(line, "\n") != 1 || !strings.HasSuffix(line, "\n") {
		return fmt.Errorf("kit acp wrote a message that is not one line: %q", line)
	}
	instance, err := jsonschema.UnmarshalJSON(strings.NewReader(line))
	if err != nil {
		return fmt.Errorf("kit acp wrote invalid JSON %q: %w", line, err)
	}
	if err := agentSchema.Validate(instance); err != nil {
		return fmt.Errorf("kit acp wrote a message the ACP schema rejects:\n%s\n%w", line, err)
	}
	return nil
}

// Canonical returns a JSON text with its objects' members sorted by name
// and no insignificant space, so messages that differ only in member order
// compare equal. Text that is not JSON is returned unchanged.
func Canonical(text string) string {
	decoder := json.NewDecoder(strings.NewReader(text))
	decoder.UseNumber()
	var value any
	if err := decoder.Decode(&value); err != nil || decoder.More() {
		return text
	}
	var buffer bytes.Buffer
	encoder := json.NewEncoder(&buffer)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(value); err != nil {
		return text
	}
	return strings.TrimSuffix(buffer.String(), "\n")
}

// scriptProvider is the model provider Start runs the server with.
type scriptProvider struct {
	mu    sync.Mutex
	calls int
}

func (p *scriptProvider) ID() string { return "test" }

func (p *scriptProvider) Models() []droids.Model {
	return []droids.Model{{
		ID: "script", Name: "Script", Provider: "test", API: droids.ModelAPIOpenAIResponses,
		Reasoning: true, ReasoningLevels: []string{"low", "high"},
		Input: []string{"text"}, ContextWindow: 100_000, MaxOutputTokens: 8_192,
		Cost: droids.Cost{Input: 1, Output: 2},
	}, {
		ID: "other", Name: "Other", Provider: "test", API: droids.ModelAPIOpenAIResponses,
		Input: []string{"text"}, ContextWindow: 50_000, MaxOutputTokens: 4_096,
	}}
}

func (p *scriptProvider) Model(id string) (droids.Model, bool) {
	for _, model := range p.Models() {
		if id == model.ID || id == model.Provider+"/"+model.ID {
			return model, true
		}
	}
	return droids.Model{}, false
}

func (p *scriptProvider) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, fmt.Errorf("unknown model %q", id)
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}

func (p *scriptProvider) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}

func (p *scriptProvider) RefreshModels(context.Context) error { return nil }

func (p *scriptProvider) Stream(ctx context.Context, model droids.Model, request droids.Request) droids.Stream {
	p.mu.Lock()
	p.calls++
	call := p.calls
	p.mu.Unlock()
	message := droids.AssistantMessage{
		Provider: "test", Model: model.ID, StopReason: droids.StopReasonStop,
		Usage: droids.Usage{Input: 1_000, Output: 100, TotalTokens: 1_100}, Timestamp: time.Now().UnixMilli(),
	}
	if strings.Contains(request.SystemPrompt, "conversation titles") {
		message.Content = []droids.AssistantContent{droids.TextContent{Text: "Scripted session"}}
		return &scriptStream{final: message}
	}
	last := request.Messages[len(request.Messages)-1]
	if result, ok := last.(droids.ToolResultMessage); ok {
		message.Content = []droids.AssistantContent{droids.TextContent{Text: "Finished " + result.ToolName + "."}}
		return &scriptStream{events: textEvents("Finished " + result.ToolName + "."), final: message}
	}
	prompt := lastUserText(request.Messages)
	command, argument, _ := strings.Cut(prompt, " ")
	toolCall := func(name string, arguments any) *scriptStream {
		raw, _ := json.Marshal(arguments)
		call := droids.ToolCall{ID: droids.ToolCallID(fmt.Sprintf("call_%d", call)), Name: name, Arguments: raw}
		message.StopReason = droids.StopReasonToolUse
		message.Content = []droids.AssistantContent{call}
		return &scriptStream{final: message}
	}
	switch command {
	case "read":
		return toolCall("read", map[string]any{"path": argument})
	case "edit":
		return toolCall("edit", map[string]any{"path": argument, "edits": []map[string]string{{"oldText": "old", "newText": "new"}}})
	case "write":
		return toolCall("write", map[string]any{"path": argument, "content": "hello\n"})
	case "confirm":
		return toolCall("confirm_from_user", map[string]any{"title": "Proceed with the change?", "detail": "It edits one file."})
	case "choose":
		return toolCall("select_from_user", map[string]any{"title": "Pick a color", "options": []map[string]string{
			{"label": "Red", "value": "red"}, {"label": "Blue", "value": "blue"},
		}})
	case "think":
		message.Content = []droids.AssistantContent{droids.ThinkingContent{Thinking: "Pondering."}, droids.TextContent{Text: "Thought it over."}}
		return &scriptStream{events: []droids.StreamEvent{droids.StreamThinkingDelta{Delta: "Pondering."}, droids.StreamTextDelta{ContentIndex: 1, Delta: "Thought it over."}}, final: message}
	case "slow":
		<-ctx.Done()
		message.StopReason, message.ErrorMessage = droids.StopReasonAborted, "aborted"
		return &scriptStream{final: message, failed: true}
	case "fail":
		message.StopReason, message.ErrorKind, message.ErrorMessage = droids.StopReasonError, droids.ProviderAuthentication, "The provider rejected the credential."
		return &scriptStream{final: message, failed: true}
	}
	message.Content = []droids.AssistantContent{droids.TextContent{Text: "Hello, world."}}
	return &scriptStream{events: textEvents("Hello, ", "world."), final: message}
}

func textEvents(parts ...string) []droids.StreamEvent {
	events := make([]droids.StreamEvent, 0, len(parts))
	for _, part := range parts {
		events = append(events, droids.StreamTextDelta{Delta: part})
	}
	return events
}

func lastUserText(messages []droids.Message) string {
	for index := len(messages) - 1; index >= 0; index-- {
		user, ok := messages[index].(droids.UserMessage)
		if !ok {
			continue
		}
		var text strings.Builder
		for _, content := range user.Content {
			switch block := content.(type) {
			case droids.TextInput:
				text.WriteString(block.Text)
			case droids.PromptCommandInput:
				text.WriteString(block.Text)
			}
		}
		return strings.TrimSpace(text.String())
	}
	return ""
}

type scriptStream struct {
	events []droids.StreamEvent
	final  droids.AssistantMessage
	failed bool
}

func (s *scriptStream) Events() <-chan droids.StreamEvent {
	events := make(chan droids.StreamEvent, len(s.events)+2)
	events <- droids.StreamStart{Partial: droids.AssistantMessage{Provider: "test", Model: s.final.Model}}
	for _, event := range s.events {
		events <- event
	}
	if s.failed {
		events <- droids.StreamError{Message: s.final}
	} else {
		events <- droids.StreamDone{Message: s.final}
	}
	close(events)
	return events
}

func (s *scriptStream) Result() droids.AssistantMessage { return s.final }

// Buffer collects what a logger writes from many goroutines.
type Buffer struct {
	mu     sync.Mutex
	buffer bytes.Buffer
}

// NewBuffer returns an empty Buffer.
func NewBuffer() *Buffer { return &Buffer{} }

// Write appends data.
func (b *Buffer) Write(data []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buffer.Write(data)
}

// String returns what was written.
func (b *Buffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buffer.String()
}

var (
	identityPattern = regexp.MustCompile(`\b([a-z]+)_[0-9a-f]{32}\b`)
	callPattern     = regexp.MustCompile(`\bcall_[0-9]+\b`)
	timePattern     = regexp.MustCompile(`"\d{4}-\d{2}-\d{2}T[0-9:.]+(Z|[+-]\d{2}:\d{2})"`)
	compactPattern  = regexp.MustCompile(`acp_compact_[0-9a-f]+`)
	// Context use depends on the size of Kit's system prompt.
	usedPattern = regexp.MustCompile(`"used":\d+`)
)

// Normalize replaces a transcript's generated identities, times, and
// working directory with stable placeholders, numbered in the order they
// first appear.
func Normalize(text, cwd string) string {
	if cwd != "" {
		if resolved, err := filepath.EvalSymlinks(cwd); err == nil && resolved != cwd {
			text = strings.ReplaceAll(text, resolved, "<cwd>")
		}
		text = strings.ReplaceAll(text, cwd, "<cwd>")
	}
	text = numbered(text, identityPattern, func(match []string) string { return match[1] })
	text = numbered(text, callPattern, func([]string) string { return "call" })
	text = timePattern.ReplaceAllString(text, `"<time>"`)
	text = usedPattern.ReplaceAllString(text, `"used":"<tokens>"`)
	return compactPattern.ReplaceAllString(text, "<compaction>")
}

func numbered(text string, pattern *regexp.Regexp, kind func([]string) string) string {
	seen := map[string]string{}
	counts := map[string]int{}
	return pattern.ReplaceAllStringFunc(text, func(found string) string {
		if placeholder, ok := seen[found]; ok {
			return placeholder
		}
		name := kind(pattern.FindStringSubmatch(found))
		counts[name]++
		placeholder := fmt.Sprintf("<%s-%d>", name, counts[name])
		seen[found] = placeholder
		return placeholder
	})
}
