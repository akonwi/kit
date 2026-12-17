package session

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/bgtask"
	"github.com/akonwi/kit/internal/codingtools"
	"github.com/akonwi/kit/internal/identifier"
)

// Background tasks (ADR 0091) are bash commands a session's model starts
// that outlive their tool call. The manager owns each task's process, under
// a context of its own, and delivers the task's outcome to its session as a
// task_result boundary once it settles. The task repository is the outbox:
// a task's delivered flag is set once the session's droid holds its
// boundary.

var (
	// errTaskShutdown stops running tasks when the server stops.
	errTaskShutdown = errors.New("the Kit server stopped")
	// ErrTasksRunning refuses to delete a session with running background
	// tasks unless the deletion confirms cancelling them.
	ErrTasksRunning = errors.New("session has running background tasks")
)

// taskCancellation is the cause of a task's cancellation.
type taskCancellation struct{ by bgtask.CancelledBy }

func (c taskCancellation) Error() string { return "background task cancelled by " + string(c.by) }

// runningTask is a task whose process runs.
type runningTask struct {
	task   bgtask.Task
	cancel context.CancelCauseFunc
	// done closes once the task's settled state is stored.
	done chan struct{}
}

// DeleteOptions changes how a deletion treats a session's work.
type DeleteOptions struct {
	// CancelTasks confirms cancelling the session's running background
	// tasks. Without it, a session running tasks isn't deleted.
	CancelTasks bool
}

// backgroundStarter starts background tasks for one session's bash tool.
type backgroundStarter struct {
	manager   *Manager
	sessionID string
}

func (s backgroundStarter) StartBackground(ctx context.Context, call droids.ToolContext, request codingtools.BackgroundRequest) (codingtools.BackgroundStart, error) {
	return s.manager.startBackgroundTask(ctx, s.sessionID, call, request)
}

// bindBackgroundTasks gives a persistent session's bash tool the background
// capability and adds the tasks tool. Every persistent session gets them,
// including one another session started; subagent conversations build their
// tools elsewhere and never get either.
func (m *Manager) bindBackgroundTasks(record SessionRecord, scope *workspaceScope, tools []droids.AnyTool) []droids.AnyTool {
	if m.tasks == nil || !record.Persistent {
		return tools
	}
	bound := make([]droids.AnyTool, 0, len(tools)+1)
	for _, tool := range tools {
		if tool.Name() == codingtools.BashToolName {
			tool = codingtools.NewBashTool(scope.CWD, record.ID, backgroundStarter{manager: m, sessionID: record.ID})
		}
		bound = append(bound, tool)
	}
	tasksTool, err := bgtask.NewTool(m, record.ID, time.Now)
	if err != nil {
		return tools
	}
	return append(bound, tasksTool)
}

