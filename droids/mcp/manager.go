// Package mcp adapts Model Context Protocol servers into progressively
// disclosed droids tools. Each configured server is exposed as one namespace
// tool; connections and remote tool schemas are loaded only when used.
package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

const (
	defaultMaxResults     = 20
	defaultMaxTools       = 1000
	defaultMaxSchemaBytes = 256 << 10
	defaultMaxResources   = 1000
	defaultMaxReadBytes   = 256 << 10
	maxToolNameLength     = 64
)

// TransportFactory creates a fresh MCP transport. MCP transports are
// single-use, so the factory may be called again after a failed connection.
type TransportFactory func(context.Context) (sdkmcp.Transport, error)

// Server configures one progressively disclosed MCP namespace.
type Server struct {
	// Name is the namespace's stable, user-facing identifier.
	Name string
	// Description tells the model when this namespace is useful. It should be
	// application-authored rather than copied from an untrusted remote server.
	Description string
	// OAuthSaved reports whether Kit currently has managed credentials. It must
	// never return credential contents.
	OAuthSaved func(context.Context) (bool, error)
	// Transport creates a fresh transport when the namespace is first used.
	// Configure HTTP authentication, including an OAuthHandler, here.
	Transport TransportFactory
	// Logout clears Kit-owned credentials for this namespace. It is nil when
	// authentication is unmanaged or logout is unsupported.
	Logout func(context.Context) error
	// Filter optionally limits the remote tools visible and callable through
	// this namespace.
	Filter func(*sdkmcp.Tool) bool
	// ExecutionMode controls concurrent calls to this namespace proxy.
	ExecutionMode droids.ExecutionMode
	// MaxResults limits list/search output. Defaults to 20.
	MaxResults int
	// MaxTools bounds discovered tools retained for this namespace. Defaults to 1000.
	MaxTools int
	// MaxSchemaBytes bounds a schema returned by describe. Defaults to 256 KiB.
	MaxSchemaBytes int
	// MaxResources bounds the resources and templates listed. Defaults to 1000.
	MaxResources int
	// MaxReadBytes bounds the text a read returns. Defaults to 256 KiB.
	MaxReadBytes int
}

// Manager owns lazy MCP connections and exposes one droids tool per server.
type Manager struct {
	mu         sync.Mutex
	closed     bool
	namespaces []*namespace
	owner      droids.ConversationID
	asker      Asker
	// updatesOwner is the conversation whose calls may subscribe, and
	// updates receives what its subscriptions report.
	updatesOwner droids.ConversationID
	updates      ResourceUpdates
	// deliveries counts receivers of updates running, which Close waits for.
	deliveries sync.WaitGroup
	// closeDone is closed once Close has finished; closeErr, written before
	// that, is its result.
	closeDone chan struct{}
	closeErr  error
}

type namespace struct {
	config   Server
	toolName string
	manager  *Manager

	mu              sync.Mutex
	state           string
	lastError       string
	connectMu       sync.Mutex
	listMu          sync.Mutex
	closed          bool
	lifetime        context.Context
	cancel          context.CancelFunc
	session         *sdkmcp.ClientSession
	tools           map[string]*sdkmcp.Tool
	toolGeneration  uint64
	cacheGeneration uint64
	// toolsStale is when the cached tools expire; zero means they last
	// until the server says they changed.
	toolsStale time.Time
	// calls are the remote tool calls in flight, by registration number, so
	// that an elicitation a server sends outside any call's request can be
	// attributed to the only call that could have caused it.
	calls    map[uint64]caller
	nextCall uint64
	// progress routes progress notifications by token to the calls they
	// belong to.
	progress     map[string]*progressSink
	nextProgress uint64
	// now reads the clock for progress throttling; nil means time.Now.
	now func() time.Time
	// subscribeMu serializes changes to the server's subscriptions.
	subscribeMu sync.Mutex
	// subscriptions are the resource URIs the model subscribed to. They
	// outlive a connection and are renewed on the next one.
	subscriptions map[string]struct{}
	// pendingUpdates collects resource updates until they are handed over.
	pendingUpdates *updateBatch
	// updateDelay is how long updates are collected; zero means
	// defaultUpdateDelay.
	updateDelay time.Duration
	// renewTimer renews the subscriptions while there are any on a
	// 2026-07-28 session; renewEvery is its period, zero meaning
	// defaultRenewEvery. renewals counts renewals running, which close
	// waits for.
	renewTimer *time.Timer
	renewEvery time.Duration
	renewals   sync.WaitGroup
}

