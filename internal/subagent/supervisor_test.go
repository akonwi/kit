package subagent_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"maps"
	"path/filepath"
	"slices"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
	"github.com/akonwi/kit/internal/subagent"
)

func TestSupervisorSteersActiveConversationAndWaitsForIdle(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "steering")
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(store, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	conversation, task, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "initial", time.Now().UTC()))
	if err != nil {
		t.Fatal(err)
	}
	if started := waitStarted(t, factory.started); started != task.ID {
		t.Fatalf("started task = %q, want %q", started, task.ID)
	}
	steered, err := supervisor.Steer(t.Context(), conversation.ID, "change direction")
	if err != nil || steered.ActiveTaskID != task.ID {
		t.Fatalf("steer = %#v, %v", steered, err)
	}
	select {
	case message := <-factory.steered:
		if message != "change direction" {
			t.Fatalf("steering message = %q", message)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("active child was not steered")
	}
	factory.release(task.ID)
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	settled, err := supervisor.WaitConversation(ctx, conversation.ID)
	cancel()
	if err != nil || settled.ActiveTaskID != "" || settled.QueuedTasks != 0 || settled.State != subagent.ConversationIdle {
		t.Fatalf("settled conversation = %#v, %v", settled, err)
	}
	startedAt := time.Now()
	if immediate, err := supervisor.WaitConversation(t.Context(), conversation.ID); err != nil || immediate.State != subagent.ConversationIdle || time.Since(startedAt) > 100*time.Millisecond {
		t.Fatalf("immediate idle wait = %#v, %v", immediate, err)
	}
}

func TestSupervisorConfiguresActiveThinkingAfterCommit(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "configure-thinking")
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(store, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	conversation, task, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "initial", time.Now().UTC()))
	if err != nil {
		t.Fatal(err)
	}
	waitStarted(t, factory.started)
	high := "high"
	configured, err := supervisor.Configure(t.Context(), conversation.ID, conversation.Generation,
		subagent.ConfigurationPatch{ThinkingLevel: &high}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if configured.Conversation.ThinkingLevel != "high" {
		t.Fatalf("thinking = %q", configured.Conversation.ThinkingLevel)
	}
	select {
	case thinking := <-factory.configured:
		if thinking != "high" {
			t.Fatalf("runtime thinking = %q", thinking)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("active child was not reconfigured")
	}
	persisted, err := store.Conversation(t.Context(), conversation.ID)
	if err != nil || persisted.ThinkingLevel != "high" {
		t.Fatalf("persisted = %#v, %v", persisted, err)
	}
	factory.release(task.ID)
}

func TestSupervisorReturnsAppliedThinkingWithWarningWhenLiveRuntimeFails(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "configure-thinking-failure")
	factory := newGatedChildFactory()
	factory.configureErr = errors.New("live reconfiguration failed")
	supervisor, err := subagent.NewSupervisor(store, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	conversation, _, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "initial", time.Now().UTC()))
	if err != nil {
		t.Fatal(err)
	}
	waitStarted(t, factory.started)
	high := "high"
	result, err := supervisor.Configure(t.Context(), conversation.ID, conversation.Generation, subagent.ConfigurationPatch{ThinkingLevel: &high}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Conversation.ThinkingLevel != high || result.Warning == "" {
		t.Fatalf("configuration result = %#v", result)
	}
	persisted, err := store.Conversation(t.Context(), conversation.ID)
	if err != nil || persisted.ThinkingLevel != high {
		t.Fatalf("persisted = %#v, %v", persisted, err)
	}
}