func (m *Manager) startBackgroundTask(ctx context.Context, sessionID string, call droids.ToolContext, request codingtools.BackgroundRequest) (codingtools.BackgroundStart, error) {
	if m.tasks == nil {
		return codingtools.BackgroundStart{}, bgtask.ErrUnavailable
	}
	if err := m.beginAdmission(); err != nil {
		return codingtools.BackgroundStart{}, fmt.Errorf("%w: %v", bgtask.ErrUnavailable, err)
	}
	defer m.endAdmission()
	if call.TurnID == "" || call.ToolCallID == "" {
		return codingtools.BackgroundStart{}, fmt.Errorf("%w: the call has no tool call identity", bgtask.ErrInvalid)
	}
	if call.ConversationID != "" && string(call.ConversationID) != sessionID {
		return codingtools.BackgroundStart{}, fmt.Errorf("%w: only the session's own conversation starts background tasks", bgtask.ErrUnavailable)
	}
	if err := bgtask.CheckKey(request.Key); err != nil {
		return codingtools.BackgroundStart{}, err
	}
	command := strings.TrimSpace(request.Command)
	if command == "" || len(command) > maxDirectBashCommandBytes || !utf8.ValidString(command) || strings.IndexByte(command, 0) >= 0 {
		return codingtools.BackgroundStart{}, fmt.Errorf("%w: the command must be non-blank UTF-8 without NUL, at most %d bytes", bgtask.ErrInvalid, maxDirectBashCommandBytes)
	}
	id := bgtask.TaskID(sessionID, call)
	replayed := func() (codingtools.BackgroundStart, error) {
		existing, err := m.tasks.GetBackgroundTask(ctx, id)
		if err != nil {
			return codingtools.BackgroundStart{}, err
		}
		if existing.SessionID != sessionID || existing.Key != request.Key || existing.Command != command ||
			existing.CWD != request.CWD || existing.Timeout != request.Timeout {
			return codingtools.BackgroundStart{}, bgtask.ErrConflict
		}
		return codingtools.BackgroundStart{ID: existing.ID, Key: existing.Key, LogPath: existing.LogPath}, nil
	}
	// A replayed call finds the task its first delivery started.
	if start, err := replayed(); !errors.Is(err, bgtask.ErrNotFound) {
		return start, err
	}
	if err := m.beginTaskStart(sessionID); err != nil {
		return codingtools.BackgroundStart{}, err
	}
	defer m.endTaskStart(sessionID)
	logPath, err := m.taskLogPath(sessionID, id)
	if err != nil {
		return codingtools.BackgroundStart{}, err
	}
	task := bgtask.Task{
		ID: id, SessionID: sessionID, Key: request.Key, Command: command, CWD: request.CWD,
		Timeout: request.Timeout, Status: bgtask.StatusStarting, LogPath: logPath, StartedAt: time.Now().UTC(),
	}
	if err := m.tasks.InsertBackgroundTask(ctx, task); err != nil {
		if errors.Is(err, bgtask.ErrConflict) {
			// A concurrent delivery of the same call stored it first.
			return replayed()
		}
		return codingtools.BackgroundStart{}, err
	}
	// The task is stored, so the call's cancellation no longer stops it.
	storeContext := context.WithoutCancel(ctx)
	log, process, err := launchBackgroundTask(task)
	if err != nil {
		return codingtools.BackgroundStart{}, m.failTaskStart(task, err)
	}
	// A task whose running can't be recorded stops, and the call fails. A
	// record that is gone leaves nothing to settle.
	if err := m.tasks.MarkBackgroundTaskRunning(storeContext, id); err != nil {
		stopped, stop := context.WithCancel(context.Background())
		stop()
		_, _ = process.Wait(stopped)
		_ = log.Close()
		if errors.Is(err, bgtask.ErrNotFound) {
			return codingtools.BackgroundStart{}, fmt.Errorf("%w: the task's record is gone", bgtask.ErrUnavailable)
		}
		return codingtools.BackgroundStart{}, m.failTaskStart(task, fmt.Errorf("record that the task runs: %w", err))
	}
	task.Status = bgtask.StatusRunning
	runContext, cancel := context.WithCancelCause(m.taskContext)
	running := &runningTask{task: task, cancel: cancel, done: make(chan struct{})}
	m.taskMu.Lock()
	m.runningTasks[id] = running
	m.taskMu.Unlock()
	m.publishTask(EventTaskStarted, task)
	// The admission held here orders this Add before shutdown's wait.
	m.taskRuns.Add(1)
	go m.runBackgroundTask(runContext, running, process, log)
	return codingtools.BackgroundStart{ID: id, Key: task.Key, LogPath: logPath}, nil
}

// failTaskStart settles task, which didn't start, as interrupted and returns
// the start's error. The call's error reports the task, so its outcome counts
// as delivered.
func (m *Manager) failTaskStart(task bgtask.Task, err error) error {
	completed := time.Now().UTC()
	failed := task
	failed.Status, failed.ErrorMessage, failed.CompletedAt, failed.Delivered = bgtask.StatusInterrupted, err.Error(), &completed, true
	if _, settleErr := m.settleTask(failed); settleErr != nil {
		err = errors.Join(err, settleErr)
		m.taskMu.Lock()
		m.taskSettleErr = errors.Join(m.taskSettleErr, settleErr)
		m.taskMu.Unlock()
	} else {
		m.publishTask(EventTaskCompleted, failed)
	}
	return fmt.Errorf("start background task: %w", err)
}

// launchBackgroundTask opens task's log and starts its command.
func launchBackgroundTask(task bgtask.Task) (*os.File, *codingtools.LoggedProcess, error) {
	log, err := os.OpenFile(task.LogPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, nil, fmt.Errorf("create task log: %w", err)
	}
	shell := os.Getenv("SHELL")
	if shell == "" {
		shell = "bash"
	}
	process, err := codingtools.StartLoggedCommand(shell, task.Command, task.CWD, task.SessionID, task.Timeout,
		codingtools.NewCappedWriter(log, bgtask.MaxLogBytes))
	if err != nil {
		_ = log.Close()
		return nil, nil, err
	}
	return log, process, nil
}

