package droids_test

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/sqlitestore"
)

func TestSDKPromptAdmissionKeyIsIdempotent(t *testing.T) {
	providers := newReadProviders()
	droid, err := droids.Spawn(t.Context(), "conversation_admission", droids.Config{
		Store: droids.NewMemoryStore(), Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(&atomic.Int32{})},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	input := droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "inspect"}}}
	first, err := droid.Prompt(t.Context(), input, droids.PromptOptions{AdmissionKey: "task_admission_1"})
	if err != nil {
		t.Fatal(err)
	}
	if outcome, err := first.Wait(t.Context()); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("first outcome = %#v, %v", outcome, err)
	}
	replayed, err := droid.Prompt(t.Context(), input, droids.PromptOptions{AdmissionKey: "task_admission_1"})
	if err != nil || replayed.TurnID() != first.TurnID() {
		t.Fatalf("replayed handle = %v/%v, want turn %s", replayed, err, first.TurnID())
	}
	if outcome, err := replayed.Wait(t.Context()); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("replayed outcome = %#v, %v", outcome, err)
	}
	different := droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "different"}}}
	if _, err := droid.Prompt(t.Context(), different, droids.PromptOptions{AdmissionKey: "task_admission_1"}); !errors.Is(err, droids.ErrConflict) {
		t.Fatalf("reused admission key error = %v", err)
	}
}

func TestSDKReactStartsIdempotentBoundaryOnlyTurn(t *testing.T) {
	providers := &reactionProviders{}
	store := droids.NewMemoryStore()
	droid, err := droids.Spawn(t.Context(), "conversation_reaction", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/reaction"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	boundary := droids.BoundaryMessage{
		ID: "mail_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", Kind: "subagent_result", Source: "subagent",
		Content: []droids.InputContent{droids.TextInput{Text: "review completed"}},
	}
	if err := droid.Inform(t.Context(), boundary); err != nil {
		t.Fatal(err)
	}
	status, err := droid.BoundaryStatus(t.Context(), boundary.ID)
	if err != nil || !status.Received || !status.Pending || status.TurnID != "" {
		t.Fatalf("pending boundary status = %+v, %v", status, err)
	}
	first, replayedAdmission, err := droid.React(t.Context(), "mailbox:"+boundary.ID)
	if err != nil || replayedAdmission {
		t.Fatal(err)
	}
	if outcome, err := first.Wait(t.Context()); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("reaction outcome = %#v, %v", outcome, err)
	}
	status, err = droid.BoundaryStatus(t.Context(), boundary.ID)
	if err != nil || !status.Received || status.Pending || status.TurnID != first.TurnID() {
		t.Fatalf("consumed boundary status = %+v, %v", status, err)
	}
	replayed, replayedAdmission, err := droid.React(t.Context(), "mailbox:"+boundary.ID)
	if err != nil || !replayedAdmission || replayed.TurnID() != first.TurnID() {
		t.Fatalf("replayed reaction = %v/%v, want turn %s", replayed, err, first.TurnID())
	}
	if _, _, err := droid.React(t.Context(), "mailbox:mail_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"); !errors.Is(err, droids.ErrUnsafeContinuation) {
		t.Fatalf("empty reaction error = %v", err)
	}
	providers.mu.Lock()
	if len(providers.requests) != 1 || len(providers.requests[0].Messages) != 1 {
		t.Fatalf("reaction requests = %+v", providers.requests)
	}
	if _, ok := providers.requests[0].Messages[0].(droids.ContextMessage); !ok {
		t.Fatalf("reaction context = %T, want ContextMessage", providers.requests[0].Messages[0])
	}
	providers.mu.Unlock()
	// Consecutive reactions from every boundary source are unlimited.
	kinds := []string{"subagent_result", "subagent_request_result", "subagent_inbox", "peer_query", "peer_result"}
	for index := 1; index <= 24; index++ {
		id := fmt.Sprintf("mail_%032x", index)
		if err := droid.Inform(t.Context(), droids.BoundaryMessage{
			ID: id, Kind: kinds[index%len(kinds)], Source: "subagent",
			Content: []droids.InputContent{droids.TextInput{Text: "continue reaction chain"}},
		}); err != nil {
			t.Fatal(err)
		}
		handle, _, err := droid.React(t.Context(), "mailbox:"+id)
		if err != nil {
			t.Fatalf("reaction %d: %v", index, err)
		}
		if outcome, err := handle.Wait(t.Context()); err != nil || outcome.Status != droids.ExecutionCompleted {
			t.Fatalf("reaction %d outcome = %#v, %v", index, outcome, err)
		}
	}
	providers.mu.Lock()
	if len(providers.requests) != 25 {
		t.Fatalf("reaction requests = %d, want 25", len(providers.requests))
	}
	providers.mu.Unlock()
	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := droids.Spawn(t.Context(), "conversation_reaction", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/reaction"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = reopened.Close() })
	status, err = reopened.BoundaryStatus(t.Context(), boundary.ID)
	if err != nil || status.TurnID != first.TurnID() {
		t.Fatalf("reopened boundary status = %+v, %v", status, err)
	}
}

func TestSDKReactDeliversBoundaryPersistedWithFormerReactionLimit(t *testing.T) {
	providers := &reactionProviders{}
	store := droids.NewMemoryStore()
	droid, err := droids.Spawn(t.Context(), "conversation_former_limit", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/reaction"),
	})
	if err != nil {
		t.Fatal(err)
	}
	boundary := droids.BoundaryMessage{
		ID: "mail_dddddddddddddddddddddddddddddddd", Kind: "subagent_result", Source: "subagent",
		Content: []droids.InputContent{droids.TextInput{Text: "held by the former limit"}},
	}
	if err := droid.Inform(t.Context(), boundary); err != nil {
		t.Fatal(err)
	}
	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}

	// Runtime state written while the former reaction limit was exhausted.
	record, err := store.Record(t.Context(), "runtime", "current")
	if err != nil {
		t.Fatal(err)
	}
	var runtime map[string]json.RawMessage
	if err := json.Unmarshal(record.Payload, &runtime); err != nil {
		t.Fatal(err)
	}
	runtime["autonomous_reactions"] = json.RawMessage("15")
	runtime["reaction_limit_deferred"] = json.RawMessage("true")
	payload, err := json.Marshal(runtime)
	if err != nil {
		t.Fatal(err)
	}
	state, err := store.State(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := store.Commit(t.Context(), droids.CommitRequest{
		ExpectedRevision: state.Revision,
		Mutations: []droids.EncodedMutation{{
			Operation: droids.MutationPut, RecordKind: record.Kind, RecordID: record.ID,
			Scope: record.Scope, Version: record.Version, Payload: payload,
		}},
	}); err != nil {
		t.Fatal(err)
	}

	reopened, err := droids.Spawn(t.Context(), "conversation_former_limit", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/reaction"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = reopened.Close() })
	handle, replayed, err := reopened.React(t.Context(), "mailbox:"+boundary.ID)
	if err != nil || replayed {
		t.Fatalf("reaction after former limit = %v, replayed %v", err, replayed)
	}
	if outcome, err := handle.Wait(t.Context()); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("reaction outcome = %#v, %v", outcome, err)
	}
	status, err := reopened.BoundaryStatus(t.Context(), boundary.ID)
	if err != nil || !status.Received || status.Pending || status.TurnID != handle.TurnID() {
		t.Fatalf("delivered boundary status = %+v, %v", status, err)
	}
}