func TestSupervisorPreparesSettledModelChangeAndPreservesThinking(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "configure-model")
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(store, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	conversation, task, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "initial", time.Now().UTC()))
	if err != nil {
		t.Fatal(err)
	}
	waitStarted(t, factory.started)
	factory.release(task.ID)
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	conversation, err = supervisor.WaitConversation(ctx, conversation.ID)
	cancel()
	if err != nil {
		t.Fatal(err)
	}
	model := "test/other"
	configured, err := supervisor.Configure(t.Context(), conversation.ID, conversation.Generation,
		subagent.ConfigurationPatch{Model: &model}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if configured.Conversation.Model != model || configured.Conversation.ThinkingLevel != conversation.ThinkingLevel || !configured.Compacted || configured.CheckpointID != "checkpoint_test" {
		t.Fatalf("configured = %#v", configured)
	}
	select {
	case prepared := <-factory.prepared:
		if prepared.Model != model || prepared.ThinkingLevel != conversation.ThinkingLevel {
			t.Fatalf("prepared = %#v", prepared)
		}
	default:
		t.Fatal("model change was not prepared")
	}
}

func TestSupervisorModelTransitionBlocksConcurrentAdmissionUntilCommit(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "configure-model-admission")
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(store, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	conversation, task, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "initial", time.Now().UTC()))
	if err != nil {
		t.Fatal(err)
	}
	waitStarted(t, factory.started)
	factory.release(task.ID)
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	conversation, err = supervisor.WaitConversation(ctx, conversation.ID)
	cancel()
	if err != nil {
		t.Fatal(err)
	}
	factory.prepareRelease = make(chan struct{})
	model := "test/other"
	configured := make(chan error, 1)
	go func() {
		_, err := supervisor.Configure(t.Context(), conversation.ID, conversation.Generation, subagent.ConfigurationPatch{Model: &model}, nil)
		configured <- err
	}()
	select {
	case <-factory.prepared:
	case <-time.After(3 * time.Second):
		t.Fatal("model preparation did not start")
	}
	if err := supervisor.BeginOwnerDeletion(owner); !errors.Is(err, subagent.ErrConflict) {
		t.Fatalf("BeginOwnerDeletion() during model transition = %v, want conflict", err)
	}
	admitted := make(chan error, 1)
	go func() {
		_, _, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "follow-up", time.Now().UTC()))
		admitted <- err
	}()
	select {
	case err := <-admitted:
		t.Fatalf("admission completed during model transition: %v", err)
	case <-time.After(50 * time.Millisecond):
	}
	close(factory.prepareRelease)
	if err := <-configured; err != nil {
		t.Fatal(err)
	}
	if err := <-admitted; err != nil {
		t.Fatal(err)
	}
	persisted, err := store.Conversation(t.Context(), conversation.ID)
	if err != nil || persisted.Model != model {
		t.Fatalf("persisted = %#v, %v", persisted, err)
	}
}

func TestWaitConversationDoesNotMissCompletionNotification(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "wait-notification")
	repository := &conversationGateRepository{Repository: store}
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(repository, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	conversation, task, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "initial", time.Now().UTC()))
	if err != nil {
		t.Fatal(err)
	}
	waitStarted(t, factory.started)
	repository.arm()
	waitDone := make(chan error, 1)
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_, waitErr := supervisor.WaitConversation(ctx, conversation.ID)
		waitDone <- waitErr
	}()
	select {
	case <-repository.read:
	case <-time.After(3 * time.Second):
		t.Fatal("wait did not read running conversation")
	}
	factory.release(task.ID)
	deadline := time.Now().Add(3 * time.Second)
	for {
		current, loadErr := store.Task(t.Context(), task.ID)
		if loadErr == nil && subagent.TerminalTask(current.State) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("task did not complete while wait read was suspended")
		}
		time.Sleep(time.Millisecond)
	}
	close(repository.release)
	select {
	case err := <-waitDone:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("wait missed completion notification")
	}
}

