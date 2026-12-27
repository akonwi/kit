// Package terminal manages server-authoritative interactive terminals backed
// by a local PTY and a headless libghostty-vt emulator (ADR 0101).
package terminal

import (
	"errors"
	"sync"

	"go.mitchellh.com/libghostty"
)

// emulator isolates all go.mitchellh.com/libghostty calls behind a narrow
// internal contract so upstream API churn stays confined to this package.
type emulator interface {
	Write(data []byte)
	Resize(cols, rows uint16) error
	SnapshotVT() ([]byte, error)
	PlainText() (string, error)
	Title() string
	Pwd() string
	Close()
}

type ghosttyEmulator struct {
	mu     sync.Mutex
	term   *libghostty.Terminal
	closed bool
}

var errEmulatorClosed = errors.New("terminal emulator is closed")

func newGhosttyEmulator(cols, rows uint16) (*ghosttyEmulator, error) {
	if cols == 0 {
		cols = 80
	}
	if rows == 0 {
		rows = 24
	}
	term, err := libghostty.NewTerminal(libghostty.WithSize(cols, rows))
	if err != nil {
		return nil, err
	}
	return &ghosttyEmulator{term: term}, nil
}

func (e *ghosttyEmulator) Write(data []byte) {
	if len(data) == 0 {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return
	}
	e.term.VTWrite(data)
}

func (e *ghosttyEmulator) Resize(cols, rows uint16) error {
	if cols == 0 {
		cols = 1
	}
	if rows == 0 {
		rows = 1
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return errEmulatorClosed
	}
	return e.term.Resize(cols, rows, 0, 0)
}

// SnapshotVT returns a VT escape sequence reconstructing the current screen
// state, colors, modes, cursor, and active metadata for attaching clients.
func (e *ghosttyEmulator) SnapshotVT() ([]byte, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return nil, errEmulatorClosed
	}
	f, err := libghostty.NewFormatter(
		e.term,
		libghostty.WithFormatterFormat(libghostty.FormatterFormatVT),
		// Omit OSC 4 palette overrides so attaching clients keep their own theme palette.
		libghostty.WithFormatterExtras(libghostty.FormatterExtrasAll&^libghostty.FormatterExtraPalette),
	)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return f.Format()
}

// PlainText returns trimmed plain text representing the current terminal buffer.
func (e *ghosttyEmulator) PlainText() (string, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return "", errEmulatorClosed
	}
	f, err := libghostty.NewFormatter(
		e.term,
		libghostty.WithFormatterFormat(libghostty.FormatterFormatPlain),
		libghostty.WithFormatterTrim(true),
	)
	if err != nil {
		return "", err
	}
	defer f.Close()
	return f.FormatString()
}

func (e *ghosttyEmulator) Title() string {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return ""
	}
	title, err := e.term.Title()
	if err != nil {
		return ""
	}
	return title
}

func (e *ghosttyEmulator) Pwd() string {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return ""
	}
	pwd, err := e.term.Pwd()
	if err != nil {
		return ""
	}
	return pwd
}

func (e *ghosttyEmulator) Close() {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.closed {
		return
	}
	e.closed = true
	e.term.Close()
	e.term = nil
}
