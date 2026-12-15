package bgtask

import (
	"fmt"
	"strings"
	"time"

	"github.com/akonwi/kit/droids"
)

// OutcomeSentence describes how task ended, or that it runs, in one
// sentence: `Task "tests" (go test ./...) exited with status 1 after 4m12s.`
func OutcomeSentence(task Task, now time.Time) string {
	subject := fmt.Sprintf("Task %q (%s)", task.Key, shortCommand(task.Command))
	duration := FormatDuration(task.Duration(now))
	switch task.Status {
	case StatusStarting, StatusRunning:
		return fmt.Sprintf("%s has been running for %s.", subject, duration)
	case StatusCompleted:
		if task.Signal != "" {
			return fmt.Sprintf("%s was killed by %s after %s.", subject, task.Signal, duration)
		}
		if task.ExitCode != nil {
			return fmt.Sprintf("%s exited with status %d after %s.", subject, *task.ExitCode, duration)
		}
		return fmt.Sprintf("%s ended after %s.", subject, duration)
	case StatusTimedOut:
		return fmt.Sprintf("%s timed out after %s and was stopped.", subject, duration)
	case StatusCancelled:
		switch task.CancelledBy {
		case CancelledByUser:
			return fmt.Sprintf("%s was stopped by the user after %s.", subject, duration)
		case CancelledByAgent:
			return fmt.Sprintf("%s was cancelled after %s.", subject, duration)
		default:
			return fmt.Sprintf("%s was stopped after %s.", subject, duration)
		}
	case StatusInterrupted:
		return fmt.Sprintf("%s was interrupted after %s when the Kit server stopped.", subject, duration)
	}
	return subject + "."
}

// shortCommand is command on one line, shortened for an outcome sentence.
func shortCommand(command string) string {
	command = strings.Join(strings.Fields(command), " ")
	return truncateUTF8(command, MaxListedCommandBytes)
}

// FormatDuration renders d as whole units, like 38s, 4m12s, or 2h05m.
func FormatDuration(d time.Duration) string {
	if d < time.Second {
		return fmt.Sprintf("%dms", d.Milliseconds())
	}
	seconds := int64(d / time.Second)
	switch {
	case seconds < 60:
		return fmt.Sprintf("%ds", seconds)
	case seconds < 3600:
		return fmt.Sprintf("%dm%02ds", seconds/60, seconds%60)
	default:
		return fmt.Sprintf("%dh%02dm", seconds/3600, seconds%3600/60)
	}
}

// boundaryDetails are the versioned details of a task_result boundary.
type boundaryDetails struct {
	Version     int         `json:"version"`
	TaskID      string      `json:"taskId"`
	Key         string      `json:"key"`
	Command     string      `json:"command"`
	Status      Status      `json:"status"`
	ExitCode    *int        `json:"exitCode,omitempty"`
	Signal      string      `json:"signal,omitempty"`
	CancelledBy CancelledBy `json:"cancelledBy,omitempty"`
	StartedAt   string      `json:"startedAt"`
	CompletedAt string      `json:"completedAt,omitempty"`
	LogPath     string      `json:"logPath"`
}

// Boundary is the task_result boundary that reports a settled task's
// outcome to its session. It carries none of the command's output.
func Boundary(task Task) (droids.BoundaryMessage, error) {
	if !task.Status.Settled() || task.CompletedAt == nil {
		return droids.BoundaryMessage{}, fmt.Errorf("%w: task %s has not settled", ErrInvalid, task.ID)
	}
	details, err := droids.EncodeDetails(boundaryDetails{
		Version: 1, TaskID: task.ID, Key: task.Key, Command: task.Command, Status: task.Status,
		ExitCode: task.ExitCode, Signal: task.Signal, CancelledBy: task.CancelledBy,
		StartedAt:   task.StartedAt.UTC().Format(time.RFC3339Nano),
		CompletedAt: task.CompletedAt.UTC().Format(time.RFC3339Nano),
		LogPath:     task.LogPath,
	})
	if err != nil {
		return droids.BoundaryMessage{}, err
	}
	return droids.BoundaryMessage{
		ID: task.ID, Kind: BoundaryKind, Source: task.Key,
		Content: []droids.InputContent{droids.TextInput{Text: OutcomeSentence(task, *task.CompletedAt)}},
		Details: details,
	}, nil
}

// truncateUTF8 shortens value to at most limit bytes at a character boundary.
func truncateUTF8(value string, limit int) string {
	if len(value) <= limit {
		return value
	}
	end := limit
	for end > 0 && end < len(value) && value[end]&0xC0 == 0x80 {
		end--
	}
	return value[:end] + "…"
}