// NewManager validates servers without connecting to them.
func NewManager(servers ...Server) (*Manager, error) {
	m := &Manager{}
	seenServers := make(map[string]struct{}, len(servers))
	seenTools := make(map[string]string, len(servers))

	for _, server := range servers {
		server.Name = strings.TrimSpace(server.Name)
		if server.Name == "" {
			return nil, fmt.Errorf("droids/mcp: server name is required")
		}
		if server.Transport == nil {
			return nil, fmt.Errorf("droids/mcp: server %q requires a transport factory", server.Name)
		}
		if _, exists := seenServers[server.Name]; exists {
			return nil, fmt.Errorf("droids/mcp: duplicate server name %q", server.Name)
		}
		seenServers[server.Name] = struct{}{}

		toolName, err := namespaceToolName(server.Name)
		if err != nil {
			return nil, err
		}
		if previous, exists := seenTools[toolName]; exists {
			return nil, fmt.Errorf("droids/mcp: server names %q and %q both map to tool %q", previous, server.Name, toolName)
		}
		seenTools[toolName] = server.Name
		if server.MaxResults <= 0 {
			server.MaxResults = defaultMaxResults
		}
		if server.MaxTools <= 0 {
			server.MaxTools = defaultMaxTools
		}
		if server.MaxSchemaBytes <= 0 {
			server.MaxSchemaBytes = defaultMaxSchemaBytes
		}
		if server.MaxResources <= 0 {
			server.MaxResources = defaultMaxResources
		}
		if server.MaxReadBytes <= 0 {
			server.MaxReadBytes = defaultMaxReadBytes
		}
		lifetime, cancel := context.WithCancel(context.Background())
		m.namespaces = append(m.namespaces, &namespace{
			config:         server,
			toolName:       toolName,
			manager:        m,
			state:          "configured",
			lifetime:       lifetime,
			cancel:         cancel,
			toolGeneration: 1,
		})
	}
	return m, nil
}

// Status is the safe runtime state of one configured namespace.
type Status struct {
	Name       string
	State      string
	ToolCount  int
	OAuthSaved bool
	LastError  string
}

// Statuses returns a point-in-time status snapshot without exposing transport
// configuration or credentials.
func (m *Manager) Statuses(ctx context.Context) []Status {
	m.mu.Lock()
	namespaces := append([]*namespace(nil), m.namespaces...)
	m.mu.Unlock()
	out := make([]Status, 0, len(namespaces))
	for _, ns := range namespaces {
		ns.mu.Lock()
		status := Status{Name: ns.config.Name, State: ns.state, ToolCount: len(ns.tools), LastError: ns.lastError}
		saved := ns.config.OAuthSaved
		ns.mu.Unlock()
		if saved != nil {
			status.OAuthSaved, _ = saved(ctx)
		}
		out = append(out, status)
	}
	return out
}

func (ns *namespace) setStatus(state string, err error) {
	ns.mu.Lock()
	ns.state = state
	if err == nil {
		ns.lastError = ""
	} else {
		ns.lastError = err.Error()
	}
	ns.mu.Unlock()
}

// Tools returns one local proxy tool per configured MCP server. It performs no
// network I/O; each namespace connects when the proxy is first executed.
func (m *Manager) Tools() []droids.AnyTool {
	m.mu.Lock()
	defer m.mu.Unlock()

	out := make([]droids.AnyTool, 0, len(m.namespaces))
	for _, ns := range m.namespaces {
		ns := ns
		out = append(out, droids.MustTool(droids.Tool[namespaceRequest]{
			Name:        ns.toolName,
			Description: namespaceDescription(ns.config),
			Parameters:  namespaceSchema(ns.config.Logout != nil),
			Mode:        ns.config.ExecutionMode,
			Execute: func(ctx context.Context, call droids.ToolContext, request namespaceRequest, update droids.ToolUpdate) (droids.ToolResult, error) {
				done := make(chan struct{})
				defer close(done)
				return ns.execute(m.callContext(ctx, call, update, done), request)
			},
		}))
	}
	return out
}

