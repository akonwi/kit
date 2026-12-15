package bgtask

import (
	"context"
	"encoding/json"
	"errors"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
)

func TestValidKey(t *testing.T) {
	for key, want := range map[string]bool{
		"tests": true, "build:web": true, "a.b_c-d": true, "": false, "has space": false,
		"emoji✓": false, "x/y": false, string(make([]byte, 65)): false,
	} {
		if got := ValidKey(key); got != want {
			t.Errorf("ValidKey(%q) = %v, want %v", key, got, want)
		}
	}
}

func TestOutcomeSentence(t *testing.T) {
	started := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	completed := started.Add(4*time.Minute + 12*time.Second)
	status := func(code int) *int { return &code }
	for _, test := range []struct {
		task Task
		want string
	}{
		{Task{Key: "tests", Command: "go test ./...", Status: StatusCompleted, ExitCode: status(1)},
			`Task "tests" (go test ./...) exited with status 1 after 4m12s.`},
		{Task{Key: "tests", Command: "go  test\n./...", Status: StatusCompleted, Signal: "SIGKILL"},
			`Task "tests" (go test ./...) was killed by SIGKILL after 4m12s.`},
		{Task{Key: "dev", Command: "bun run dev", Status: StatusTimedOut},
			`Task "dev" (bun run dev) timed out after 4m12s and was stopped.`},
		{Task{Key: "e2e", Command: "bun run e2e", Status: StatusCancelled, CancelledBy: CancelledByUser},
			`Task "e2e" (bun run e2e) was stopped by the user after 4m12s.`},
		{Task{Key: "e2e", Command: "bun run e2e", Status: StatusCancelled, CancelledBy: CancelledByAgent},
			`Task "e2e" (bun run e2e) was cancelled after 4m12s.`},
		{Task{Key: "dev", Command: "bun run dev", Status: StatusInterrupted},
			`Task "dev" (bun run dev) was interrupted after 4m12s when the Kit server stopped.`},
	} {
		test.task.StartedAt, test.task.CompletedAt = started, &completed
		if got := OutcomeSentence(test.task, completed); got != test.want {
			t.Errorf("OutcomeSentence = %q, want %q", got, test.want)
		}
	}
	running := Task{Key: "tests", Command: "go test ./...", Status: StatusRunning, StartedAt: started}
	if got, want := OutcomeSentence(running, started.Add(38*time.Second)), `Task "tests" (go test ./...) has been running for 38s.`; got != want {
		t.Errorf("OutcomeSentence = %q, want %q", got, want)
	}
}

func TestBoundaryReportsTheOutcomeWithoutOutput(t *testing.T) {
	started := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	completed := started.Add(38 * time.Second)
	code := 1
	task := Task{
		ID: "task_0123456789abcdef0123456789abcdef", SessionID: "session_0123456789abcdef0123456789abcdef",
		Key: "lint", Command: "golangci-lint run", Status: StatusCompleted, ExitCode: &code,
		LogPath: "/home/kit/tasks/s/t.log", StartedAt: started, CompletedAt: &completed,
	}
	boundary, err := Boundary(task)
	if err != nil {
		t.Fatal(err)
	}
	if boundary.ID != task.ID || boundary.Kind != BoundaryKind || boundary.Source != "lint" {
		t.Fatalf("boundary identity = %q %q %q", boundary.ID, boundary.Kind, boundary.Source)
	}
	if len(boundary.Content) != 1 || boundary.Content[0].(droids.TextInput).Text != `Task "lint" (golangci-lint run) exited with status 1 after 38s.` {
		t.Fatalf("boundary content = %#v", boundary.Content)
	}
	want := `{"version":1,"taskId":"task_0123456789abcdef0123456789abcdef","key":"lint","command":"golangci-lint run","status":"completed","exitCode":1,"startedAt":"2026-01-02T03:04:05Z","completedAt":"2026-01-02T03:04:43Z","logPath":"/home/kit/tasks/s/t.log"}`
	if string(boundary.Details) != want {
		t.Fatalf("boundary details = %s\nwant %s", boundary.Details, want)
	}
	running := task
	running.Status, running.CompletedAt = StatusRunning, nil
	if _, err := Boundary(running); !errors.Is(err, ErrInvalid) {
		t.Fatalf("Boundary(running) error = %v, want ErrInvalid", err)
	}
}

func TestQueryNormalize(t *testing.T) {
	query, err := Query{}.Normalize()
	if err != nil || query.Order != OrderNewest || query.Limit != DefaultPageSize {
		t.Fatalf("Normalize() = %+v, %v", query, err)
	}
	for name, invalid := range map[string]Query{
		"key":      {Keys: []string{"bad key"}},
		"prefix":   {KeyPrefix: "a b"},
		"state":    {State: "done"},
		"outcome":  {Outcomes: []Outcome{"lost"}},
		"order":    {Order: "random"},
		"limit":    {Limit: MaxPageSize + 1},
		"negative": {Limit: -1},
		"cursor":   {Cursor: "not-a-cursor"},
		"session":  {SessionIDs: []string{"nope"}},
	} {
		if _, err := invalid.Normalize(); !errors.Is(err, ErrInvalid) {
			t.Errorf("%s: Normalize error = %v, want ErrInvalid", name, err)
		}
	}
}

