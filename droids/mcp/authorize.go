package mcp

import (
	"context"
	"errors"
	"slices"
	"sync"
	"sync/atomic"

	"github.com/akonwi/kit/droids"
)

// AuthorizationRequest asks the user to authorize an MCP server in a browser.
type AuthorizationRequest struct {
	// Server is the namespace's name.
	Server string
	// URL is the authorization page to open.
	URL string
	// RedirectURI is where the authorization server sends the browser after
	// approval.
	RedirectURI string
}

// Asker asks the person who owns a namespace tool call a question on that
// call and waits for its settlement. The manager asks through it to
// authorize a server and to answer a server's elicitations. An application
// validates the questions it is asked as it sees fit.
type Asker func(ctx context.Context, call droids.ToolContext, question droids.Question) (droids.Settlement, error)

// ErrNoAsker reports a question that no person can be asked: one asked
// outside a running namespace tool call, from a conversation other than the
// asker's owner, or by a manager with no asker.
var ErrNoAsker = errors.New("no user can be asked here")

// ErrAuthorizationDeclined reports that the person did not authorize a
// server: they declined, steered the turn instead, or the question ended
// without an answer.
var ErrAuthorizationDeclined = errors.New("the user did not authorize the MCP server")

type callerContextKey struct{}

// caller is the namespace tool call running in a context.
type caller struct {
	call  droids.ToolContext
	owner droids.ConversationID
	asker Asker
	// done closes when the tool call returns. Work the call started may
	// outlive it, but can no longer ask its user.
	done <-chan struct{}
	// asking holds one token while a question of this call is being asked,
	// so the call's questions are asked one at a time.
	asking chan struct{}
	// notes collects what the call's result should say about questions
	// that couldn't be asked.
	notes *callNotes
	// waiting, when set, is told when the call starts and stops waiting for
	// its user's answer.
	waiting func(bool)
}

// maxCallNotes bounds the notes one call's result carries.
const maxCallNotes = 4

// callNotes are the distinct notes a call's result ends with.
type callNotes struct {
	mu    sync.Mutex
	notes []string
}

// add records note once, up to maxCallNotes.
func (n *callNotes) add(note string) {
	if n == nil {
		return
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	if len(n.notes) < maxCallNotes && !slices.Contains(n.notes, note) {
		n.notes = append(n.notes, note)
	}
}

// list returns the notes recorded so far.
func (n *callNotes) list() []string {
	if n == nil {
		return nil
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	return slices.Clone(n.notes)
}

// connectScopeKey marks the context a connection is made with. go-sdk keeps
// that context's values for the whole connection: every request the server
// sends later is handled in a context carrying them. The call that connected
// may ask its user and show progress while it connects, for example to sign
// in, but once the connection is made its values describe no request the
// server sends, so they are ignored from then on.
type connectScopeKey struct{}

// connectScope reports when the connection it marks has been made.
type connectScope struct{ made atomic.Bool }

// connectingContext marks ctx as making a connection. Calling the returned
// function ends the call's hold on the connection's context.
func connectingContext(ctx context.Context) (context.Context, func()) {
	scope := &connectScope{}
	return context.WithValue(ctx, connectScopeKey{}, scope), func() { scope.made.Store(true) }
}

// outlivesCall reports whether ctx belongs to a connection made by an
// earlier call rather than to a call itself.
func outlivesCall(ctx context.Context) bool {
	scope, ok := ctx.Value(connectScopeKey{}).(*connectScope)
	return ok && scope.made.Load()
}

// SetAsker sets how the manager's namespace tool calls ask their user. Only
// calls in the owner conversation may ask; other conversations borrowing the
// manager's tools cannot. Calls already running keep the asker they started
// with, and connections already made keep the capabilities they declared.
func (m *Manager) SetAsker(owner droids.ConversationID, asker Asker) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.owner, m.asker = owner, asker
}

// canAsk reports whether the manager has an asker, so that its connections
// may declare that they can ask their user.
func (m *Manager) canAsk() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.asker != nil
}

// callContext carries a namespace tool call's progress updates and its
// asker, bound to the call until done closes, to the namespace's transport.
func (m *Manager) callContext(ctx context.Context, call droids.ToolContext, update droids.ToolUpdate, done <-chan struct{}) context.Context {
	return withCaller(ctx, m.newCaller(call, done), update)
}

