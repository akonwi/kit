package droidstest

import (
	"encoding/json"
	"fmt"
	"reflect"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
)

// Script is an ordered sequence of expected calls and emitted actions. The fake
// runs consecutive actions synchronously after each matched call and stops at
// the next expectation. Each turn starts with ExpectPrompt and ends with
// ToolCall plans a canned tool call. Calls in one batch share an assistant
// message. The first ToolResult closes that message with a tool-use stop reason.
// Empty arguments are treated as an empty JSON object.
type ToolCall struct{ Call droids.ToolCall }

// ToolResult settles a planned call without executing a tool. Results support
// text, JSON details and IsError. A tool batch must settle before more text.
type ToolResult struct {
	ID     droids.ToolCallID
	Result droids.ToolResult
}

// Boundary introduces external context. It is pending until the next prompt
// or assistant message starts, at which point it joins the turn's history.
// Use an explicit ID and plain-text content. No external source is contacted.
type Boundary struct{ Message droids.BoundaryMessage }

// Complete or Fail, with all its requests and tool calls settled. Leading
// Boundary steps are applied when the fake is constructed.
type Script []Step

// Step is one expectation or action in a Script. Use the value forms below.
type Step interface{ scriptStep() }

// ExpectPrompt admits a new turn for the exact plain-text prompt. Empty Text
// matches any nonblank text. Prompt options must be their zero value.
type ExpectPrompt struct{ Text string }

// Request raises a confirmation or text input. Key is a script-local name;
// clients receive the generated interaction ID, not the key.
type Request struct {
	Key      string
	Question droids.Question
}

// ExpectResponse waits for the exact answer to the pending request named Key.
type ExpectResponse struct {
	Key    string
	Answer droids.Answer
}

// TextDelta appends one chunk to the current turn's assistant message, opening
// the message on the first chunk.
type TextDelta string

// Complete settles the current turn successfully.
type Complete struct{}

// Fail settles the current turn with a scripted provider error. Any text
// already streamed is retained as the failed assistant message.
type Fail string

func (ExpectPrompt) scriptStep()   {}
func (Request) scriptStep()        {}
func (ExpectResponse) scriptStep() {}
func (TextDelta) scriptStep()      {}
func (ToolCall) scriptStep()       {}
func (ToolResult) scriptStep()     {}
func (Boundary) scriptStep()       {}
func (Complete) scriptStep()       {}
func (Fail) scriptStep()           {}

func compile(script Script) (Script, error) {
	if len(script) == 0 || len(script) > 128 {
		return nil, fmt.Errorf("droidstest: script requires 1–128 steps")
	}
	steps := make(Script, 0, len(script))
	pending := make(map[string]droids.QuestionKind)
	seen := make(map[string]bool)
	var active, settlingTools bool
	calls := make(map[droids.ToolCallID]bool)
	openCalls := make(map[droids.ToolCallID]bool)
	boundaries := make(map[string]bool)
	var replyBytes int
	for i, step := range script {
		invalid := func(why string) (Script, error) {
			return nil, fmt.Errorf("droidstest: step %d (%T): %s", i+1, step, why)
		}
		_, prompt := step.(ExpectPrompt)
		_, boundary := step.(Boundary)
		if !prompt && !boundary && !active {
			return invalid("expected a prompt to start the turn")
		}
		switch value := step.(type) {
		case ExpectPrompt:
			if active || (value.Text != "" && !validText(value.Text, maxText)) {
				return invalid("expected a new turn and nonblank prompt text or an empty wildcard")
			}
			active, replyBytes = true, 0
			clear(seen)
			clear(calls)
		case Request:
			if !validText(value.Key, 128) || seen[value.Key] || len(pending) == 8 || !validQuestion(value.Question) {
				return invalid("expected a unique key and a valid confirmation or text question (at most eight pending)")
			}
			seen[value.Key], pending[value.Key] = true, value.Question.Kind
			value.Question.Default = copyPtr(value.Question.Default)
			step = value
		case ExpectResponse:
			kind, ok := pending[value.Key]
			if !ok || !validAnswer(kind, value.Answer) {
				return invalid("expected a pending request and an answer matching its kind")
			}
			delete(pending, value.Key)
			value.Answer = copyAnswer(value.Answer)
			step = value
		case Boundary:
			msg := value.Message
			if !validLabel(msg.ID, 256) || !validLabel(msg.Kind, 128) || (msg.Source != "" && !validLabel(msg.Source, 256)) ||
				boundaries[msg.ID] || len(msg.ReceiptIDs) != 0 || !validJSON(msg.Details) || !validBoundaryContent(msg.Content) {
				return invalid("expected unique boundary ID, kind, and plain text; custom receipt IDs are unsupported")
			}
			boundaries[msg.ID] = true
			value.Message = copyBoundary(msg)
			step = value
		case ToolCall:
			call := value.Call
			if settlingTools || calls[call.ID] || !validLabel(string(call.ID), 256) || !validLabel(call.Name, 128) ||
				!validJSON(call.Arguments) || len(openCalls) == 8 {
				return invalid("expected a distinct tool call before any results (at most eight per batch)")
			}
			calls[call.ID], openCalls[call.ID] = true, true
			if len(call.Arguments) == 0 {
				value.Call.Arguments = []byte("{}")
			} else {
				value.Call.Arguments = slices.Clone(call.Arguments)
			}
			step = value
		case ToolResult:
			if !openCalls[value.ID] || !validResult(value.Result) {
				return invalid("expected a planned tool call and a canned text result")
			}
			delete(openCalls, value.ID)
			settlingTools = len(openCalls) != 0
			value.Result = copyToolResult(value.Result)
			step = value
		case TextDelta:
			if len(openCalls) != 0 {
				return invalid("finish the tool batch before streaming more text")
			}
			if len(value) == 0 || len(value) > maxText-replyBytes || !utf8.ValidString(string(value)) {
				return invalid("expected a nonempty UTF-8 chunk (at most 32 KiB total per turn)")
			}
			replyBytes += len(value)
		case Complete, Fail:
			if len(pending) != 0 || len(openCalls) != 0 {
				return invalid("turn ended with unanswered requests or unresolved tool calls")
			}
			if failure, ok := value.(Fail); ok && !validText(string(failure), 1024) {
				return invalid("expected a nonblank failure message of at most 1024 bytes")
			}
			active = false
		default:
			return invalid("unsupported step; use a step value, not a pointer")
		}
		steps = append(steps, step)
	}
	if active {
		return nil, fmt.Errorf("droidstest: final turn must end with Complete or Fail")
	}
	return steps, nil
}