// taskLogPath returns where task id of sessionID logs, creating the
// session's private log directory.
func (m *Manager) taskLogPath(sessionID, id string) (string, error) {
	if !identifier.Valid(sessionID, "session_") || !bgtask.ValidID(id) {
		return "", fmt.Errorf("%w: invalid task identity", bgtask.ErrInvalid)
	}
	if err := privateDirectory(m.taskLogDirectory); err != nil {
		return "", err
	}
	directory := filepath.Join(m.taskLogDirectory, sessionID)
	if err := privateDirectory(directory); err != nil {
		return "", err
	}
	return filepath.Join(directory, id+".log"), nil
}

// privateDirectory makes sure path is a directory only its owner can use,
// creating it if needed. A symbolic link is refused, not followed.
func privateDirectory(path string) error {
	if err := os.Mkdir(path, 0o700); err != nil && !errors.Is(err, os.ErrExist) {
		return fmt.Errorf("create task log directory: %w", err)
	}
	info, err := os.Lstat(path)
	if err != nil {
		return fmt.Errorf("inspect task log directory: %w", err)
	}
	if !info.IsDir() {
		return fmt.Errorf("task log directory %s is not a directory", path)
	}
	if info.Mode().Perm() != 0o700 {
		if err := os.Chmod(path, 0o700); err != nil {
			return fmt.Errorf("protect task log directory: %w", err)
		}
	}
	return nil
}

// runBackgroundTask waits for a task's process, stores how it settled, and
// makes sure its outcome reaches the session.
func (m *Manager) runBackgroundTask(ctx context.Context, running *runningTask, process *codingtools.LoggedProcess, log *os.File) {
	defer m.taskRuns.Done()
	outcome, waitErr := process.Wait(ctx)
	_ = log.Sync()
	_ = log.Close()
	completed := time.Now().UTC()
	settled := running.task
	settled.CompletedAt = &completed
	switch {
	case outcome.Stopped:
		var cancellation taskCancellation
		if errors.As(context.Cause(ctx), &cancellation) {
			settled.Status, settled.CancelledBy = bgtask.StatusCancelled, cancellation.by
			// A deleted session reads nothing. The model's cancel reports the
			// outcome, and marks it delivered once it has.
			settled.Delivered = cancellation.by == bgtask.CancelledByDeletion
		} else {
			settled.Status, settled.ErrorMessage = bgtask.StatusInterrupted, errTaskShutdown.Error()
		}
	case outcome.TimedOut:
		settled.Status = bgtask.StatusTimedOut
	case outcome.ExitCode == nil && outcome.Signal == "":
		// A completed task has an exit status or a signal. A wait that
		// learned neither knows only that the task stopped running.
		settled.Status, settled.ErrorMessage = bgtask.StatusInterrupted, "the command's exit status is unknown"
		if waitErr != nil {
			settled.ErrorMessage = waitErr.Error()
		}
	default:
		settled.Status, settled.ExitCode, settled.Signal = bgtask.StatusCompleted, outcome.ExitCode, outcome.Signal
		if waitErr != nil {
			settled.ErrorMessage = waitErr.Error()
		}
	}
	stored, err := m.settleTask(settled)
	m.taskMu.Lock()
	if m.runningTasks[settled.ID] == running {
		delete(m.runningTasks, settled.ID)
	}
	if err != nil {
		// The process has ended, so the task is no longer running whatever
		// its record says; the next server start records it interrupted.
		// Shutdown reports the failure.
		m.taskSettleErr = errors.Join(m.taskSettleErr, err)
	}
	m.taskMu.Unlock()
	close(running.done)
	running.cancel(nil)
	if err == nil && stored {
		m.publishTask(EventTaskCompleted, settled)
		if !settled.Delivered {
			m.noteTaskOutcome(settled.SessionID)
		}
	}
}

// settleTaskAttempts bounds the tries to store a task's terminal state. A
// task left unsettled by a store that keeps failing is interrupted when the
// server next starts.
const settleTaskAttempts = 8

// settleTask stores a task's terminal state, retrying failures with backoff,
// and reports whether this call settled it. A task whose session was deleted
// has no record left to settle.
func (m *Manager) settleTask(settled bgtask.Task) (bool, error) {
	delay := 50 * time.Millisecond
	var err error
	for attempt := 0; attempt < settleTaskAttempts; attempt++ {
		var stored bool
		stored, err = m.tasks.SettleBackgroundTask(context.Background(), settled)
		if err == nil || errors.Is(err, bgtask.ErrNotFound) {
			return stored, nil
		}
		time.Sleep(delay)
		delay = min(delay*2, 2*time.Second)
	}
	return false, fmt.Errorf("store task %s outcome: %w", settled.ID, err)
}