func TestCursorRoundTrip(t *testing.T) {
	cursor := Cursor{StartedAt: time.Date(2026, 1, 2, 3, 4, 5, 6, time.UTC), ID: "task_0123456789abcdef0123456789abcdef"}
	decoded, err := DecodeCursor(EncodeCursor(cursor))
	if err != nil || !decoded.StartedAt.Equal(cursor.StartedAt) || decoded.ID != cursor.ID {
		t.Fatalf("DecodeCursor(EncodeCursor) = %+v, %v", decoded, err)
	}
}

func TestQueryMatches(t *testing.T) {
	started := time.Date(2026, 1, 2, 3, 0, 0, 0, time.UTC)
	completed := started.Add(time.Minute)
	zero, one := 0, 1
	passed := Task{SessionID: "s", Key: "build:web", Command: "bun run build", Status: StatusCompleted, ExitCode: &zero, StartedAt: started, CompletedAt: &completed}
	failed := Task{SessionID: "s", Key: "tests", Command: "go test ./...", Status: StatusCompleted, ExitCode: &one, StartedAt: started, CompletedAt: &completed}
	running := Task{SessionID: "s", Key: "dev", Command: "bun run dev", Status: StatusRunning, StartedAt: started}
	after := started.Add(-time.Second)
	for _, test := range []struct {
		name  string
		query Query
		want  []bool
	}{
		{"prefix", Query{KeyPrefix: "build:"}, []bool{true, false, false}},
		{"text", Query{Text: "GO TEST"}, []bool{false, true, false}},
		{"running", Query{State: StateRunning}, []bool{false, false, true}},
		{"settled", Query{State: StateSettled}, []bool{true, true, false}},
		{"failed", Query{Outcomes: []Outcome{OutcomeFailed}}, []bool{false, true, false}},
		{"succeeded", Query{Outcomes: []Outcome{OutcomeSucceeded}}, []bool{true, false, false}},
		{"settledAfter", Query{SettledAfter: &after}, []bool{true, true, false}},
	} {
		for index, task := range []Task{passed, failed, running} {
			if got := test.query.Matches(task); got != test.want[index] {
				t.Errorf("%s: Matches(%s) = %v, want %v", test.name, task.Key, got, test.want[index])
			}
		}
	}
}

type fakeService struct {
	query     Query
	page      Page
	result    Result
	cancelled Task
	selector  Selector
}

func (s *fakeService) ListTasks(_ context.Context, _ string, query Query) (Page, error) {
	s.query = query
	return s.page, nil
}

func (s *fakeService) TaskResult(_ context.Context, _ string, selector Selector) (Result, error) {
	s.selector = selector
	return s.result, nil
}

func (s *fakeService) CancelTask(_ context.Context, _ string, _ droids.ToolContext, selector Selector) (Task, error) {
	s.selector = selector
	return s.cancelled, nil
}

func runTool(t *testing.T, service Service, arguments map[string]any) (string, bool) {
	t.Helper()
	now := time.Date(2026, 1, 2, 3, 10, 0, 0, time.UTC)
	if _, err := NewTool(service, "session_0123456789abcdef0123456789abcdef", func() time.Time { return now }); err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(arguments)
	var args toolArguments
	if err := json.Unmarshal(raw, &args); err != nil {
		t.Fatal(err)
	}
	result := execute(t.Context(), service, "session_0123456789abcdef0123456789abcdef", droids.ToolContext{TurnID: "turn", ToolCallID: "call"}, args, func() time.Time { return now })
	return result.Content[0].(droids.TextContent).Text, result.IsError
}

func TestToolListsWithFilters(t *testing.T) {
	started := time.Date(2026, 1, 2, 3, 0, 0, 0, time.UTC)
	code := 1
	completed := started.Add(38 * time.Second)
	service := &fakeService{page: Page{NextCursor: "next", Tasks: []Task{{
		ID: "task_0123456789abcdef0123456789abcdef", Key: "lint", Command: "golangci-lint run",
		Status: StatusCompleted, ExitCode: &code, StartedAt: started, CompletedAt: &completed, LogPath: "/logs/lint.log",
	}}}}
	text, isError := runTool(t, service, map[string]any{
		"action": "list", "keyPrefix": "li", "outcomes": []string{"failed"}, "settledAfter": "2026-01-02T00:00:00Z", "limit": 5,
	})
	want := `{"tasks":[{"id":"task_0123456789abcdef0123456789abcdef","key":"lint","command":"golangci-lint run","status":"completed","outcome":"failed","exitCode":1,"startedAt":"2026-01-02T03:00:00Z","completedAt":"2026-01-02T03:00:38Z","duration":"38s","logPath":"/logs/lint.log"}],"nextCursor":"next"}`
	if isError || text != want {
		t.Fatalf("list = %s (error %v)\nwant %s", text, isError, want)
	}
	if got := service.query; len(got.SessionIDs) != 1 || got.SessionIDs[0] != "session_0123456789abcdef0123456789abcdef" ||
		got.KeyPrefix != "li" || len(got.Outcomes) != 1 || got.Outcomes[0] != OutcomeFailed || got.Limit != 5 ||
		got.SettledAfter == nil || got.Order != OrderNewest {
		t.Fatalf("list query = %+v", got)
	}
}