func validText(text string, limit int) bool {
	return len(text) <= limit && utf8.ValidString(text) && strings.TrimSpace(text) != ""
}

func validQuestion(q droids.Question) bool {
	text := func(value string, limit int) bool {
		return len(value) <= limit && utf8.ValidString(value) && !strings.ContainsFunc(value, func(r rune) bool {
			return unicode.IsControl(r) && r != '\n' && r != '\t'
		})
	}
	if !text(q.Title, 512) || strings.TrimSpace(q.Title) == "" || !text(q.Detail, 8<<10) {
		return false
	}
	supported := droids.Question{Kind: q.Kind, Title: q.Title, Detail: q.Detail}
	switch q.Kind {
	case droids.QuestionConfirm:
		if !text(q.ConfirmLabel, 128) || !text(q.CancelLabel, 128) {
			return false
		}
		supported.ConfirmLabel, supported.CancelLabel, supported.Default = q.ConfirmLabel, q.CancelLabel, q.Default
	case droids.QuestionInput:
		if !text(q.Placeholder, 128) || !text(q.InitialValue, 16<<10) {
			return false
		}
		supported.Placeholder, supported.InitialValue = q.Placeholder, q.InitialValue
	default:
		return false
	}
	return reflect.DeepEqual(q, supported)
}

func validAnswer(kind droids.QuestionKind, answer droids.Answer) bool {
	if answer.OptionID != "" || answer.Answers != nil {
		return false
	}
	if answer.Declined {
		return answer.Confirmed == nil && answer.Value == nil
	}
	if kind == droids.QuestionConfirm {
		return answer.Confirmed != nil && answer.Value == nil
	}
	return answer.Confirmed == nil && answer.Value != nil && validText(*answer.Value, 16<<10)
}

func validLabel(s string, limit int) bool {
	return validText(s, limit) && !strings.ContainsFunc(s, func(r rune) bool { return unicode.IsControl(r) || unicode.Is(unicode.Cf, r) })
}

func validJSON(data []byte) bool {
	return len(data) == 0 || (len(data) <= 8<<10 && json.Valid(data))
}

func validBoundaryContent(content []droids.InputContent) bool {
	if len(content) == 0 || len(content) > 16 {
		return false
	}
	remaining := maxText
	for _, block := range content {
		text, ok := block.(droids.TextInput)
		if !ok || text != (droids.TextInput{Text: text.Text}) || !validText(text.Text, remaining) {
			return false
		}
		remaining -= len(text.Text)
	}
	return true
}

func validResult(result droids.ToolResult) bool {
	if result.Terminate || !validJSON(result.Details) || len(result.Content) > 16 {
		return false
	}
	remaining := maxText
	for _, block := range result.Content {
		text, ok := block.(droids.TextContent)
		if !ok || !validText(text.Text, remaining) {
			return false
		}
		remaining -= len(text.Text)
	}
	return true
}