// Logout closes one namespace's active session and clears its saved credentials.
// The namespace remains available and will authorize again on its next use.
func (m *Manager) Logout(ctx context.Context, name string) error {
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return errors.New("droids/mcp: manager is closed")
	}
	var selected *namespace
	for _, ns := range m.namespaces {
		if ns.config.Name == name {
			selected = ns
			break
		}
	}
	m.mu.Unlock()
	if selected == nil {
		return fmt.Errorf("droids/mcp: unknown namespace %q", name)
	}
	if selected.config.Logout == nil {
		return fmt.Errorf("droids/mcp: namespace %q does not use managed authentication", name)
	}
	return selected.logout(ctx)
}

// Close closes all connected MCP sessions. It is safe to call more than once
// and concurrently; every call returns once the first has finished, with its
// result.
func (m *Manager) Close() error {
	m.mu.Lock()
	if m.closed {
		done := m.closeDone
		m.mu.Unlock()
		<-done
		return m.closeErr
	}
	m.closed = true
	m.closeDone = make(chan struct{})
	namespaces := append([]*namespace(nil), m.namespaces...)
	m.mu.Unlock()
	m.closeErr = m.closeNamespaces(namespaces)
	close(m.closeDone)
	return m.closeErr
}

func (m *Manager) closeNamespaces(namespaces []*namespace) error {

	// Namespaces own independent transports. Close them concurrently so one
	// unresponsive server cannot consume the runtime's entire shutdown budget
	// before the remaining connections even begin teardown.
	errs := make([]error, len(namespaces))
	var closing sync.WaitGroup
	closing.Add(len(namespaces))
	for index, ns := range namespaces {
		index, ns := index, ns
		go func() {
			defer closing.Done()
			if err := ns.close(); err != nil {
				errs[index] = fmt.Errorf("%s: %w", ns.config.Name, err)
			}
		}()
	}
	closing.Wait()
	// No receiver starts once closed is set; wait for those already running.
	m.deliveries.Wait()
	return errors.Join(errs...)
}

// ErrAuthenticationChanged asks the manager to discard a session whose saved
// credential generation changed concurrently.
var ErrAuthenticationChanged = errors.New("MCP authentication generation changed")

type progressContextKey struct{}
type authorizationContextKey struct{}

// PublishAuthorizationProgress marks the active namespace as authorizing and
// emits the user-facing progress message when an interactive call owns it.
func PublishAuthorizationProgress(ctx context.Context, message string) bool {
	if mark, ok := ctx.Value(authorizationContextKey{}).(func()); ok && mark != nil {
		mark()
	}
	return PublishProgress(ctx, message)
}

// PublishProgress emits transport-owned progress through the active namespace
// tool call. It returns false when no interactive call owns the context.
func PublishProgress(ctx context.Context, message string) bool {
	update, ok := progressIn(ctx)
	if !ok || message == "" {
		return false
	}
	update(droids.ToolResultDelta{Content: []droids.ResultContent{droids.TextContent{Text: message}}})
	return true
}

type namespaceRequest struct {
	Action    string         `json:"action"`
	Query     string         `json:"query,omitempty"`
	Tool      string         `json:"tool,omitempty"`
	Arguments map[string]any `json:"arguments,omitempty"`
	URI       string         `json:"uri,omitempty"`
}

func namespaceSchema(managedAuth bool) map[string]any {
	actions := []string{"list", "search", "describe", "call", "resources", "read", "subscribe", "unsubscribe"}
	actionDescription := "List tools, search tools, inspect one tool's schema, call one tool, list resources, read one resource, or subscribe to or unsubscribe from one."
	if managedAuth {
		actions = append(actions, "logout")
		actionDescription = "List tools, search tools, inspect or call one tool, list, read, subscribe to or unsubscribe from resources, or clear this namespace's managed login."
	}
	return map[string]any{
		"type":                 "object",
		"additionalProperties": false,
		"properties": map[string]any{
			"action": map[string]any{
				"type":        "string",
				"enum":        actions,
				"description": actionDescription,
			},
			"query": map[string]any{
				"type":        "string",
				"description": "Search query. Required when action is search; narrows resources.",
			},
			"tool": map[string]any{
				"type":        "string",
				"description": "Remote tool name. Required for describe and call.",
			},
			"arguments": map[string]any{
				"type":                 "object",
				"description":          "Remote tool arguments. Used when action is call.",
				"additionalProperties": true,
			},
			"uri": map[string]any{
				"type":        "string",
				"description": "Resource URI. Required when action is read, subscribe or unsubscribe.",
			},
		},
		"required": []string{"action"},
	}
}