func TestSDKReactToAdmitsBoundaryAndTurnAtomically(t *testing.T) {
	providers := newSteeringProviders()
	store := droids.NewMemoryStore()
	droid, err := droids.Spawn(t.Context(), "conversation_react_to", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/steer"),
	})
	if err != nil {
		t.Fatal(err)
	}
	pending := droids.BoundaryMessage{
		ID: "mail_11111111111111111111111111111111", Kind: "subagent_result", Source: "subagent",
		Content: []droids.InputContent{droids.TextInput{Text: "already pending"}},
	}
	if err := droid.Inform(t.Context(), pending); err != nil {
		t.Fatal(err)
	}
	message := droids.BoundaryMessage{
		ID: "pluginmsg_a", ReceiptIDs: []string{"pluginmsg_a", "pluginmsg_a_content"},
		Kind: "plugin_message", Source: "autoresearch",
		Content: []droids.InputContent{droids.TextInput{Text: "Continue the experiment loop."}},
	}
	handle, err := droid.ReactTo(t.Context(), message)
	if err != nil {
		t.Fatal(err)
	}
	<-providers.started

	// A second submission while the turn is active records nothing.
	busy := droids.BoundaryMessage{
		ID: "pluginmsg_b", Kind: "plugin_message", Source: "autoresearch",
		Content: []droids.InputContent{droids.TextInput{Text: "rejected while busy"}},
	}
	if _, err := droid.ReactTo(t.Context(), busy); !errors.Is(err, droids.ErrBusy) {
		t.Fatalf("busy ReactTo error = %v, want ErrBusy", err)
	}
	if status, err := droid.BoundaryStatus(t.Context(), busy.ID); err != nil || status != (droids.BoundaryStatus{}) {
		t.Fatalf("busy boundary status = %+v, %v; want unrecorded", status, err)
	}
	close(providers.release)
	if outcome, err := handle.Wait(t.Context()); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("ReactTo outcome = %#v, %v", outcome, err)
	}

	requests := providers.Requests()
	if len(requests) != 1 {
		t.Fatalf("provider requests = %d, want 1", len(requests))
	}
	var framed []string
	for _, item := range requests[0].Messages {
		boundary, ok := item.(droids.ContextMessage)
		if !ok {
			t.Fatalf("reaction message = %T, want ContextMessage", item)
		}
		var texts []string
		for _, content := range boundary.Content {
			texts = append(texts, content.(droids.TextInput).Text)
		}
		framed = append(framed, strings.Join(texts, "|"))
	}
	want := []string{
		"[subagent_result from subagent]|already pending",
		"[plugin_message from autoresearch]|Continue the experiment loop.",
	}
	if !slices.Equal(framed, want) {
		t.Fatalf("reaction context = %q, want %q", framed, want)
	}
	for _, id := range []string{pending.ID, message.ID, "pluginmsg_a_content"} {
		status, err := droid.BoundaryStatus(t.Context(), id)
		if err != nil || status != (droids.BoundaryStatus{Received: true, TurnID: handle.TurnID()}) {
			t.Fatalf("boundary %s status = %+v, %v; want consumed by %s", id, status, err, handle.TurnID())
		}
	}
	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}

	reopened, err := droids.Spawn(t.Context(), "conversation_react_to", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/steer"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = reopened.Close() })
	if _, err := reopened.ReactTo(t.Context(), message); !errors.Is(err, droids.ErrDuplicateBoundary) {
		t.Fatalf("duplicate ReactTo error = %v, want ErrDuplicateBoundary", err)
	}
	partial := message
	partial.ReceiptIDs = []string{"pluginmsg_a", "pluginmsg_a_other_content"}
	if _, err := reopened.ReactTo(t.Context(), partial); !errors.Is(err, droids.ErrConflict) {
		t.Fatalf("partial ReactTo error = %v, want ErrConflict", err)
	}
	if status, err := reopened.BoundaryStatus(t.Context(), "pluginmsg_a_other_content"); err != nil || status != (droids.BoundaryStatus{}) {
		t.Fatalf("conflicting receipt status = %+v, %v; want unrecorded", status, err)
	}
	if len(providers.Requests()) != 1 {
		t.Fatalf("provider requests after rejected admissions = %d, want 1", len(providers.Requests()))
	}
}

// faultingCommitStore fails the next commit, either before it persists or
// after it persists (an ambiguous failure the runtime must reconcile).
type faultingCommitStore struct {
	droids.Store
	failBefore, failAfter atomic.Bool
}

func (s *faultingCommitStore) Commit(ctx context.Context, request droids.CommitRequest) (droids.CommitResult, error) {
	if s.failBefore.CompareAndSwap(true, false) {
		return droids.CommitResult{}, errors.New("injected commit failure")
	}
	result, err := s.Store.Commit(ctx, request)
	if err == nil && s.failAfter.CompareAndSwap(true, false) {
		return droids.CommitResult{}, errors.New("injected ambiguous commit failure")
	}
	return result, err
}

func TestSDKReactToRecordsNothingWhenAdmissionCommitFails(t *testing.T) {
	providers := &reactionProviders{}
	store := &faultingCommitStore{Store: droids.NewMemoryStore()}
	droid, err := droids.Spawn(t.Context(), "conversation_react_to_fault", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/reaction"),
	})
	if err != nil {
		t.Fatal(err)
	}
	pending := droids.BoundaryMessage{
		ID: "mail_22222222222222222222222222222222", Kind: "subagent_result", Source: "subagent",
		Content: []droids.InputContent{droids.TextInput{Text: "pending before the failure"}},
	}
	if err := droid.Inform(t.Context(), pending); err != nil {
		t.Fatal(err)
	}
	message := droids.BoundaryMessage{
		ID: "pluginmsg_fault", ReceiptIDs: []string{"pluginmsg_fault", "pluginmsg_fault_content"},
		Kind: "plugin_message", Source: "autoresearch",
		Content: []droids.InputContent{droids.TextInput{Text: "Continue."}},
	}
	store.failBefore.Store(true)
	if _, err := droid.ReactTo(t.Context(), message); err == nil {
		t.Fatal("ReactTo succeeded despite a failed commit")
	}
	for _, id := range []string{"pluginmsg_fault", "pluginmsg_fault_content"} {
		if status, err := droid.BoundaryStatus(t.Context(), id); err != nil || status != (droids.BoundaryStatus{}) {
			t.Fatalf("receipt %s after failed commit = %+v, %v; want unrecorded", id, status, err)
		}
	}
	if status, err := droid.BoundaryStatus(t.Context(), pending.ID); err != nil || status != (droids.BoundaryStatus{Received: true, Pending: true}) {
		t.Fatalf("earlier boundary after failed commit = %+v, %v; want pending", status, err)
	}
	snapshot, err := droid.Snapshot(t.Context(), droids.SnapshotOptions{})
	if err != nil || snapshot.Active != nil || len(snapshot.Pending.Boundaries) != 1 || snapshot.Pending.Boundaries[0].Message.ID != pending.ID {
		t.Fatalf("snapshot after failed commit = active %+v, pending %+v, %v", snapshot.Active, snapshot.Pending.Boundaries, err)
	}

	// An ambiguous failure that did persist reconciles to the admitted turn.
	store.failAfter.Store(true)
	handle, err := droid.ReactTo(t.Context(), message)
	if err != nil {
		t.Fatalf("ReactTo after ambiguous commit = %v, want reconciled admission", err)
	}
	if outcome, err := handle.Wait(t.Context()); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("ReactTo outcome = %#v, %v", outcome, err)
	}
	if _, err := droid.ReactTo(t.Context(), message); !errors.Is(err, droids.ErrDuplicateBoundary) {
		t.Fatalf("repeat after reconciled admission = %v, want ErrDuplicateBoundary", err)
	}
	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := droids.Spawn(t.Context(), "conversation_react_to_fault", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/reaction"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = reopened.Close() })
	for _, id := range []string{pending.ID, "pluginmsg_fault", "pluginmsg_fault_content"} {
		if status, err := reopened.BoundaryStatus(t.Context(), id); err != nil || status != (droids.BoundaryStatus{Received: true, TurnID: handle.TurnID()}) {
			t.Fatalf("reopened boundary %s = %+v, %v; want consumed by %s", id, status, err, handle.TurnID())
		}
	}
	if len(providers.requests) != 1 {
		t.Fatalf("provider requests = %d, want 1", len(providers.requests))
	}
}

