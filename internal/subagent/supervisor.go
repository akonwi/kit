package subagent

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/akonwi/kit/internal/identifier"
)

const configurationTransitionTimeout = 2 * time.Minute

var (
	errTaskCanceled     = errors.New("subagent task canceled")
	errConversationGone = errors.New("subagent conversation dismissed")
	errSupervisorStop   = errors.New("subagent supervisor shutting down")
)

// Supervisor owns daemon-wide fair scheduling and independently cancelable workers.
type Supervisor struct {
	repository Repository
	requests   RequestRepository
	factory    ChildRuntimeFactory
	limits     Limits
	sink       EventSink

	ctx    context.Context
	cancel context.CancelCauseFunc
	wake   chan struct{}
	done   chan struct{}

	mu                   sync.Mutex
	started              bool
	closed               bool
	cursor               string
	deletingOwners       map[string]struct{}
	ownerAdmissions      map[string]int
	parentPostFences     map[ConversationID]struct{}
	running              map[TaskID]*worker
	live                 map[ConversationID]*liveEventJournal
	conversationLocks    map[ConversationID]*conversationLock
	configurationLocks   map[ConversationID]*conversationLock
	ownerTransitionLocks map[string]*conversationLock
	liveClock            uint64
	changed              chan struct{}
	startErr             error
	workerWG             sync.WaitGroup
}

type liveEventJournal struct {
	streamID string
	next     int64
	events   []LiveEvent
	bytes    int
	updated  uint64
}

type conversationLock struct {
	mu   sync.Mutex
	refs int
}

type worker struct {
	claim      Claim
	ctx        context.Context
	cancel     context.CancelCauseFunc
	generation atomic.Uint64

	// mu guards only the short state flips below. It is never held across
	// child-runtime calls: callers take a runtime lease under mu and call the
	// runtime without it, so cancellation and shutdown never wait on runtime I/O.
	mu             sync.Mutex
	runtime        ChildRuntime
	steerable      bool
	closing        bool
	leases         int
	leasesDrained  chan struct{}
	conversationMu *conversationLock
}

// advanceGeneration raises the worker's cancellation generation and never
// lowers it. Reconciliation reads can race with a newer Cancel or Dismiss
// commit, so a value read earlier must not overwrite a later one.
func (w *worker) advanceGeneration(generation uint64) {
	for {
		current := w.generation.Load()
		if generation <= current || w.generation.CompareAndSwap(current, generation) {
			return
		}
	}
}

// acquireRuntimeLocked leases the open runtime for one call made without
// w.mu. It returns nil once the worker has begun closing the runtime.
func (w *worker) acquireRuntimeLocked() ChildRuntime {
	if w.runtime == nil || w.closing {
		return nil
	}
	w.leases++
	return w.runtime
}

// releaseRuntime ends a lease taken by acquireRuntimeLocked.
func (w *worker) releaseRuntime() {
	w.mu.Lock()
	w.leases--
	if w.leases == 0 && w.leasesDrained != nil {
		close(w.leasesDrained)
		w.leasesDrained = nil
	}
	w.mu.Unlock()
}

// beginClose stops new leases and returns a channel that closes once every
// in-flight runtime call has returned. Those calls are bounded by their own
// callers' contexts.
func (w *worker) beginClose() <-chan struct{} {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.steerable = false
	w.closing = true
	drained := make(chan struct{})
	if w.leases == 0 {
		close(drained)
	} else {
		w.leasesDrained = drained
	}
	return drained
}

// NewSupervisor constructs one daemon-wide supervisor. Start performs recovery
// synchronously before queued work can be claimed.
func NewSupervisor(repository Repository, factory ChildRuntimeFactory, limits Limits, sink EventSink) (*Supervisor, error) {
	if repository == nil {
		return nil, errors.New("subagent repository is required")
	}
	if factory == nil {
		return nil, errors.New("subagent child runtime factory is required")
	}
	if err := limits.Validate(); err != nil {
		return nil, err
	}
	ctx, cancel := context.WithCancelCause(context.Background())
	requests, _ := repository.(RequestRepository)
	return &Supervisor{
		repository: repository, requests: requests, factory: factory, limits: limits, sink: sink,
		ctx: ctx, cancel: cancel, wake: make(chan struct{}, 1), done: make(chan struct{}),
		running: make(map[TaskID]*worker), live: make(map[ConversationID]*liveEventJournal),
		deletingOwners:    make(map[string]struct{}),
		ownerAdmissions:   make(map[string]int),
		parentPostFences:  make(map[ConversationID]struct{}),
		conversationLocks: make(map[ConversationID]*conversationLock), configurationLocks: make(map[ConversationID]*conversationLock),
		ownerTransitionLocks: make(map[string]*conversationLock), changed: make(chan struct{}),
	}, nil
}

// SetEventSink installs the lifecycle sink before Start.
func (s *Supervisor) SetEventSink(sink EventSink) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.started || s.closed {
		return ErrConflict
	}
	s.sink = sink
	return nil
}

// Start commits restart recovery, then begins scheduling preserved queued work.
func (s *Supervisor) Start(ctx context.Context) (Recovery, error) {
	s.mu.Lock()
	if s.started {
		err := s.startErr
		s.mu.Unlock()
		return Recovery{}, err
	}
	if s.closed {
		s.mu.Unlock()
		return Recovery{}, ErrClosed
	}
	s.started = true
	s.mu.Unlock()

	recovery, err := s.repository.RecoverRunning(ctx, time.Now().UTC())
	if err == nil {
		var tombstones []Conversation
		tombstones, err = s.repository.AllDismissedConversations(ctx)
		if err == nil {
			for _, conversation := range tombstones {
				if deleteErr := s.factory.Delete(ctx, conversation); deleteErr != nil {
					err = fmt.Errorf("clean dismissed child %s: %w", conversation.ID, deleteErr)
					break
				}
			}
		}
	}
	s.mu.Lock()
	s.startErr = err
	if err != nil {
		s.closed = true
		s.cancel(err)
		close(s.done)
		s.signalChangedLocked()
		s.mu.Unlock()
		return Recovery{}, err
	}
	for _, task := range recovery.InterruptedTasks {
		s.emitChanged(task.OwnerSessionID, task.ConversationID, task.ID)
	}
	s.mu.Unlock()
	go s.scheduleLoop()
	s.Wake()
	return recovery, nil
}

