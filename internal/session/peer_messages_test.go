package session_test

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/codingtools"
	"github.com/akonwi/kit/internal/peer"
	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/skills"
	"github.com/akonwi/kit/internal/storage"
)

// testSessionMarker adds each test session's ID to its system prompt on a
// line of its own, so the shared provider can tell sessions apart.
const testSessionMarker = "\nTEST-SESSION "

type sessionTaggedBuilder struct {
	inner session.RuntimeBundleBuilder
	// hook, when set, runs before each build.
	hook *buildHook
}

type buildHook struct {
	mu  sync.Mutex
	run func(session.SessionRecord)
}

func (h *buildHook) set(run func(session.SessionRecord)) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.run = run
}

func (b sessionTaggedBuilder) Build(ctx context.Context, record session.SessionRecord, cwd codingtools.CWDProvider) (session.RuntimeBundle, error) {
	b.hook.mu.Lock()
	run := b.hook.run
	b.hook.mu.Unlock()
	if run != nil {
		run(record)
	}
	bundle, err := b.inner.Build(ctx, record, cwd)
	bundle.Prompt.Prompt += testSessionMarker + record.ID
	return bundle, err
}

// peerResponder answers one model call of one session. call counts that
// session's model calls from 1.
type peerResponder func(ctx context.Context, sessionID string, call int, request droids.Request) droids.AssistantMessage

type peerProviders struct {
	mu       sync.Mutex
	calls    map[string]int
	requests map[string][]droids.Request
	respond  peerResponder
}

func (p *peerProviders) ID() string             { return "test" }
func (p *peerProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *peerProviders) Model(id string) (droids.Model, bool) {
	return p.model(), id == "echo" || id == "test/echo"
}
func (p *peerProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, fmt.Errorf("unknown model %q", id)
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (*peerProviders) RefreshModels(context.Context) error { return nil }
func (*peerProviders) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}
func (*peerProviders) model() droids.Model {
	return droids.Model{ID: "echo", Provider: "test", API: droids.ModelAPIOpenAIResponses, ContextWindow: 128_000, MaxOutputTokens: 8_192}
}
func (p *peerProviders) Stream(ctx context.Context, _ droids.Model, request droids.Request) droids.Stream {
	sessionID := ""
	if at := strings.Index(request.SystemPrompt, testSessionMarker); at >= 0 {
		sessionID, _, _ = strings.Cut(request.SystemPrompt[at+len(testSessionMarker):], "\n")
	}
	p.mu.Lock()
	p.calls[sessionID]++
	call := p.calls[sessionID]
	p.requests[sessionID] = append(p.requests[sessionID], request)
	respond := p.respond
	p.mu.Unlock()
	message := text("done")
	if respond != nil {
		message = respond(ctx, sessionID, call, request)
	}
	if ctx.Err() != nil {
		message = droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonError, ErrorKind: droids.ProviderAuthentication, ErrorMessage: "canceled"}
	}
	return &authorityStream{message: message}
}

func (p *peerProviders) setResponder(respond peerResponder) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.respond = respond
}

func (p *peerProviders) sessionRequests(sessionID string) []droids.Request {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]droids.Request(nil), p.requests[sessionID]...)
}

func text(value string) droids.AssistantMessage {
	return droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonStop, Content: []droids.AssistantContent{droids.TextContent{Text: value}}}
}

// sendTo is a model call that sends a peer message.
func sendTo(callID, recipient, message, inReplyTo string) droids.AssistantMessage {
	arguments := map[string]string{"action": "send", "sessionId": recipient, "message": message}
	if inReplyTo != "" {
		arguments["inReplyTo"] = inReplyTo
	}
	raw, _ := json.Marshal(arguments)
	return droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonToolUse,
		Content: []droids.AssistantContent{droids.ToolCall{ID: droids.ToolCallID(callID), Name: "peer_session", Arguments: raw}}}
}

