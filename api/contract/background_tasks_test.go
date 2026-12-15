package contract

import (
	"strings"
	"testing"
)

func validBackgroundTask() BackgroundTask {
	zero := 0
	return BackgroundTask{
		ID: "task_0123456789abcdef0123456789abcdef", SessionID: "session_0123456789abcdef0123456789abcdef",
		Key: "tests", Command: "go test ./...", CWD: "/work", Status: BackgroundTaskCompleted, Outcome: BackgroundTaskSucceeded,
		ExitCode: &zero, LogPath: "/home/tasks/task.log", StartedAt: "2026-11-01T12:00:00Z", CompletedAt: "2026-11-01T12:04:12Z",
	}
}

func TestABackgroundTaskEndsAsItsStatusSays(t *testing.T) {
	t.Parallel()
	one := 1
	for _, test := range []struct {
		name   string
		change func(*BackgroundTask)
		want   string
	}{
		{"a success", func(*BackgroundTask) {}, ""},
		{"a failure", func(task *BackgroundTask) { task.ExitCode, task.Outcome = &one, BackgroundTaskFailed }, ""},
		{"a signal", func(task *BackgroundTask) {
			task.ExitCode, task.Signal, task.Outcome = nil, "SIGKILL", BackgroundTaskFailed
		}, ""},
		{"a running task", func(task *BackgroundTask) {
			task.Status, task.Outcome, task.ExitCode, task.CompletedAt = BackgroundTaskRunning, "", nil, ""
		}, ""},
		{"a cancellation", func(task *BackgroundTask) {
			task.Status, task.Outcome, task.ExitCode, task.CancelledBy = BackgroundTaskCancelled, BackgroundTaskOutcomeCancelled, nil, BackgroundTaskCancelledByUser
		}, ""},
		{"an outcome another status has", func(task *BackgroundTask) { task.Outcome = BackgroundTaskOutcomeCancelled }, "does not match its status"},
		{"a failure called a success", func(task *BackgroundTask) { task.ExitCode = &one }, "does not match its status"},
		{"a completion without an exit", func(task *BackgroundTask) { task.ExitCode, task.Outcome = nil, BackgroundTaskFailed }, "exit does not match"},
		{"an exit code and a signal", func(task *BackgroundTask) { task.Signal, task.Outcome = "SIGTERM", BackgroundTaskFailed }, "exit does not match"},
		{"an exit after a timeout", func(task *BackgroundTask) {
			task.Status, task.Outcome = BackgroundTaskTimedOut, BackgroundTaskOutcomeTimedOut
		}, "exit does not match"},
		{"a cancellation without a canceller", func(task *BackgroundTask) {
			task.Status, task.Outcome, task.ExitCode = BackgroundTaskCancelled, BackgroundTaskOutcomeCancelled, nil
		}, "canceller does not match"},
		{"a canceller of a completed task", func(task *BackgroundTask) { task.CancelledBy = BackgroundTaskCancelledByAgent }, "canceller does not match"},
		{"an end before the start", func(task *BackgroundTask) { task.CompletedAt = "2026-11-01T11:00:00Z" }, "completedAt is invalid"},
		{"a running task with an end", func(task *BackgroundTask) {
			task.Status, task.Outcome, task.ExitCode = BackgroundTaskRunning, "", nil
		}, "completion does not match"},
	} {
		task := validBackgroundTask()
		test.change(&task)
		err := task.Validate()
		if test.want == "" && err != nil || test.want != "" && (err == nil || !strings.Contains(err.Error(), test.want)) {
			t.Errorf("%s: Validate() = %v, want %q", test.name, err, test.want)
		}
	}
}

func TestASnapshotListsRunningThenUndeliveredTasks(t *testing.T) {
	t.Parallel()
	running := validBackgroundTask()
	running.ID, running.Status, running.Outcome, running.ExitCode, running.CompletedAt = "task_11111111111111111111111111111111", BackgroundTaskRunning, "", nil, ""
	settled := validBackgroundTask()
	if err := validateSnapshotBackgroundTasks(settled.SessionID, []BackgroundTask{running, settled}); err != nil {
		t.Fatal(err)
	}
	if err := validateSnapshotBackgroundTasks(settled.SessionID, []BackgroundTask{settled, running}); err == nil {
		t.Fatal("a running task listed after a settled one was accepted")
	}
	settled.Delivered = true
	if err := validateSnapshotBackgroundTasks(settled.SessionID, []BackgroundTask{running, settled}); err == nil {
		t.Fatal("a delivered settled task was accepted")
	}
}
