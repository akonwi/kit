package session_test

import (
	"context"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/pullrequest"
	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/skills"
	"github.com/akonwi/kit/internal/storage"
)

// statusFixture stands in for the daemon's pull-request observer. Every
// runtime the harness loads observes it, across restarts.
type statusFixture struct {
	mu          sync.Mutex
	current     session.PullRequestStatusUpdate
	subscribers map[*statusFixtureSubscription]struct{}
}

type statusFixtureSubscription struct {
	fixture *statusFixture
	values  chan session.PullRequestStatusUpdate
}

// setCurrent changes the latest status without delivering an observation.
func (f *statusFixture) setCurrent(update session.PullRequestStatusUpdate) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.current = update
}

// deliver hands subscribers an observation without changing the latest
// status, like one that queued behind a newer state.
func (f *statusFixture) deliver(update session.PullRequestStatusUpdate) {
	f.mu.Lock()
	subscribers := make([]*statusFixtureSubscription, 0, len(f.subscribers))
	for subscription := range f.subscribers {
		subscribers = append(subscribers, subscription)
	}
	f.mu.Unlock()
	for _, subscription := range subscribers {
		subscription.values <- update
	}
}

// publish observes update as the latest status.
func (f *statusFixture) publish(update session.PullRequestStatusUpdate) {
	f.setCurrent(update)
	f.deliver(update)
}

func (s *statusFixtureSubscription) Next(ctx context.Context) (session.PullRequestStatusUpdate, error) {
	select {
	case <-ctx.Done():
		return session.PullRequestStatusUpdate{}, ctx.Err()
	case value := <-s.values:
		return value, nil
	}
}

func (s *statusFixtureSubscription) Close() {
	s.fixture.mu.Lock()
	defer s.fixture.mu.Unlock()
	delete(s.fixture.subscribers, s)
}

type statusPluginHost struct {
	mockPluginHost
	fixture *statusFixture
}

func (h *statusPluginHost) CurrentPullRequestStatus() session.PullRequestStatusUpdate {
	h.fixture.mu.Lock()
	defer h.fixture.mu.Unlock()
	return h.fixture.current
}

// SubscribePullRequestStatus delivers the current status first, as the
// daemon's observer does.
func (h *statusPluginHost) SubscribePullRequestStatus() (session.PullRequestStatusSubscription, error) {
	h.fixture.mu.Lock()
	defer h.fixture.mu.Unlock()
	subscription := &statusFixtureSubscription{fixture: h.fixture, values: make(chan session.PullRequestStatusUpdate, 64)}
	subscription.values <- h.fixture.current
	h.fixture.subscribers[subscription] = struct{}{}
	return subscription, nil
}

type reactionHarness struct {
	t         *testing.T
	root      string
	store     *storage.Store
	providers *peerProviders
	fixture   *statusFixture
	manager   *session.Manager
}