// Admit durably queues one task and wakes the scheduler. Request cancellation
// after this returns does not cancel the admitted work.
func (s *Supervisor) Admit(ctx context.Context, admission Admission) (Conversation, Task, error) {
	if err := s.available(); err != nil {
		return Conversation{}, Task{}, err
	}
	if err := s.beginOwnerOperation(admission.OwnerSessionID); err != nil {
		return Conversation{}, Task{}, err
	}
	defer s.endOwnerOperation(admission.OwnerSessionID)
	transitionMu := s.retainOwnerTransitionLock(admission.OwnerSessionID)
	transitionMu.mu.Lock()
	defer func() {
		transitionMu.mu.Unlock()
		s.releaseOwnerTransitionLock(admission.OwnerSessionID, transitionMu)
	}()
	conversation, task, err := s.repository.Admit(ctx, admission, s.limits)
	if err != nil {
		return Conversation{}, Task{}, err
	}
	s.emitChanged(task.OwnerSessionID, task.ConversationID, task.ID)
	s.signalChanged()
	s.Wake()
	return conversation, task, nil
}

func (s *Supervisor) beginOwnerOperation(ownerSessionID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return ErrClosed
	}
	if _, deleting := s.deletingOwners[ownerSessionID]; deleting {
		return ErrConflict
	}
	s.ownerAdmissions[ownerSessionID]++
	return nil
}

func (s *Supervisor) endOwnerOperation(ownerSessionID string) {
	s.mu.Lock()
	s.ownerAdmissions[ownerSessionID]--
	if s.ownerAdmissions[ownerSessionID] == 0 {
		delete(s.ownerAdmissions, ownerSessionID)
	}
	s.mu.Unlock()
}

// Wake hints that authoritative queue state may now be schedulable.
func (s *Supervisor) Wake() {
	select {
	case s.wake <- struct{}{}:
	default:
	}
}

func (s *Supervisor) scheduleLoop() {
	defer close(s.done)
	ticker := time.NewTicker(5 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-s.ctx.Done():
			return
		case <-s.wake:
		case <-ticker.C:
		}
		if s.requests != nil {
			_, _ = s.requests.SettleSubagentRequests(s.ctx, time.Now().UTC(), 256)
			owners, err := s.requests.PendingSubagentDeliveryOwners(s.ctx, 1024)
			if err == nil {
				admitted := 0
				for admitted < 32 {
					progress := false
					for _, owner := range owners {
						if err := s.beginOwnerOperation(owner); err != nil {
							continue
						}
						transitionMu := s.retainOwnerTransitionLock(owner)
						transitionMu.mu.Lock()
						task, err := s.requests.AdmitPendingSubagentDelivery(s.ctx, owner, s.limits)
						transitionMu.mu.Unlock()
						s.releaseOwnerTransitionLock(owner, transitionMu)
						s.endOwnerOperation(owner)
						if err != nil {
							continue
						}
						admitted++
						progress = true
						s.emitChanged(task.OwnerSessionID, task.ConversationID, task.ID)
						if admitted >= 32 {
							break
						}
					}
					if !progress {
						break
					}
				}
			}
		}
		if s.schedule() {
			s.Wake()
		}
	}
}

// schedule makes one fair sweep: it claims at most one eligible task for each
// owner with queued work, in rotation after the owner last claimed for, and
// reports whether it claimed any. Running children are not counted: a task is
// eligible whenever its conversation has no running task. The schedule loop
// sweeps again after a productive sweep, running request maintenance between
// sweeps, so admissions arriving during a long drain cannot hold the loop in
// one call. A finishing worker wakes the loop for its conversation's next task.
func (s *Supervisor) schedule() bool {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return false
	}
	cursor := s.cursor
	s.mu.Unlock()

	owners, err := s.repository.QueuedSessions(s.ctx)
	if err != nil || len(owners) == 0 {
		return false
	}
	owners = rotateOwners(owners, cursor)
	claimed := false
	for _, owner := range owners {
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			return false
		}
		_, deleting := s.deletingOwners[owner]
		s.mu.Unlock()
		if deleting {
			continue
		}
		// Cover the durable claim-to-worker-registration window. Owner deletion
		// must not pass its admission check while a task can be claimed but has
		// not yet entered the running map.
		if err := s.beginOwnerOperation(owner); err != nil {
			continue
		}
		transitionMu := s.retainOwnerTransitionLock(owner)
		transitionMu.mu.Lock()
		claim, err := s.repository.ClaimNext(s.ctx, owner, time.Now().UTC())
		if errors.Is(err, ErrNotFound) || errors.Is(err, ErrConflict) {
			transitionMu.mu.Unlock()
			s.releaseOwnerTransitionLock(owner, transitionMu)
			s.endOwnerOperation(owner)
			continue
		}
		if err != nil {
			transitionMu.mu.Unlock()
			s.releaseOwnerTransitionLock(owner, transitionMu)
			s.endOwnerOperation(owner)
			return claimed
		}
		workerContext, cancel := context.WithCancelCause(s.ctx)
		owned := &worker{claim: claim, ctx: workerContext, cancel: cancel}
		owned.generation.Store(claim.Task.CancellationGeneration)
		s.mu.Lock()
		if s.closed {
			s.mu.Unlock()
			transitionMu.mu.Unlock()
			s.releaseOwnerTransitionLock(owner, transitionMu)
			cancel(errSupervisorStop)
			s.endOwnerOperation(owner)
			_, _ = s.repository.Cancel(context.Background(), claim.Task.ID, claim.Task.CancellationGeneration, "supervisor stopped", time.Now().UTC())
			return false
		}
		conversationMu := s.retainConversationLockLocked(claim.Task.ConversationID)
		owned.conversationMu = conversationMu
		s.running[claim.Task.ID] = owned
		if streamID, streamErr := identifier.New("substream_"); streamErr == nil {
			s.liveClock++
			s.live[claim.Task.ConversationID] = &liveEventJournal{streamID: streamID, next: 1, updated: s.liveClock}
		}
		s.cursor = owner
		s.workerWG.Add(1)
		s.signalChangedLocked()
		s.mu.Unlock()
		transitionMu.mu.Unlock()
		s.releaseOwnerTransitionLock(owner, transitionMu)
		s.endOwnerOperation(owner)
		s.emitChanged(owner, claim.Task.ConversationID, claim.Task.ID)
		// Cancellation or dismissal can commit after the claim but before the
		// worker is published. Reconcile authoritative state now that later
		// operations can find the worker in the running map.
		if current, stateErr := s.repository.Task(context.Background(), claim.Task.ID); stateErr == nil {
			owned.advanceGeneration(current.CancellationGeneration)
			if TerminalTask(current.State) {
				owned.cancel(errConversationGone)
			} else if current.CancellationGeneration != claim.Task.CancellationGeneration {
				owned.cancel(errTaskCanceled)
			}
		}
		go s.execute(owned)
		claimed = true
	}
	return claimed
}