func TestToolRejectsMalformedFilters(t *testing.T) {
	text, isError := runTool(t, &fakeService{}, map[string]any{"action": "list", "startedAfter": "yesterday"})
	if !isError || text != "invalid task request: startedAfter must be an RFC 3339 time" {
		t.Fatalf("list = %q (error %v)", text, isError)
	}
	text, isError = runTool(t, &fakeService{}, map[string]any{"action": "result", "key": "a", "id": "task_x"})
	if !isError || text != "invalid task request: give exactly one of key and id" {
		t.Fatalf("result = %q (error %v)", text, isError)
	}
}

func TestToolReturnsTheResultWithTheEndOfTheOutput(t *testing.T) {
	started := time.Date(2026, 1, 2, 3, 0, 0, 0, time.UTC)
	completed := started.Add(38 * time.Second)
	code := 1
	service := &fakeService{result: Result{
		Task: Task{Key: "lint", Command: "golangci-lint run", Status: StatusCompleted, ExitCode: &code,
			StartedAt: started, CompletedAt: &completed, LogPath: "/logs/lint.log"},
		Tail: "a.go:1: unused\n2 issues", TailShortened: true,
	}}
	text, isError := runTool(t, service, map[string]any{"action": "result", "key": "lint"})
	want := "Task \"lint\" (golangci-lint run) exited with status 1 after 38s.\nLog: /logs/lint.log\nLast output (earlier output is in the log):\na.go:1: unused\n2 issues"
	if isError || text != want || service.selector != (Selector{Key: "lint"}) {
		t.Fatalf("result = %q (error %v), selector %+v", text, isError, service.selector)
	}
}

func TestToolCancelReportsTheOutcome(t *testing.T) {
	started := time.Date(2026, 1, 2, 3, 0, 0, 0, time.UTC)
	completed := started.Add(2*time.Minute + 3*time.Second)
	service := &fakeService{cancelled: Task{Key: "e2e", Command: "bun run e2e", Status: StatusCancelled,
		CancelledBy: CancelledByAgent, StartedAt: started, CompletedAt: &completed, LogPath: "/logs/e2e.log"}}
	text, isError := runTool(t, service, map[string]any{"action": "cancel", "id": "task_0123456789abcdef0123456789abcdef"})
	want := "Task \"e2e\" (bun run e2e) was cancelled after 2m03s.\nLog: /logs/e2e.log"
	if isError || text != want || service.selector != (Selector{ID: "task_0123456789abcdef0123456789abcdef"}) {
		t.Fatalf("cancel = %q (error %v), selector %+v", text, isError, service.selector)
	}
}

func TestOnlyASuccessfulCancelResultReportsTheTaskItNames(t *testing.T) {
	started := time.Date(2026, 1, 2, 3, 0, 0, 0, time.UTC)
	completed := started.Add(time.Minute)
	id := "task_0123456789abcdef0123456789abcdef"
	service := &fakeService{cancelled: Task{ID: id, Key: "e2e", Command: "bun run e2e", Status: StatusCancelled,
		CancelledBy: CancelledByAgent, StartedAt: started, CompletedAt: &completed, LogPath: "/logs/e2e.log"}}
	result := execute(t.Context(), service, "session_0123456789abcdef0123456789abcdef", droids.ToolContext{TurnID: "turn", ToolCallID: "call"},
		toolArguments{Action: "cancel", ID: id}, func() time.Time { return completed })
	want := `{"version":1,"action":"cancel","taskId":"task_0123456789abcdef0123456789abcdef","status":"cancelled"}`
	if string(result.Details) != want {
		t.Fatalf("cancel details = %s, want %s", result.Details, want)
	}
	message := droids.ToolResultMessage{ToolCallID: "call", ToolName: ToolName, Content: result.Content, Details: result.Details}
	if details, ok := CancelReport(message); !ok || details != (CancelDetails{Version: 1, Action: "cancel", TaskID: id, Status: StatusCancelled}) {
		t.Fatalf("CancelReport = %+v, %v", details, ok)
	}
	failed := message
	failed.IsError = true
	other := message
	other.ToolName = "bash"
	bare := message
	bare.Details = nil
	for name, message := range map[string]droids.ToolResultMessage{"an error": failed, "another tool's": other, "a detail-less": bare} {
		if details, ok := CancelReport(message); ok {
			t.Errorf("%s result reported %+v", name, details)
		}
	}
}