// beginTaskStart admits starting a task in sessionID unless its deletion
// has closed it to new tasks. endTaskStart ends the admission.
func (m *Manager) beginTaskStart(sessionID string) error {
	m.mu.Lock()
	deleting := m.deleting[sessionID]
	m.mu.Unlock()
	m.taskMu.Lock()
	defer m.taskMu.Unlock()
	if deleting || m.taskSessionsClosed[sessionID] {
		return fmt.Errorf("%w: the session is being deleted", bgtask.ErrUnavailable)
	}
	m.taskStarts[sessionID]++
	return nil
}

func (m *Manager) endTaskStart(sessionID string) {
	m.taskMu.Lock()
	defer m.taskMu.Unlock()
	if m.taskStarts[sessionID]--; m.taskStarts[sessionID] > 0 {
		return
	}
	delete(m.taskStarts, sessionID)
	if idle := m.taskStartsIdle[sessionID]; idle != nil {
		close(idle)
		delete(m.taskStartsIdle, sessionID)
	}
}

// closeSessionTaskStarts closes sessionID to new tasks and waits until no
// start it admitted is in progress, so its running tasks are all it has.
// reopenSessionTasks undoes it.
func (m *Manager) closeSessionTaskStarts(ctx context.Context, sessionID string) error {
	m.taskMu.Lock()
	m.taskSessionsClosed[sessionID] = true
	if m.taskStarts[sessionID] == 0 {
		m.taskMu.Unlock()
		return nil
	}
	idle := m.taskStartsIdle[sessionID]
	if idle == nil {
		idle = make(chan struct{})
		m.taskStartsIdle[sessionID] = idle
	}
	m.taskMu.Unlock()
	select {
	case <-idle:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// noteTaskOutcome makes sure a settled task's outcome reaches its loaded
// session. A session that isn't loaded reads it when it loads.
func (m *Manager) noteTaskOutcome(sessionID string) {
	m.mu.Lock()
	loaded := m.runtimes[sessionID]
	m.mu.Unlock()
	if loaded == nil {
		return
	}
	loaded.taskOutcomesPending.Store(true)
	m.wakeReactions(sessionID)
}

// noteUndeliveredTaskOutcomes records whether a runtime that just loaded has
// undelivered task outcomes, and wakes it if so.
func (m *Manager) noteUndeliveredTaskOutcomes(loaded *runtime, sessionID string) {
	if m.tasks == nil {
		return
	}
	undelivered, err := m.tasks.UndeliveredBackgroundTasks(context.Background(), sessionID)
	if err != nil || len(undelivered) == 0 {
		return
	}
	loaded.taskOutcomesPending.Store(true)
	m.wakeReactions(sessionID)
}

// flushTaskOutcomes records the outcomes of sessionID's settled, undelivered
// tasks as pending boundaries in its droid, and marks each delivered once
// the droid holds it. Outcomes that don't fit, because the droid holds as
// many pending boundaries as it can, wait for the next wake.
//
// It reports whether to try again because the task store failed.
func (m *Manager) flushTaskOutcomes(ctx context.Context, sessionID string) bool {
	if m.tasks == nil {
		return false
	}
	m.mu.Lock()
	loaded := m.runtimes[sessionID]
	if m.closed || m.deleting[sessionID] || loaded == nil {
		m.mu.Unlock()
		return false
	}
	// A delivery in progress keeps the session from being deleted.
	m.boundaryDeliveries[sessionID]++
	m.mu.Unlock()
	defer m.endTaskDelivery(sessionID)
	if !loaded.taskOutcomesPending.Swap(false) {
		return false
	}
	undelivered, err := m.tasks.UndeliveredBackgroundTasks(ctx, sessionID)
	if err != nil {
		loaded.taskOutcomesPending.Store(true)
		return ctx.Err() == nil
	}
	retry := false
	for _, task := range undelivered {
		if task.Status == bgtask.StatusCancelled && task.CancelledBy == bgtask.CancelledByAgent {
			reported, pending, err := m.cancelReported(ctx, loaded, task)
			switch {
			case err != nil:
				loaded.taskOutcomesPending.Store(true)
				retry = retry || ctx.Err() == nil
				continue
			case pending:
				// The cancelling turn's end wakes the session again.
				loaded.taskOutcomesPending.Store(true)
				continue
			case reported:
				// The model read the outcome as its cancel's result.
				if err := m.tasks.MarkBackgroundTaskDelivered(context.WithoutCancel(ctx), task.ID); err != nil {
					loaded.taskOutcomesPending.Store(true)
					retry = true
				}
				continue
			}
		}
		boundary, err := bgtask.Boundary(task)
		if err != nil {
			// A record that can't be reported stays undelivered, and listing
			// still shows it.
			continue
		}
		loaded.mu.Lock()
		informErr := informBoundary(ctx, loaded.droid, loaded.events, sessionID, boundary)
		received := informErr == nil || boundaryReceived(context.WithoutCancel(ctx), loaded.droid, boundary)
		if received {
			loaded.reactionsPending.Store(true)
		}
		loaded.mu.Unlock()
		if !received {
			// The session's next turn end or load tries again.
			loaded.taskOutcomesPending.Store(true)
			return retry
		}
		if err := m.tasks.MarkBackgroundTaskDelivered(context.WithoutCancel(ctx), task.ID); err != nil {
			// The droid drops the repeat by its receipt.
			loaded.taskOutcomesPending.Store(true)
			retry = true
		}
	}
	return retry
}

func (m *Manager) endTaskDelivery(sessionID string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.boundaryDeliveries[sessionID]--; m.boundaryDeliveries[sessionID] <= 0 {
		delete(m.boundaryDeliveries, sessionID)
	}
}

// sessionsRunningTasks lists the sessions with running background tasks.
func (m *Manager) sessionsRunningTasks() []string {
	m.taskMu.Lock()
	defer m.taskMu.Unlock()
	seen := make(map[string]struct{}, len(m.runningTasks))
	sessions := make([]string, 0, len(m.runningTasks))
	for _, running := range m.runningTasks {
		if _, ok := seen[running.task.SessionID]; !ok {
			seen[running.task.SessionID] = struct{}{}
			sessions = append(sessions, running.task.SessionID)
		}
	}
	return sessions
}

// runningSessionTasks returns sessionID's running tasks.
func (m *Manager) runningSessionTasks(sessionID string) []*runningTask {
	m.taskMu.Lock()
	defer m.taskMu.Unlock()
	var tasks []*runningTask
	for _, running := range m.runningTasks {
		if running.task.SessionID == sessionID {
			tasks = append(tasks, running)
		}
	}
	return tasks
}

// RunningTaskKeys lists the keys of sessionID's running background tasks.
func (m *Manager) RunningTaskKeys(sessionID string) []string {
	var keys []string
	for _, running := range m.runningSessionTasks(sessionID) {
		keys = append(keys, running.task.Key)
	}
	return keys
}

// cancelSessionTasks stops sessionID's running tasks, waiting until each
// has settled or ctx ends. The session must be closed to new tasks.
func (m *Manager) cancelSessionTasks(ctx context.Context, sessionID string) error {
	for _, running := range m.runningSessionTasks(sessionID) {
		running.cancel(taskCancellation{by: bgtask.CancelledByDeletion})
	}
	for _, running := range m.runningSessionTasks(sessionID) {
		select {
		case <-running.done:
		case <-ctx.Done():
			return ctx.Err()
		}
	}
	return nil
}

// reopenSessionTasks lets sessionID start tasks again after a deletion that
// didn't go ahead.
func (m *Manager) reopenSessionTasks(sessionID string) {
	m.taskMu.Lock()
	delete(m.taskSessionsClosed, sessionID)
	m.taskMu.Unlock()
}

// removeSessionTaskLogs removes sessionID's task logs.
func (m *Manager) removeSessionTaskLogs(sessionID string) error {
	if m.tasks == nil || !identifier.Valid(sessionID, "session_") {
		return nil
	}
	if err := os.RemoveAll(filepath.Join(m.taskLogDirectory, sessionID)); err != nil {
		return fmt.Errorf("remove task logs: %w", err)
	}
	return nil
}

// RecoverBackgroundTasks settles every task a previous server left starting
// or running as interrupted. Their outcomes are delivered when each session
// loads. Call it once, before sessions load.
func (m *Manager) RecoverBackgroundTasks(ctx context.Context) error {
	if m.tasks == nil {
		return nil
	}
	_, err := m.tasks.InterruptUnsettledBackgroundTasks(ctx, "the Kit server stopped", time.Now().UTC())
	return err
}

// ListTasks lists one page of sessionID's tasks. It implements the tasks
// tool's service, which is bound to its own session.
func (m *Manager) ListTasks(ctx context.Context, sessionID string, query bgtask.Query) (bgtask.Page, error) {
	query.SessionIDs = []string{sessionID}
	return m.QueryBackgroundTasks(ctx, query)
}

// QueryBackgroundTasks lists one page of the tasks query matches, across the
// sessions it names or every session's.
func (m *Manager) QueryBackgroundTasks(ctx context.Context, query bgtask.Query) (bgtask.Page, error) {
	if m.tasks == nil {
		return bgtask.Page{}, bgtask.ErrUnavailable
	}
	query, err := query.Normalize()
	if err != nil {
		return bgtask.Page{}, err
	}
	return m.tasks.ListBackgroundTasks(ctx, query)
}

// GetBackgroundTask returns one of sessionID's tasks by ID.
func (m *Manager) GetBackgroundTask(ctx context.Context, sessionID, taskID string) (bgtask.Task, error) {
	if m.tasks == nil {
		return bgtask.Task{}, bgtask.ErrUnavailable
	}
	if !bgtask.ValidID(taskID) {
		return bgtask.Task{}, fmt.Errorf("%w: invalid task id", bgtask.ErrInvalid)
	}
	task, err := m.tasks.GetBackgroundTask(ctx, taskID)
	if err != nil {
		return bgtask.Task{}, err
	}
	if task.SessionID != sessionID {
		return bgtask.Task{}, bgtask.ErrNotFound
	}
	return task, nil
}

// resolveTask finds the task selector names in sessionID.
func (m *Manager) resolveTask(ctx context.Context, sessionID string, selector bgtask.Selector) (bgtask.Task, error) {
	if m.tasks == nil {
		return bgtask.Task{}, bgtask.ErrUnavailable
	}
	if err := selector.Check(); err != nil {
		return bgtask.Task{}, err
	}
	if selector.Key != "" {
		task, err := m.tasks.LatestBackgroundTaskByKey(ctx, sessionID, selector.Key)
		if errors.Is(err, bgtask.ErrNotFound) {
			return bgtask.Task{}, fmt.Errorf("%w: no task has key %q", bgtask.ErrNotFound, selector.Key)
		}
		return task, err
	}
	return m.GetBackgroundTask(ctx, sessionID, selector.ID)
}

// TaskResult returns the task selector names with the end of its output.
func (m *Manager) TaskResult(ctx context.Context, sessionID string, selector bgtask.Selector) (bgtask.Result, error) {
	task, err := m.resolveTask(ctx, sessionID, selector)
	if err != nil {
		return bgtask.Result{}, err
	}
	result := bgtask.Result{Task: task}
	if !task.Status.Settled() {
		return result, nil
	}
	path, err := m.storedTaskLog(task)
	if err != nil {
		return bgtask.Result{}, err
	}
	result.Tail, result.TailShortened, err = readLogTail(path, bgtask.MaxResultTailBytes)
	if err != nil && !errors.Is(err, os.ErrNotExist) {
		return bgtask.Result{}, err
	}
	return result, nil
}

// CancelTask stops the task selector names for the model's tasks tool. A
// replay of the same call acts on the task the call first resolved. The
// outcome it returns is the model's report of a task it cancelled, so no
// task_result follows; if it can't return one, the outcome is delivered.
func (m *Manager) CancelTask(ctx context.Context, sessionID string, call droids.ToolContext, selector bgtask.Selector) (bgtask.Task, error) {
	if m.tasks == nil {
		return bgtask.Task{}, bgtask.ErrUnavailable
	}
	callID := ""
	if call.TurnID != "" && call.ToolCallID != "" {
		callID = string(call.TurnID) + "/" + string(call.ToolCallID)
		if task, err := m.tasks.BackgroundTaskByCancelCall(ctx, sessionID, callID); err == nil {
			return m.agentCancel(ctx, task)
		} else if !errors.Is(err, bgtask.ErrNotFound) {
			return bgtask.Task{}, err
		}
	}
	task, err := m.resolveTask(ctx, sessionID, selector)
	if err != nil {
		return bgtask.Task{}, err
	}
	// The call binds even to a settled task, so a replay of it after the
	// key names a later task still acts on this one.
	if callID != "" {
		bound, err := m.tasks.BindBackgroundTaskCancelCall(ctx, task.ID, callID)
		if err != nil {
			return bgtask.Task{}, err
		}
		task = bound
	}
	return m.agentCancel(ctx, task)
}

// agentCancel cancels task for the model. The outcome it returns is the
// model's report of the task, so its task_result is delivered only if the
// cancel's result doesn't reach the conversation (see cancelReported).
func (m *Manager) agentCancel(ctx context.Context, task bgtask.Task) (bgtask.Task, error) {
	return m.cancelBackgroundTask(ctx, task, bgtask.CancelledByAgent)
}

// cancelReported reports whether the conversation holds a successful result
// of a tool call that cancelled task and reported its outcome, or whether
// that can't be known yet because a cancelling turn hasn't ended. Turns are
// found by their stored records, which a turn has once it ends.
func (m *Manager) cancelReported(ctx context.Context, loaded *runtime, task bgtask.Task) (reported, pending bool, err error) {
	calls, err := m.tasks.BackgroundTaskCancelCalls(ctx, task.ID)
	if err != nil || len(calls) == 0 {
		return false, false, err
	}
	loaded.mu.Lock()
	defer loaded.mu.Unlock()
	busy := loaded.activeRun != ""
	wanted := make(map[droids.ToolCallID]droids.TurnID, len(calls))
	for _, call := range calls {
		turnID, toolCallID, ok := strings.Cut(call, "/")
		if !ok {
			continue
		}
		if _, err := loaded.droid.Turn(ctx, droids.TurnID(turnID)); errors.Is(err, droids.ErrTurnNotFound) {
			if busy {
				return false, true, nil
			}
			// No turn will end with this call's result.
			continue
		} else if err != nil {
			return false, false, err
		}
		wanted[droids.ToolCallID(toolCallID)] = droids.TurnID(turnID)
	}
	if len(wanted) == 0 {
		return false, false, nil
	}
	// The results follow the task's start, so the search stops there.
	query := droids.HistoryQuery{Limit: 200, Descending: true}
	for {
		page, err := loaded.droid.History(ctx, query)
		if err != nil {
			return false, false, err
		}
		for _, envelope := range page.Messages {
			if envelope.CreatedAt.Before(task.StartedAt) {
				return false, false, nil
			}
			result, ok := envelope.Message.(droids.ToolResultMessage)
			if !ok {
				continue
			}
			if turnID, cancelling := wanted[result.ToolCallID]; !cancelling || turnID != envelope.TurnID {
				continue
			}
			// Only a result that reported this task settled as it is
			// reported its outcome.
			if details, ok := bgtask.CancelReport(result); ok && details.TaskID == task.ID && details.Status == task.Status {
				return true, false, nil
			}
		}
		if !page.HasMore || len(page.Messages) == 0 {
			return false, false, nil
		}
		query.Before = page.Messages[len(page.Messages)-1].Sequence
	}
}

// StopBackgroundTask stops one of sessionID's tasks for a person, whose
// stopping the task's outcome reports.
func (m *Manager) StopBackgroundTask(ctx context.Context, sessionID, taskID string) (bgtask.Task, error) {
	task, err := m.GetBackgroundTask(ctx, sessionID, taskID)
	if err != nil {
		return bgtask.Task{}, err
	}
	if task.Status.Settled() {
		return task, nil
	}
	return m.cancelBackgroundTask(ctx, task, bgtask.CancelledByUser)
}

// cancelBackgroundTask stops task if it runs and returns it once settled.
func (m *Manager) cancelBackgroundTask(ctx context.Context, task bgtask.Task, by bgtask.CancelledBy) (bgtask.Task, error) {
	m.taskMu.Lock()
	running := m.runningTasks[task.ID]
	m.taskMu.Unlock()
	if running != nil {
		running.cancel(taskCancellation{by: by})
		select {
		case <-running.done:
		case <-ctx.Done():
			return bgtask.Task{}, ctx.Err()
		}
	}
	return m.tasks.GetBackgroundTask(context.WithoutCancel(ctx), task.ID)
}

// storedTaskLog returns the path of task's log. Kit derives a log's path, and
// the stored one must be the derived one, so a damaged record can't name
// another file.
func (m *Manager) storedTaskLog(task bgtask.Task) (string, error) {
	expected := filepath.Join(m.taskLogDirectory, task.SessionID, task.ID+".log")
	if task.LogPath != expected {
		return "", fmt.Errorf("task log path is not the one Kit derives")
	}
	return expected, nil
}

// readLogTail returns the last limit bytes of the log at path at most, cut at
// a line boundary when earlier output exists, and whether it was shortened.
func readLogTail(path string, limit int) (string, bool, error) {
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return "", false, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return "", false, err
	}
	if !info.Mode().IsRegular() {
		return "", false, fmt.Errorf("task log is not a regular file")
	}
	size := info.Size()
	start := size - int64(limit)
	shortened := start > 0
	if start < 0 {
		start = 0
	}
	buffer := make([]byte, size-start)
	if _, err := file.ReadAt(buffer, start); err != nil && !errors.Is(err, io.EOF) {
		return "", false, err
	}
	text := string(buffer)
	if shortened {
		if newline := strings.IndexByte(text, '\n'); newline >= 0 && newline < len(text)-1 {
			text = text[newline+1:]
		} else {
			for len(text) > 0 && !utf8.RuneStart(text[0]) {
				text = text[1:]
			}
		}
	}
	return strings.TrimRight(strings.ToValidUTF8(text, "\uFFFD"), "\r\n"), shortened, nil
}

var _ bgtask.Service = (*Manager)(nil)

// taskPayloadBytes is a task's share of an event's payload bound.
func taskPayloadBytes(task bgtask.Task) int {
	return len(task.ID) + len(task.SessionID) + len(task.Key) + len(task.Command) + len(task.CWD) +
		len(task.ErrorMessage) + len(task.LogPath) + len(task.Signal) + 128
}

// publishTask appends a task event to its session's stream when the session
// is loaded. A session that isn't loaded lists the task in its snapshot.
func (m *Manager) publishTask(kind EventKind, task bgtask.Task) {
	m.mu.Lock()
	loaded := m.runtimes[task.SessionID]
	deleting := m.deleting[task.SessionID]
	m.mu.Unlock()
	if loaded == nil || deleting || loaded.events == nil {
		return
	}
	published := task
	published.ExitCode = cloneInt(task.ExitCode)
	if task.CompletedAt != nil {
		completed := *task.CompletedAt
		published.CompletedAt = &completed
	}
	if err := loaded.events.append([]NewEvent{{SessionID: task.SessionID, Kind: kind, Task: &published}}); err != nil {
		loaded.events.invalidate()
	}
}

// snapshotTasks lists sessionID's running tasks, oldest first, then the
// settled ones whose outcomes aren't delivered, oldest first, at most
// bgtask.MaxPageSize in all. more reports that it left some out.
func (m *Manager) snapshotTasks(ctx context.Context, sessionID string) (tasks []bgtask.Task, more bool, err error) {
	if m.tasks == nil {
		return nil, false, nil
	}
	list := func(state bgtask.State, limit int) (bgtask.Page, error) {
		undelivered := false
		return m.tasks.ListBackgroundTasks(ctx, bgtask.Query{
			SessionIDs: []string{sessionID}, State: state, Delivered: &undelivered, Order: bgtask.OrderOldest, Limit: limit,
		})
	}
	running, err := list(bgtask.StateRunning, bgtask.MaxPageSize)
	if err != nil {
		return nil, false, err
	}
	// A full page of running tasks leaves room only to learn whether
	// settled ones wait.
	settled, err := list(bgtask.StateSettled, max(bgtask.MaxPageSize-len(running.Tasks), 1))
	if err != nil {
		return nil, false, err
	}
	tasks = running.Tasks
	if len(running.Tasks) < bgtask.MaxPageSize {
		tasks = append(tasks, settled.Tasks...)
	}
	more = running.NextCursor != "" || settled.NextCursor != "" || len(running.Tasks) == bgtask.MaxPageSize && len(settled.Tasks) > 0
	return tasks, more, nil
}

// TaskLogChunk is a range of a task's log.
type TaskLogChunk struct {
	Data    []byte
	Offset  int64
	Size    int64
	Settled bool
}

// ReadBackgroundTaskLog reads up to limit bytes of one of sessionID's task
// logs from offset. Settled is read before the log, so a settled chunk that
// ends at Size is the log's end.
func (m *Manager) ReadBackgroundTaskLog(ctx context.Context, sessionID, taskID string, offset int64, limit int) (TaskLogChunk, error) {
	if offset < 0 || limit <= 0 {
		return TaskLogChunk{}, fmt.Errorf("%w: offset must be nonnegative and limit positive", bgtask.ErrInvalid)
	}
	task, err := m.GetBackgroundTask(ctx, sessionID, taskID)
	if err != nil {
		return TaskLogChunk{}, err
	}
	expected, err := m.storedTaskLog(task)
	if err != nil {
		return TaskLogChunk{}, err
	}
	chunk := TaskLogChunk{Offset: offset, Settled: task.Status.Settled()}
	file, err := os.OpenFile(expected, os.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if errors.Is(err, os.ErrNotExist) {
		if offset > 0 {
			return TaskLogChunk{}, fmt.Errorf("%w: offset is past the log's end", bgtask.ErrInvalid)
		}
		return chunk, nil
	}
	if err != nil {
		return TaskLogChunk{}, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return TaskLogChunk{}, err
	}
	if !info.Mode().IsRegular() {
		return TaskLogChunk{}, fmt.Errorf("task log is not a regular file")
	}
	chunk.Size = info.Size()
	if offset > chunk.Size {
		return TaskLogChunk{}, fmt.Errorf("%w: offset is past the log's end", bgtask.ErrInvalid)
	}
	length := min(int64(limit), chunk.Size-offset)
	chunk.Data = make([]byte, length)
	read, err := file.ReadAt(chunk.Data, offset)
	if err != nil && !errors.Is(err, io.EOF) {
		return TaskLogChunk{}, err
	}
	chunk.Data = chunk.Data[:read]
	return chunk, nil
}