func rotateOwners(owners []string, cursor string) []string {
	if len(owners) < 2 || cursor == "" {
		return owners
	}
	for index, owner := range owners {
		if owner == cursor {
			start := (index + 1) % len(owners)
			rotated := append([]string(nil), owners[start:]...)
			return append(rotated, owners[:start]...)
		}
	}
	return owners
}

func (s *Supervisor) execute(owned *worker) {
	defer s.workerWG.Done()
	owned.conversationMu.mu.Lock()
	var releaseOnce sync.Once
	releaseConversation := func() {
		releaseOnce.Do(func() {
			owned.conversationMu.mu.Unlock()
			s.releaseConversationLock(owned.claim.Conversation.ID, owned.conversationMu)
		})
	}
	defer releaseConversation()
	claim := owned.claim
	if cause := context.Cause(owned.ctx); cause != nil {
		s.finishWorker(owned, ChildOutcome{State: stateForWorkerError(cause), Error: cause.Error()}, cause, releaseConversation)
		return
	}
	runtime, openErr := s.factory.Open(owned.ctx, claim.Conversation)
	if openErr != nil {
		s.finishWorker(owned, ChildOutcome{State: stateForWorkerError(context.Cause(owned.ctx)), Error: openErr.Error()}, openErr, releaseConversation)
		return
	}
	if claim.Conversation.DroidInitializedAt == nil {
		if err := s.repository.MarkConversationInitialized(context.Background(), claim.Conversation.ID, time.Now().UTC()); err != nil {
			_ = runtime.Close(context.Background())
			s.finishWorker(owned, ChildOutcome{State: TaskFailed, Error: err.Error()}, err, releaseConversation)
			return
		}
		now := time.Now().UTC()
		claim.Conversation.DroidInitializedAt = &now
		owned.claim.Conversation.DroidInitializedAt = &now
	}
	owned.mu.Lock()
	owned.runtime = runtime
	cause := context.Cause(owned.ctx)
	owned.steerable = cause == nil
	owned.mu.Unlock()
	s.signalChanged()
	if cause != nil {
		_ = runtime.Abort(context.Background())
	}
	outcome, runErr := runtime.Run(owned.ctx, claim.Task, func(childTurnID string) error {
		generation := owned.generation.Load()
		_, err := s.repository.BindChildTurn(context.Background(), claim.Task.ID, generation, childTurnID)
		return err
	}, func(event LiveEvent) {
		s.publishChildEvent(claim.Task.OwnerSessionID, claim.Task.ConversationID, claim.Task.ID, event)
	})
	// Close outside owned.mu so cancellation and shutdown never wait on it.
	<-owned.beginClose()
	closeErr := runtime.Close(context.Background())
	owned.mu.Lock()
	owned.runtime = nil
	owned.mu.Unlock()
	if runErr == nil {
		runErr = closeErr
	} else if closeErr != nil {
		runErr = errors.Join(runErr, closeErr)
	}
	s.finishWorker(owned, outcome, runErr, releaseConversation)
}

func stateForWorkerError(cause error) TaskState {
	switch {
	case errors.Is(cause, errTaskCanceled), errors.Is(cause, errConversationGone):
		return TaskAborted
	case errors.Is(cause, errSupervisorStop):
		return TaskInterrupted
	default:
		return TaskFailed
	}
}

// finishWorker commits the terminal transition, then calls releaseConversation
// once the child store is no longer needed and before the worker leaves the
// running set, so callers that observe a settled conversation can own it.
func (s *Supervisor) finishWorker(owned *worker, outcome ChildOutcome, runErr error, releaseConversation func()) {
	claim := owned.claim
	cause := context.Cause(owned.ctx)
	state := outcome.State
	if !TerminalTask(state) {
		state = stateForWorkerError(cause)
		if state == TaskFailed && runErr == nil {
			runErr = errors.New("child runtime returned a non-terminal state")
		}
	}
	if cause != nil {
		state = stateForWorkerError(cause)
	}
	errorText := outcome.Error
	if errorText == "" && runErr != nil {
		errorText = runErr.Error()
	}
	if errorText == "" && cause != nil {
		errorText = cause.Error()
	}
	completion := Completion{
		TaskID: claim.Task.ID, ConversationID: claim.Task.ConversationID,
		CancellationGeneration: owned.generation.Load(), State: state,
		ChildTurnID: outcome.TurnID, ResultSummary: outcome.Text, Error: errorText,
		FinishedAt: time.Now().UTC(),
	}
	completed, mailbox, durable := s.completeDurably(completion)
	if conversation, loadErr := s.repository.Conversation(context.Background(), claim.Task.ConversationID); loadErr == nil && conversation.DismissedAt != nil {
		_ = s.factory.Delete(context.Background(), conversation)
	}
	releaseConversation()
	s.mu.Lock()
	delete(s.running, claim.Task.ID)
	s.signalChangedLocked()
	s.mu.Unlock()
	s.Wake()
	if !durable {
		return // Startup recovery will classify the still-running authoritative row.
	}
	// Parent notification I/O must not retain a child execution slot.
	s.emitChanged(completed.OwnerSessionID, completed.ConversationID, completed.ID)
	if mailbox != nil && s.sink != nil {
		s.sink.MailboxAdded(context.Background(), *mailbox)
	}
}