func namespaceDescription(server Server) string {
	description := fmt.Sprintf("Explore and call tools in the %s MCP namespace.", server.Name)
	if strings.TrimSpace(server.Description) != "" {
		description += " " + strings.TrimSpace(server.Description) + "."
	}
	actions := " Use list or search to discover tools, describe to inspect a tool's input schema, and call to run it. Use resources to list the server's resources, read to read one by URI, and subscribe to be told when one changes."
	if server.Logout != nil {
		actions = " Use list or search to discover tools, describe to inspect a tool's input schema, call to run it, and logout to clear managed authentication. Use resources to list the server's resources, read to read one by URI, and subscribe to be told when one changes."
	}
	return description + actions
}

func namespaceToolName(name string) (string, error) {
	var b strings.Builder
	underscore := false
	for _, r := range strings.ToLower(name) {
		if r <= 127 && ((r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_' || r == '-') {
			b.WriteRune(r)
			underscore = false
			continue
		}
		if !underscore {
			b.WriteByte('_')
			underscore = true
		}
	}
	toolName := strings.Trim(b.String(), "_-")
	if toolName == "" {
		return "", fmt.Errorf("droids/mcp: server name %q has no usable tool-name characters", name)
	}
	if droids.ReservedToolName(toolName) {
		return "", fmt.Errorf("droids/mcp: server name %q produces reserved tool prefix in %q", name, toolName)
	}
	if len(toolName) > maxToolNameLength {
		return "", fmt.Errorf("droids/mcp: server name %q produces tool name longer than %d characters", name, maxToolNameLength)
	}
	return toolName, nil
}

// noteFailure records err as the namespace's error when an operation failed
// because the namespace could not connect.
func (ns *namespace) noteFailure(err error) {
	if err == nil {
		return
	}
	ns.mu.Lock()
	connectionFailed := ns.session == nil && (ns.state == "connecting" || ns.state == "authorizing" || ns.state == "connected")
	ns.mu.Unlock()
	if connectionFailed {
		ns.setStatus("error", err)
	}
}

func (ns *namespace) execute(ctx context.Context, req namespaceRequest) (result droids.ToolResult, resultErr error) {
	defer func() { ns.noteFailure(resultErr) }()
	if req.Action == "logout" {
		if ns.config.Logout == nil {
			return droids.ToolResult{}, fmt.Errorf("MCP namespace %q does not use managed authentication", ns.config.Name)
		}
		if err := ns.logout(ctx); err != nil {
			return droids.ToolResult{}, err
		}
		ns.setStatus("configured", nil)
		return droids.ToolText(fmt.Sprintf("Logged out of the %s MCP namespace.", ns.config.Name)), nil
	}
	ctx, cancel := ns.operationContext(ctx)
	defer cancel()
	switch req.Action {
	case "list":
		return ns.list(ctx)
	case "search":
		if strings.TrimSpace(req.Query) == "" {
			return droids.ToolResult{}, fmt.Errorf("query is required when action is search")
		}
		return ns.search(ctx, req.Query)
	case "describe":
		if strings.TrimSpace(req.Tool) == "" {
			return droids.ToolResult{}, fmt.Errorf("tool is required when action is describe")
		}
		return ns.describe(ctx, req.Tool)
	case "call":
		if strings.TrimSpace(req.Tool) == "" {
			return droids.ToolResult{}, fmt.Errorf("tool is required when action is call")
		}
		return ns.call(ctx, req.Tool, req.Arguments)
	case "resources":
		return ns.resources(ctx, req.Query)
	case "read":
		if strings.TrimSpace(req.URI) == "" {
			return droids.ToolResult{}, fmt.Errorf("uri is required when action is read")
		}
		return ns.read(ctx, req.URI)
	case "subscribe":
		return ns.subscribe(ctx, req.URI)
	case "unsubscribe":
		return ns.unsubscribe(ctx, req.URI)
	default:
		return droids.ToolResult{}, fmt.Errorf("unknown action %q; use list, search, describe, call, resources, read, subscribe, unsubscribe, or logout", req.Action)
	}
}

func (ns *namespace) connect(ctx context.Context) (*sdkmcp.ClientSession, error) {
	ns.connectMu.Lock()
	defer ns.connectMu.Unlock()

	ns.mu.Lock()
	if ns.closed {
		ns.mu.Unlock()
		return nil, fmt.Errorf("MCP namespace %q is closed", ns.config.Name)
	}
	if ns.session != nil {
		session := ns.session
		ns.mu.Unlock()
		return session, nil
	}
	ns.mu.Unlock()

	ns.setStatus("connecting", nil)
	ctx = context.WithValue(ctx, authorizationContextKey{}, func() { ns.setStatus("authorizing", nil) })
	ctx, made := connectingContext(ctx)
	defer made()
	transport, err := ns.config.Transport(ctx)
	if err != nil {
		return nil, fmt.Errorf("create transport for MCP namespace %q: %w", ns.config.Name, err)
	}
	if transport == nil {
		return nil, fmt.Errorf("create transport for MCP namespace %q: factory returned nil", ns.config.Name)
	}

	options := &sdkmcp.ClientOptions{
		// Declare no roots or sampling. Elicitation is declared below only
		// when someone can be asked.
		Capabilities: &sdkmcp.ClientCapabilities{},
		ToolListChangedHandler: func(context.Context, *sdkmcp.ToolListChangedRequest) {
			ns.mu.Lock()
			ns.toolGeneration++
			ns.mu.Unlock()
		},
		// Declaring it asks a 2026-07-28 server for resource list changes,
		// which keeps go-sdk's resource caches fresh.
		ResourceListChangedHandler:  func(context.Context, *sdkmcp.ResourceListChangedRequest) {},
		ResourceUpdatedHandler:      ns.receiveResourceUpdate,
		ProgressNotificationHandler: ns.receiveProgress,
	}
	if ns.manager != nil && ns.manager.canAsk() {
		options.Capabilities.Elicitation = &sdkmcp.ElicitationCapabilities{Form: &sdkmcp.FormElicitationCapabilities{}}
		options.ElicitationHandler = ns.elicit
	}
	client := sdkmcp.NewClient(&sdkmcp.Implementation{Name: "droids-mcp-" + ns.config.Name, Version: "0.1.0"}, options)
	session, err := client.Connect(ctx, transport, nil)
	if err != nil {
		return nil, fmt.Errorf("connect MCP namespace %q: %w", ns.config.Name, err)
	}
	// Requests the server sends from now on are handled in a context with
	// this call's values, but don't come from it.
	made()

	ns.mu.Lock()
	if ns.closed {
		ns.mu.Unlock()
		_ = session.Close()
		return nil, fmt.Errorf("MCP namespace %q is closed", ns.config.Name)
	}
	ns.session = session
	ns.state = "connected"
	ns.lastError = ""
	ns.mu.Unlock()
	go func() {
		waitErr := session.Wait()
		if ns.invalidateSession(session) {
			if waitErr == nil {
				waitErr = errors.New("MCP connection closed")
			}
			ns.setStatus("error", waitErr)
		}
	}()
	ns.resubscribe(session)
	return session, nil
}

func (ns *namespace) loadTools(ctx context.Context) (map[string]*sdkmcp.Tool, error) {
	session, err := ns.connect(ctx)
	if err != nil {
		return nil, err
	}

	ns.listMu.Lock()
	defer ns.listMu.Unlock()
	ns.mu.Lock()
	if ns.closed {
		ns.mu.Unlock()
		return nil, fmt.Errorf("MCP namespace %q is closed", ns.config.Name)
	}
	now := ns.clock()
	if ns.tools != nil && ns.cacheGeneration == ns.toolGeneration && (ns.toolsStale.IsZero() || now.Before(ns.toolsStale)) {
		tools := copyTools(ns.tools)
		ns.mu.Unlock()
		return tools, nil
	}
	generation := ns.toolGeneration
	ns.mu.Unlock()

	tools := make(map[string]*sdkmcp.Tool)
	// Only 2026-07-28 and later results say how long they stay fresh. Older
	// servers' lists last until they say they changed.
	freshness := time.Duration(-1)
	err = eachPage("tools", func(cursor string) (string, error) {
		result, err := session.ListTools(ctx, &sdkmcp.ListToolsParams{Cursor: cursor})
		if err != nil {
			return "", err
		}
		if declaresFreshness(session) {
			ttl := time.Duration(max(result.TTLMs, 0)) * time.Millisecond
			if freshness < 0 || ttl < freshness {
				freshness = ttl
			}
		}
		for _, tool := range result.Tools {
			if tool == nil || (ns.config.Filter != nil && !ns.config.Filter(tool)) {
				continue
			}
			if strings.TrimSpace(tool.Name) == "" || strings.IndexFunc(tool.Name, unicode.IsControl) >= 0 {
				return "", fmt.Errorf("MCP namespace %q returned an invalid tool name", ns.config.Name)
			}
			if _, exists := tools[tool.Name]; exists {
				return "", fmt.Errorf("MCP namespace %q returned duplicate tool %q", ns.config.Name, tool.Name)
			}
			if len(tools) >= ns.config.MaxTools {
				return "", fmt.Errorf("MCP namespace %q exceeds the %d tool discovery limit", ns.config.Name, ns.config.MaxTools)
			}
			tools[tool.Name] = tool
		}
		return result.NextCursor, nil
	})
	if err != nil {
		return nil, ns.listFailure("tools", session, err)
	}
	ns.mu.Lock()
	if ns.closed {
		ns.mu.Unlock()
		return nil, fmt.Errorf("MCP namespace %q is closed", ns.config.Name)
	}
	if ns.toolGeneration == generation {
		ns.tools = tools
		ns.cacheGeneration = generation
		ns.toolsStale = time.Time{}
		if freshness >= 0 {
			ns.toolsStale = now.Add(freshness)
		}
		ns.state = "connected"
		ns.lastError = ""
	}
	ns.mu.Unlock()
	return copyTools(tools), nil
}

func copyTools(in map[string]*sdkmcp.Tool) map[string]*sdkmcp.Tool {
	out := make(map[string]*sdkmcp.Tool, len(in))
	for name, tool := range in {
		out[name] = tool
	}
	return out
}

func sortedTools(tools map[string]*sdkmcp.Tool) []*sdkmcp.Tool {
	out := make([]*sdkmcp.Tool, 0, len(tools))
	for _, tool := range tools {
		out = append(out, tool)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func (ns *namespace) list(ctx context.Context) (droids.ToolResult, error) {
	tools, err := ns.loadTools(ctx)
	if err != nil {
		return droids.ToolResult{}, err
	}
	all := sortedTools(tools)
	shown := all
	if len(shown) > ns.config.MaxResults {
		shown = shown[:ns.config.MaxResults]
	}

	lines := []string{fmt.Sprintf("%s MCP namespace: %d tool(s)", ns.config.Name, len(all)), ""}
	for _, tool := range shown {
		lines = append(lines, formatToolSummary(tool))
	}
	if len(shown) < len(all) {
		lines = append(lines, "", fmt.Sprintf("Showing %d of %d tools. Use search to narrow the list.", len(shown), len(all)))
	}
	return discoveryResult(ns.config.Name, "list", "", strings.Join(lines, "\n"), len(shown)), nil
}

func (ns *namespace) search(ctx context.Context, query string) (droids.ToolResult, error) {
	tools, err := ns.loadTools(ctx)
	if err != nil {
		return droids.ToolResult{}, err
	}
	query = strings.ToLower(strings.TrimSpace(query))
	var matches []*sdkmcp.Tool
	for _, tool := range tools {
		haystack := strings.ToLower(tool.Name + " " + tool.Description)
		if strings.Contains(haystack, query) {
			matches = append(matches, tool)
		}
	}
	sort.Slice(matches, func(i, j int) bool { return matches[i].Name < matches[j].Name })
	if len(matches) > ns.config.MaxResults {
		matches = matches[:ns.config.MaxResults]
	}
	if len(matches) == 0 {
		return discoveryResult(ns.config.Name, "search", "", fmt.Sprintf("No tools in %s matched %q.", ns.config.Name, query), 0), nil
	}
	lines := []string{fmt.Sprintf("Tools in %s matching %q:", ns.config.Name, query), ""}
	for _, tool := range matches {
		lines = append(lines, formatToolSummary(tool))
	}
	return discoveryResult(ns.config.Name, "search", "", strings.Join(lines, "\n"), len(matches)), nil
}

func (ns *namespace) describe(ctx context.Context, name string) (droids.ToolResult, error) {
	tools, err := ns.loadTools(ctx)
	if err != nil {
		return droids.ToolResult{}, err
	}
	tool, ok := tools[name]
	if !ok {
		return droids.ToolResult{}, fmt.Errorf("tool %q was not found in MCP namespace %q", name, ns.config.Name)
	}
	input, err := json.MarshalIndent(tool.InputSchema, "", "  ")
	if err != nil {
		return droids.ToolResult{}, fmt.Errorf("encode input schema for %s.%s: %w", ns.config.Name, name, err)
	}
	if len(input) > ns.config.MaxSchemaBytes {
		return droids.ToolResult{}, fmt.Errorf("input schema for %s.%s exceeds the %d byte limit", ns.config.Name, name, ns.config.MaxSchemaBytes)
	}
	lines := []string{name}
	if tool.Description != "" {
		lines = append(lines, cleanMetadata(tool.Description, 2000))
	}
	readOnly := "Read-only: no"
	if readOnlyTool(tool) {
		readOnly = "Read-only: yes"
	}
	lines = append(lines, "", readOnly, "", "Input schema:", string(input))
	if tool.OutputSchema != nil {
		output, err := json.MarshalIndent(tool.OutputSchema, "", "  ")
		if err != nil {
			return droids.ToolResult{}, fmt.Errorf("encode output schema for %s.%s: %w", ns.config.Name, name, err)
		}
		if len(output) > ns.config.MaxSchemaBytes {
			return droids.ToolResult{}, fmt.Errorf("output schema for %s.%s exceeds the %d byte limit", ns.config.Name, name, ns.config.MaxSchemaBytes)
		}
		lines = append(lines, "", "Output schema:", string(output))
	}
	return discoveryResult(ns.config.Name, "describe", name, strings.Join(lines, "\n"), 1), nil
}

func (ns *namespace) call(ctx context.Context, name string, arguments map[string]any) (droids.ToolResult, error) {
	if len(arguments) == 0 {
		tools, err := ns.loadTools(ctx)
		if err != nil {
			return droids.ToolResult{}, err
		}
		if required := requiredArguments(tools[name]); len(required) > 0 {
			return droids.ToolResult{}, fmt.Errorf("%s.%s requires the arguments %s, but the call has none. Pass them in the arguments field: {\"action\": \"call\", \"tool\": %q, \"arguments\": {%q: ...}}",
				ns.config.Name, name, strings.Join(required, ", "), name, required[0])
		}
	}
	result, notes, err := ns.callRemote(ctx, name, arguments)
	if err != nil {
		return droids.ToolResult{}, err
	}
	converted, err := convertCallResult(ns.config.Name, name, result)
	if err != nil {
		return droids.ToolResult{}, err
	}
	for _, note := range notes {
		converted.Content = append(converted.Content, droids.TextContent{Text: note})
	}
	return converted, nil
}

// callRemote calls one remote tool and returns its result as the server
// sent it, with the notes its result should end with.
func (ns *namespace) callRemote(ctx context.Context, name string, arguments map[string]any) (*sdkmcp.CallToolResult, []string, error) {
	tools, err := ns.loadTools(ctx)
	if err != nil {
		return nil, nil, err
	}
	if _, ok := tools[name]; !ok {
		return nil, nil, fmt.Errorf("tool %q was not found in MCP namespace %q", name, ns.config.Name)
	}
	session, err := ns.connect(ctx)
	if err != nil {
		return nil, nil, err
	}
	if arguments == nil {
		arguments = map[string]any{}
	}
	finish := ns.trackCall(ctx)
	defer finish()
	params := &sdkmcp.CallToolParams{Name: name, Arguments: arguments}
	token, untrack := ns.trackProgress(ctx)
	defer untrack()
	if token != "" {
		params.SetProgressToken(token)
	}
	result, err := session.CallTool(ctx, params)
	if err != nil {
		if isConnectionError(err) && ns.invalidateSession(session) && errors.Is(err, ErrAuthenticationChanged) {
			_ = closeSessionBounded(context.Background(), session)
		}
		return nil, nil, fmt.Errorf("call MCP tool %s.%s: %w", ns.config.Name, name, err)
	}
	if result == nil {
		return nil, nil, fmt.Errorf("MCP tool %s.%s returned no result", ns.config.Name, name)
	}
	return result, finish(), nil
}

func (ns *namespace) logout(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	// Cancel a connection in progress first, which may be waiting minutes
	// for its user to authorize, so logout need not wait for it.
	ns.mu.Lock()
	ns.cancel()
	ns.mu.Unlock()
	ns.connectMu.Lock()
	defer ns.connectMu.Unlock()
	ns.mu.Lock()
	if ns.closed {
		ns.mu.Unlock()
		return fmt.Errorf("MCP namespace %q is closed", ns.config.Name)
	}
	// Cancel operations from the old credential generation, then install a new
	// lifetime so the namespace remains usable after logout.
	ns.cancel()
	ns.lifetime, ns.cancel = context.WithCancel(context.Background())
	session := ns.session
	ns.session = nil
	ns.tools = nil
	ns.toolGeneration++
	ns.dropSubscriptionsLocked()
	ns.mu.Unlock()
	// With no subscriptions or session left, no renewal starts. One running
	// finishes before the session it renews on closes.
	ns.renewals.Wait()

	// Tombstone credentials before waiting for graceful session close. An
	// independent in-flight refresh then fails its generation check instead of
	// resurrecting the logged-out credential.
	logoutErr := ns.config.Logout(ctx)
	var closeErr error
	if session != nil {
		closeErr = closeSessionBounded(ctx, session)
		if closeErr != nil {
			closeErr = fmt.Errorf("close MCP namespace %q during logout: %w", ns.config.Name, closeErr)
		}
	}
	return errors.Join(logoutErr, closeErr)
}

func (ns *namespace) close() error {
	ns.mu.Lock()
	if ns.closed {
		ns.mu.Unlock()
		return nil
	}
	ns.closed = true
	ns.cancel()
	ns.dropSubscriptionsLocked()
	ns.mu.Unlock()
	// No renewal starts once closed is set. One running finishes before the
	// session it renews on closes.
	ns.renewals.Wait()

	// Wait for a connection handshake to observe cancellation before taking
	// ownership of the final session. All tool operations derive from lifetime,
	// so ClientSession.Close does not wait on uncancelled calls.
	ns.connectMu.Lock()
	defer ns.connectMu.Unlock()
	ns.mu.Lock()
	session := ns.session
	ns.session = nil
	ns.tools = nil
	ns.mu.Unlock()
	if session != nil {
		return session.Close()
	}
	return nil
}

func (ns *namespace) operationContext(parent context.Context) (context.Context, context.CancelFunc) {
	if parent == nil {
		parent = context.Background()
	}
	ns.mu.Lock()
	lifetime := ns.lifetime
	ns.mu.Unlock()
	ctx, cancel := context.WithCancel(parent)
	stop := context.AfterFunc(lifetime, cancel)
	return ctx, func() {
		stop()
		cancel()
	}
}

func isConnectionError(err error) bool {
	return errors.Is(err, sdkmcp.ErrConnectionClosed) || errors.Is(err, sdkmcp.ErrSessionMissing) || errors.Is(err, ErrAuthenticationChanged)
}

func (ns *namespace) invalidateSession(session *sdkmcp.ClientSession) bool {
	ns.mu.Lock()
	defer ns.mu.Unlock()
	if ns.session != session {
		return false
	}
	ns.session = nil
	ns.tools = nil
	ns.toolGeneration++
	return true
}

func closeSessionBounded(ctx context.Context, session *sdkmcp.ClientSession) error {
	if session == nil {
		return nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if _, bounded := ctx.Deadline(); !bounded {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
	}
	settled := make(chan error, 1)
	go func() { settled <- session.Close() }()
	select {
	case err := <-settled:
		return err
	case <-ctx.Done():
		return ctx.Err()
	}
}

func formatToolSummary(tool *sdkmcp.Tool) string {
	if strings.TrimSpace(tool.Description) == "" {
		return "- " + tool.Name
	}
	return fmt.Sprintf("- %s — %s", tool.Name, cleanMetadata(tool.Description, 200))
}

func cleanMetadata(text string, maxRunes int) string {
	text = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, text)
	text = strings.Join(strings.Fields(text), " ")
	runes := []rune(text)
	if len(runes) > maxRunes {
		return string(runes[:maxRunes-3]) + "..."
	}
	return text
}

// DiscoveryDetails is persisted with namespace discovery results for UI and
// observability without adding metadata to the model-visible text.
type DiscoveryDetails struct {
	Namespace string
	Action    string
	Tool      string
	URI       string `json:",omitempty"`
	Count     int
}

func discoveryResult(namespace, action, tool, text string, count int) droids.ToolResult {
	details, _ := droids.EncodeDetails(DiscoveryDetails{Namespace: namespace, Action: action, Tool: tool, Count: count})
	return droids.ToolResult{
		Content: []droids.ResultContent{droids.TextContent{Text: text}},
		Details: details,
	}
}

// requiredArguments returns the properties tool's input schema requires.
func requiredArguments(tool *sdkmcp.Tool) []string {
	if tool == nil || tool.InputSchema == nil {
		return nil
	}
	encoded, err := json.Marshal(tool.InputSchema)
	if err != nil {
		return nil
	}
	var schema struct {
		Required []string `json:"required"`
	}
	if json.Unmarshal(encoded, &schema) != nil {
		return nil
	}
	return schema.Required
}