func TestSupervisorRunsEveryEligibleChildAtOnceInFairFIFOOrder(t *testing.T) {
	store := openSupervisorStore(t)
	ownerA := createSupervisorOwner(t, store, "a")
	ownerB := createSupervisorOwner(t, store, "b")
	limits := subagent.Limits{PerConversationQueue: 8, PerSessionQueue: 8, GlobalQueue: 16}
	base := time.Now().Add(-time.Minute)
	admit := func(owner, agent, message string, offset time.Duration) (subagent.Conversation, subagent.Task) {
		t.Helper()
		admission := supervisorAdmission(owner, message, base.Add(offset))
		admission.Definition.Name = agent
		conversation, task, err := store.Admit(t.Context(), admission, limits)
		if err != nil {
			t.Fatal(err)
		}
		return conversation, task
	}
	conversationAAlpha, aAlpha := admit(ownerA, "alpha", "a alpha", 0)
	_, aBeta := admit(ownerA, "beta", "a beta", time.Second)
	_, aGamma := admit(ownerA, "gamma", "a gamma", 2*time.Second)
	_, bAlpha := admit(ownerB, "alpha", "b alpha", 3*time.Second)
	_, bBeta := admit(ownerB, "beta", "b beta", 4*time.Second)
	_, aAlphaFollowUp := admit(ownerA, "alpha", "a alpha follow-up", 5*time.Second)

	repository := &claimRecordingRepository{Repository: store}
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(repository, factory, limits, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}

	// Three children of one parent and five in all run together, held open by
	// their gates; the follow-up waits behind its conversation's running task.
	running := []subagent.TaskID{aAlpha.ID, bAlpha.ID, aBeta.ID, bBeta.ID, aGamma.ID}
	started := make(map[subagent.TaskID]bool)
	for range running {
		started[waitStarted(t, factory.started)] = true
	}
	want := map[subagent.TaskID]bool{aAlpha.ID: true, aBeta.ID: true, aGamma.ID: true, bAlpha.ID: true, bBeta.ID: true}
	if !maps.Equal(started, want) {
		t.Fatalf("started children = %v, want %v", started, want)
	}
	if claims := repository.claims(); !slices.Equal(claims, running) {
		t.Fatalf("claim order = %v, want owners alternating %v", claims, running)
	}
	for _, taskID := range running {
		task, err := store.Task(t.Context(), taskID)
		if err != nil || task.State != subagent.TaskRunning {
			t.Fatalf("held child %s = %#v, %v", taskID, task, err)
		}
	}
	followUp, err := store.Task(t.Context(), aAlphaFollowUp.ID)
	if err != nil || followUp.State != subagent.TaskQueued {
		t.Fatalf("follow-up behind running conversation task = %#v, %v", followUp, err)
	}
	live, err := supervisor.LiveEvents(t.Context(), conversationAAlpha.ID, "", 0)
	if err != nil || len(live.Events) != 1 || live.Events[0].Delta != "working" || live.StreamID == "" {
		t.Fatalf("live child events = %#v, %v", live, err)
	}

	factory.release(aAlpha.ID)
	if next := waitStarted(t, factory.started); next != aAlphaFollowUp.ID {
		t.Fatalf("next task = %s, want FIFO follow-up %s", next, aAlphaFollowUp.ID)
	}
	for _, taskID := range append(running[1:], aAlphaFollowUp.ID) {
		factory.release(taskID)
	}
	for _, taskID := range append(running, aAlphaFollowUp.ID) {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		task, err := supervisor.WaitTask(ctx, taskID)
		cancel()
		if err != nil || task.State != subagent.TaskCompleted {
			t.Fatalf("task %s = %#v, %v", taskID, task, err)
		}
	}
}