func (s *Supervisor) completeDurably(completion Completion) (Task, *MailboxItem, bool) {
	delay := 25 * time.Millisecond
	shutdownRetries := 0
	for {
		completed, mailbox, err := s.repository.Complete(context.Background(), completion)
		if err == nil {
			return completed, mailbox, true
		}
		if errors.Is(err, ErrConflict) {
			if current, loadErr := s.repository.Task(context.Background(), completion.TaskID); loadErr == nil {
				completion.CancellationGeneration = current.CancellationGeneration
				if TerminalTask(current.State) {
					completion.State = current.State
				} else {
					completion.State = TaskAborted
					if completion.Error == "" {
						completion.Error = errTaskCanceled.Error()
					}
				}
			}
		}
		if s.ctx.Err() != nil {
			shutdownRetries++
			if shutdownRetries >= 3 {
				return Task{}, nil, false
			}
		}
		time.Sleep(delay)
		if delay < 2*time.Second {
			delay *= 2
		}
	}
}

func (s *Supervisor) publishChildEvent(owner string, conversationID ConversationID, taskID TaskID, event LiveEvent) {
	const (
		maxChildEventBytes   = 16 << 10
		maxChildJournalBytes = 1 << 20
		maxChildEvents       = 128
		maxGlobalLiveBytes   = 16 << 20
	)
	if liveEventBytes(event) > maxChildEventBytes {
		return
	}
	s.mu.Lock()
	journal := s.live[conversationID]
	if journal == nil {
		streamID, err := identifier.New("substream_")
		if err != nil {
			s.mu.Unlock()
			return
		}
		journal = &liveEventJournal{streamID: streamID, next: 1}
		s.live[conversationID] = journal
	}
	event.Sequence = journal.next
	journal.next++
	eventBytes := liveEventBytes(event)
	journal.events = append(journal.events, event)
	journal.bytes += eventBytes
	s.liveClock++
	journal.updated = s.liveClock
	for len(journal.events) > maxChildEvents || journal.bytes > maxChildJournalBytes {
		journal.bytes -= liveEventBytes(journal.events[0])
		journal.events = journal.events[1:]
	}
	for totalLiveEventBytes(s.live) > maxGlobalLiveBytes {
		var oldestID ConversationID
		oldest := ^uint64(0)
		for id, candidate := range s.live {
			if id != conversationID && candidate.updated < oldest {
				oldestID, oldest = id, candidate.updated
			}
		}
		if oldestID == "" {
			break
		}
		delete(s.live, oldestID)
	}
	s.signalChangedLocked()
	s.mu.Unlock()
	// Parent clients need lifecycle invalidations, not one full-roster reload per text delta.
	switch event.Kind {
	case "message.completed", "tool.started", "tool.completed", "turn.settled", "execution.settled":
		s.emitChanged(owner, conversationID, taskID)
	}
}

func liveEventBytes(event LiveEvent) int {
	return len(event.Kind) + len(event.TurnID) + len(event.MessageID) + len(event.Delta) + len(event.Text) + len(event.ToolCallID) + len(event.ToolName) +
		len(event.BoundaryID) + len(event.BoundaryKind) + len(event.BoundarySource) + len(event.Details) + 64
}

func totalLiveEventBytes(journals map[ConversationID]*liveEventJournal) int {
	total := 0
	for _, journal := range journals {
		total += journal.bytes
	}
	return total
}

