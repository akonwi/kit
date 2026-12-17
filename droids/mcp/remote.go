package mcp

import (
	"context"
	"fmt"
	"strings"
	"sync"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

// remote.go lets an application call a namespace's remote tools on behalf
// of a tool call it is executing, as the namespace's own call action does.

// Namespace describes one configured namespace without connecting to it.
type Namespace struct {
	// Name is the server's configured name.
	Name string
	// Tool is the namespace tool's name. It identifies the namespace to
	// RemoteCalls.
	Tool string
	// Description is the application-authored description, if any.
	Description string
}

// Namespaces returns the manager's namespaces in configuration order. It
// performs no network I/O.
func (m *Manager) Namespaces() []Namespace {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]Namespace, 0, len(m.namespaces))
	for _, ns := range m.namespaces {
		out = append(out, Namespace{Name: ns.config.Name, Tool: ns.toolName, Description: strings.TrimSpace(ns.config.Description)})
	}
	return out
}

// RemoteTool is one remote tool a namespace offers.
type RemoteTool struct {
	Name        string
	Description string
	// ReadOnly reports that the server marks the tool readOnlyHint: true.
	// It is the server's own claim.
	ReadOnly bool
}

// RemoteResult is one remote tool's result.
type RemoteResult struct {
	// Structured is the result's structuredContent decoded from JSON, or
	// nil when it has none.
	Structured any
	// Text is the result's text content, one block per line. Images are
	// left out.
	Text string
	// IsError reports that the tool reported a failure.
	IsError bool
	// Notes say what happened to questions the server asked during the call
	// that couldn't be asked.
	Notes []string
}

// RemoteOptions configures RemoteCalls.
type RemoteOptions struct {
	// Waiting, when set, is told when a remote call starts and stops waiting
	// for the person to answer a question, such as a server's question or a
	// sign-in.
	Waiting func(waiting bool)
}

// RemoteCalls calls remote tools on behalf of one executing tool call, with
// the connection, attribution, progress, questions and authorization the
// namespace's call action has. It is bound to that tool call until Release.
// Its methods may be called from one goroutine at a time.
type RemoteCalls struct {
	manager *Manager
	caller  caller
	update  droids.ToolUpdate
	done    chan struct{}
	release sync.Once
}

// Remote binds remote calls to call, the tool call executing, whose
// progress update publishes. Release it before the tool call returns.
func (m *Manager) Remote(call droids.ToolContext, update droids.ToolUpdate, options RemoteOptions) *RemoteCalls {
	done := make(chan struct{})
	c := m.newCaller(call, done)
	c.waiting = options.Waiting
	return &RemoteCalls{manager: m, caller: c, update: update, done: done}
}

// Release ends the binding. A question still waiting is no longer asked.
func (r *RemoteCalls) Release() {
	r.release.Do(func() { close(r.done) })
}

// Tools returns the remote tools of the namespace whose tool name is
// namespace, connecting to it if it is not yet connected.
func (r *RemoteCalls) Tools(ctx context.Context, namespace string) (_ []RemoteTool, resultErr error) {
	ns, err := r.manager.namespaceByTool(namespace)
	if err != nil {
		return nil, err
	}
	defer func() { ns.noteFailure(resultErr) }()
	ctx, cancel := ns.operationContext(r.context(ctx))
	defer cancel()
	tools, err := ns.loadTools(ctx)
	if err != nil {
		return nil, err
	}
	out := make([]RemoteTool, 0, len(tools))
	for _, tool := range sortedTools(tools) {
		out = append(out, RemoteTool{Name: tool.Name, Description: cleanMetadata(tool.Description, 200), ReadOnly: readOnlyTool(tool)})
	}
	return out, nil
}

// Call calls one remote tool of the namespace whose tool name is namespace
// with arguments.
func (r *RemoteCalls) Call(ctx context.Context, namespace, tool string, arguments map[string]any) (_ RemoteResult, resultErr error) {
	ns, err := r.manager.namespaceByTool(namespace)
	if err != nil {
		return RemoteResult{}, err
	}
	defer func() { ns.noteFailure(resultErr) }()
	ctx, cancel := ns.operationContext(r.context(ctx))
	defer cancel()
	result, notes, err := ns.callRemote(ctx, tool, arguments)
	if err != nil {
		return RemoteResult{}, err
	}
	converted, err := convertCallResult(ns.config.Name, tool, result)
	if err != nil {
		return RemoteResult{}, err
	}
	var text []string
	for _, block := range converted.Content {
		if block, ok := block.(droids.TextContent); ok {
			text = append(text, block.Text)
		}
	}
	return RemoteResult{Structured: result.StructuredContent, Text: strings.Join(text, "\n"), IsError: result.IsError, Notes: notes}, nil
}

// context carries the binding's caller, with notes of its own for one
// operation, to the namespace's transport.
func (r *RemoteCalls) context(ctx context.Context) context.Context {
	c := r.caller
	c.notes = &callNotes{}
	return withCaller(ctx, c, r.update)
}

func (m *Manager) namespaceByTool(tool string) (*namespace, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return nil, fmt.Errorf("droids/mcp: manager is closed")
	}
	for _, ns := range m.namespaces {
		if ns.toolName == tool {
			return ns, nil
		}
	}
	return nil, fmt.Errorf("droids/mcp: unknown namespace %q", tool)
}

// readOnlyTool reports whether the server marks tool readOnlyHint: true.
func readOnlyTool(tool *sdkmcp.Tool) bool {
	return tool != nil && tool.Annotations != nil && tool.Annotations.ReadOnlyHint
}