// newCaller makes the caller of a tool call that returns when done closes.
func (m *Manager) newCaller(call droids.ToolContext, done <-chan struct{}) caller {
	m.mu.Lock()
	owner, asker := m.owner, m.asker
	m.mu.Unlock()
	return caller{call: call, owner: owner, asker: asker, done: done, asking: make(chan struct{}, 1), notes: &callNotes{}}
}

// withCaller carries c and where its progress shows to the namespace's
// transport.
func withCaller(ctx context.Context, c caller, update droids.ToolUpdate) context.Context {
	ctx = context.WithValue(ctx, progressContextKey{}, update)
	return context.WithValue(ctx, callerContextKey{}, c)
}

// callerIn returns the namespace tool call running in ctx, if any, whether
// or not it can ask. A connection's context has none once it is made.
func callerIn(ctx context.Context) (caller, bool) {
	if outlivesCall(ctx) {
		return caller{}, false
	}
	c, ok := ctx.Value(callerContextKey{}).(caller)
	return c, ok
}

// progressIn returns where the call running in ctx shows progress, if
// anywhere.
func progressIn(ctx context.Context) (droids.ToolUpdate, bool) {
	if outlivesCall(ctx) {
		return nil, false
	}
	update, ok := ctx.Value(progressContextKey{}).(droids.ToolUpdate)
	return update, ok && update != nil
}

// canAsk reports whether the call can ask its user now.
func (c caller) canAsk() bool {
	if c.asker == nil || c.call.ConversationID != c.owner || c.call.TurnID == "" || c.call.ToolCallID == "" {
		return false
	}
	select {
	case <-c.done:
		return false
	default:
		return true
	}
}

// ask asks the call's user one question, after any question of the call
// being asked has settled. A question still waiting when the call returns
// is not asked.
func (c caller) ask(ctx context.Context, question droids.Question) (droids.Settlement, error) {
	if !c.canAsk() {
		return droids.Settlement{}, ErrNoAsker
	}
	select {
	case c.asking <- struct{}{}:
	case <-c.done:
		return droids.Settlement{}, ErrNoAsker
	case <-ctx.Done():
		return droids.Settlement{}, ctx.Err()
	}
	defer func() { <-c.asking }()
	// The call may have returned, or ctx ended, while this question waited.
	if !c.canAsk() {
		return droids.Settlement{}, ErrNoAsker
	}
	if err := ctx.Err(); err != nil {
		return droids.Settlement{}, err
	}
	if c.waiting != nil {
		c.waiting(true)
		defer c.waiting(false)
	}
	return c.asker(ctx, c.call, question)
}

func callerOf(ctx context.Context) (caller, bool) {
	c, ok := callerIn(ctx)
	if !ok || !c.canAsk() {
		return caller{}, false
	}
	return c, true
}

// CanAsk reports whether a question could be asked in ctx. A transport
// checks it before discarding credentials it cannot replace.
func CanAsk(ctx context.Context) bool {
	_, ok := callerOf(ctx)
	return ok
}

// Authorize asks the user who owns the namespace tool call running in ctx to
// authorize a server, marking the namespace as authorizing, and returns the
// answer: the URL the browser was redirected to, or what the page showed. A
// transport's OAuth handler calls it. It returns ErrNoAsker when no user can
// be asked, and ErrAuthorizationDeclined when the question ends without an
// answer.
func Authorize(ctx context.Context, request AuthorizationRequest) (string, error) {
	c, ok := callerOf(ctx)
	if !ok {
		return "", ErrNoAsker
	}
	PublishAuthorizationProgress(ctx, "Waiting for authorization of the "+request.Server+" MCP server")
	settlement, err := c.ask(ctx, droids.Question{
		Kind:        droids.QuestionAuthorize,
		Title:       "Authorize the " + request.Server + " MCP server",
		URL:         request.URL,
		RedirectURI: request.RedirectURI,
	})
	if err != nil {
		return "", err
	}
	if settlement.Status == droids.InteractionAnswered && settlement.Answer.Value != nil {
		return *settlement.Answer.Value, nil
	}
	if err := ctx.Err(); err != nil {
		return "", err
	}
	return "", ErrAuthorizationDeclined
}
