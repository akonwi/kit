package storage

import (
	"errors"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/bgtask"
	"github.com/akonwi/kit/internal/session"
)

const (
	sessionA = "session_0000000000000000000000000000000a"
	sessionB = "session_0000000000000000000000000000000b"
)

func openTaskStore(t *testing.T, sessions ...string) *Store {
	t.Helper()
	store, err := Open(t.Context(), filepath.Join(t.TempDir(), "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	for _, id := range sessions {
		if _, err := store.CreateSession(t.Context(), session.NewSession{
			ID: id, ScratchpadOwnerID: id, CWD: t.TempDir(), Persistent: true, ModelProvider: "test", ModelID: "model",
		}); err != nil {
			t.Fatal(err)
		}
	}
	return store
}

func taskID(n int) string { return fmt.Sprintf("task_%032x", n) }

func startingTask(n int, sessionID, key, command string, started time.Time) bgtask.Task {
	return bgtask.Task{
		ID: taskID(n), SessionID: sessionID, Key: key, Command: command, CWD: "/work",
		Status: bgtask.StatusStarting, LogPath: "/logs/" + taskID(n) + ".log", StartedAt: started,
	}
}

func settle(t *testing.T, store *Store, task bgtask.Task, status bgtask.Status, exitCode int, at time.Time) bgtask.Task {
	t.Helper()
	task.Status, task.ExitCode, task.CompletedAt = status, &exitCode, &at
	stored, err := store.SettleBackgroundTask(t.Context(), task)
	if err != nil || !stored {
		t.Fatalf("settle %s = %v, %v", task.Key, stored, err)
	}
	return task
}

func keys(tasks []bgtask.Task) []string {
	result := make([]string, 0, len(tasks))
	for _, task := range tasks {
		result = append(result, task.Key)
	}
	return result
}

func TestABackgroundTaskKeyNamesOneUnsettledTask(t *testing.T) {
	t.Parallel()
	store := openTaskStore(t, sessionA, sessionB)
	started := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	first := startingTask(1, sessionA, "tests", "go test ./...", started)
	if err := store.InsertBackgroundTask(t.Context(), first); err != nil {
		t.Fatal(err)
	}
	if err := store.InsertBackgroundTask(t.Context(), startingTask(2, sessionA, "tests", "go test ./...", started)); !errors.Is(err, bgtask.ErrKeyInUse) {
		t.Fatalf("second insert error = %v, want ErrKeyInUse", err)
	}
	if err := store.InsertBackgroundTask(t.Context(), startingTask(3, sessionB, "tests", "go test ./...", started)); err != nil {
		t.Fatalf("another session's key: %v", err)
	}
	if err := store.MarkBackgroundTaskRunning(t.Context(), first.ID); err != nil {
		t.Fatal(err)
	}
	settle(t, store, first, bgtask.StatusCompleted, 0, started.Add(time.Minute))
	if err := store.InsertBackgroundTask(t.Context(), startingTask(4, sessionA, "tests", "go test ./...", started.Add(2*time.Minute))); err != nil {
		t.Fatalf("reusing a settled key: %v", err)
	}
	latest, err := store.LatestBackgroundTaskByKey(t.Context(), sessionA, "tests")
	if err != nil || latest.ID != taskID(4) || latest.Status != bgtask.StatusStarting {
		t.Fatalf("latest = %+v, %v", latest, err)
	}
}

func TestATaskSettlesOnce(t *testing.T) {
	t.Parallel()
	store := openTaskStore(t, sessionA)
	started := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	task := startingTask(1, sessionA, "tests", "go test ./...", started)
	if err := store.InsertBackgroundTask(t.Context(), task); err != nil {
		t.Fatal(err)
	}
	settle(t, store, task, bgtask.StatusCompleted, 3, started.Add(time.Second))
	again := task
	completed := started.Add(time.Hour)
	again.Status, again.CompletedAt, again.CancelledBy = bgtask.StatusCancelled, &completed, bgtask.CancelledByUser
	if stored, err := store.SettleBackgroundTask(t.Context(), again); err != nil || stored {
		t.Fatalf("second settle = %v, %v, want not stored", stored, err)
	}
	got, err := store.GetBackgroundTask(t.Context(), task.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got.Status != bgtask.StatusCompleted || got.ExitCode == nil || *got.ExitCode != 3 || got.Delivered ||
		!got.CompletedAt.Equal(started.Add(time.Second)) || got.Command != "go test ./..." || got.LogPath != task.LogPath {
		t.Fatalf("task = %+v", got)
	}
	undelivered, err := store.UndeliveredBackgroundTasks(t.Context(), sessionA)
	if err != nil || len(undelivered) != 1 {
		t.Fatalf("undelivered = %+v, %v", undelivered, err)
	}
	if err := store.MarkBackgroundTaskDelivered(t.Context(), task.ID); err != nil {
		t.Fatal(err)
	}
	if undelivered, err := store.UndeliveredBackgroundTasks(t.Context(), sessionA); err != nil || len(undelivered) != 0 {
		t.Fatalf("undelivered after delivery = %+v, %v", undelivered, err)
	}
}

func TestListingBackgroundTasksFiltersAndPages(t *testing.T) {
	t.Parallel()
	store := openTaskStore(t, sessionA, sessionB)
	base := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	for n, spec := range []struct {
		session, key, command string
		status                bgtask.Status
		exit                  int
	}{
		{sessionA, "build:web", "bun run build", bgtask.StatusCompleted, 0},
		{sessionA, "build:api", "go build ./...", bgtask.StatusCompleted, 2},
		{sessionA, "tests", "go test ./...", bgtask.StatusTimedOut, 0},
		{sessionA, "dev", "bun run dev", bgtask.StatusRunning, 0},
		{sessionB, "lint", "golangci-lint run", bgtask.StatusCancelled, 0},
	} {
		task := startingTask(n+1, spec.session, spec.key, spec.command, base.Add(time.Duration(n)*time.Minute))
		if err := store.InsertBackgroundTask(t.Context(), task); err != nil {
			t.Fatal(err)
		}
		switch spec.status {
		case bgtask.StatusRunning:
			if err := store.MarkBackgroundTaskRunning(t.Context(), task.ID); err != nil {
				t.Fatal(err)
			}
		default:
			settle(t, store, task, spec.status, spec.exit, task.StartedAt.Add(30*time.Second))
		}
	}
	list := func(query bgtask.Query) bgtask.Page {
		t.Helper()
		query, err := query.Normalize()
		if err != nil {
			t.Fatal(err)
		}
		page, err := store.ListBackgroundTasks(t.Context(), query)
		if err != nil {
			t.Fatal(err)
		}
		return page
	}
	after := base.Add(90 * time.Second)
	for _, test := range []struct {
		name  string
		query bgtask.Query
		want  []string
	}{
		{"everything, newest first", bgtask.Query{}, []string{"lint", "dev", "tests", "build:api", "build:web"}},
		{"one session, oldest first", bgtask.Query{SessionIDs: []string{sessionA}, Order: bgtask.OrderOldest}, []string{"build:web", "build:api", "tests", "dev"}},
		{"prefix", bgtask.Query{KeyPrefix: "build:"}, []string{"build:api", "build:web"}},
		{"prefix matches case", bgtask.Query{KeyPrefix: "BUILD:"}, []string{}},
		{"text in the command", bgtask.Query{Text: "BUN RUN"}, []string{"dev", "build:web"}},
		{"running", bgtask.Query{State: bgtask.StateRunning}, []string{"dev"}},
		{"succeeded or failed", bgtask.Query{Outcomes: []bgtask.Outcome{bgtask.OutcomeSucceeded, bgtask.OutcomeFailed}}, []string{"build:api", "build:web"}},
		{"failed", bgtask.Query{Outcomes: []bgtask.Outcome{bgtask.OutcomeFailed}}, []string{"build:api"}},
		{"timed out or cancelled", bgtask.Query{Outcomes: []bgtask.Outcome{bgtask.OutcomeTimedOut, bgtask.OutcomeCancelled}}, []string{"lint", "tests"}},
		{"started after", bgtask.Query{StartedAfter: &after}, []string{"lint", "dev", "tests"}},
		{"settled before", bgtask.Query{SettledBefore: &after}, []string{"build:web"}},
		{"keys", bgtask.Query{Keys: []string{"dev", "lint"}}, []string{"lint", "dev"}},
	} {
		if got := keys(list(test.query).Tasks); fmt.Sprint(got) != fmt.Sprint(test.want) {
			t.Errorf("%s: %v, want %v", test.name, got, test.want)
		}
	}

	first := list(bgtask.Query{Limit: 2})
	if fmt.Sprint(keys(first.Tasks)) != "[lint dev]" || first.NextCursor == "" {
		t.Fatalf("first page = %v, cursor %q", keys(first.Tasks), first.NextCursor)
	}
	// A task that starts while paging lands before the cursor and doesn't
	// shift the pages.
	if err := store.InsertBackgroundTask(t.Context(), startingTask(9, sessionA, "late", "true", base.Add(time.Hour))); err != nil {
		t.Fatal(err)
	}
	second := list(bgtask.Query{Limit: 2, Cursor: first.NextCursor})
	third := list(bgtask.Query{Limit: 2, Cursor: second.NextCursor})
	if fmt.Sprint(keys(second.Tasks)) != "[tests build:api]" || fmt.Sprint(keys(third.Tasks)) != "[build:web]" || third.NextCursor != "" {
		t.Fatalf("pages = %v %v, last cursor %q", keys(second.Tasks), keys(third.Tasks), third.NextCursor)
	}
}

func TestInterruptingUnsettledBackgroundTasks(t *testing.T) {
	t.Parallel()
	store := openTaskStore(t, sessionA)
	started := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	starting := startingTask(1, sessionA, "build", "make", started)
	running := startingTask(2, sessionA, "dev", "bun run dev", started)
	done := startingTask(3, sessionA, "tests", "go test", started)
	for _, task := range []bgtask.Task{starting, running, done} {
		if err := store.InsertBackgroundTask(t.Context(), task); err != nil {
			t.Fatal(err)
		}
	}
	if err := store.MarkBackgroundTaskRunning(t.Context(), running.ID); err != nil {
		t.Fatal(err)
	}
	settle(t, store, done, bgtask.StatusCompleted, 0, started.Add(time.Second))
	at := started.Add(time.Hour)
	interrupted, err := store.InterruptUnsettledBackgroundTasks(t.Context(), "the Kit server stopped", at)
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(keys(interrupted)) != "[build dev]" {
		t.Fatalf("interrupted = %v", keys(interrupted))
	}
	for _, task := range interrupted {
		if task.Status != bgtask.StatusInterrupted || task.ErrorMessage != "the Kit server stopped" || !task.CompletedAt.Equal(at) || task.Delivered {
			t.Fatalf("interrupted task = %+v", task)
		}
	}
}

func TestDeletingASessionDeletesItsBackgroundTasks(t *testing.T) {
	t.Parallel()
	store := openTaskStore(t, sessionA)
	task := startingTask(1, sessionA, "tests", "go test", time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC))
	if err := store.InsertBackgroundTask(t.Context(), task); err != nil {
		t.Fatal(err)
	}
	if _, err := store.DeleteSession(t.Context(), sessionA); err != nil {
		t.Fatal(err)
	}
	if _, err := store.GetBackgroundTask(t.Context(), task.ID); !errors.Is(err, bgtask.ErrNotFound) {
		t.Fatalf("task after deletion: %v, want ErrNotFound", err)
	}
}

func TestConcurrentStartsUnderOneKeyLetOneRun(t *testing.T) {
	t.Parallel()
	store := openTaskStore(t, sessionA)
	at := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	const starts = 8
	results := make(chan error, starts)
	for n := range starts {
		go func() {
			results <- store.InsertBackgroundTask(t.Context(), startingTask(n+1, sessionA, "dev", "bun run dev", at))
		}()
	}
	inserted := 0
	for range starts {
		switch err := <-results; {
		case err == nil:
			inserted++
		case !errors.Is(err, bgtask.ErrKeyInUse):
			t.Fatalf("a refused start = %v, want ErrKeyInUse", err)
		}
	}
	if inserted != 1 {
		t.Fatalf("started %d tasks under one key, want 1", inserted)
	}
	if err := store.InsertBackgroundTask(t.Context(), startingTask(99, sessionA, "other", "true", at)); err != nil {
		t.Fatal(err)
	}
	if err := store.InsertBackgroundTask(t.Context(), startingTask(99, sessionA, "again", "true", at)); !errors.Is(err, bgtask.ErrConflict) {
		t.Fatalf("reusing a task id = %v, want ErrConflict", err)
	}
}

func TestACancelCallCancelsOneTask(t *testing.T) {
	t.Parallel()
	store := openTaskStore(t, sessionA)
	at := time.Date(2026, 11, 1, 12, 0, 0, 0, time.UTC)
	first, second := startingTask(1, sessionA, "dev", "sleep 30", at), startingTask(2, sessionA, "web", "sleep 30", at)
	for _, task := range []bgtask.Task{first, second} {
		if err := store.InsertBackgroundTask(t.Context(), task); err != nil {
			t.Fatal(err)
		}
	}
	bound, err := store.BindBackgroundTaskCancelCall(t.Context(), first.ID, "run_1/call_1")
	if err != nil || bound.ID != first.ID {
		t.Fatalf("first binding = %s, %v", bound.ID, err)
	}
	// A replay of the call that resolves another task still cancels the first.
	if bound, err = store.BindBackgroundTaskCancelCall(t.Context(), second.ID, "run_1/call_1"); err != nil || bound.ID != first.ID {
		t.Fatalf("replayed binding = %s, %v; want %s", bound.ID, err, first.ID)
	}
	// Another call may cancel the same task, and is bound to it too.
	if bound, err = store.BindBackgroundTaskCancelCall(t.Context(), first.ID, "run_2/call_1"); err != nil || bound.ID != first.ID {
		t.Fatalf("second call's binding = %s, %v", bound.ID, err)
	}
	for _, call := range []string{"run_1/call_1", "run_2/call_1"} {
		if found, err := store.BackgroundTaskByCancelCall(t.Context(), sessionA, call); err != nil || found.ID != first.ID {
			t.Fatalf("task cancelled by %s = %s, %v", call, found.ID, err)
		}
	}
	if calls, err := store.BackgroundTaskCancelCalls(t.Context(), first.ID); err != nil || fmt.Sprint(calls) != "[run_1/call_1 run_2/call_1]" {
		t.Fatalf("calls cancelling the first task = %v, %v", calls, err)
	}
	if calls, err := store.BackgroundTaskCancelCalls(t.Context(), second.ID); err != nil || len(calls) != 0 {
		t.Fatalf("calls cancelling the second task = %v, %v", calls, err)
	}
}