func TestSDKActiveBoundaryIsDurablyAssociatedBeforeCompletion(t *testing.T) {
	providers := newSteeringProviders()
	droid, err := droids.Spawn(t.Context(), "conversation_active_boundary", droids.Config{
		Store: droids.NewMemoryStore(), Model: resolvedTestModel(providers, "test/steer"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "start"}}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	<-providers.started
	boundary := droids.BoundaryMessage{
		ID: "mail_cccccccccccccccccccccccccccccccc", Kind: "subagent_result", Source: "subagent",
		Content: []droids.InputContent{droids.TextInput{Text: "active result"}},
	}
	if err := droid.Inform(t.Context(), boundary); err != nil {
		t.Fatal(err)
	}
	status, err := droid.BoundaryStatus(t.Context(), boundary.ID)
	if err != nil || !status.Pending || status.TurnID != "" {
		t.Fatalf("accepted active boundary = %+v, %v", status, err)
	}
	close(providers.release)
	if _, err := handle.Wait(t.Context()); err != nil {
		t.Fatal(err)
	}
	status, err = droid.BoundaryStatus(t.Context(), boundary.ID)
	if err != nil || status.Pending || status.TurnID != handle.TurnID() {
		t.Fatalf("consumed active boundary = %+v, %v", status, err)
	}
	if requests := providers.Requests(); len(requests) != 2 {
		t.Fatalf("provider requests = %d, want boundary reaction cycle", len(requests))
	}
}

func TestSDKMemoryAndSQLite(t *testing.T) {
	t.Run("memory", func(t *testing.T) {
		store := droids.NewMemoryStore()
		exerciseDroid(t, store, nil)
	})
	t.Run("sqlite", func(t *testing.T) {
		path := filepath.Join(t.TempDir(), "droid.sqlite")
		store, err := sqlitestore.Open(t.Context(), sqlitestore.Options{Path: path})
		if err != nil {
			t.Fatal(err)
		}
		var toolRuns atomic.Int32
		exerciseDroid(t, store, &toolRuns)
		if err := store.Close(); err != nil {
			t.Fatal(err)
		}

		reopenedStore, err := sqlitestore.Open(t.Context(), sqlitestore.Options{Path: path})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = reopenedStore.Close() })
		providers := newReadProviders()
		droid, err := droids.Spawn(t.Context(), "conversation_integration", droids.Config{
			Store: reopenedStore, Model: resolvedTestModel(providers, "test/read"),
			Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
		})
		if err != nil {
			t.Fatalf("reopen droid: %v", err)
		}
		t.Cleanup(func() { _ = droid.Close() })
		if err := droid.Resume(t.Context()); err != nil {
			t.Fatalf("Resume settled droid: %v", err)
		}
		history, err := droid.History(t.Context(), droids.HistoryQuery{Limit: 10})
		if err != nil {
			t.Fatalf("History after reopen: %v", err)
		}
		if len(history.Messages) != 4 {
			t.Fatalf("history messages = %d, want 4", len(history.Messages))
		}
		if got := toolRuns.Load(); got != 1 {
			t.Fatalf("tool executions after reopen = %d, want 1", got)
		}
	})
}

func exerciseDroid(t *testing.T, store droids.Store, externalRuns *atomic.Int32) {
	t.Helper()
	var localRuns atomic.Int32
	runs := externalRuns
	if runs == nil {
		runs = &localRuns
	}
	providers := newReadProviders()
	droid, err := droids.Spawn(t.Context(), "conversation_integration", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(runs)},
	})
	if err != nil {
		t.Fatalf("Open droid: %v", err)
	}
	t.Cleanup(func() { _ = droid.Close() })

	handle, err := droid.Prompt(t.Context(), droids.Input{
		Content: []droids.InputContent{droids.TextInput{Text: "Read the fixture."}},
	}, droids.PromptOptions{})
	if err != nil {
		t.Fatalf("Prompt: %v", err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil {
		t.Fatalf("Wait: %v", err)
	}
	if outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("status = %q, error = %+v", outcome.Status, outcome.Error)
	}
	if outcome.FinalMessage == nil || outcome.FinalMessage.Message.(droids.AssistantMessage).Text() != "Read complete." {
		t.Fatalf("final message = %+v", outcome.FinalMessage)
	}
	if got := runs.Load(); got != 1 {
		t.Fatalf("tool executions = %d, want 1", got)
	}
	history, err := droid.History(t.Context(), droids.HistoryQuery{Limit: 10})
	if err != nil {
		t.Fatalf("History: %v", err)
	}
	if len(history.Messages) != 4 {
		t.Fatalf("history messages = %d, want 4", len(history.Messages))
	}
	for index, message := range history.Messages {
		if message.Sequence == 0 || index > 0 && message.Sequence <= history.Messages[index-1].Sequence {
			t.Fatalf("history message %d sequence = %d", index, message.Sequence)
		}
	}
	recent, err := droid.History(t.Context(), droids.HistoryQuery{Limit: 2, Descending: true})
	if err != nil {
		t.Fatalf("descending History: %v", err)
	}
	if len(recent.Messages) != 2 || !recent.HasMore || recent.Messages[0].ID != history.Messages[3].ID || recent.Messages[1].ID != history.Messages[2].ID {
		t.Fatalf("descending history = %+v", recent)
	}
	older, err := droid.History(t.Context(), droids.HistoryQuery{Before: recent.Next, Limit: 2, Descending: true})
	if err != nil {
		t.Fatalf("older descending History: %v", err)
	}
	if len(older.Messages) != 2 || older.HasMore || older.Messages[0].ID != history.Messages[1].ID || older.Messages[1].ID != history.Messages[0].ID {
		t.Fatalf("older descending history = %+v", older)
	}
	call := history.Messages[1].Message.(droids.AssistantMessage).ToolCalls()[0]
	result := history.Messages[2].Message.(droids.ToolResultMessage)
	if call.ID == "" || call.ID != result.ToolCallID || call.ProviderCallID != "call_read_fixture" || result.ProviderCallID != call.ProviderCallID {
		t.Fatalf("canonical call = %+v, result = %+v", call, result)
	}
	events, err := store.Events(t.Context(), droids.EventQuery{Limit: 100})
	if err != nil {
		t.Fatalf("Events: %v", err)
	}
	if len(events.Events) < 8 {
		t.Fatalf("durable events = %d, want at least 8", len(events.Events))
	}
}

func TestSDKTurnReturnsCanonicalOutcomeAcrossReopen(t *testing.T) {
	store := droids.NewMemoryStore()
	providers := newReadProviders()
	var toolRuns atomic.Int32
	droid, err := droids.Spawn(t.Context(), "conversation_turn_query", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
	})
	if err != nil {
		t.Fatal(err)
	}
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "query me"}}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if outcome, err := handle.Wait(ctx); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %+v, %v", outcome, err)
	}
	turnID := handle.TurnID()
	turn, err := droid.Turn(t.Context(), turnID)
	if err != nil || turn.ID != turnID || turn.Status != droids.ExecutionCompleted {
		t.Fatalf("Turn = %+v, %v", turn, err)
	}
	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := droids.Spawn(t.Context(), "conversation_turn_query", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = reopened.Close() })
	turn, err = reopened.Turn(t.Context(), turnID)
	if err != nil || turn.Status != droids.ExecutionCompleted {
		t.Fatalf("reopened Turn = %+v, %v", turn, err)
	}
}