// LiveEvents returns a bounded runtime-local child event page.
func (s *Supervisor) LiveEvents(_ context.Context, conversationID ConversationID, streamID string, after int64) (LiveEventPage, error) {
	if after < 0 {
		return LiveEventPage{}, fmt.Errorf("%w: child event cursor is negative", ErrInvalidInput)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	journal := s.live[conversationID]
	if journal == nil {
		return LiveEventPage{}, ErrNotFound
	}
	page := LiveEventPage{StreamID: journal.streamID}
	if len(journal.events) == 0 {
		return page, nil
	}
	page.FirstSequence = journal.events[0].Sequence
	page.LastSequence = journal.events[len(journal.events)-1].Sequence
	if streamID != "" && streamID != journal.streamID || after > page.LastSequence || after > 0 && after < page.FirstSequence-1 {
		page.ResyncRequired = true
		return page, nil
	}
	for _, event := range journal.events {
		if event.Sequence > after {
			page.Events = append(page.Events, event)
		}
	}
	return page, nil
}

// Cancel generation-safely cancels only the named task.
func (s *Supervisor) Cancel(ctx context.Context, taskID TaskID, expectedGeneration uint64, reason string) (Task, error) {
	if err := s.available(); err != nil {
		return Task{}, err
	}
	existing, err := s.repository.Task(ctx, taskID)
	if err != nil {
		return Task{}, err
	}
	if err := s.beginOwnerOperation(existing.OwnerSessionID); err != nil {
		return Task{}, err
	}
	defer s.endOwnerOperation(existing.OwnerSessionID)
	task, err := s.repository.Cancel(ctx, taskID, expectedGeneration, reason, time.Now().UTC())
	if err != nil {
		return Task{}, err
	}
	if task.State == TaskRunning {
		s.mu.Lock()
		owned := s.running[task.ID]
		if owned != nil {
			owned.advanceGeneration(task.CancellationGeneration)
		}
		s.mu.Unlock()
		if owned != nil {
			s.cancelWorker(owned, errTaskCanceled)
		}
	}
	s.emitChanged(task.OwnerSessionID, task.ConversationID, task.ID)
	s.signalChanged()
	s.Wake()
	return task, nil
}

// Dismiss tombstones a conversation and cancels all runtime work it owns.
func (s *Supervisor) Dismiss(ctx context.Context, conversationID ConversationID, expectedGeneration uint64, reason string) ([]Task, error) {
	if err := s.available(); err != nil {
		return nil, err
	}
	conversation, err := s.repository.Conversation(ctx, conversationID)
	if err != nil {
		return nil, err
	}
	if err := s.beginOwnerOperation(conversation.OwnerSessionID); err != nil {
		return nil, err
	}
	defer s.endOwnerOperation(conversation.OwnerSessionID)
	if !s.tryParentPostFence(conversationID) {
		return nil, ErrConflict
	}
	tasks, err := s.repository.Dismiss(ctx, conversationID, expectedGeneration, reason, time.Now().UTC())
	s.releaseParentPostFence(conversationID)
	if err != nil {
		return nil, err
	}
	hasRunningWorker := false
	for _, task := range tasks {
		if task.StartedAt != nil {
			hasRunningWorker = true
		}
		s.mu.Lock()
		owned := s.running[task.ID]
		if owned != nil {
			hasRunningWorker = true
		}
		if owned != nil {
			owned.advanceGeneration(task.CancellationGeneration)
		}
		s.mu.Unlock()
		if owned != nil {
			s.cancelWorker(owned, errConversationGone)
		}
		s.emitChanged(task.OwnerSessionID, task.ConversationID, task.ID)
	}
	if !hasRunningWorker {
		s.cleanupConversation(conversationID)
	}
	s.mu.Lock()
	delete(s.live, conversationID)
	s.mu.Unlock()
	s.signalChanged()
	s.Wake()
	return tasks, nil
}

func (s *Supervisor) cancelWorker(owned *worker, cause error) {
	// Refuse new steering before publishing cancellation to ChildRuntime.Run. A
	// steer already in flight may overlap cancellation, which the ChildRuntime
	// contract permits. The runtime owns translating context cancellation into
	// its bounded abort path.
	owned.mu.Lock()
	owned.steerable = false
	owned.cancel(cause)
	owned.mu.Unlock()
}

// BeginOwnerDeletion blocks new child work and rejects deletion while a child worker is active.
func (s *Supervisor) BeginOwnerDeletion(ownerSessionID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return ErrClosed
	}
	if _, deleting := s.deletingOwners[ownerSessionID]; deleting || s.ownerAdmissions[ownerSessionID] > 0 {
		return ErrConflict
	}
	for _, owned := range s.running {
		if owned.claim.Task.OwnerSessionID == ownerSessionID {
			return ErrConflict
		}
	}
	s.deletingOwners[ownerSessionID] = struct{}{}
	return nil
}

// EndOwnerDeletion re-enables scheduling when session deletion did not complete.
func (s *Supervisor) EndOwnerDeletion(ownerSessionID string) {
	s.mu.Lock()
	delete(s.deletingOwners, ownerSessionID)
	s.mu.Unlock()
	s.Wake()
}

// ForgetOwnerConversations removes runtime-local child event journals after the owner is deleted.
func (s *Supervisor) ForgetOwnerConversations(conversationIDs []ConversationID) error {
	var result error
	for _, conversationID := range conversationIDs {
		s.mu.Lock()
		active := false
		for _, owned := range s.running {
			if owned.claim.Conversation.ID == conversationID {
				active = true
				break
			}
		}
		if !active {
			delete(s.live, conversationID)
		}
		s.mu.Unlock()
		if active {
			result = errors.Join(result, fmt.Errorf("conversation %q is still active", conversationID))
		}
	}
	return result
}

// CancelOwner stops every in-memory worker after the owner's archival transaction commits.
func (s *Supervisor) CancelOwner(ownerSessionID string) {
	s.mu.Lock()
	workers := make([]*worker, 0)
	activeConversations := make(map[ConversationID]bool)
	for _, owned := range s.running {
		if owned.claim.Task.OwnerSessionID == ownerSessionID {
			workers = append(workers, owned)
			activeConversations[owned.claim.Conversation.ID] = true
		}
	}
	s.mu.Unlock()
	for _, owned := range workers {
		s.cancelWorker(owned, errConversationGone)
	}
	if conversations, err := s.repository.ListDismissedConversations(context.Background(), ownerSessionID); err == nil {
		for _, conversation := range conversations {
			if !activeConversations[conversation.ID] {
				s.cleanupConversation(conversation.ID)
			}
		}
	}
	s.signalChanged()
	s.Wake()
}

func (s *Supervisor) retainOwnerTransitionLock(owner string) *conversationLock {
	s.mu.Lock()
	defer s.mu.Unlock()
	lock := s.ownerTransitionLocks[owner]
	if lock == nil {
		lock = &conversationLock{}
		s.ownerTransitionLocks[owner] = lock
	}
	lock.refs++
	return lock
}

func (s *Supervisor) releaseOwnerTransitionLock(owner string, lock *conversationLock) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if lock == nil || lock.refs < 1 || s.ownerTransitionLocks[owner] != lock {
		panic("subagent: release of unretained owner transition lock")
	}
	lock.refs--
	if lock.refs == 0 {
		delete(s.ownerTransitionLocks, owner)
	}
}

func (s *Supervisor) retainConfigurationLock(conversationID ConversationID) *conversationLock {
	s.mu.Lock()
	defer s.mu.Unlock()
	configurationMu := s.configurationLocks[conversationID]
	if configurationMu == nil {
		configurationMu = &conversationLock{}
		s.configurationLocks[conversationID] = configurationMu
	}
	configurationMu.refs++
	return configurationMu
}