func TestSupervisorCancelRunningTaskIsGenerationSafe(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "cancel")
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(store, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })

	admissionContext, cancelAdmission := context.WithCancel(context.Background())
	conversation, task, err := supervisor.Admit(admissionContext, supervisorAdmission(owner, "cancel me", time.Now()))
	if err != nil {
		t.Fatal(err)
	}
	cancelAdmission()
	if started := waitStarted(t, factory.started); started != task.ID {
		t.Fatalf("started task = %s, want %s", started, task.ID)
	}
	canceled, err := supervisor.Cancel(t.Context(), task.ID, task.CancellationGeneration, "stop")
	if err != nil || canceled.CancellationGeneration != task.CancellationGeneration+1 {
		t.Fatalf("Cancel() = %#v, %v", canceled, err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	settled, err := supervisor.WaitTask(ctx, task.ID)
	if err != nil || settled.State != subagent.TaskAborted {
		t.Fatalf("settled = %#v, %v", settled, err)
	}
	pending, err := store.PendingMailbox(t.Context(), owner, 10)
	if err != nil || len(pending) != 1 || pending[0].ConversationID != conversation.ID || pending[0].State != subagent.TaskAborted {
		t.Fatalf("mailbox = %#v, %v", pending, err)
	}
	if _, err := supervisor.Cancel(t.Context(), task.ID, task.CancellationGeneration, "stale"); err == nil {
		t.Fatal("stale cancellation succeeded")
	}
}

func TestDismissSerializesChildStoreDeletionWithTranscriptInspection(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "dismiss-inspection")
	baseFactory := newGatedChildFactory()
	factory := &inspectionGateFactory{gatedChildFactory: baseFactory, openStarted: make(chan struct{}), releaseOpen: make(chan struct{})}
	supervisor, err := subagent.NewSupervisor(store, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	conversation, task, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "complete first", time.Now()))
	if err != nil {
		t.Fatal(err)
	}
	if started := waitStarted(t, factory.started); started != task.ID {
		t.Fatalf("started = %s", started)
	}
	factory.release(task.ID)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	if _, err := supervisor.WaitTask(ctx, task.ID); err != nil {
		cancel()
		t.Fatal(err)
	}
	cancel()
	conversation, err = supervisor.Conversation(t.Context(), conversation.ID)
	if err != nil {
		t.Fatal(err)
	}
	factory.inspect.Store(true)
	transcriptDone := make(chan error, 1)
	go func() {
		_, err := supervisor.Transcript(context.Background(), conversation.ID, 0)
		transcriptDone <- err
	}()
	select {
	case <-factory.openStarted:
	case <-time.After(3 * time.Second):
		t.Fatal("transcript inspection did not reach open gate")
	}
	dismissDone := make(chan error, 1)
	go func() {
		_, err := supervisor.Dismiss(context.Background(), conversation.ID, conversation.Generation, "dismiss")
		dismissDone <- err
	}()
	select {
	case err := <-dismissDone:
		t.Fatalf("dismiss returned before inspection released: %v", err)
	case <-time.After(50 * time.Millisecond):
	}
	close(factory.releaseOpen)
	if err := <-transcriptDone; err != nil {
		t.Fatal(err)
	}
	if err := <-dismissDone; err != nil {
		t.Fatal(err)
	}
	if factory.deletes.Load() != 1 {
		t.Fatalf("child store deletions = %d, want 1", factory.deletes.Load())
	}
}

func TestSupervisorRetainsWorkerUntilCompletionIsDurable(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "completion-retry")
	repository := &failingCompletionRepository{Repository: store}
	repository.remaining.Store(2)
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(repository, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	_, task, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "persist", time.Now()))
	if err != nil {
		t.Fatal(err)
	}
	if started := waitStarted(t, factory.started); started != task.ID {
		t.Fatalf("started = %s", started)
	}
	factory.release(task.ID)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	settled, err := supervisor.WaitTask(ctx, task.ID)
	if err != nil || settled.State != subagent.TaskCompleted || repository.calls.Load() < 3 {
		t.Fatalf("settled = %#v, calls=%d, error=%v", settled, repository.calls.Load(), err)
	}
}

func TestSupervisorReconcilesCancellationBetweenClaimAndWorkerPublication(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "claim-race")
	repository := &claimGateRepository{Repository: store, claimed: make(chan subagent.Claim, 1), release: make(chan struct{})}
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(repository, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	_, task, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "race", time.Now()))
	if err != nil {
		t.Fatal(err)
	}
	select {
	case claim := <-repository.claimed:
		if claim.Task.ID != task.ID {
			t.Fatalf("claim = %#v", claim)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("claim did not reach publication gate")
	}
	if err := supervisor.BeginOwnerDeletion(owner); err != subagent.ErrConflict {
		t.Fatalf("BeginOwnerDeletion() during claim = %v, want ErrConflict", err)
	}
	canceled, err := supervisor.Cancel(t.Context(), task.ID, task.CancellationGeneration, "race cancel")
	if err != nil || canceled.CancellationGeneration != task.CancellationGeneration+1 {
		t.Fatalf("Cancel() = %#v, %v", canceled, err)
	}
	close(repository.release)
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	settled, err := supervisor.WaitTask(ctx, task.ID)
	if err != nil || settled.State != subagent.TaskAborted {
		t.Fatalf("settled = %#v, %v", settled, err)
	}
}

