package session

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/systemprompt"
)

// ReloadSessionToolName is the model-facing name of the tool that reloads the
// calling session's configuration.
const ReloadSessionToolName = "reload_session"

const (
	// maxReloadToolDiagnostics is the number of diagnostics a reload_session
	// result lists; it counts the rest.
	maxReloadToolDiagnostics = 20
	// maxReloadToolLineBytes bounds one diagnostic or error line of a
	// reload_session result.
	maxReloadToolLineBytes = 512
)

type reloadSessionArgs struct{}

// reloadSessionTool reloads sessionID's runtime exactly as the client reload
// command does. The tool runs inside one of the session's own turns, which
// holds the admission lock but not transitionMu, so ReloadSession neither
// waits for that turn nor for itself: a transition already holding
// transitionMu makes it report ErrReloadBusy at once.
func (m *Manager) reloadSessionTool(sessionID string) droids.AnyTool {
	return droids.MustTool(droids.Tool[reloadSessionArgs]{
		Name: ReloadSessionToolName,
		Description: "Reload this session's Kit configuration from disk after you create or change it: context guidance (AGENTS.md), skills, prompt commands, subagent definitions, plugins, and MCP servers. " +
			"Your next model request uses the reloaded system prompt and tools; history is kept. " +
			"It doesn't change the session's model, thinking level, or working directory. " +
			"Make it the last tool call in its response: calls after it in the same response may use the previous configuration or be blocked.",
		Parameters: map[string]any{
			"type": "object", "additionalProperties": false, "properties": map[string]any{},
		},
		Mode: droids.ModeSequential,
		Execute: func(ctx context.Context, _ droids.ToolContext, _ reloadSessionArgs, _ droids.ToolUpdate) (droids.ToolResult, error) {
			result, err := m.ReloadSession(ctx, sessionID)
			if err != nil {
				if ctx.Err() != nil {
					return droids.ToolResult{}, ctx.Err()
				}
				return droids.ToolResult{Content: []droids.ResultContent{droids.TextContent{Text: reloadToolFailureText(err)}}, IsError: true}, nil
			}
			return droids.ToolResult{Content: []droids.ResultContent{droids.TextContent{Text: reloadToolSuccessText(result.Diagnostics)}}}, nil
		},
	})
}

func reloadToolSuccessText(diagnostics []systemprompt.Diagnostic) string {
	var text strings.Builder
	text.WriteString("Reloaded this session's configuration. The next model request uses the reloaded system prompt and tools. Plugins restart in the background, and their tools return once they're ready.")
	if len(diagnostics) == 0 {
		return text.String()
	}
	fmt.Fprintf(&text, "\n\nDiagnostics (%d):", len(diagnostics))
	for index, diagnostic := range diagnostics {
		if index == maxReloadToolDiagnostics {
			fmt.Fprintf(&text, "\n- %d more not shown", len(diagnostics)-index)
			break
		}
		location := diagnostic.Source.Path
		if location == "" {
			location = diagnostic.Source.ID
		}
		line := string(diagnostic.Severity) + " " + diagnostic.Code
		if location != "" {
			line += " (" + location + ")"
		}
		text.WriteString("\n- " + reloadToolLine(line+": "+diagnostic.Message))
	}
	return text.String()
}

func reloadToolFailureText(err error) string {
	const kept = " The previous configuration stays active."
	switch {
	case errors.Is(err, ErrReloadBusy):
		return "Error: another change to this session is in progress, so the reload didn't apply." + kept + " Try again once it finishes."
	case errors.Is(err, ErrDeleteBusy):
		return "Error: this session is being deleted, so the reload didn't apply."
	case errors.Is(err, ErrClosed):
		return "Error: the Kit server is stopping, so the reload didn't apply."
	}
	return "Error: the reload didn't apply." + kept + " " + reloadToolLine(err.Error())
}

// reloadToolLine makes text one bounded line of valid UTF-8 without control
// or format characters.
func reloadToolLine(text string) string {
	text = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			return ' '
		}
		return r
	}, strings.ToValidUTF8(text, "\uFFFD"))
	text = strings.TrimSpace(text)
	if len(text) <= maxReloadToolLineBytes {
		return text
	}
	const ellipsis = "…"
	text = text[:maxReloadToolLineBytes-len(ellipsis)]
	for !utf8.ValidString(text) {
		text = text[:len(text)-1]
	}
	return text + ellipsis
}