func (s *Supervisor) releaseConfigurationLock(conversationID ConversationID, configurationMu *conversationLock) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if configurationMu == nil || configurationMu.refs < 1 || s.configurationLocks[conversationID] != configurationMu {
		panic("subagent: release of unretained configuration lock")
	}
	configurationMu.refs--
	if configurationMu.refs == 0 {
		delete(s.configurationLocks, conversationID)
	}
}

func (s *Supervisor) retainConversationLockLocked(conversationID ConversationID) *conversationLock {
	conversationMu := s.conversationLocks[conversationID]
	if conversationMu == nil {
		conversationMu = &conversationLock{}
		s.conversationLocks[conversationID] = conversationMu
	}
	conversationMu.refs++
	return conversationMu
}

func (s *Supervisor) releaseConversationLock(conversationID ConversationID, conversationMu *conversationLock) {
	s.mu.Lock()
	s.releaseConversationLockLocked(conversationID, conversationMu)
	s.mu.Unlock()
}

func (s *Supervisor) releaseConversationLockLocked(conversationID ConversationID, conversationMu *conversationLock) {
	if conversationMu == nil || conversationMu.refs < 1 || s.conversationLocks[conversationID] != conversationMu {
		panic("subagent: release of unretained conversation lock")
	}
	conversationMu.refs--
	if conversationMu.refs == 0 {
		delete(s.conversationLocks, conversationID)
	}
}

func (s *Supervisor) cleanupConversation(conversationID ConversationID) {
	s.mu.Lock()
	conversationMu := s.retainConversationLockLocked(conversationID)
	for _, owned := range s.running {
		if owned.claim.Conversation.ID == conversationID {
			s.releaseConversationLockLocked(conversationID, conversationMu)
			s.mu.Unlock()
			return
		}
	}
	s.mu.Unlock()
	conversationMu.mu.Lock()
	defer func() {
		conversationMu.mu.Unlock()
		s.releaseConversationLock(conversationID, conversationMu)
	}()
	s.mu.Lock()
	for _, owned := range s.running {
		if owned.claim.Conversation.ID == conversationID {
			s.mu.Unlock()
			return
		}
	}
	s.mu.Unlock()
	conversation, err := s.repository.Conversation(context.Background(), conversationID)
	if err == nil && conversation.DismissedAt != nil {
		_ = s.factory.Delete(context.Background(), conversation)
	}
}

// Configure serializes and persists one exact child configuration. Thinking
// changes are forwarded to an active runtime after the commit; model changes
// require a fully settled child and prepare its durable context before commit.
func (s *Supervisor) Configure(ctx context.Context, conversationID ConversationID, expectedGeneration uint64, patch ConfigurationPatch, resolve ConfigurationResolver) (ConfigurationResult, error) {
	if err := s.available(); err != nil {
		return ConfigurationResult{}, err
	}
	configurationMu := s.retainConfigurationLock(conversationID)
	configurationMu.mu.Lock()
	defer func() {
		configurationMu.mu.Unlock()
		s.releaseConfigurationLock(conversationID, configurationMu)
	}()
	current, err := s.repository.Conversation(ctx, conversationID)
	if err != nil {
		return ConfigurationResult{}, err
	}
	if current.DismissedAt != nil {
		return ConfigurationResult{}, ErrDismissed
	}
	if current.Generation != expectedGeneration {
		return ConfigurationResult{}, ErrConflict
	}
	if err := s.beginOwnerOperation(current.OwnerSessionID); err != nil {
		return ConfigurationResult{}, err
	}
	defer s.endOwnerOperation(current.OwnerSessionID)
	transitionMu := s.retainOwnerTransitionLock(current.OwnerSessionID)
	transitionMu.mu.Lock()
	defer func() {
		transitionMu.mu.Unlock()
		s.releaseOwnerTransitionLock(current.OwnerSessionID, transitionMu)
	}()
	current, err = s.repository.Conversation(ctx, conversationID)
	if err != nil {
		return ConfigurationResult{}, err
	}
	if current.DismissedAt != nil || current.Generation != expectedGeneration {
		return ConfigurationResult{}, ErrConflict
	}
	configuration := Configuration{Model: current.Model, ThinkingLevel: current.ThinkingLevel}
	if patch.Model != nil {
		configuration.Model = *patch.Model
	}
	if patch.ThinkingLevel != nil {
		configuration.ThinkingLevel = *patch.ThinkingLevel
	}
	if resolve != nil {
		configuration, err = resolve(ctx, configuration)
		if err != nil {
			return ConfigurationResult{}, err
		}
	}
	modelChanged := current.Model != configuration.Model
	thinkingChanged := current.ThinkingLevel != configuration.ThinkingLevel
	var compacted bool
	var checkpointID string
	operationContext := ctx
	if modelChanged {
		var cancel context.CancelFunc
		operationContext, cancel = context.WithTimeout(context.WithoutCancel(ctx), configurationTransitionTimeout)
		defer cancel()
		// Own the child store across context assessment and the durable commit.
		// The owner transition lock blocks admissions and claims, while this lock
		// also excludes transcript readers that temporarily open the child store.
		s.mu.Lock()
		conversationMu := s.retainConversationLockLocked(conversationID)
		s.mu.Unlock()
		if !conversationMu.mu.TryLock() {
			s.releaseConversationLock(conversationID, conversationMu)
			return ConfigurationResult{}, ErrConflict
		}
		defer func() {
			conversationMu.mu.Unlock()
			s.releaseConversationLock(conversationID, conversationMu)
		}()
		current, err = s.repository.Conversation(operationContext, conversationID)
		if err != nil {
			return ConfigurationResult{}, err
		}
		if current.Generation != expectedGeneration || !conversationSettled(current) {
			return ConfigurationResult{}, ErrConflict
		}
		preparer, ok := s.factory.(ChildConfigurationPreparer)
		if !ok {
			return ConfigurationResult{}, ErrClosed
		}
		compacted, checkpointID, err = preparer.PrepareConfiguration(operationContext, current, configuration)
		if err != nil {
			return ConfigurationResult{}, err
		}
	}
	configured, err := s.repository.ConfigureConversation(operationContext, conversationID, expectedGeneration, configuration, modelChanged, time.Now().UTC())
	if err != nil {
		return ConfigurationResult{}, err
	}
	s.emitChanged(configured.OwnerSessionID, configured.ID, "")
	s.signalChanged()
	warning := ""
	if thinkingChanged && !modelChanged && configured.ActiveTaskID != "" {
		applyContext, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		err = s.configureActiveThinking(applyContext, configured.ID, configuration.ThinkingLevel)
		cancel()
		if err != nil {
			s.stopConversationWorker(configured.ID, err)
			warning = "Thinking was saved, but active work was stopped so the new setting can be applied safely."
		}
	}
	return ConfigurationResult{Conversation: configured, Compacted: compacted, CheckpointID: checkpointID, Warning: warning}, nil
}