func TestSupervisorShutdownInterruptsRunningAndLeavesQueuedDurable(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "shutdown")
	limits := subagent.Limits{PerConversationQueue: 8, PerSessionQueue: 8, GlobalQueue: 16}
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(store, factory, limits, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	_, running, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "running", time.Now()))
	if err != nil {
		t.Fatal(err)
	}
	_, queued, err := supervisor.Admit(t.Context(), supervisorAdmission(owner, "queued", time.Now().Add(time.Second)))
	if err != nil {
		t.Fatal(err)
	}
	if started := waitStarted(t, factory.started); started != running.ID {
		t.Fatalf("started task = %s", started)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if err := supervisor.Shutdown(ctx); err != nil {
		t.Fatal(err)
	}
	runningState, err := store.Task(t.Context(), running.ID)
	if err != nil || runningState.State != subagent.TaskInterrupted {
		t.Fatalf("running after shutdown = %#v, %v", runningState, err)
	}
	queuedState, err := store.Task(t.Context(), queued.ID)
	if err != nil || queuedState.State != subagent.TaskQueued {
		t.Fatalf("queued after shutdown = %#v, %v", queuedState, err)
	}
}

type inspectionGateFactory struct {
	*gatedChildFactory
	inspect     atomic.Bool
	openStarted chan struct{}
	releaseOpen chan struct{}
	deletes     atomic.Int32
}

