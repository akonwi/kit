package codemode

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/mcp"
)

// ToolName is the name of the code mode tool. It avoids the mcp_ and mcp.
// prefixes, which the Anthropic API reserves for its own MCP tooling: a
// request that defines such a tool is refused as requiring extra usage.
const ToolName = "codemode"

// Request is codemode's input.
type Request struct {
	Code string `json:"code"`
}

// New returns the codemode tool over manager's namespaces, or nil when the
// manager has none.
func New(manager *mcp.Manager, limits Limits) droids.AnyTool {
	if manager == nil {
		return nil
	}
	namespaces := manager.Namespaces()
	if len(namespaces) == 0 {
		return nil
	}
	return droids.MustTool(droids.Tool[Request]{
		Name:        ToolName,
		Description: Description(namespaces, limits),
		Parameters: map[string]any{
			"type":                 "object",
			"additionalProperties": false,
			"properties": map[string]any{
				"code": map[string]any{
					"type":        "string",
					"description": "The JavaScript program: the body of an async function that returns the answer.",
				},
			},
			"required": []string{"code"},
		},
		Execute: func(ctx context.Context, call droids.ToolContext, request Request, update droids.ToolUpdate) (droids.ToolResult, error) {
			return execute(ctx, manager, namespaces, limits, call, request, update)
		},
	})
}

// execute runs one codemode call.
func execute(ctx context.Context, manager *mcp.Manager, namespaces []mcp.Namespace, limits Limits, call droids.ToolContext, request Request, update droids.ToolUpdate) (droids.ToolResult, error) {
	clock := newClock(limits.Time)
	remote := manager.Remote(call, update, mcp.RemoteOptions{Waiting: clock.setWaiting})
	defer remote.Release()
	var publish func(string)
	if update != nil {
		publish = func(line string) {
			update(droids.ToolResultDelta{Content: []droids.ResultContent{droids.TextContent{Text: line}}})
		}
	}
	result, err := runProgram(ctx, request.Code, namespaces, remote, limits, clock, publish)
	if err != nil {
		return droids.ToolResult{}, err
	}
	details, err := droids.EncodeDetails(result.Details)
	if err != nil {
		return droids.ToolResult{}, errors.Join(errors.New("encode codemode details"), err)
	}
	return droids.ToolResult{
		Content: []droids.ResultContent{droids.TextContent{Text: result.Text}},
		Details: details,
		IsError: result.Details.Outcome != OutcomeAnswered,
	}, nil
}

// Description is codemode's description: the complete reference for writing
// a program, with the namespaces available to it.
func Description(namespaces []mcp.Namespace, limits Limits) string {
	names := make([]string, 0, len(namespaces))
	for _, ns := range namespaces {
		names = append(names, ns.Tool)
	}
	var b strings.Builder
	b.WriteString(`Run a JavaScript program (ES2023) that calls read-only tools of the MCP namespaces below, and get back only its answer. Use it to page through, filter or join results, within one namespace or across several, instead of making many calls.

The program runs as the body of an async function: await each call, and return the answer as a string. Any other value is returned as JSON. An error the program throws ends the run.

Each namespace is an object in the global mcp, keyed by its tool name, and is also a global of its own where shown below. A remote tool is a method of its namespace, named as the server names it, that takes the tool's arguments as one object:

  const page = await storage.list_buckets({ cursor })
  const team = await mcp["team-directory"].get_team({ id })

A result is the tool's structured content, as an object, when it has some, and otherwise its text, as a string. A failed call rejects with an Error whose message is the failure. Calls run one at a time.

A program can call only tools whose describe says "Read-only: yes"; call any other with its namespace's call action. Learn a namespace's tools and their arguments with its list, search and describe actions before writing a program, and a result's shape from its output schema or from one call. There is no console, timer, fetch, require or import.

`)
	fmt.Fprintf(&b, "Each run may make %d remote calls, run for %s, use %s of memory and receive %s of results. Its answer may be up to %s and its program up to %s.\n\nNamespaces:\n",
		limits.Calls, limits.Time, formatBytes(limits.MemoryBytes), formatBytes(limits.ResultBytes), formatBytes(limits.AnswerBytes), formatBytes(limits.SourceBytes))
	for _, ns := range namespaces {
		access := fmt.Sprintf("mcp[%q]", ns.Tool)
		if global := globalName(ns.Tool, names); global != "" {
			access += ", or " + global
		}
		line := "- " + access
		if ns.Description != "" {
			line += ": " + strings.TrimSuffix(ns.Description, ".") + "."
		}
		b.WriteString(line + "\n")
	}
	return strings.TrimSuffix(b.String(), "\n")
}