// peerMessageTexts returns the peer messages a model call read, each as the
// model read it.
func peerMessageTexts(request droids.Request) []string {
	var messages []string
	for _, message := range request.Messages {
		boundary, ok := message.(droids.ContextMessage)
		if !ok || boundary.Kind != peer.BoundaryKind {
			continue
		}
		var parts []string
		for _, content := range boundary.Content {
			if input, ok := content.(droids.TextInput); ok {
				parts = append(parts, input.Text)
			}
		}
		messages = append(messages, strings.Join(parts, "\n"))
	}
	return messages
}

// peerToolResult returns the peer_session result a model call read.
func peerToolResult(request droids.Request) (string, bool) {
	for _, message := range request.Messages {
		result, ok := message.(droids.ToolResultMessage)
		if !ok || result.ToolName != "peer_session" {
			continue
		}
		var parts []string
		for _, content := range result.Content {
			if value, ok := content.(droids.TextContent); ok {
				parts = append(parts, value.Text)
			}
		}
		return strings.Join(parts, ""), true
	}
	return "", false
}

type sentMessage struct {
	Action  string `json:"action"`
	Message struct {
		ID                 string `json:"id"`
		RecipientSessionID string `json:"recipientSessionId"`
		InReplyTo          string `json:"inReplyTo"`
		Delivery           string `json:"delivery"`
	} `json:"message"`
	Error string `json:"error"`
}

func decodeSent(t *testing.T, raw string) sentMessage {
	t.Helper()
	var sent sentMessage
	if err := json.Unmarshal([]byte(raw), &sent); err != nil {
		t.Fatalf("peer_session result %q: %v", raw, err)
	}
	return sent
}

type peerHarness struct {
	t         *testing.T
	root      string
	store     *storage.Store
	providers *peerProviders
	builds    buildHook
	manager   *session.Manager
}