func newReactionHarness(t *testing.T, initial session.PullRequestStatusUpdate) *reactionHarness {
	t.Helper()
	root := t.TempDir()
	store, err := storage.Open(t.Context(), filepath.Join(root, "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	h := &reactionHarness{
		t: t, root: root, store: store,
		providers: &peerProviders{calls: map[string]int{}, requests: map[string][]droids.Request{}},
		fixture:   &statusFixture{current: initial, subscribers: map[*statusFixtureSubscription]struct{}{}},
	}
	h.open()
	return h
}

func (h *reactionHarness) open() {
	h.t.Helper()
	registry, err := skills.NewRegistry()
	if err != nil {
		h.t.Fatal(err)
	}
	builder, err := session.NewRuntimeBundleBuilder(session.RuntimeBundleOptions{Core: "system", Registry: registry})
	if err != nil {
		h.t.Fatal(err)
	}
	manager, err := session.NewManager(h.store, h.providers, sessionTaggedBuilder{inner: builder, hook: &buildHook{}},
		session.WithDroidStoreDirectory(filepath.Join(h.root, "droids")),
		session.WithPluginHostFactory(func(context.Context, session.PluginSession, func()) session.PluginHost {
			return &statusPluginHost{fixture: h.fixture}
		}))
	if err != nil {
		h.t.Fatal(err)
	}
	h.manager = manager
	h.t.Cleanup(manager.Close)
}

// create makes a session and loads its runtime, which starts observing.
func (h *reactionHarness) create() session.SessionRecord {
	h.t.Helper()
	record, err := h.manager.Create(h.t.Context(), session.CreateInput{CWD: h.t.TempDir(), Name: "Worker", Model: "test/echo"})
	if err != nil {
		h.t.Fatal(err)
	}
	if _, err := h.manager.Snapshot(h.t.Context(), record.ID); err != nil {
		h.t.Fatal(err)
	}
	return record
}

func (h *reactionHarness) statusRows(sessionID string) []session.TranscriptMessage {
	h.t.Helper()
	snapshot, err := h.manager.Snapshot(h.t.Context(), sessionID)
	if err != nil {
		h.t.Fatal(err)
	}
	var rows []session.TranscriptMessage
	for _, message := range snapshot.Messages {
		if message.Role == "context" && message.BoundaryKind == "pull_request_status" {
			rows = append(rows, message)
		}
	}
	return rows
}

// waitStatusRows waits until sessionID has recorded count status boundaries.
func (h *reactionHarness) waitStatusRows(sessionID string, count int) []session.TranscriptMessage {
	h.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		rows := h.statusRows(sessionID)
		if len(rows) >= count {
			return rows
		}
		if time.Now().After(deadline) {
			h.t.Fatalf("session %s recorded %d status boundaries, want %d", sessionID, len(rows), count)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// waitAnnounced waits until sessionID's event stream announces a status
// boundary after cursor.
func (h *reactionHarness) waitAnnounced(sessionID, streamID string, cursor int64) {
	h.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		page, err := h.manager.Events(h.t.Context(), sessionID, streamID, cursor)
		if err != nil || page.ResyncRequired {
			h.t.Fatalf("events: %+v, %v", page, err)
		}
		for _, event := range page.Events {
			if event.Kind == session.EventBoundaryCreated && event.BoundaryKind == "pull_request_status" {
				return
			}
		}
		if time.Now().After(deadline) {
			h.t.Fatalf("session %s announced no status boundary", sessionID)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// waitSettled waits until sessionID has made calls model calls, has recorded
// rows status boundaries and had a turn read each, and runs no turn.
func (h *reactionHarness) waitSettled(sessionID string, calls, rows int) {
	h.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for {
		// A model call counted here belongs to a turn the snapshot shows.
		made := len(h.providers.sessionRequests(sessionID))
		snapshot, err := h.manager.Snapshot(h.t.Context(), sessionID)
		if err != nil {
			h.t.Fatal(err)
		}
		recorded := h.statusRows(sessionID)
		read := len(recorded) == rows
		for _, row := range recorded {
			read = read && row.TurnID != ""
		}
		if made == calls && read && snapshot.ActiveRunID == "" {
			return
		}
		if made > calls || time.Now().After(deadline) {
			h.t.Fatalf("session %s made %d model calls (want %d), status rows %d (want %d, all read), active run %q", sessionID, made, calls, len(recorded), rows, snapshot.ActiveRunID)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// statusReads returns the status boundaries a model call read, as it read
// them.
func statusReads(request droids.Request) []string {
	var reads []string
	for _, message := range request.Messages {
		boundary, ok := message.(droids.ContextMessage)
		if !ok || boundary.Kind != "pull_request_status" {
			continue
		}
		var parts []string
		for _, content := range boundary.Content {
			if input, ok := content.(droids.TextInput); ok {
				parts = append(parts, input.Text)
			}
		}
		reads = append(reads, strings.Join(parts, "\n"))
	}
	return reads
}

const (
	fixtureHead     = "0123456789abcdef0123456789abcdef01234567"
	noNewPermission = " This grants no permission the user hasn't given, such as to push or merge."
)

// prState is one observed state of pull request #42 and the summary the
// model reads for it.
type prState struct {
	update session.PullRequestStatusUpdate
	text   string
}

func observed(change func(*pullrequest.Status)) session.PullRequestStatusUpdate {
	status := &pullrequest.Status{
		Number: 42, URL: "https://github.com/acme/widgets/pull/42", HeadRefName: "feature", HeadOID: fixtureHead, State: "OPEN",
		Mergeable: "MERGEABLE", MergeState: "BLOCKED", ReviewDecision: "REVIEW_REQUIRED",
		RequiredChecks: pullrequest.RequirementPending, RequiredApprovals: pullrequest.RequirementPending, Readiness: pullrequest.ReadinessBlocked,
		Checks: []pullrequest.Check{
			{Name: "lint", Workflow: "ci", State: pullrequest.CheckPending},
			{Name: "test", Workflow: "ci", State: pullrequest.CheckPending, Required: true},
		},
	}
	if change != nil {
		change(status)
	}
	return session.PullRequestStatusUpdate{CWD: "/repo", Root: "/repo", RepositoryID: "repository-1", Branch: "feature", Status: status}
}

func summary(passed, pending, failed int, decision, checks, approvals, readiness string) string {
	return fmt.Sprintf("[pull_request_status from github]\nPull request #42 status changed: checks %d passed, %d pending, %d failed, 0 skipped, 0 canceled, 0 unknown; review decision %s; required checks %s; required approvals %s; merge readiness %s.",
		passed, pending, failed, decision, checks, approvals, readiness)
}

var (
	opened = prState{observed(nil), summary(0, 2, 0, "REVIEW_REQUIRED", "pending", "pending", "blocked")}
	linted = prState{observed(func(s *pullrequest.Status) { s.Checks[0].State = pullrequest.CheckPassed }),
		summary(1, 1, 0, "REVIEW_REQUIRED", "pending", "pending", "blocked")}
	testFailed = prState{observed(func(s *pullrequest.Status) {
		s.Checks[0].State, s.Checks[1].State, s.RequiredChecks = pullrequest.CheckPassed, pullrequest.CheckFailed, pullrequest.RequirementUnsatisfied
	}), summary(1, 0, 1, "REVIEW_REQUIRED", "unsatisfied", "pending", "blocked")}
	testFailedLintFailed = prState{observed(func(s *pullrequest.Status) {
		s.Checks[0].State, s.Checks[1].State, s.RequiredChecks = pullrequest.CheckFailed, pullrequest.CheckFailed, pullrequest.RequirementUnsatisfied
	}), summary(0, 0, 2, "REVIEW_REQUIRED", "unsatisfied", "pending", "blocked")}
	testRerunning    = linted
	changesRequested = prState{observed(func(s *pullrequest.Status) {
		s.Checks[0].State = pullrequest.CheckPassed
		s.ReviewDecision, s.RequiredApprovals = "CHANGES_REQUESTED", pullrequest.RequirementUnsatisfied
		s.Reviews = []pullrequest.Review{{Author: "reviewer", State: "CHANGES_REQUESTED"}}
	}), summary(1, 1, 0, "CHANGES_REQUESTED", "pending", "unsatisfied", "blocked")}
	mergeReady = prState{observed(func(s *pullrequest.Status) {
		s.Checks[0].State, s.Checks[1].State = pullrequest.CheckPassed, pullrequest.CheckPassed
		s.ReviewDecision, s.RequiredChecks, s.RequiredApprovals = "APPROVED", pullrequest.RequirementSatisfied, pullrequest.RequirementSatisfied
		s.MergeState, s.Readiness = "CLEAN", pullrequest.ReadinessReady
	}), summary(2, 0, 0, "APPROVED", "satisfied", "satisfied", "ready")}
)

func actionable(state prState, reason string) string {
	return state.text + " Actionable: " + reason + "." + noNewPermission
}

// The first observation and ordinary changes only inform; an actionable
// transition starts one turn, which reads every pending status.
func TestPullRequestActionableTransitionsStartAReactionTurn(t *testing.T) {
	for _, test := range []struct {
		name   string
		state  prState
		reason string
	}{
		{"required check fails", testFailed, "a required check failed"},
		{"changes requested", changesRequested, "a reviewer requested changes"},
		{"merge-ready", mergeReady, "it is ready to merge"},
	} {
		t.Run(test.name, func(t *testing.T) {
			h := newReactionHarness(t, opened.update)
			worker := h.create()
			h.waitStatusRows(worker.ID, 1)
			h.fixture.publish(linted.update)
			h.waitStatusRows(worker.ID, 2)
			h.fixture.publish(test.state.update)

			h.waitSettled(worker.ID, 1, 3)
			want := []string{opened.text, linted.text, actionable(test.state, test.reason)}
			if got := statusReads(h.providers.sessionRequests(worker.ID)[0]); !equalStrings(got, want) {
				t.Fatalf("reaction read %q, want %q", got, want)
			}
			rows := h.statusRows(worker.ID)
			if len(rows) != 3 || rows[0].TurnID != rows[2].TurnID || rows[1].TurnID != rows[2].TurnID {
				t.Fatalf("status rows = %+v, want three read by one turn", rows)
			}
		})
	}
}

// A repeated observation records nothing, and a transition that keeps a
// failure failing only informs; the next actionable transition starts the
// next turn.
func TestPullRequestRepeatedObservationsReactOnce(t *testing.T) {
	h := newReactionHarness(t, opened.update)
	worker := h.create()
	h.waitStatusRows(worker.ID, 1)
	h.fixture.publish(testFailed.update)
	h.waitSettled(worker.ID, 1, 2)

	h.fixture.publish(testFailed.update)
	h.fixture.publish(testFailedLintFailed.update)
	h.waitStatusRows(worker.ID, 3)
	h.fixture.publish(changesRequested.update)

	h.waitSettled(worker.ID, 2, 4)
	want := []string{opened.text, actionable(testFailed, "a required check failed"), testFailedLintFailed.text, actionable(changesRequested, "a reviewer requested changes")}
	if got := statusReads(h.providers.sessionRequests(worker.ID)[1]); !equalStrings(got, want) {
		t.Fatalf("second reaction read %q, want %q", got, want)
	}
}

// A transition that no longer holds when the session could react to it only
// informs.
func TestPullRequestStaleTransitionOnlyInforms(t *testing.T) {
	h := newReactionHarness(t, opened.update)
	worker := h.create()
	h.waitStatusRows(worker.ID, 1)
	// The failure is observed after the check was already rerun.
	h.fixture.setCurrent(testRerunning.update)
	h.fixture.deliver(testFailed.update)
	h.waitStatusRows(worker.ID, 2)
	h.fixture.deliver(testRerunning.update)
	h.waitStatusRows(worker.ID, 3)
	h.fixture.publish(mergeReady.update)

	h.waitSettled(worker.ID, 1, 4)
	want := []string{opened.text, actionable(testFailed, "a required check failed"), testRerunning.text, actionable(mergeReady, "it is ready to merge")}
	if got := statusReads(h.providers.sessionRequests(worker.ID)[0]); !equalStrings(got, want) {
		t.Fatalf("reaction read %q, want %q", got, want)
	}
}

// A transition observed during a turn is read by that turn, like a peer
// message, and starts no turn of its own.
func TestPullRequestTransitionDuringATurnIsReadByIt(t *testing.T) {
	h := newReactionHarness(t, opened.update)
	worker := h.create()
	h.waitStatusRows(worker.ID, 1)
	busy, release := make(chan struct{}), make(chan struct{})
	h.providers.setResponder(func(_ context.Context, _ string, call int, _ droids.Request) droids.AssistantMessage {
		if call == 1 {
			close(busy)
			<-release
		}
		return text("done")
	})
	released := false
	defer func() {
		if !released {
			close(release)
		}
	}()
	run, err := h.manager.StartPrompt(t.Context(), worker.ID, "Keep working.")
	if err != nil {
		t.Fatal(err)
	}
	waitClosed(t, busy, "the worker's turn")
	before, err := h.manager.Snapshot(t.Context(), worker.ID)
	if err != nil {
		t.Fatal(err)
	}
	h.fixture.publish(testFailed.update)
	// A boundary created during a turn reaches clients as an event only.
	h.waitAnnounced(worker.ID, before.EventStreamID, before.EventCursor)
	released = true
	close(release)
	h.waitSettled(worker.ID, 2, 2)
	if got, want := statusReads(h.providers.sessionRequests(worker.ID)[1]), []string{opened.text, actionable(testFailed, "a required check failed")}; !equalStrings(got, want) {
		t.Fatalf("turn read %q, want %q", got, want)
	}

	h.fixture.publish(changesRequested.update)
	h.waitSettled(worker.ID, 3, 3)
	rows := h.statusRows(worker.ID)
	if len(rows) != 3 || rows[0].TurnID != run.TurnID || rows[1].TurnID != run.TurnID || rows[2].TurnID == run.TurnID {
		t.Fatalf("status rows = %+v, want two read by turn %s and one by the next", rows, run.TurnID)
	}
}

// A reaction the user aborts has read its transition, so no turn reacts to
// it again.
func TestPullRequestAbortedReactionIsNotRepeated(t *testing.T) {
	h := newReactionHarness(t, opened.update)
	worker := h.create()
	h.waitStatusRows(worker.ID, 1)
	busy := make(chan struct{})
	h.providers.setResponder(func(ctx context.Context, _ string, call int, _ droids.Request) droids.AssistantMessage {
		if call == 1 {
			close(busy)
			<-ctx.Done()
			return text("aborted")
		}
		return text("done")
	})
	h.fixture.publish(testFailed.update)
	waitClosed(t, busy, "the reaction")
	snapshot, err := h.manager.Snapshot(t.Context(), worker.ID)
	if err != nil {
		t.Fatal(err)
	}
	if err := h.manager.Abort(t.Context(), worker.ID, snapshot.ActiveRunID); err != nil {
		t.Fatal(err)
	}
	h.waitSettled(worker.ID, 1, 2)

	h.fixture.publish(changesRequested.update)
	h.waitSettled(worker.ID, 2, 3)
	rows := h.statusRows(worker.ID)
	if len(rows) != 3 || rows[1].TurnID != snapshot.ActiveRunID || rows[2].TurnID == snapshot.ActiveRunID {
		t.Fatalf("status rows = %+v, want the failure read by aborted turn %s only", rows, snapshot.ActiveRunID)
	}
}

// A transition a turn ends without reading, because the user aborted it,
// starts a turn of its own once that turn ends, like a peer message.
func TestPullRequestTransitionLeftByAnAbortedTurnStartsATurn(t *testing.T) {
	h := newReactionHarness(t, opened.update)
	worker := h.create()
	h.waitStatusRows(worker.ID, 1)
	busy := make(chan struct{})
	h.providers.setResponder(func(ctx context.Context, _ string, call int, _ droids.Request) droids.AssistantMessage {
		if call == 1 {
			close(busy)
			<-ctx.Done()
			return text("aborted")
		}
		return text("done")
	})
	run, err := h.manager.StartPrompt(t.Context(), worker.ID, "Work for a long time.")
	if err != nil {
		t.Fatal(err)
	}
	waitClosed(t, busy, "the worker's turn")
	before, err := h.manager.Snapshot(t.Context(), worker.ID)
	if err != nil {
		t.Fatal(err)
	}
	h.fixture.publish(testFailed.update)
	h.waitAnnounced(worker.ID, before.EventStreamID, before.EventCursor)
	if err := h.manager.Abort(t.Context(), worker.ID, run.RunID); err != nil {
		t.Fatal(err)
	}

	h.waitSettled(worker.ID, 2, 2)
	if got, want := statusReads(h.providers.sessionRequests(worker.ID)[1]), []string{opened.text, actionable(testFailed, "a required check failed")}; !equalStrings(got, want) {
		t.Fatalf("reaction read %q, want %q", got, want)
	}
	rows := h.statusRows(worker.ID)
	if len(rows) != 2 || rows[0].TurnID != run.TurnID || rows[1].TurnID == run.TurnID {
		t.Fatalf("status rows = %+v, want the failure read outside aborted turn %s", rows, run.TurnID)
	}
}
