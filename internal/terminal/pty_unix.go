//go:build unix

package terminal

import (
	"errors"
	"io"
	"os"
	"os/exec"
	"sync"
	"syscall"

	"golang.org/x/sys/unix"
)

type ptyOptions struct {
	Dir     string
	Shell   string
	Command []string
	Env     []string
	Cols    uint16
	Rows    uint16
}

type ptyProcess struct {
	mu      sync.Mutex
	master  *os.File
	cmd     *exec.Cmd
	pid     int
	closed  bool
	exited  chan struct{}
	exitErr error
}

var errPTYClosed = errors.New("terminal pty is closed")

func startPTY(opts ptyOptions) (*ptyProcess, error) {
	cols, rows := opts.Cols, opts.Rows
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}

	master, slave, err := openPTYPair()
	if err != nil {
		return nil, err
	}

	if err := setPTYSize(master.Fd(), cols, rows); err != nil {
		_ = master.Close()
		_ = slave.Close()
		return nil, err
	}

	var cmd *exec.Cmd
	if len(opts.Command) > 0 {
		cmd = exec.Command(opts.Command[0], opts.Command[1:]...)
	} else {
		shell := opts.Shell
		if shell == "" {
			shell = os.Getenv("SHELL")
		}
		if shell == "" {
			shell = "/bin/sh"
		}
		cmd = exec.Command(shell)
		cmd.Args = []string{"-" + baseName(shell)}
	}
	if opts.Dir != "" {
		cmd.Dir = opts.Dir
	}
	cmd.Env = buildPTYEnv(opts.Env)
	cmd.Stdin = slave
	cmd.Stdout = slave
	cmd.Stderr = slave
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Setsid:  true,
		Setctty: true,
		Ctty:    0,
	}

	if err := cmd.Start(); err != nil {
		_ = master.Close()
		_ = slave.Close()
		return nil, err
	}
	_ = slave.Close()

	p := &ptyProcess{
		master: master,
		cmd:    cmd,
		pid:    cmd.Process.Pid,
		exited: make(chan struct{}),
	}
	go func() {
		p.exitErr = cmd.Wait()
		close(p.exited)
	}()
	return p, nil
}

func (p *ptyProcess) Read(buf []byte) (int, error) {
	return p.master.Read(buf)
}

func (p *ptyProcess) Write(data []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return 0, errPTYClosed
	}
	return p.master.Write(data)
}

func (p *ptyProcess) Resize(cols, rows uint16) error {
	if cols == 0 {
		cols = 1
	}
	if rows == 0 {
		rows = 1
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return errPTYClosed
	}
	return setPTYSize(p.master.Fd(), cols, rows)
}

func (p *ptyProcess) HasForegroundProcess() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed || p.pid <= 0 {
		return false
	}
	pgrp, err := unix.IoctlGetInt(int(p.master.Fd()), unix.TIOCGPGRP)
	if err != nil {
		return false
	}
	return pgrp > 0 && pgrp != p.pid
}

func (p *ptyProcess) Wait() (int, error) {
	<-p.exited
	if p.exitErr == nil {
		return 0, nil
	}
	var exitErr *exec.ExitError
	if errors.As(p.exitErr, &exitErr) {
		return exitErr.ExitCode(), nil
	}
	return -1, p.exitErr
}

func (p *ptyProcess) Close() error {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil
	}
	p.closed = true
	master := p.master
	pid := p.pid
	p.mu.Unlock()

	if pid > 0 {
		// Terminate the shell's process group gracefully first.
		_ = syscall.Kill(-pid, syscall.SIGHUP)
	}
	err := master.Close()
	if errors.Is(err, io.ErrClosedPipe) || errors.Is(err, os.ErrClosed) {
		return nil
	}
	return err
}

func setPTYSize(fd uintptr, cols, rows uint16) error {
	return unix.IoctlSetWinsize(int(fd), unix.TIOCSWINSZ, &unix.Winsize{
		Row: rows,
		Col: cols,
	})
}

func buildPTYEnv(extra []string) []string {
	env := os.Environ()
	env = append(env, "TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Kit")
	if os.Getenv("LANG") == "" {
		env = append(env, "LANG=en_US.UTF-8")
	}
	return append(env, extra...)
}

func baseName(path string) string {
	for i := len(path) - 1; i >= 0; i-- {
		if path[i] == '/' {
			return path[i+1:]
		}
	}
	return path
}