func (s *Supervisor) stopConversationWorker(conversationID ConversationID, cause error) {
	s.mu.Lock()
	var owned *worker
	for _, candidate := range s.running {
		if candidate.claim.Conversation.ID == conversationID {
			owned = candidate
			break
		}
	}
	s.mu.Unlock()
	if owned != nil {
		s.cancelWorker(owned, cause)
	}
}

func (s *Supervisor) configureActiveThinking(ctx context.Context, conversationID ConversationID, thinking string) error {
	for {
		s.mu.Lock()
		changed := s.changed
		var owned *worker
		for _, candidate := range s.running {
			if candidate.claim.Conversation.ID == conversationID {
				owned = candidate
				break
			}
		}
		s.mu.Unlock()
		if owned != nil {
			owned.mu.Lock()
			var runtime ChildRuntime
			if context.Cause(owned.ctx) == nil {
				runtime = owned.acquireRuntimeLocked()
			}
			owned.mu.Unlock()
			if runtime != nil {
				defer owned.releaseRuntime()
				configurable, ok := runtime.(interface {
					ConfigureThinking(context.Context, string) error
				})
				if !ok {
					return ErrClosed
				}
				err := configurable.ConfigureThinking(ctx, thinking)
				if err != nil {
					owned.cancel(err)
				}
				return err
			}
		}
		conversation, err := s.repository.Conversation(ctx, conversationID)
		if err != nil || conversation.ActiveTaskID == "" {
			return err
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-changed:
		}
	}
}

// Steer durably adds a user message to the active child turn. It waits through
// the short claim/open window so callers do not need a task or runtime token.
func (s *Supervisor) Steer(ctx context.Context, conversationID ConversationID, message string) (Conversation, error) {
	if err := s.available(); err != nil {
		return Conversation{}, err
	}
	message = strings.TrimSpace(message)
	if message == "" {
		return Conversation{}, fmt.Errorf("%w: message is required", ErrInvalidInput)
	}
	operationStarted := false
	for {
		s.mu.Lock()
		changed := s.changed
		s.mu.Unlock()
		conversation, err := s.repository.Conversation(ctx, conversationID)
		if err != nil {
			return Conversation{}, err
		}
		if !operationStarted {
			if err := s.beginOwnerOperation(conversation.OwnerSessionID); err != nil {
				return Conversation{}, err
			}
			operationStarted = true
			defer s.endOwnerOperation(conversation.OwnerSessionID)
		}
		if conversation.DismissedAt != nil {
			return Conversation{}, ErrDismissed
		}
		if conversation.ActiveTaskID == "" {
			return conversation, ErrConflict
		}
		s.mu.Lock()
		owned := s.running[conversation.ActiveTaskID]
		s.mu.Unlock()
		if owned != nil {
			owned.mu.Lock()
			opened := owned.runtime != nil
			var runtime ChildRuntime
			if owned.steerable && context.Cause(owned.ctx) == nil {
				runtime = owned.acquireRuntimeLocked()
			}
			owned.mu.Unlock()
			if opened && runtime == nil {
				return conversation, ErrConflict
			}
			if runtime != nil {
				err = func() error {
					defer owned.releaseRuntime()
					return runtime.Steer(ctx, message)
				}()
				if err != nil {
					return conversation, err
				}
				current, loadErr := s.repository.Conversation(ctx, conversationID)
				if loadErr != nil {
					return Conversation{}, loadErr
				}
				if current.DismissedAt != nil {
					return Conversation{}, ErrDismissed
				}
				return current, nil
			}
		}
		select {
		case <-ctx.Done():
			return Conversation{}, ctx.Err()
		case <-changed:
		}
	}
}

func conversationSettled(conversation Conversation) bool {
	return conversation.ActiveTaskID == "" && conversation.QueuedTasks == 0
}

// WaitConversation waits until a child has no active or queued work.
func (s *Supervisor) WaitConversation(ctx context.Context, conversationID ConversationID) (Conversation, error) {
	for {
		s.mu.Lock()
		changed := s.changed
		s.mu.Unlock()
		conversation, err := s.repository.Conversation(ctx, conversationID)
		if err != nil || conversationSettled(conversation) {
			return conversation, err
		}
		select {
		case <-ctx.Done():
			return Conversation{}, ctx.Err()
		case <-changed:
		}
	}
}

// WaitTask waits for a named task to become terminal or for the caller's bounded context.
func (s *Supervisor) WaitTask(ctx context.Context, taskID TaskID) (Task, error) {
	for {
		s.mu.Lock()
		changed := s.changed
		s.mu.Unlock()
		task, err := s.repository.Task(ctx, taskID)
		if err != nil || TerminalTask(task.State) {
			return task, err
		}
		select {
		case <-ctx.Done():
			return Task{}, ctx.Err()
		case <-changed:
		}
	}
}