func TestSDKBoundaryIDRemainsIdempotentAcrossReopen(t *testing.T) {
	store := droids.NewMemoryStore()
	providers := newReadProviders()
	droid, err := droids.Spawn(t.Context(), "conversation_boundary_receipt", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
	})
	if err != nil {
		t.Fatal(err)
	}
	receipts := make([]string, 65)
	for index := range receipts {
		receipts[index] = fmt.Sprintf("bash_%032x", index)
	}
	boundary := droids.BoundaryMessage{
		ID: "bash_batch_0123456789abcdef0123456789abcdef", ReceiptIDs: receipts,
		Kind: "bash", Source: "test",
		Content: []droids.InputContent{droids.TextInput{Text: "durable boundary batch"}},
		Details: json.RawMessage(`{"status":"completed","exitCode":0}`),
	}
	if err := droid.Inform(t.Context(), boundary); err != nil {
		t.Fatal(err)
	}
	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := droids.Spawn(t.Context(), "conversation_boundary_receipt", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = reopened.Close() })
	if err := reopened.Inform(t.Context(), boundary); err != nil {
		t.Fatal(err)
	}
	snapshot, err := reopened.Snapshot(t.Context(), droids.SnapshotOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if snapshot.Pending.Boundary != 1 || len(snapshot.Pending.Boundaries) != 1 {
		t.Fatalf("pending boundaries = %+v, want one idempotent delivery", snapshot.Pending)
	}
	pending := snapshot.Pending.Boundaries[0]
	if pending.Message.ID != boundary.ID || pending.Message.Kind != boundary.Kind ||
		pending.Message.Source != boundary.Source || string(pending.Message.Details) != string(boundary.Details) ||
		len(pending.Message.ReceiptIDs) != len(receipts) || pending.Message.ReceiptIDs[len(receipts)-1] != receipts[len(receipts)-1] {
		t.Fatalf("pending boundary = %+v, want %+v", pending, boundary)
	}
	handle, err := reopened.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "continue"}}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	for _, receiptID := range []string{receipts[0], receipts[len(receipts)-1]} {
		status, err := reopened.BoundaryStatus(t.Context(), receiptID)
		if err != nil || status.Pending || status.TurnID != handle.TurnID() {
			t.Fatalf("receipt %q status = %+v, %v", receiptID, status, err)
		}
	}
	if _, err := handle.Wait(t.Context()); err != nil {
		t.Fatal(err)
	}
}

func TestSDKAbortPendingHookProducesReplayableTerminalContext(t *testing.T) {
	store := droids.NewMemoryStore()
	providers := newReadProviders()
	var toolRuns atomic.Int32
	hookStarted := make(chan struct{})
	droid, err := droids.Spawn(t.Context(), "conversation_abort_hook", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
		BeforeToolCall: func(ctx context.Context, _ droids.ToolContext, _ droids.ToolCall) (droids.BeforeToolResult, error) {
			close(hookStarted)
			<-ctx.Done()
			return droids.BeforeToolResult{}, ctx.Err()
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "read"},
	}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	<-hookStarted
	if err := droid.Abort(t.Context()); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil || outcome.Status != droids.ExecutionAborted {
		t.Fatalf("outcome = %+v, error = %v", outcome, err)
	}
	if err := droid.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := droids.Spawn(t.Context(), "conversation_abort_hook", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
	})
	if err != nil {
		t.Fatalf("reopen aborted droid: %v", err)
	}
	t.Cleanup(func() { _ = reopened.Close() })
	if err := reopened.Resume(t.Context()); err != nil {
		t.Fatalf("resume terminal droid: %v", err)
	}
	if toolRuns.Load() != 0 {
		t.Fatalf("aborted tool ran %d times", toolRuns.Load())
	}
}