func newPeerHarness(t *testing.T) *peerHarness {
	t.Helper()
	root := t.TempDir()
	store, err := storage.Open(t.Context(), filepath.Join(root, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	h := &peerHarness{t: t, root: root, store: store, providers: &peerProviders{calls: map[string]int{}, requests: map[string][]droids.Request{}}}
	h.open()
	return h
}

func (h *peerHarness) open() {
	h.t.Helper()
	registry, err := skills.NewRegistry()
	if err != nil {
		h.t.Fatal(err)
	}
	tools := &peer.ToolService{}
	builder, err := session.NewRuntimeBundleBuilder(session.RuntimeBundleOptions{Core: "system", Registry: registry, PeerToolFactory: tools})
	if err != nil {
		h.t.Fatal(err)
	}
	manager, err := session.NewManager(h.store, h.providers, sessionTaggedBuilder{inner: builder, hook: &h.builds}, session.WithDroidStoreDirectory(filepath.Join(h.root, "droids")))
	if err != nil {
		h.t.Fatal(err)
	}
	tools.Service = manager
	h.manager = manager
	h.t.Cleanup(manager.Close)
}

// restart shuts the manager down, which interrupts running turns, and opens
// a new one over the same stores, with no session loaded.
func (h *peerHarness) restart() {
	h.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := h.manager.Shutdown(ctx); err != nil {
		h.t.Fatal(err)
	}
	h.open()
}

func (h *peerHarness) create(name string) session.SessionRecord {
	h.t.Helper()
	record, err := h.manager.Create(h.t.Context(), session.CreateInput{CWD: h.t.TempDir(), Name: name, Model: "test/echo"})
	if err != nil {
		h.t.Fatal(err)
	}
	return record
}

// waitSettled waits until sessionID has made at least calls model calls and
// runs no turn.
func (h *peerHarness) waitSettled(sessionID string, calls int) {
	h.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		snapshot, err := h.manager.Snapshot(h.t.Context(), sessionID)
		if err != nil {
			h.t.Fatal(err)
		}
		if len(h.providers.sessionRequests(sessionID)) >= calls && snapshot.ActiveRunID == "" {
			return
		}
		if time.Now().After(deadline) {
			h.t.Fatalf("session %s made %d model calls (want %d), active run %q", sessionID, len(h.providers.sessionRequests(sessionID)), calls, snapshot.ActiveRunID)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func (h *peerHarness) peerRows(sessionID string) []session.TranscriptMessage {
	h.t.Helper()
	snapshot, err := h.manager.Snapshot(h.t.Context(), sessionID)
	if err != nil {
		h.t.Fatal(err)
	}
	var rows []session.TranscriptMessage
	for _, message := range snapshot.Messages {
		if message.Role == "context" && message.BoundaryKind == peer.BoundaryKind {
			rows = append(rows, message)
		}
	}
	return rows
}

func peerModelText(sender session.SessionRecord, id, body, inReplyTo string) string {
	heading := fmt.Sprintf("Message %s from session %q (%s)", id, sender.Name, sender.ID)
	if inReplyTo != "" {
		heading += ", in reply to " + inReplyTo
	}
	return "[peer_message from " + sender.ID + "]\n" + heading + ":\n" + body
}

func waitClosed(t *testing.T, ch <-chan struct{}, what string) {
	t.Helper()
	select {
	case <-ch:
	case <-time.After(10 * time.Second):
		t.Fatalf("timed out waiting for %s", what)
	}
}

func TestPeerMessageStartsATurnInAnIdleRecipient(t *testing.T) {
	h := newPeerHarness(t)
	coordinator, worker := h.create("Coordinator"), h.create("Worker")
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		if sessionID == coordinator.ID && call == 1 {
			return sendTo("call_send", worker.ID, "Run the tests.", "")
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), coordinator.ID, "Ask the worker to run the tests."); err != nil {
		t.Fatal(err)
	}
	raw, ok := peerToolResult(h.providers.sessionRequests(coordinator.ID)[1])
	if !ok {
		t.Fatal("the coordinator read no peer_session result")
	}
	sent := decodeSent(t, raw)
	want := fmt.Sprintf(`{"action":"send","message":{"id":"%s","recipientSessionId":"%s","delivery":"started"}}`, sent.Message.ID, worker.ID)
	if raw != want || !strings.HasPrefix(sent.Message.ID, peer.MessageIDPrefix) {
		t.Fatalf("send result = %s, want %s", raw, want)
	}

	h.waitSettled(worker.ID, 1)
	requests := h.providers.sessionRequests(worker.ID)
	if got, want := peerMessageTexts(requests[0]), []string{peerModelText(coordinator, sent.Message.ID, "Run the tests.", "")}; !equalStrings(got, want) {
		t.Fatalf("worker read %q, want %q", got, want)
	}
	rows := h.peerRows(worker.ID)
	if len(rows) != 1 || rows[0].BoundaryID != sent.Message.ID || rows[0].BoundarySource != coordinator.ID {
		t.Fatalf("worker peer rows = %+v", rows)
	}
	var details struct {
		Version         int    `json:"version"`
		MessageID       string `json:"messageId"`
		SenderSessionID string `json:"senderSessionId"`
		SenderName      string `json:"senderName"`
		Text            string `json:"text"`
	}
	if err := json.Unmarshal(rows[0].Details, &details); err != nil || details.Version != 1 || details.MessageID != sent.Message.ID ||
		details.SenderSessionID != coordinator.ID || details.SenderName != "Coordinator" || details.Text != "Run the tests." {
		t.Fatalf("details = %s (%v)", rows[0].Details, err)
	}
}

// Two busy sessions message each other: neither send waits for the other
// session, and each running turn reads the other's message before it ends.
func TestPeerMessagesBetweenTwoBusySessions(t *testing.T) {
	h := newPeerHarness(t)
	left, right := h.create("Left"), h.create("Right")
	// meet returns once both turns have reached m, or false if a turn's
	// model call is canceled first.
	type meeting struct {
		mu      sync.Mutex
		arrived int
		all     chan struct{}
	}
	started, sent := &meeting{all: make(chan struct{})}, &meeting{all: make(chan struct{})}
	meet := func(ctx context.Context, m *meeting) bool {
		m.mu.Lock()
		if m.arrived++; m.arrived == 2 {
			close(m.all)
		}
		m.mu.Unlock()
		select {
		case <-m.all:
			return true
		case <-ctx.Done():
			return false
		}
	}
	h.providers.setResponder(func(ctx context.Context, sessionID string, call int, request droids.Request) droids.AssistantMessage {
		other := right.ID
		if sessionID == right.ID {
			other = left.ID
		}
		switch call {
		case 1:
			// Both turns are running before either sends.
			if !meet(ctx, started) {
				return text("canceled")
			}
			return sendTo("call_send", other, "Hello from "+sessionID, "")
		case 2:
			// A turn makes its second call only after its send returned, so
			// once both are here, each message waits in a turn still running.
			// One more call reads it there.
			if !meet(ctx, sent) {
				return text("canceled")
			}
			return droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonToolUse,
				Content: []droids.AssistantContent{droids.ToolCall{ID: "call_discover", Name: "peer_session", Arguments: []byte(`{"action":"discover"}`)}}}
		}
		return text("done")
	})
	type outcome struct {
		result session.PromptResult
		err    error
	}
	results := make(chan outcome, 2)
	for _, record := range []session.SessionRecord{left, right} {
		go func() {
			result, err := h.manager.RunPrompt(context.Background(), record.ID, "Say hello.")
			results <- outcome{result, err}
		}()
	}
	turns := map[string]string{}
	for range 2 {
		select {
		case done := <-results:
			if done.err != nil || done.result.Status != session.RunStatusCompleted {
				t.Fatalf("turn = %+v, %v", done.result, done.err)
			}
			turns[done.result.SessionID] = done.result.TurnID
		case <-time.After(15 * time.Second):
			t.Fatal("the sessions deadlocked")
		}
	}
	for _, pair := range [][2]session.SessionRecord{{left, right}, {right, left}} {
		recipient, sender := pair[0], pair[1]
		requests := h.providers.sessionRequests(recipient.ID)
		raw, _ := peerToolResult(requests[1])
		if sent := decodeSent(t, raw); sent.Message.Delivery != string(peer.DeliveryPending) {
			t.Fatalf("%s's send = %s, want delivery pending", recipient.Name, raw)
		}
		rows := h.peerRows(recipient.ID)
		if len(rows) != 1 || rows[0].TurnID != turns[recipient.ID] || rows[0].BoundarySource != sender.ID {
			t.Fatalf("%s peer rows = %+v, want one in turn %s", recipient.Name, rows, turns[recipient.ID])
		}
		last := requests[len(requests)-1]
		if got := peerMessageTexts(last); len(got) != 1 || !strings.HasSuffix(got[0], ":\nHello from "+sender.ID) {
			t.Fatalf("%s's last model call read %q", recipient.Name, got)
		}
	}
}

// A send loads a recipient that isn't loaded and starts its turn.
func TestPeerMessageToAnUnloadedSession(t *testing.T) {
	h := newPeerHarness(t)
	coordinator, worker := h.create("Coordinator"), h.create("Worker")
	if _, err := h.manager.RunPrompt(t.Context(), worker.ID, "Get ready."); err != nil {
		t.Fatal(err)
	}
	h.restart()
	h.providers.setResponder(func(_ context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		if sessionID == coordinator.ID && call == 1 {
			return sendTo("call_send", worker.ID, "Start.", "")
		}
		return text("done")
	})
	if _, err := h.manager.RunPrompt(t.Context(), coordinator.ID, "Tell the worker to start."); err != nil {
		t.Fatal(err)
	}
	raw, _ := peerToolResult(h.providers.sessionRequests(coordinator.ID)[1])
	sent := decodeSent(t, raw)
	if sent.Message.Delivery != string(peer.DeliveryStarted) {
		t.Fatalf("send = %s, want delivery started", raw)
	}
	h.waitSettled(worker.ID, 2)
	requests := h.providers.sessionRequests(worker.ID)
	if got, want := peerMessageTexts(requests[1]), []string{peerModelText(coordinator, sent.Message.ID, "Start.", "")}; !equalStrings(got, want) {
		t.Fatalf("worker read %q, want %q", got, want)
	}
}

// A message pending when the server stops is read once the session loads.
func TestPeerMessagePendingAcrossARestart(t *testing.T) {
	h := newPeerHarness(t)
	coordinator, worker := h.create("Coordinator"), h.create("Worker")
	workerBusy := make(chan struct{})
	h.providers.setResponder(func(ctx context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		switch {
		case sessionID == worker.ID && call == 1:
			close(workerBusy)
			<-ctx.Done()
			return text("interrupted")
		case sessionID == coordinator.ID && call == 1:
			return sendTo("call_send", worker.ID, "Check in after the restart.", "")
		}
		return text("done")
	})
	if _, err := h.manager.StartPrompt(t.Context(), worker.ID, "Work for a long time."); err != nil {
		t.Fatal(err)
	}
	waitClosed(t, workerBusy, "the worker's turn")
	if _, err := h.manager.RunPrompt(t.Context(), coordinator.ID, "Message the worker."); err != nil {
		t.Fatal(err)
	}
	raw, _ := peerToolResult(h.providers.sessionRequests(coordinator.ID)[1])
	sent := decodeSent(t, raw)
	if sent.Message.Delivery != string(peer.DeliveryPending) {
		t.Fatalf("send = %s, want delivery pending", raw)
	}
	h.restart()

	// Loading the worker resumes its interrupted turn, which reads the message.
	if _, err := h.manager.Snapshot(t.Context(), worker.ID); err != nil {
		t.Fatal(err)
	}
	h.waitSettled(worker.ID, 2)
	var read []string
	for _, request := range h.providers.sessionRequests(worker.ID)[1:] {
		read = append(read, peerMessageTexts(request)...)
	}
	if want := []string{peerModelText(coordinator, sent.Message.ID, "Check in after the restart.", "")}; len(read) == 0 || read[len(read)-1] != want[0] {
		t.Fatalf("worker read %q after the restart, want %q", read, want)
	}
	if rows := h.peerRows(worker.ID); len(rows) != 1 || rows[0].BoundaryID != sent.Message.ID {
		t.Fatalf("worker peer rows = %+v", rows)
	}
}

// A worker answers a coordinator whose turn is still running, the exchange
// a route check used to refuse as a cycle.
func TestPeerReplyReachesASenderStillWaitingOnIt(t *testing.T) {
	h := newPeerHarness(t)
	coordinator, worker := h.create("Coordinator"), h.create("Worker")
	replied := make(chan struct{})
	var question string
	h.providers.setResponder(func(ctx context.Context, sessionID string, call int, request droids.Request) droids.AssistantMessage {
		switch {
		case sessionID == coordinator.ID && call == 1:
			return sendTo("call_ask", worker.ID, "Which tests fail?", "")
		case sessionID == coordinator.ID && call == 2:
			// The coordinator keeps working until the reply has been sent.
			select {
			case <-replied:
			case <-ctx.Done():
			}
			return text("still working")
		case sessionID == worker.ID && call == 1:
			texts := peerMessageTexts(request)
			if len(texts) == 1 {
				question = strings.Fields(texts[0])[4]
			}
			return sendTo("call_reply", coordinator.ID, "None fail.", question)
		case sessionID == worker.ID && call == 2:
			close(replied)
		}
		return text("done")
	})
	result, err := h.manager.RunPrompt(t.Context(), coordinator.ID, "Find out which tests fail.")
	if err != nil || result.Status != session.RunStatusCompleted {
		t.Fatalf("coordinator turn = %+v, %v", result, err)
	}
	h.waitSettled(worker.ID, 2)
	raw, _ := peerToolResult(h.providers.sessionRequests(worker.ID)[1])
	reply := decodeSent(t, raw)
	if reply.Error != "" || reply.Message.Delivery != string(peer.DeliveryPending) || reply.Message.InReplyTo != question || !strings.HasPrefix(question, peer.MessageIDPrefix) {
		t.Fatalf("reply = %s, want pending in reply to %s", raw, question)
	}
	requests := h.providers.sessionRequests(coordinator.ID)
	want := []string{peerModelText(worker, reply.Message.ID, "None fail.", question)}
	if got := peerMessageTexts(requests[len(requests)-1]); !equalStrings(got, want) {
		t.Fatalf("coordinator read %q, want %q", got, want)
	}
	if rows := h.peerRows(coordinator.ID); len(rows) != 1 || rows[0].TurnID != result.TurnID {
		t.Fatalf("coordinator peer rows = %+v, want one in turn %s", rows, result.TurnID)
	}
}

// A message that arrives while a turn runs, and that the turn ends without
// reading because the user aborted it, is read by a turn of its own.
func TestPeerMessagePendingAfterAnAbortStartsATurn(t *testing.T) {
	h := newPeerHarness(t)
	coordinator, worker := h.create("Coordinator"), h.create("Worker")
	workerBusy := make(chan struct{})
	h.providers.setResponder(func(ctx context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		switch {
		case sessionID == worker.ID && call == 1:
			close(workerBusy)
			<-ctx.Done()
			return text("aborted")
		case sessionID == coordinator.ID && call == 1:
			return sendTo("call_send", worker.ID, "Stop and report.", "")
		}
		return text("done")
	})
	run, err := h.manager.StartPrompt(t.Context(), worker.ID, "Work for a long time.")
	if err != nil {
		t.Fatal(err)
	}
	waitClosed(t, workerBusy, "the worker's turn")
	if _, err := h.manager.RunPrompt(t.Context(), coordinator.ID, "Message the worker."); err != nil {
		t.Fatal(err)
	}
	raw, _ := peerToolResult(h.providers.sessionRequests(coordinator.ID)[1])
	sent := decodeSent(t, raw)
	if err := h.manager.Abort(t.Context(), worker.ID, run.RunID); err != nil {
		t.Fatal(err)
	}
	h.waitSettled(worker.ID, 2)
	requests := h.providers.sessionRequests(worker.ID)
	if got, want := peerMessageTexts(requests[1]), []string{peerModelText(coordinator, sent.Message.ID, "Stop and report.", "")}; !equalStrings(got, want) {
		t.Fatalf("worker read %q, want %q", got, want)
	}
	rows := h.peerRows(worker.ID)
	if len(rows) != 1 || rows[0].TurnID == run.TurnID {
		t.Fatalf("worker peer rows = %+v, want one outside aborted turn %s", rows, run.TurnID)
	}
}

// A message that arrives while the recipient reloads waits for the reload,
// then starts a turn.
func TestPeerMessageDuringATransitionStartsATurnAfterIt(t *testing.T) {
	h := newPeerHarness(t)
	sender, recipient := h.create("Sender"), h.create("Recipient")
	if _, err := h.manager.Snapshot(t.Context(), recipient.ID); err != nil {
		t.Fatal(err)
	}
	building, release := make(chan struct{}), make(chan struct{})
	h.builds.set(func(record session.SessionRecord) {
		if record.ID == recipient.ID {
			close(building)
			<-release
		}
	})
	reloaded := make(chan error, 1)
	go func() {
		_, err := h.manager.ReloadSession(context.Background(), recipient.ID)
		reloaded <- err
	}()
	waitClosed(t, building, "the reload")
	sent, err := h.manager.SendPeerMessage(t.Context(), sender.ID, droids.ToolContext{TurnID: "turn_sender", ToolCallID: "call_send"}, recipient.ID, "After the reload.", "")
	if err != nil || sent.Delivery != peer.DeliveryPending {
		t.Fatalf("send during the reload = %+v, %v; want pending", sent, err)
	}
	if calls := len(h.providers.sessionRequests(recipient.ID)); calls != 0 {
		t.Fatalf("recipient made %d model calls during the reload", calls)
	}
	h.builds.set(nil)
	close(release)
	if err := <-reloaded; err != nil {
		t.Fatal(err)
	}
	h.waitSettled(recipient.ID, 1)
	if got, want := peerMessageTexts(h.providers.sessionRequests(recipient.ID)[0]), []string{peerModelText(sender, sent.ID, "After the reload.", "")}; !equalStrings(got, want) {
		t.Fatalf("recipient read %q, want %q", got, want)
	}
}

func TestPeerMessageRefusals(t *testing.T) {
	h := newPeerHarness(t)
	sender, busy, archived := h.create("Sender"), h.create("Busy"), h.create("Archived")
	if err := h.store.ArchiveSession(t.Context(), archived.ID, time.Now()); err != nil {
		t.Fatal(err)
	}
	busyStarted := make(chan struct{})
	h.providers.setResponder(func(ctx context.Context, sessionID string, call int, _ droids.Request) droids.AssistantMessage {
		if sessionID == busy.ID && call == 1 {
			close(busyStarted)
			<-ctx.Done()
		}
		return text("done")
	})
	run, err := h.manager.StartPrompt(t.Context(), busy.ID, "Work for a long time.")
	if err != nil {
		t.Fatal(err)
	}
	waitClosed(t, busyStarted, "the busy session's turn")
	calls := 0
	send := func(recipient, body, inReplyTo string) error {
		calls++
		_, err := h.manager.SendPeerMessage(t.Context(), sender.ID, droids.ToolContext{TurnID: "turn_sender", ToolCallID: droids.ToolCallID(fmt.Sprintf("call_%d", calls))}, recipient, body, inReplyTo)
		return err
	}
	unknown := "session_" + strings.Repeat("0", 32)
	for _, test := range []struct {
		name      string
		recipient string
		body      string
		inReplyTo string
		want      error
	}{
		{"self", sender.ID, "hi", "", peer.ErrInvalid},
		{"malformed recipient", "session_x", "hi", "", peer.ErrInvalid},
		{"blank", busy.ID, " \n", "", peer.ErrInvalid},
		{"oversized", busy.ID, strings.Repeat("x", peer.MaxMessageBytes+1), "", peer.ErrInvalid},
		{"NUL", busy.ID, "a\x00b", "", peer.ErrInvalid},
		{"malformed reply reference", busy.ID, "hi", "peer_1", peer.ErrInvalid},
		{"unknown", unknown, "hi", "", peer.ErrNotFound},
		{"archived", archived.ID, "hi", "", peer.ErrArchived},
	} {
		if err := send(test.recipient, test.body, test.inReplyTo); !errors.Is(err, test.want) {
			t.Errorf("%s: err = %v, want %v", test.name, err, test.want)
		}
	}
	// The busy session's turn reads nothing until it resumes, so its pending
	// boundaries fill up.
	for i := 0; ; i++ {
		err := send(busy.ID, fmt.Sprintf("message %d", i), "")
		if errors.Is(err, peer.ErrFull) {
			if i != 64 {
				t.Fatalf("full after %d messages, want 64", i)
			}
			break
		}
		if err != nil || i > 64 {
			t.Fatalf("message %d: %v", i, err)
		}
	}
	if err := h.manager.Abort(t.Context(), busy.ID, run.RunID); err != nil {
		t.Fatal(err)
	}
}

// Delivering one tool call's message twice records it once.
func TestPeerMessageDeliveryIsIdempotentPerToolCall(t *testing.T) {
	h := newPeerHarness(t)
	sender, recipient := h.create("Sender"), h.create("Recipient")
	call := droids.ToolContext{TurnID: "turn_sender", ToolCallID: "call_once"}
	first, err := h.manager.SendPeerMessage(t.Context(), sender.ID, call, recipient.ID, "Once.", "")
	if err != nil {
		t.Fatal(err)
	}
	h.waitSettled(recipient.ID, 1)
	again, err := h.manager.SendPeerMessage(t.Context(), sender.ID, call, recipient.ID, "Once.", "")
	if err != nil || again.ID != first.ID {
		t.Fatalf("second delivery = %+v, %v; want %s", again, err, first.ID)
	}
	h.waitSettled(recipient.ID, 1)
	if rows := h.peerRows(recipient.ID); len(rows) != 1 || rows[0].BoundaryID != first.ID {
		t.Fatalf("recipient peer rows = %+v", rows)
	}
	if calls := len(h.providers.sessionRequests(recipient.ID)); calls != 1 {
		t.Fatalf("recipient model calls = %d, want 1", calls)
	}
}

func equalStrings(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
