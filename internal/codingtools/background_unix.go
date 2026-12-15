//go:build darwin || linux

package codingtools

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"sync"
	"syscall"
	"time"

	"github.com/akonwi/kit/droids"
)

// BackgroundStarter starts bash commands as background tasks (ADR 0091). A
// bash tool built with one accepts the background argument.
type BackgroundStarter interface {
	StartBackground(ctx context.Context, call droids.ToolContext, request BackgroundRequest) (BackgroundStart, error)
}

// BackgroundRequest is a background call's command.
type BackgroundRequest struct {
	Key     string
	Command string
	CWD     string
	// Timeout is zero when the call set none.
	Timeout time.Duration
}

// BackgroundStart describes a task a background call started, or the task
// a replayed call had started.
type BackgroundStart struct {
	ID      string
	Key     string
	LogPath string
}

// LoggedOutcome is how a logged command ended.
type LoggedOutcome struct {
	ExitCode *int
	// Signal names the signal that killed the command's shell, if one did.
	Signal   string
	TimedOut bool
	// Stopped reports that the command was stopped because Wait's context
	// ended.
	Stopped bool
}

// LoggedProcess is a command started with StartLoggedCommand.
type LoggedProcess struct {
	cmd      *exec.Cmd
	done     chan error
	timeout  time.Duration
	started  time.Time
	waitOnce sync.Once
	outcome  LoggedOutcome
	err      error
}

// StartLoggedCommand starts command with shell in cwd, in its own process
// group, writing its combined output to log. Like RunCommand, the command
// sees sessionID in KIT_SESSION_ID, and a watcher stops its process group if
// this process dies. timeout is zero for none.
func StartLoggedCommand(shell, command, cwd, sessionID string, timeout time.Duration, log io.Writer) (*LoggedProcess, error) {
	if err := CheckCWD(cwd, ""); err != nil {
		return nil, err
	}
	lifetimeRead, lifetimeWrite, err := os.Pipe()
	if err != nil {
		return nil, fmt.Errorf("create command lifetime pipe: %w", err)
	}
	cmd := exec.Command("/bin/sh", "-c", commandLifetimeWrapper, "kit-command", shell, command)
	cmd.Dir = cwd
	cmd.Env = commandEnvironment(cmd.Environ(), sessionID)
	cmd.ExtraFiles = []*os.File{lifetimeRead}
	cmd.Stdout = log
	cmd.Stderr = log
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.WaitDelay = commandPipeWait
	if err := cmd.Start(); err != nil {
		_ = lifetimeRead.Close()
		_ = lifetimeWrite.Close()
		return nil, fmt.Errorf("start command: %w", err)
	}
	_ = lifetimeRead.Close()
	process := &LoggedProcess{cmd: cmd, done: make(chan error, 1), timeout: timeout, started: time.Now()}
	go func() {
		process.done <- cmd.Wait()
		_ = lifetimeWrite.Close()
	}()
	return process, nil
}

// Wait waits for the command to exit, stopping its process group when ctx
// ends or its timeout passes: TERM, then KILL after a grace period. Only
// the first call waits; later calls return its result.
func (p *LoggedProcess) Wait(ctx context.Context) (LoggedOutcome, error) {
	p.waitOnce.Do(func() {
		var timer <-chan time.Time
		if p.timeout > 0 {
			t := time.NewTimer(p.timeout - time.Since(p.started))
			defer t.Stop()
			timer = t.C
		}
		var waitErr error
		select {
		case waitErr = <-p.done:
		case <-ctx.Done():
			waitErr = p.stop(&p.outcome.Stopped)
		case <-timer:
			waitErr = p.stop(&p.outcome.TimedOut)
		}
		if state := p.cmd.ProcessState; state != nil {
			if status, ok := state.Sys().(syscall.WaitStatus); ok && status.Signaled() {
				p.outcome.Signal = signalName(status.Signal())
			} else if code := state.ExitCode(); code >= 0 {
				p.outcome.ExitCode = &code
			}
		}
		if errors.Is(waitErr, exec.ErrWaitDelay) {
			terminateRemainingProcessGroup(p.cmd.Process.Pid)
			waitErr = nil
		}
		var exitError *exec.ExitError
		if waitErr != nil && !errors.As(waitErr, &exitError) {
			p.err = fmt.Errorf("wait for command: %w", waitErr)
		}
	})
	return p.outcome, p.err
}

// stop stops the command's process group and sets reason, unless the
// command has already exited: an exit that is ready when a stop is due wins,
// so a command that ended by itself is never reported stopped.
func (p *LoggedProcess) stop(reason *bool) error {
	select {
	case err := <-p.done:
		return err
	default:
	}
	*reason = true
	return terminateCommand(p.cmd.Process.Pid, p.done)
}

// signalName names a signal the way shells and logs usually do.
func signalName(signal syscall.Signal) string {
	switch signal {
	case syscall.SIGHUP:
		return "SIGHUP"
	case syscall.SIGINT:
		return "SIGINT"
	case syscall.SIGQUIT:
		return "SIGQUIT"
	case syscall.SIGABRT:
		return "SIGABRT"
	case syscall.SIGKILL:
		return "SIGKILL"
	case syscall.SIGSEGV:
		return "SIGSEGV"
	case syscall.SIGPIPE:
		return "SIGPIPE"
	case syscall.SIGTERM:
		return "SIGTERM"
	case syscall.SIGBUS:
		return "SIGBUS"
	}
	return fmt.Sprintf("signal %d", int(signal))
}

// CappedWriter writes to its file until limit bytes, then discards the rest
// and records that it did.
type CappedWriter struct {
	mu      sync.Mutex
	file    io.Writer
	limit   int64
	written int64
	capped  bool
}

// NewCappedWriter returns a writer to file that stops writing after limit
// bytes.
func NewCappedWriter(file io.Writer, limit int64) *CappedWriter {
	return &CappedWriter{file: file, limit: limit}
}

// Write writes what fits and reports every byte as written, so a command
// never sees a write error for output past the cap.
func (w *CappedWriter) Write(data []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.capped || w.file == nil {
		return len(data), nil
	}
	remaining := w.limit - w.written
	chunk := data
	if int64(len(chunk)) > remaining {
		chunk = chunk[:remaining]
		w.capped = true
	}
	written, err := w.file.Write(chunk)
	w.written += int64(written)
	if err != nil {
		// A log that fails to write keeps the command running; its output
		// is lost from here on.
		w.capped = true
	}
	return len(data), nil
}

// Capped reports whether output was discarded.
func (w *CappedWriter) Capped() bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.capped
}