func TestSDKDurableHookResumesAfterReopen(t *testing.T) {
	store := droids.NewMemoryStore()
	providers := newReadProviders()
	var toolRuns atomic.Int32
	hookStarted := make(chan struct{})
	var signalOnce sync.Once
	var firstContext droids.ToolContext
	first, err := droids.Spawn(t.Context(), "conversation_hook", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
		BeforeToolCall: func(ctx context.Context, call droids.ToolContext, _ droids.ToolCall) (droids.BeforeToolResult, error) {
			firstContext = call
			signalOnce.Do(func() { close(hookStarted) })
			<-ctx.Done()
			return droids.BeforeToolResult{}, ctx.Err()
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := first.Prompt(t.Context(), droids.Input{
		Content: []droids.InputContent{droids.TextInput{Text: "Read the fixture."}},
	}, droids.PromptOptions{}); err != nil {
		t.Fatal(err)
	}
	select {
	case <-hookStarted:
	case <-time.After(5 * time.Second):
		t.Fatal("before hook did not start")
	}
	if err := first.Shutdown(t.Context()); err != nil {
		t.Fatalf("Shutdown: %v", err)
	}
	if got := toolRuns.Load(); got != 0 {
		t.Fatalf("tool ran before approval: %d", got)
	}

	var resumedContext droids.ToolContext
	second, err := droids.Spawn(t.Context(), "conversation_hook", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
		BeforeToolCall: func(_ context.Context, call droids.ToolContext, _ droids.ToolCall) (droids.BeforeToolResult, error) {
			resumedContext = call
			return droids.BeforeToolResult{}, nil
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = second.Close() })
	if err := second.Resume(t.Context()); err != nil {
		t.Fatalf("Resume: %v", err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	state, err := second.WaitQuiescent(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if state.Kind != droids.QuiescentSettled {
		t.Fatalf("quiescent state = %q", state.Kind)
	}
	if got := toolRuns.Load(); got != 1 {
		t.Fatalf("tool executions = %d, want 1", got)
	}
	if resumedContext != firstContext || resumedContext.ToolCallID == "" {
		t.Fatalf("resumed tool context = %+v, want %+v", resumedContext, firstContext)
	}
}

func TestSDKPauseWinsRaceWithFinalResponse(t *testing.T) {
	providers := newSteeringProviders()
	droid, err := droids.Spawn(t.Context(), "conversation_pause_race", droids.Config{
		Model: resolvedTestModel(providers, "test/steer"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "initial"},
	}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	<-providers.started
	if err := droid.Pause(t.Context(), "operator requested"); err != nil {
		t.Fatal(err)
	}
	close(providers.release)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if outcome.Status != droids.ExecutionPaused {
		t.Fatalf("status = %q, want paused", outcome.Status)
	}
}

func TestSDKAbortWinsRaceWithFinalResponse(t *testing.T) {
	providers := newSteeringProviders()
	droid, err := droids.Spawn(t.Context(), "conversation_abort_race", droids.Config{
		Model: resolvedTestModel(providers, "test/steer"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "initial"},
	}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	<-providers.started
	if err := droid.Abort(t.Context()); err != nil {
		t.Fatal(err)
	}
	close(providers.release)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if outcome.Status != droids.ExecutionAborted {
		t.Fatalf("status = %q, want aborted", outcome.Status)
	}
}

func TestSDKSteeringKeepsNoToolResponseAlive(t *testing.T) {
	providers := newSteeringProviders()
	droid, err := droids.Spawn(t.Context(), "conversation_steer", droids.Config{
		Model: resolvedTestModel(providers, "test/steer"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	handle, err := droid.Prompt(t.Context(), droids.Input{
		Content: []droids.InputContent{droids.TextInput{Text: "initial"}},
	}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-providers.started:
	case <-time.After(5 * time.Second):
		t.Fatal("provider did not start")
	}
	if _, err := droid.Prompt(t.Context(), droids.Input{
		Content: []droids.InputContent{droids.TextInput{Text: "busy"}},
	}, droids.PromptOptions{}); !errors.Is(err, droids.ErrBusy) {
		t.Fatalf("default busy prompt error = %v", err)
	}
	steered, err := droid.Prompt(t.Context(), droids.Input{
		Content: []droids.InputContent{droids.TextInput{Text: "steering"}},
	}, droids.PromptOptions{Steer: true})
	if err != nil {
		t.Fatalf("steer: %v", err)
	}
	if steered.TurnID() != handle.TurnID() {
		t.Fatalf("steered turn = %q, want %q", steered.TurnID(), handle.TurnID())
	}
	close(providers.release)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("status = %q", outcome.Status)
	}
	requests := providers.Requests()
	if len(requests) != 2 {
		t.Fatalf("provider requests = %d, want 2", len(requests))
	}
	lastUser := requests[1].Messages[len(requests[1].Messages)-1].(droids.UserMessage)
	if text := lastUser.Content[0].(droids.TextInput).Text; text != "steering" {
		t.Fatalf("steering text = %q", text)
	}
}

func TestSDKSteeringRequiresActiveTurn(t *testing.T) {
	providers := newSteeringProviders()
	droid, err := droids.Spawn(t.Context(), "conversation_idle_steer", droids.Config{
		Store: droids.NewMemoryStore(), Model: resolvedTestModel(providers, "test/steer"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	if _, err := droid.Prompt(t.Context(), droids.Input{
		Content: []droids.InputContent{droids.TextInput{Text: "must not start"}},
	}, droids.PromptOptions{Steer: true}); !errors.Is(err, droids.ErrConflict) {
		t.Fatalf("idle steering error = %v, want conflict", err)
	}
	history, err := droid.History(t.Context(), droids.HistoryQuery{})
	if err != nil {
		t.Fatal(err)
	}
	if len(history.Messages) != 0 {
		t.Fatalf("idle steering persisted %d messages", len(history.Messages))
	}
}

func TestSDKLengthTruncatedToolCallGetsSyntheticResult(t *testing.T) {
	providers := &truncatedToolProviders{}
	var toolRuns atomic.Int32
	droid, err := droids.Spawn(t.Context(), "conversation_truncated", droids.Config{
		Model: resolvedTestModel(providers, "test/truncated"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "read"},
	}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %+v, droid error = %+v, wait error = %v", outcome, outcome.Error, err)
	}
	if toolRuns.Load() != 0 {
		t.Fatalf("truncated tool executed %d times", toolRuns.Load())
	}
	requests := providers.Requests()
	if len(requests) != 2 {
		t.Fatalf("provider requests = %d, want 2", len(requests))
	}
	result := requests[1].Messages[len(requests[1].Messages)-1].(droids.ToolResultMessage)
	if !result.IsError || !strings.Contains(result.Content[0].(droids.TextContent).Text, "not executed") {
		t.Fatalf("synthetic result = %+v", result)
	}
}

func TestSDKCycleBudgetPausesAndResumeRenewsIt(t *testing.T) {
	providers := newReadProviders()
	var toolRuns atomic.Int32
	droid, err := droids.Spawn(t.Context(), "conversation_budget", droids.Config{
		Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
		Execution: &droids.ExecutionPolicy{
			Budget:        droids.ExecutionBudget{MaxModelCycles: 1},
			ToolExecution: droids.ModeParallel, MaxParallelTools: 2,
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	handle, err := droid.Prompt(t.Context(), droids.Input{
		Content: []droids.InputContent{droids.TextInput{Text: "Read the fixture."}},
	}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	paused, err := handle.Wait(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if paused.Status != droids.ExecutionPaused {
		t.Fatalf("first outcome = %q, want paused", paused.Status)
	}
	if err := droid.Resume(t.Context()); err != nil {
		t.Fatal(err)
	}
	state, err := droid.WaitQuiescent(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if state.Kind != droids.QuiescentSettled {
		t.Fatalf("quiescent state = %q", state.Kind)
	}
	if got := toolRuns.Load(); got != 1 {
		t.Fatalf("tool executions = %d, want 1", got)
	}
}

func TestSDKRunsMoreThanOneHundredModelCycles(t *testing.T) {
	providers := &longLoopProviders{toolCycles: 105}
	var toolRuns atomic.Int32
	droid, err := droids.Spawn(t.Context(), "conversation_long", droids.Config{
		Model: resolvedTestModel(providers, "test/long"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "continue until done"},
	}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("status = %q: %+v", outcome.Status, outcome.Error)
	}
	if providers.calls.Load() != 106 || toolRuns.Load() != 105 {
		t.Fatalf("provider calls=%d tool calls=%d", providers.calls.Load(), toolRuns.Load())
	}
}

func TestSDKRetriesTransientProviderFailure(t *testing.T) {
	providers := &retryProviders{}
	droid, err := droids.Spawn(t.Context(), "conversation_retry", droids.Config{
		Model: resolvedTestModel(providers, "test/retry"),
		Retry: &droids.RetryPolicy{
			Enabled: true, MaxRetries: 1, BaseDelay: 2 * time.Second, MaxDelay: 2 * time.Second,
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	subscription, err := droid.Subscribe(t.Context(), droids.SubscribeOptions{Buffer: 32})
	if err != nil {
		t.Fatal(err)
	}
	defer subscription.Close()
	handle, err := droid.Prompt(t.Context(), droids.Input{
		Content: []droids.InputContent{droids.TextInput{Text: "retry"}},
	}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	var scheduled struct {
		Retry   int       `json:"retry"`
		RetryAt time.Time `json:"retry_at"`
	}
	for scheduled.Retry == 0 {
		select {
		case envelope := <-subscription.Events():
			event, ok := envelope.Event.(droids.LifecycleEvent)
			if !ok || event.Kind != "attempt.retry_scheduled" {
				continue
			}
			if err := json.Unmarshal(event.Data, &scheduled); err != nil {
				t.Fatal(err)
			}
		case <-ctx.Done():
			t.Fatal("retry schedule event was not delivered")
		}
	}
	snapshot, err := droid.Snapshot(ctx, droids.SnapshotOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if snapshot.Active == nil || snapshot.Active.Retry == nil || snapshot.Active.Retry.Count != scheduled.Retry ||
		!snapshot.Active.Retry.RetryAt.Equal(scheduled.RetryAt) {
		t.Fatalf("retry snapshot = %+v, scheduled = %+v", snapshot.Active, scheduled)
	}
	outcome, err := handle.Wait(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("status = %q, error = %+v", outcome.Status, outcome.Error)
	}
	if providers.calls.Load() != 2 {
		t.Fatalf("provider calls = %d, want 2", providers.calls.Load())
	}
}

func TestSDKSettlementFailureReturnsWaitAndShutdownErrors(t *testing.T) {
	store := &failSettlementStore{Store: droids.NewMemoryStore()}
	providers := &retryProviders{alwaysSucceed: true}
	droid, err := droids.Spawn(t.Context(), "conversation_settlement_failure", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/retry"),
	})
	if err != nil {
		t.Fatal(err)
	}
	store.failNext.Store(true)
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "complete"},
	}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if _, err := handle.Wait(ctx); err == nil {
		t.Fatalf("Wait error = %v", err)
	}
	if err := droid.Shutdown(ctx); err == nil {
		t.Fatalf("Shutdown error = %v", err)
	}
}

func TestSDKRawToolResultFailureBlocksContinuation(t *testing.T) {
	store := &failRawResultStore{Store: droids.NewMemoryStore()}
	providers := newReadProviders()
	var toolRuns atomic.Int32
	droid, err := droids.Spawn(t.Context(), "conversation_raw_failure", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/read"),
		Tools: []droids.AnyTool{readOnlyTool(&toolRuns)},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	store.failNext.Store(true)
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "read"},
	}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if outcome.Status != droids.ExecutionInterrupted {
		t.Fatalf("status = %q, want interrupted", outcome.Status)
	}
	if toolRuns.Load() != 1 {
		t.Fatalf("tool executions = %d, want 1", toolRuns.Load())
	}
	if err := droid.Resume(t.Context()); !errors.Is(err, droids.ErrUnsafeContinuation) {
		t.Fatalf("Resume error = %v, want ErrUnsafeContinuation", err)
	}
	if _, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "new work"},
	}}, droids.PromptOptions{}); !errors.Is(err, droids.ErrBusy) {
		t.Fatalf("Prompt error = %v, want ErrBusy", err)
	}
	// The interrupted turn stays with its source; a fork starts from the
	// settled boundary before it.
	forked, err := droid.Fork(t.Context(), "conversation_raw_failure_fork", droids.ForkOptions{})
	if err != nil {
		t.Fatalf("Fork interrupted droid error = %v, want a fork from the settled boundary", err)
	}
	if snapshot, err := forked.Droid.Snapshot(t.Context(), droids.SnapshotOptions{}); err != nil || snapshot.Active != nil || snapshot.Context.Messages != 0 {
		t.Fatalf("fork of interrupted droid = %+v, %v; want a ready child without the interrupted turn", snapshot, err)
	}
	_ = forked.Droid.Close()
	if err := droid.Abort(t.Context()); err != nil {
		t.Fatal(err)
	}
}

func TestSDKReconcilesAmbiguousCommit(t *testing.T) {
	store := &ambiguousStore{Store: droids.NewMemoryStore()}
	providers := &retryProviders{alwaysSucceed: true}
	droid, err := droids.Spawn(t.Context(), "conversation_ambiguous", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/retry"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	store.failNext.Store(true)
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "complete"},
	}}, droids.PromptOptions{})
	if err != nil {
		t.Fatalf("Prompt after committed error: %v", err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	outcome, err := handle.Wait(ctx)
	if err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %+v, error = %v", outcome, err)
	}
}

func TestSDKSubscriptionReplaysAndFollowsDurableEvents(t *testing.T) {
	providers := &retryProviders{alwaysSucceed: true}
	droid, err := droids.Spawn(t.Context(), "conversation_subscription", droids.Config{
		Model: resolvedTestModel(providers, "test/retry"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	subscription, err := droid.Subscribe(t.Context(), droids.SubscribeOptions{})
	if err != nil {
		t.Fatal(err)
	}
	defer subscription.Close()
	first := <-subscription.Events()
	if !first.Durable || first.Sequence != 1 || first.Event.(droids.LifecycleEvent).Kind != "conversation.created" {
		t.Fatalf("first event = %+v", first)
	}
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
		droids.TextInput{Text: "complete"},
	}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if _, err := handle.Wait(ctx); err != nil {
		t.Fatal(err)
	}
	foundSettled := false
	for !foundSettled {
		select {
		case envelope := <-subscription.Events():
			if event, ok := envelope.Event.(droids.LifecycleEvent); ok && event.Kind == "execution.settled" {
				foundSettled = true
			}
		case <-ctx.Done():
			t.Fatal("settlement event was not delivered")
		}
	}
}

func TestSDKAutomaticCompactionPreservesHistory(t *testing.T) {
	providers := &compactionProviders{}
	droid, err := droids.Spawn(t.Context(), "conversation_compaction", droids.Config{
		Model: resolvedTestModel(providers, "test/compact"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	for index := range 4 {
		handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
			droids.TextInput{Text: strings.Repeat(string(rune('a'+index)), 450)},
		}}, droids.PromptOptions{})
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
		outcome, waitErr := handle.Wait(ctx)
		cancel()
		if waitErr != nil {
			t.Fatal(waitErr)
		}
		if outcome.Status != droids.ExecutionCompleted {
			t.Fatalf("prompt %d status = %q: %+v", index, outcome.Status, outcome.Error)
		}
	}
	if providers.compactions.Load() == 0 {
		t.Fatal("automatic compaction did not run")
	}
	history, err := droid.History(t.Context(), droids.HistoryQuery{Limit: 20})
	if err != nil {
		t.Fatal(err)
	}
	if len(history.Messages) != 8 {
		t.Fatalf("diagnostic messages = %d, want 8", len(history.Messages))
	}
	snapshot, err := droid.Snapshot(t.Context(), droids.SnapshotOptions{RecentMessageLimit: 20})
	if err != nil {
		t.Fatal(err)
	}
	if snapshot.Context.CheckpointID == "" || snapshot.Context.Messages >= len(history.Messages) {
		t.Fatalf("compacted context = %+v, history=%d", snapshot.Context, len(history.Messages))
	}
	wantUsage := int(providers.calls.Load() + providers.compactions.Load())
	if snapshot.Usage.TotalTokens != wantUsage {
		t.Fatalf("cumulative usage = %+v, want total tokens %d", snapshot.Usage, wantUsage)
	}
	forked, err := droid.Fork(t.Context(), "conversation_compaction_fork", droids.ForkOptions{})
	if err != nil {
		t.Fatalf("fork compacted droid: %v", err)
	}
	t.Cleanup(func() { _ = forked.Droid.Close() })
	forkSnapshot, err := forked.Droid.Snapshot(t.Context(), droids.SnapshotOptions{RecentMessageLimit: 20})
	if err != nil {
		t.Fatal(err)
	}
	if forkSnapshot.Context.CheckpointID != snapshot.Context.CheckpointID || forkSnapshot.Context.Messages != snapshot.Context.Messages {
		t.Fatalf("fork compacted context = %+v, want %+v", forkSnapshot.Context, snapshot.Context)
	}
	forkHistory, err := forked.Droid.History(t.Context(), droids.HistoryQuery{Limit: 20})
	if err != nil {
		t.Fatal(err)
	}
	if len(forkHistory.Messages) != len(history.Messages) {
		t.Fatalf("fork compacted history = %d, want %d", len(forkHistory.Messages), len(history.Messages))
	}
}

type failSettlementStore struct {
	droids.Store
	failNext atomic.Bool
}

func (s *failSettlementStore) Commit(ctx context.Context, request droids.CommitRequest) (droids.CommitResult, error) {
	for _, event := range request.Events {
		if event.Kind == "execution.settled" && s.failNext.CompareAndSwap(true, false) {
			return droids.CommitResult{}, errors.New("simulated settlement persistence failure")
		}
	}
	return s.Store.Commit(ctx, request)
}

type failRawResultStore struct {
	droids.Store
	failNext atomic.Bool
}

func (s *failRawResultStore) Commit(ctx context.Context, request droids.CommitRequest) (droids.CommitResult, error) {
	for _, event := range request.Events {
		if event.Kind == "tool.raw_result" && s.failNext.CompareAndSwap(true, false) {
			return droids.CommitResult{}, errors.New("simulated raw result persistence failure")
		}
	}
	return s.Store.Commit(ctx, request)
}

type ambiguousStore struct {
	droids.Store
	failNext atomic.Bool
}

func (s *ambiguousStore) Commit(ctx context.Context, request droids.CommitRequest) (droids.CommitResult, error) {
	result, err := s.Store.Commit(ctx, request)
	if err == nil && s.failNext.CompareAndSwap(true, false) {
		return droids.CommitResult{}, errors.New("simulated response loss after commit")
	}
	return result, err
}

type readArgs struct {
	Path string `json:"path" jsonschema:"required"`
}

func readOnlyTool(runs *atomic.Int32) droids.AnyTool {
	return droids.MustTool(droids.Tool[readArgs]{
		Name: "read_fixture", Description: "Read a fixture without modifying it.",
		Execute: func(context.Context, droids.ToolContext, readArgs, droids.ToolUpdate) (droids.ToolResult, error) {
			runs.Add(1)
			return droids.ToolText("fixture contents"), nil
		},
	})
}

type reactionProviders struct {
	mu       sync.Mutex
	requests []droids.Request
}

func (p *reactionProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *reactionProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, errors.New("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (p *reactionProviders) Model(id string) (droids.Model, bool) {
	return p.model(), id == "test/reaction" || id == "reaction"
}
func (*reactionProviders) RefreshModels(context.Context) error { return nil }
func (p *reactionProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	p.mu.Lock()
	p.requests = append(p.requests, request)
	p.mu.Unlock()
	return sdkStaticStream(droids.AssistantMessage{
		Provider: "test", Model: "reaction", StopReason: droids.StopReasonStop,
		Content: []droids.AssistantContent{droids.TextContent{Text: "Reaction complete."}},
	})
}
func (*reactionProviders) model() droids.Model {
	return droids.Model{ID: "reaction", Provider: "test", API: droids.ModelAPIOpenAIResponses, ContextWindow: 128_000, MaxOutputTokens: 8_192}
}

type readProviders struct {
	mu       sync.Mutex
	requests []droids.Request
}

func newReadProviders() *readProviders { return &readProviders{} }

func (p *readProviders) ID() string             { return "test" }
func (p *readProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *readProviders) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}
func (p *readProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, errors.New("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (p *readProviders) Model(id string) (droids.Model, bool) {
	if id == "test/read" || id == "read" {
		return p.model(), true
	}
	return droids.Model{}, false
}
func (p *readProviders) RefreshModels(context.Context) error { return nil }
func (p *readProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	p.mu.Lock()
	p.requests = append(p.requests, request)
	call := len(p.requests)
	p.mu.Unlock()
	if call == 1 {
		return sdkStaticStream(droids.AssistantMessage{
			Provider: "test", Model: "read", StopReason: droids.StopReasonToolUse,
			Content: []droids.AssistantContent{droids.ToolCall{
				ID: "call_read_fixture", Name: "read_fixture", Arguments: []byte(`{"path":"fixture.txt"}`),
			}},
		})
	}
	return sdkStaticStream(droids.AssistantMessage{
		Provider: "test", Model: "read", StopReason: droids.StopReasonStop,
		Content: []droids.AssistantContent{droids.TextContent{Text: "Read complete."}},
	})
}
func (p *readProviders) model() droids.Model {
	return droids.Model{
		ID: "read", Provider: "test", API: droids.ModelAPIOpenAIResponses,
		ContextWindow: 128_000, MaxOutputTokens: 8_192,
	}
}

type readStream struct {
	message droids.AssistantMessage
}

func sdkStaticStream(message droids.AssistantMessage) droids.Stream {
	return &readStream{message: message}
}
func (s *readStream) Events() <-chan droids.StreamEvent {
	events := make(chan droids.StreamEvent, 2)
	events <- droids.StreamStart{Partial: droids.AssistantMessage{Provider: s.message.Provider, Model: s.message.Model}}
	events <- droids.StreamDone{Message: s.message}
	close(events)
	return events
}
func (s *readStream) Result() droids.AssistantMessage { return s.message }

type steeringProviders struct {
	mu       sync.Mutex
	requests []droids.Request
	started  chan struct{}
	release  chan struct{}
	// blockCall is the provider call that waits for release; zero means the first.
	blockCall int
}

func newSteeringProviders() *steeringProviders {
	return &steeringProviders{started: make(chan struct{}), release: make(chan struct{})}
}
func (p *steeringProviders) ID() string             { return "test" }
func (p *steeringProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *steeringProviders) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}
func (p *steeringProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, errors.New("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (p *steeringProviders) Model(id string) (droids.Model, bool) {
	if id == "test/steer" || id == "steer" {
		return p.model(), true
	}
	return droids.Model{}, false
}
func (p *steeringProviders) RefreshModels(context.Context) error { return nil }
func (p *steeringProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	p.mu.Lock()
	p.requests = append(p.requests, request)
	call := len(p.requests)
	p.mu.Unlock()
	message := droids.AssistantMessage{
		Provider: "test", Model: "steer", StopReason: droids.StopReasonStop,
		Content: []droids.AssistantContent{droids.TextContent{Text: "complete"}},
	}
	if call == max(p.blockCall, 1) {
		return &blockingReadStream{message: message, started: p.started, release: p.release}
	}
	return sdkStaticStream(message)
}
func (p *steeringProviders) model() droids.Model {
	return droids.Model{
		ID: "steer", Provider: "test", API: droids.ModelAPIOpenAIResponses,
		ContextWindow: 128_000, MaxOutputTokens: 8_192,
	}
}
func (p *steeringProviders) Requests() []droids.Request {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]droids.Request(nil), p.requests...)
}

type blockingReadStream struct {
	message droids.AssistantMessage
	started chan struct{}
	release chan struct{}
}

func (s *blockingReadStream) Events() <-chan droids.StreamEvent {
	events := make(chan droids.StreamEvent, 2)
	go func() {
		events <- droids.StreamStart{Partial: droids.AssistantMessage{Provider: s.message.Provider, Model: s.message.Model}}
		close(s.started)
		<-s.release
		events <- droids.StreamDone{Message: s.message}
		close(events)
	}()
	return events
}
func (s *blockingReadStream) Result() droids.AssistantMessage { return s.message }

type truncatedToolProviders struct {
	mu       sync.Mutex
	requests []droids.Request
}

func (p *truncatedToolProviders) ID() string             { return "test" }
func (p *truncatedToolProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *truncatedToolProviders) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}
func (p *truncatedToolProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, errors.New("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (p *truncatedToolProviders) Model(id string) (droids.Model, bool) {
	if id == "test/truncated" || id == "truncated" {
		return p.model(), true
	}
	return droids.Model{}, false
}
func (p *truncatedToolProviders) RefreshModels(context.Context) error { return nil }
func (p *truncatedToolProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	p.mu.Lock()
	p.requests = append(p.requests, request)
	call := len(p.requests)
	p.mu.Unlock()
	if call == 1 {
		return sdkStaticStream(droids.AssistantMessage{
			Provider: "test", Model: "truncated", StopReason: droids.StopReasonLength,
			Content: []droids.AssistantContent{droids.ToolCall{
				Name: "read_fixture", Arguments: []byte(`{"path":"fix`),
			}},
		})
	}
	return sdkStaticStream(droids.AssistantMessage{
		Provider: "test", Model: "truncated", StopReason: droids.StopReasonStop,
		Content: []droids.AssistantContent{droids.TextContent{Text: "recovered"}},
	})
}
func (p *truncatedToolProviders) model() droids.Model {
	return droids.Model{
		ID: "truncated", Provider: "test", API: droids.ModelAPIOpenAIResponses,
		ContextWindow: 128_000, MaxOutputTokens: 8_192,
	}
}
func (p *truncatedToolProviders) Requests() []droids.Request {
	p.mu.Lock()
	defer p.mu.Unlock()
	return append([]droids.Request(nil), p.requests...)
}

type longLoopProviders struct {
	calls      atomic.Int32
	toolCycles int32
}

func (p *longLoopProviders) ID() string             { return "test" }
func (p *longLoopProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *longLoopProviders) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}
func (p *longLoopProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, errors.New("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (p *longLoopProviders) Model(id string) (droids.Model, bool) {
	if id == "test/long" || id == "long" {
		return p.model(), true
	}
	return droids.Model{}, false
}
func (p *longLoopProviders) RefreshModels(context.Context) error { return nil }
func (p *longLoopProviders) Stream(context.Context, droids.Model, droids.Request) droids.Stream {
	call := p.calls.Add(1)
	if call <= p.toolCycles {
		return sdkStaticStream(droids.AssistantMessage{
			Provider: "test", Model: "long", StopReason: droids.StopReasonToolUse,
			Content: []droids.AssistantContent{droids.ToolCall{
				ID: droids.ToolCallID(fmt.Sprintf("call_%03d", call)), Name: "read_fixture",
				Arguments: []byte(`{"path":"fixture.txt"}`),
			}},
		})
	}
	return sdkStaticStream(droids.AssistantMessage{
		Provider: "test", Model: "long", StopReason: droids.StopReasonStop,
		Content: []droids.AssistantContent{droids.TextContent{Text: "done"}},
	})
}
func (p *longLoopProviders) model() droids.Model {
	return droids.Model{
		ID: "long", Provider: "test", API: droids.ModelAPIOpenAIResponses,
		ContextWindow: 1_000_000, MaxOutputTokens: 8_192,
	}
}

type retryProviders struct {
	calls         atomic.Int32
	alwaysSucceed bool
}

func (p *retryProviders) ID() string             { return "test" }
func (p *retryProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *retryProviders) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}
func (p *retryProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, errors.New("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (p *retryProviders) Model(id string) (droids.Model, bool) {
	if id == "test/retry" || id == "retry" {
		return p.model(), true
	}
	return droids.Model{}, false
}
func (p *retryProviders) RefreshModels(context.Context) error { return nil }
func (p *retryProviders) Stream(context.Context, droids.Model, droids.Request) droids.Stream {
	if p.calls.Add(1) == 1 && !p.alwaysSucceed {
		return sdkStaticStream(droids.AssistantMessage{
			Provider: "test", Model: "retry", StopReason: droids.StopReasonError,
			ErrorKind: droids.ErrorTransport, ErrorMessage: "temporary transport failure",
		})
	}
	return sdkStaticStream(droids.AssistantMessage{
		Provider: "test", Model: "retry", StopReason: droids.StopReasonStop,
		Content: []droids.AssistantContent{droids.TextContent{Text: "recovered"}},
	})
}
func (p *retryProviders) model() droids.Model {
	return droids.Model{
		ID: "retry", Provider: "test", API: droids.ModelAPIOpenAIResponses,
		ContextWindow: 128_000, MaxOutputTokens: 8_192,
	}
}

type compactionProviders struct {
	calls       atomic.Int32
	compactions atomic.Int32
}

func (p *compactionProviders) ID() string             { return "test" }
func (p *compactionProviders) Models() []droids.Model { return []droids.Model{p.model()} }
func (p *compactionProviders) ValidateReplay(context.Context, droids.Model, []droids.Message) error {
	return nil
}
func (p *compactionProviders) Resolve(id string) (droids.Model, error) {
	model, ok := p.Model(id)
	if !ok {
		return droids.Model{}, errors.New("unknown model")
	}
	return droids.BindModel(droids.AdaptProvider("test", p.Models(), p.Stream), model)
}
func (p *compactionProviders) Model(id string) (droids.Model, bool) {
	if id == "test/compact" || id == "compact" {
		return p.model(), true
	}
	return droids.Model{}, false
}
func (p *compactionProviders) RefreshModels(context.Context) error { return nil }
func (p *compactionProviders) Stream(_ context.Context, _ droids.Model, request droids.Request) droids.Stream {
	p.calls.Add(1)
	if strings.Contains(request.SystemPrompt, "Summarize the supplied conversation") {
		p.compactions.Add(1)
		return sdkStaticStream(droids.AssistantMessage{
			Provider: "test", Model: "compact", StopReason: droids.StopReasonStop,
			Content: []droids.AssistantContent{droids.TextContent{Text: "Earlier prompts contained repeated test data."}},
			Usage:   droids.Usage{Input: 1, Output: 1, TotalTokens: 2},
		})
	}
	return sdkStaticStream(droids.AssistantMessage{
		Provider: "test", Model: "compact", StopReason: droids.StopReasonStop,
		Content: []droids.AssistantContent{droids.TextContent{Text: "ok"}},
		Usage:   droids.Usage{TotalTokens: 1},
	})
}
func (p *compactionProviders) model() droids.Model {
	return droids.Model{
		ID: "compact", Provider: "test", API: droids.ModelAPIOpenAIResponses,
		ContextWindow: 1_000, MaxInputTokens: 900, MaxOutputTokens: 64,
	}
}

func TestSDKReviseBoundaryReplacesOnlyAPendingBoundary(t *testing.T) {
	providers := &reactionProviders{}
	store := droids.NewMemoryStore()
	droid, err := droids.Spawn(t.Context(), "conversation_revise", droids.Config{
		Store: store, Model: resolvedTestModel(providers, "test/reaction"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	boundary := droids.BoundaryMessage{
		ID: "update_1", Kind: "resource_updated", Source: "docs",
		Content: []droids.InputContent{droids.TextInput{Text: "notes://a changed"}},
		Details: json.RawMessage(`{"uris":["notes://a"]}`),
	}
	if err := droid.Inform(t.Context(), boundary); err != nil {
		t.Fatal(err)
	}
	revised := boundary
	revised.Content = []droids.InputContent{droids.TextInput{Text: "notes://a and notes://b changed"}}
	revised.Details = json.RawMessage(`{"uris":["notes://a","notes://b"]}`)
	if ok, err := droid.ReviseBoundary(t.Context(), revised); err != nil || !ok {
		t.Fatalf("revise pending = %v, %v; want true", ok, err)
	}
	moved := revised
	moved.Source = "other"
	if _, err := droid.ReviseBoundary(t.Context(), moved); err == nil {
		t.Fatal("revising a boundary's source succeeded")
	}
	snapshot, err := droid.Snapshot(t.Context(), droids.SnapshotOptions{RecentMessageLimit: 1})
	if err != nil {
		t.Fatal(err)
	}
	if len(snapshot.Pending.Boundaries) != 1 {
		t.Fatalf("pending boundaries = %+v, want one", snapshot.Pending.Boundaries)
	}
	pending := snapshot.Pending.Boundaries[0].Message
	if string(pending.Details) != `{"uris":["notes://a","notes://b"]}` || !onlyText(pending.Content, "notes://a and notes://b changed") {
		t.Fatalf("pending boundary = %+v", pending)
	}
	if status, err := droid.BoundaryStatus(t.Context(), boundary.ID); err != nil || !status.Received || !status.Pending {
		t.Fatalf("revised boundary status = %+v, %v", status, err)
	}

	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "go"}}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if outcome, err := handle.Wait(t.Context()); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %#v, %v", outcome, err)
	}
	providers.mu.Lock()
	var read string
	for _, message := range providers.requests[0].Messages {
		if context, ok := message.(droids.ContextMessage); ok && context.BoundaryID == boundary.ID {
			for _, content := range context.Content {
				if text, ok := content.(droids.TextInput); ok {
					read += text.Text + "\n"
				}
			}
		}
	}
	providers.mu.Unlock()
	if !strings.Contains(read, "notes://a and notes://b changed") {
		t.Fatalf("model read %q, want the revised boundary", read)
	}
	late := revised
	late.Content = []droids.InputContent{droids.TextInput{Text: "too late"}}
	if ok, err := droid.ReviseBoundary(t.Context(), late); err != nil || ok {
		t.Fatalf("revise consumed = %v, %v; want false", ok, err)
	}
	if ok, err := droid.ReviseBoundary(t.Context(), droids.BoundaryMessage{ID: "never", Kind: "resource_updated"}); err != nil || ok {
		t.Fatalf("revise unknown = %v, %v; want false", ok, err)
	}
}

// A turn reads either the latest revision of a boundary or none: every
// revision that reports success before the turn consumes it reaches the
// model, and every later one reports false. Revising with the same content
// again succeeds without changing what the model reads.
func TestSDKReviseBoundaryRacesConsumption(t *testing.T) {
	providers := &reactionProviders{}
	droid, err := droids.Spawn(t.Context(), "conversation_revise_race", droids.Config{
		Store: droids.NewMemoryStore(), Model: resolvedTestModel(providers, "test/reaction"),
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })
	revision := func(n int) droids.BoundaryMessage {
		return droids.BoundaryMessage{
			ID: "update_race", Kind: "resource_updated", Source: "docs",
			Content: []droids.InputContent{droids.TextInput{Text: fmt.Sprintf("revision %d", n)}},
		}
	}
	if err := droid.Inform(t.Context(), revision(0)); err != nil {
		t.Fatal(err)
	}
	if ok, err := droid.ReviseBoundary(t.Context(), revision(0)); err != nil || !ok {
		t.Fatalf("revise unchanged = %v, %v; want true", ok, err)
	}
	lastAccepted := make(chan int, 1)
	revising := make(chan struct{})
	go func() {
		last := 0
		for n := 1; ; n++ {
			ok, err := droid.ReviseBoundary(t.Context(), revision(n))
			if err != nil {
				t.Errorf("revise %d: %v", n, err)
				break
			}
			if !ok {
				break
			}
			last = n
			if n == 10 {
				close(revising)
			}
		}
		if last < 10 {
			close(revising)
		}
		lastAccepted <- last
	}()
	<-revising
	handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{droids.TextInput{Text: "go"}}}, droids.PromptOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if outcome, err := handle.Wait(t.Context()); err != nil || outcome.Status != droids.ExecutionCompleted {
		t.Fatalf("outcome = %#v, %v", outcome, err)
	}
	last := <-lastAccepted
	providers.mu.Lock()
	var read []string
	for _, message := range providers.requests[0].Messages {
		if context, ok := message.(droids.ContextMessage); ok && context.BoundaryID == "update_race" {
			for _, content := range context.Content[1:] {
				read = append(read, content.(droids.TextInput).Text)
			}
		}
	}
	providers.mu.Unlock()
	if want := fmt.Sprintf("revision %d", last); len(read) != 1 || read[0] != want {
		t.Fatalf("model read %q, want %q", read, want)
	}
}

func onlyText(content []droids.InputContent, want string) bool {
	return len(content) == 1 && content[0] == droids.InputContent(droids.TextInput{Text: want})
}