func (f *inspectionGateFactory) Open(ctx context.Context, conversation subagent.Conversation) (subagent.ChildRuntime, error) {
	if f.inspect.Load() {
		select {
		case <-f.openStarted:
		default:
			close(f.openStarted)
		}
		select {
		case <-f.releaseOpen:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	return f.gatedChildFactory.Open(ctx, conversation)
}

func (f *inspectionGateFactory) OpenTranscript(ctx context.Context, conversation subagent.Conversation) (subagent.ChildTranscriptReader, error) {
	return f.Open(ctx, conversation)
}

func (f *inspectionGateFactory) Delete(context.Context, subagent.Conversation) error {
	f.deletes.Add(1)
	return nil
}

type failingCompletionRepository struct {
	subagent.Repository
	remaining atomic.Int32
	calls     atomic.Int32
}

func (r *failingCompletionRepository) Complete(ctx context.Context, completion subagent.Completion) (subagent.Task, *subagent.MailboxItem, error) {
	r.calls.Add(1)
	if r.remaining.Add(-1) >= 0 {
		return subagent.Task{}, nil, context.DeadlineExceeded
	}
	return r.Repository.Complete(ctx, completion)
}

type conversationGateRepository struct {
	subagent.Repository
	enabled atomic.Bool
	read    chan struct{}
	release chan struct{}
}

func (r *conversationGateRepository) arm() {
	r.read = make(chan struct{})
	r.release = make(chan struct{})
	r.enabled.Store(true)
}

func (r *conversationGateRepository) Conversation(ctx context.Context, id subagent.ConversationID) (subagent.Conversation, error) {
	conversation, err := r.Repository.Conversation(ctx, id)
	if r.enabled.CompareAndSwap(true, false) {
		close(r.read)
		select {
		case <-r.release:
		case <-ctx.Done():
			return subagent.Conversation{}, ctx.Err()
		}
	}
	return conversation, err
}

func TestSupervisorSettlesRequestsBetweenSchedulingSweeps(t *testing.T) {
	store := openSupervisorStore(t)
	owner := createSupervisorOwner(t, store, "sweeps")
	base := time.Now().Add(-time.Minute)
	var queued []subagent.TaskID
	for index, agent := range []string{"alpha", "beta", "gamma"} {
		admission := supervisorAdmission(owner, agent+" work", base.Add(time.Duration(index)*time.Second))
		admission.Definition.Name = agent
		_, task, err := store.Admit(t.Context(), admission, subagent.DefaultLimits())
		if err != nil {
			t.Fatal(err)
		}
		queued = append(queued, task.ID)
	}
	repository := &maintenanceRecordingRepository{Store: store}
	factory := newGatedChildFactory()
	supervisor, err := subagent.NewSupervisor(repository, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	for range queued {
		waitStarted(t, factory.started)
	}
	// One owner gets one claim per sweep, and request maintenance runs before
	// every sweep, so no claim directly follows another.
	events := repository.recorded()
	var claims []string
	for index, event := range events {
		if event == "settle" {
			continue
		}
		claims = append(claims, event)
		if index == 0 || events[index-1] != "settle" {
			t.Fatalf("events = %v, want settle before every claim", events)
		}
	}
	want := []string{"claim " + string(queued[0]), "claim " + string(queued[1]), "claim " + string(queued[2])}
	if !slices.Equal(claims, want) {
		t.Fatalf("claims = %v, want %v", claims, want)
	}
	for _, taskID := range queued {
		factory.release(taskID)
	}
}

// maintenanceRecordingRepository records request settlement and successful
// claims in the order the scheduler performs them.
type maintenanceRecordingRepository struct {
	*storage.Store
	mu     sync.Mutex
	events []string
}

func (r *maintenanceRecordingRepository) SettleSubagentRequests(ctx context.Context, at time.Time, limit int) (int, error) {
	r.record("settle")
	return r.Store.SettleSubagentRequests(ctx, at, limit)
}

func (r *maintenanceRecordingRepository) ClaimNext(ctx context.Context, owner string, at time.Time) (subagent.Claim, error) {
	claim, err := r.Store.ClaimNext(ctx, owner, at)
	if err == nil {
		r.record("claim " + string(claim.Task.ID))
	}
	return claim, err
}

func (r *maintenanceRecordingRepository) record(event string) {
	r.mu.Lock()
	r.events = append(r.events, event)
	r.mu.Unlock()
}

func (r *maintenanceRecordingRepository) recorded() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return slices.Clone(r.events)
}

// claimRecordingRepository records the order of successful claims.
type claimRecordingRepository struct {
	subagent.Repository
	mu      sync.Mutex
	claimed []subagent.TaskID
}

func (r *claimRecordingRepository) ClaimNext(ctx context.Context, owner string, at time.Time) (subagent.Claim, error) {
	claim, err := r.Repository.ClaimNext(ctx, owner, at)
	if err == nil {
		r.mu.Lock()
		r.claimed = append(r.claimed, claim.Task.ID)
		r.mu.Unlock()
	}
	return claim, err
}

func (r *claimRecordingRepository) claims() []subagent.TaskID {
	r.mu.Lock()
	defer r.mu.Unlock()
	return slices.Clone(r.claimed)
}

type claimGateRepository struct {
	subagent.Repository
	claimed chan subagent.Claim
	release chan struct{}
}

func (r *claimGateRepository) ClaimNext(ctx context.Context, owner string, at time.Time) (subagent.Claim, error) {
	claim, err := r.Repository.ClaimNext(ctx, owner, at)
	if err != nil {
		return claim, err
	}
	r.claimed <- claim
	select {
	case <-r.release:
		return claim, nil
	case <-ctx.Done():
		return subagent.Claim{}, ctx.Err()
	}
}

type gatedChildFactory struct {
	started        chan subagent.TaskID
	steered        chan string
	configured     chan string
	prepared       chan subagent.Configuration
	prepareRelease chan struct{}
	configureErr   error
	mu             sync.Mutex
	gates          map[subagent.TaskID]chan struct{}
}

func newGatedChildFactory() *gatedChildFactory {
	return &gatedChildFactory{
		started: make(chan subagent.TaskID, 32), steered: make(chan string, 32), configured: make(chan string, 32), prepared: make(chan subagent.Configuration, 32),
		gates: make(map[subagent.TaskID]chan struct{}),
	}
}

func (f *gatedChildFactory) Open(_ context.Context, _ subagent.Conversation) (subagent.ChildRuntime, error) {
	return &gatedChildRuntime{factory: f}, nil
}
func (f *gatedChildFactory) OpenTranscript(_ context.Context, _ subagent.Conversation) (subagent.ChildTranscriptReader, error) {
	return &gatedChildRuntime{factory: f}, nil
}
func (f *gatedChildFactory) PrepareConfiguration(ctx context.Context, _ subagent.Conversation, configuration subagent.Configuration) (bool, string, error) {
	f.prepared <- configuration
	if f.prepareRelease != nil {
		select {
		case <-f.prepareRelease:
		case <-ctx.Done():
			return false, "", ctx.Err()
		}
	}
	return true, "checkpoint_test", nil
}
func (*gatedChildFactory) Delete(context.Context, subagent.Conversation) error { return nil }

func (f *gatedChildFactory) release(taskID subagent.TaskID) {
	f.mu.Lock()
	gate := f.gates[taskID]
	f.mu.Unlock()
	if gate != nil {
		close(gate)
	}
}

type gatedChildRuntime struct{ factory *gatedChildFactory }

func (r *gatedChildRuntime) Run(ctx context.Context, task subagent.Task, admitted func(string) error, emit func(subagent.LiveEvent)) (subagent.ChildOutcome, error) {
	if err := admitted("turn_" + string(task.ID)); err != nil {
		return subagent.ChildOutcome{}, err
	}
	gate := make(chan struct{})
	r.factory.mu.Lock()
	r.factory.gates[task.ID] = gate
	r.factory.mu.Unlock()
	if emit != nil {
		emit(subagent.LiveEvent{Kind: "message.text.delta", TurnID: "turn_" + string(task.ID), MessageID: "message_test", Delta: "working"})
	}
	r.factory.started <- task.ID
	select {
	case <-gate:
		return subagent.ChildOutcome{TurnID: "turn_" + string(task.ID), State: subagent.TaskCompleted, Text: "done " + task.Message}, nil
	case <-ctx.Done():
		return subagent.ChildOutcome{TurnID: "turn_" + string(task.ID), State: subagent.TaskAborted}, ctx.Err()
	}
}

func (r *gatedChildRuntime) ConfigureThinking(_ context.Context, thinking string) error {
	r.factory.configured <- thinking
	return r.factory.configureErr
}

func (r *gatedChildRuntime) Steer(_ context.Context, message string) error {
	r.factory.steered <- message
	return nil
}
func (*gatedChildRuntime) Abort(context.Context) error { return nil }
func (*gatedChildRuntime) Transcript(context.Context, uint64) (subagent.Transcript, error) {
	return subagent.Transcript{}, nil
}
func (*gatedChildRuntime) Close(context.Context) error { return nil }

func waitStarted(t *testing.T, started <-chan subagent.TaskID) subagent.TaskID {
	t.Helper()
	select {
	case taskID := <-started:
		return taskID
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for child start")
		return ""
	}
}

func openSupervisorStore(t *testing.T) *storage.Store {
	t.Helper()
	store, err := storage.Open(t.Context(), filepath.Join(t.TempDir(), "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	return store
}

func createSupervisorOwner(t *testing.T, store *storage.Store, suffix string) string {
	t.Helper()
	digest := sha256.Sum256([]byte(suffix))
	id := "session_" + hex.EncodeToString(digest[:16])
	_, err := store.CreateSession(t.Context(), session.NewSession{
		ID: id, ScratchpadOwnerID: id, CWD: t.TempDir(), Persistent: true,
		ModelProvider: "test", ModelID: "model", ThinkingLevel: "medium",
	})
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func supervisorAdmission(owner, message string, at time.Time) subagent.Admission {
	return subagent.Admission{
		OwnerSessionID: owner,
		Definition: subagent.Definition{
			Name: "scout", Description: "finds things", Instructions: "Inspect carefully.",
			Source: subagent.Source{Kind: subagent.SourceUser, Path: "/tmp/scout.md"},
		},
		CWD: "/tmp", Model: "test/model", ThinkingLevel: "medium", Message: message, Now: at,
	}
}