// Task returns authoritative task state without loading a child runtime.
func (s *Supervisor) Task(ctx context.Context, id TaskID) (Task, error) {
	return s.repository.Task(ctx, id)
}

// Conversation returns authoritative conversation state.
func (s *Supervisor) Conversation(ctx context.Context, id ConversationID) (Conversation, error) {
	return s.repository.Conversation(ctx, id)
}

// ConversationByAgent returns an owner's active conversation for one agent.
func (s *Supervisor) ConversationByAgent(ctx context.Context, owner, agent string) (Conversation, error) {
	return s.repository.ConversationByAgent(ctx, owner, agent)
}

// ListConversations returns one parent's authoritative roster.
func (s *Supervisor) ListConversations(ctx context.Context, owner string) ([]Conversation, error) {
	return s.repository.ListConversations(ctx, owner)
}

// ListTasks returns ordered task history for one conversation.
func (s *Supervisor) ListTasks(ctx context.Context, conversationID ConversationID) ([]Task, error) {
	return s.repository.ListTasks(ctx, conversationID)
}

// Transcript returns one complete-turn page of durable child history without
// exposing its storage identity. A zero before cursor selects the newest page.
func (s *Supervisor) Transcript(ctx context.Context, conversationID ConversationID, before uint64) (Transcript, error) {
	conversation, err := s.repository.Conversation(ctx, conversationID)
	if err != nil {
		return Transcript{}, err
	}
	if err := s.beginOwnerOperation(conversation.OwnerSessionID); err != nil {
		return Transcript{}, err
	}
	defer s.endOwnerOperation(conversation.OwnerSessionID)
	if conversation.DismissedAt != nil {
		return Transcript{}, ErrDismissed
	}
	s.mu.Lock()
	for _, owned := range s.running {
		if owned.claim.Conversation.ID != conversationID {
			continue
		}
		owned.mu.Lock()
		runtime := owned.acquireRuntimeLocked()
		owned.mu.Unlock()
		s.mu.Unlock()
		if runtime == nil {
			return Transcript{}, ErrConflict
		}
		defer owned.releaseRuntime()
		transcript, err := runtime.Transcript(ctx, before)
		if transcript.ConversationID == "" {
			transcript.ConversationID = conversationID
		}
		return transcript, err
	}
	conversationMu := s.retainConversationLockLocked(conversationID)
	s.mu.Unlock()
	conversationMu.mu.Lock()
	defer func() {
		conversationMu.mu.Unlock()
		s.releaseConversationLock(conversationID, conversationMu)
	}()
	// A task may have been claimed while inspection waited for ownership.
	s.mu.Lock()
	for _, owned := range s.running {
		if owned.claim.Conversation.ID == conversationID {
			s.mu.Unlock()
			return Transcript{}, ErrConflict
		}
	}
	s.mu.Unlock()
	conversation, err = s.repository.Conversation(ctx, conversationID)
	if err != nil || conversation.DismissedAt != nil {
		if err == nil {
			err = ErrDismissed
		}
		return Transcript{}, err
	}
	reader, err := s.factory.OpenTranscript(ctx, conversation)
	if err != nil {
		return Transcript{}, err
	}
	transcript, transcriptErr := reader.Transcript(ctx, before)
	closeErr := reader.Close(context.Background())
	if transcript.ConversationID == "" {
		transcript.ConversationID = conversationID
	}
	return transcript, errors.Join(transcriptErr, closeErr)
}

// Shutdown stops new claims, interrupts workers, and waits for bounded cleanup.
func (s *Supervisor) Shutdown(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}
	s.mu.Lock()
	started := s.started
	if !s.closed {
		s.closed = true
		// Every worker context derives from s.ctx, so this cancels them all with
		// errSupervisorStop; steering checks that cause, so no per-worker pass
		// is needed before the bounded wait below.
		s.cancel(errSupervisorStop)
		s.signalChangedLocked()
	}
	s.mu.Unlock()
	finished := make(chan struct{})
	go func() {
		if started {
			<-s.done
		}
		s.workerWG.Wait()
		close(finished)
	}()
	select {
	case <-finished:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *Supervisor) available() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return ErrClosed
	}
	if !s.started {
		return fmt.Errorf("%w: supervisor has not started", ErrClosed)
	}
	if s.startErr != nil {
		return s.startErr
	}
	return nil
}

func (s *Supervisor) signalChanged() {
	s.mu.Lock()
	s.signalChangedLocked()
	s.mu.Unlock()
}

func (s *Supervisor) signalChangedLocked() {
	close(s.changed)
	s.changed = make(chan struct{})
}

func (s *Supervisor) emitChanged(owner string, conversationID ConversationID, taskID TaskID) {
	if s.sink != nil {
		s.sink.SubagentChanged(context.Background(), owner, conversationID, taskID)
	}
}

// SendRequest admits a durable request while holding the owner's deletion gate.
func (s *Supervisor) SendRequest(ctx context.Context, admission RequestAdmission) (Request, error) {
	if s.requests == nil {
		return Request{}, ErrNotFound
	}
	if err := s.beginOwnerOperation(admission.OwnerSessionID); err != nil {
		return Request{}, err
	}
	defer s.endOwnerOperation(admission.OwnerSessionID)
	request, err := s.requests.CreateSubagentRequest(ctx, admission)
	if err == nil {
		s.Wake()
	}
	return request, err
}

// ReplyRequest commits a recipient's explicit reply under the owner's deletion gate.
func (s *Supervisor) ReplyRequest(ctx context.Context, owner string, recipient ConversationID, receipt, callIdentity, message string) (Request, error) {
	if s.requests == nil {
		return Request{}, ErrNotFound
	}
	if err := s.beginOwnerOperation(owner); err != nil {
		return Request{}, err
	}
	defer s.endOwnerOperation(owner)
	request, err := s.requests.ReplySubagentRequest(ctx, recipient, receipt, callIdentity, message)
	if err == nil {
		s.Wake()
	}
	return request, err
}
