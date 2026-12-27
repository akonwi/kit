//go:build unix

package terminal

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"sync"
	"time"
)

const (
	// DefaultSubscriberQueue bounds buffered events per attached client so a slow
	// consumer never stalls PTY reads or sibling clients.
	DefaultSubscriberQueue = 64
	ptyReadBufferSize      = 32 * 1024
)

var (
	// ErrNotFound reports a missing or already-closed terminal ID.
	ErrNotFound = errors.New("terminal not found")
	// ErrClosed reports operations attempted against a closed terminal or manager.
	ErrClosed = errors.New("terminal closed")
)

// EventKind identifies a server-to-client terminal stream event.
type EventKind string

const (
	EventOutput   EventKind = "output"
	EventSnapshot EventKind = "snapshot"
	EventMetadata EventKind = "metadata"
	EventExit     EventKind = "exit"
)

// Metadata describes a server-authoritative terminal.
type Metadata struct {
	ID                   string    `json:"id"`
	SessionID            string    `json:"sessionId"`
	Title                string    `json:"title,omitempty"`
	Directory            string    `json:"directory,omitempty"`
	Columns              uint16    `json:"columns"`
	Lines                uint16    `json:"lines"`
	HasForegroundProcess bool      `json:"hasForegroundProcess"`
	Running              bool      `json:"running"`
	ExitStatus           *int      `json:"exitStatus,omitempty"`
	CreatedAt            time.Time `json:"createdAt"`
}

// Event is delivered over a Subscription to an attached client.
type Event struct {
	Kind     EventKind
	Data     []byte
	Metadata Metadata
}

// CreateOptions configures a new server-authoritative terminal.
type CreateOptions struct {
	SessionID string
	Directory string
	Shell     string
	Command   []string
	Env       []string
	Columns   uint16
	Lines     uint16
}

// Attachment holds a consistent point-in-time snapshot and live event stream
// for one attached client.
type Attachment struct {
	Snapshot     []byte
	Metadata     Metadata
	Subscription *Subscription
}

// Subscription streams live events for a single attached client.
type Subscription struct {
	terminal *Terminal
	events   chan Event
	done     chan struct{}
	once     sync.Once

	mu          sync.Mutex
	closed      bool
	needsResync bool
}

// Events returns the channel of terminal events. Closed when the subscription
// ends or the terminal shuts down.
func (s *Subscription) Events() <-chan Event { return s.events }

// NeedsResync reports whether output was dropped due to a full queue and the
// caller should request a fresh VT snapshot.
func (s *Subscription) NeedsResync() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.needsResync
}

// ClearResync resets the dropped-output marker after the client receives a
// fresh snapshot.
func (s *Subscription) ClearResync() {
	s.mu.Lock()
	s.needsResync = false
	s.mu.Unlock()
}

// Close detaches this client from the terminal. Safe to call multiple times.
func (s *Subscription) Close() {
	s.once.Do(func() {
		s.terminal.removeSubscriber(s)
		close(s.done)
	})
}

func (s *Subscription) closeEvents() {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	s.closed = true
	close(s.events)
}

func (s *Subscription) trySend(ev Event) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	if ev.Kind == EventOutput && s.needsResync {
		return
	}
	select {
	case s.events <- ev:
	default:
		if ev.Kind == EventOutput {
			s.needsResync = true
		}
	}
}

// Terminal owns one PTY process, one headless libghostty-vt emulator, and a
// fan-out set of attached client subscriptions.
type Terminal struct {
	id        string
	sessionID string
	createdAt time.Time
	queueSize int

	pty *ptyProcess
	emu emulator

	mu          sync.Mutex
	cols        uint16
	lines       uint16
	title       string
	directory   string
	running     bool
	exitStatus  *int
	closed      bool
	subscribers map[*Subscription]struct{}

	readDone chan struct{}
	onClose  func(id string)
}

func newTerminal(opts CreateOptions, queueSize int, onClose func(id string)) (*Terminal, error) {
	if queueSize <= 0 {
		queueSize = DefaultSubscriberQueue
	}
	cols, lines := opts.Columns, opts.Lines
	if cols == 0 {
		cols = 80
	}
	if rows := lines; rows == 0 {
		lines = 24
	}
	emu, err := newGhosttyEmulator(cols, lines)
	if err != nil {
		return nil, err
	}
	pty, err := startPTY(ptyOptions{
		Dir:     opts.Directory,
		Shell:   opts.Shell,
		Command: opts.Command,
		Env:     opts.Env,
		Cols:    cols,
		Rows:    lines,
	})
	if err != nil {
		emu.Close()
		return nil, err
	}

	t := &Terminal{
		id:          newTerminalID(),
		sessionID:   opts.SessionID,
		createdAt:   time.Now().UTC(),
		queueSize:   queueSize,
		pty:         pty,
		emu:         emu,
		cols:        cols,
		lines:       lines,
		directory:   opts.Directory,
		running:     true,
		subscribers: make(map[*Subscription]struct{}),
		readDone:    make(chan struct{}),
		onClose:     onClose,
	}
	go t.readLoop()
	return t, nil
}

// ID returns the terminal's unique identifier.
func (t *Terminal) ID() string { return t.id }

// SessionID returns the owning Kit session ID.
func (t *Terminal) SessionID() string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.sessionID
}

func (t *Terminal) isWarmReusable() bool {
	t.mu.Lock()
	defer t.mu.Unlock()
	return !t.closed && t.running && !t.pty.HasForegroundProcess()
}

func (t *Terminal) adoptSession(sessionID string, cols, rows uint16) bool {
	t.mu.Lock()
	if t.closed || !t.running || t.pty.HasForegroundProcess() {
		t.mu.Unlock()
		return false
	}
	t.sessionID = sessionID
	t.createdAt = time.Now().UTC()
	needResize := (cols > 0 && cols != t.cols) || (rows > 0 && rows != t.lines)
	targetCols := t.cols
	targetRows := t.lines
	if cols > 0 {
		targetCols = cols
	}
	if rows > 0 {
		targetRows = rows
	}
	if needResize {
		t.cols = targetCols
		t.lines = targetRows
		_ = t.pty.Resize(targetCols, targetRows)
		_ = t.emu.Resize(targetCols, targetRows)
	}
	t.mu.Unlock()
	return true
}

// Metadata returns a point-in-time copy of terminal metadata.
func (t *Terminal) Metadata() Metadata {
	t.mu.Lock()
	defer t.mu.Unlock()
	return t.metadataLocked()
}

func (t *Terminal) metadataLocked() Metadata {
	var exitCopy *int
	if t.exitStatus != nil {
		v := *t.exitStatus
		exitCopy = &v
	}
	fg := false
	if t.running && !t.closed {
		fg = t.pty.HasForegroundProcess()
	}
	return Metadata{
		ID:                   t.id,
		SessionID:            t.sessionID,
		Title:                t.title,
		Directory:            t.directory,
		Columns:              t.cols,
		Lines:                t.lines,
		HasForegroundProcess: fg,
		Running:              t.running,
		ExitStatus:           exitCopy,
		CreatedAt:            t.createdAt,
	}
}

// Snapshot returns the current VT-formatted screen snapshot and metadata.
func (t *Terminal) Snapshot() ([]byte, Metadata, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return nil, Metadata{}, ErrClosed
	}
	snap, err := t.emu.SnapshotVT()
	if err != nil {
		return nil, Metadata{}, err
	}
	return snap, t.metadataLocked(), nil
}

// PlainText returns trimmed plain text from the server-side emulator buffer.
func (t *Terminal) PlainText() (string, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return "", ErrClosed
	}
	return t.emu.PlainText()
}

// Attach atomically captures a consistent VT snapshot + metadata and registers
// a live subscription so no output bytes are lost or duplicated across attach.
func (t *Terminal) Attach() (*Attachment, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.closed {
		return nil, ErrClosed
	}
	snap, err := t.emu.SnapshotVT()
	if err != nil {
		return nil, err
	}
	sub := &Subscription{
		terminal: t,
		events:   make(chan Event, t.queueSize),
		done:     make(chan struct{}),
	}
	t.subscribers[sub] = struct{}{}
	return &Attachment{
		Snapshot:     snap,
		Metadata:     t.metadataLocked(),
		Subscription: sub,
	}, nil
}

// WriteInput forwards client keystrokes/bytes to the PTY.
func (t *Terminal) WriteInput(data []byte) error {
	if len(data) == 0 {
		return nil
	}
	t.mu.Lock()
	closed := t.closed || !t.running
	t.mu.Unlock()
	if closed {
		return ErrClosed
	}
	_, err := t.pty.Write(data)
	return err
}

// Resize applies last-writer-wins dimensions to both the PTY and emulator and
// broadcasts updated metadata to all attached clients.
func (t *Terminal) Resize(cols, rows uint16) error {
	if cols == 0 {
		cols = 1
	}
	if rows == 0 {
		rows = 1
	}
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return ErrClosed
	}
	t.cols = cols
	t.lines = rows
	_ = t.pty.Resize(cols, rows)
	err := t.emu.Resize(cols, rows)
	meta := t.metadataLocked()
	subs := t.snapshotSubscribersLocked()
	t.mu.Unlock()

	if err != nil {
		return err
	}
	broadcast(subs, Event{Kind: EventMetadata, Metadata: meta})
	return nil
}

// Close terminates the PTY, closes all attached subscriptions, and waits for
// the PTY reader goroutine to exit. Safe to call multiple times.
func (t *Terminal) Close() {
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		<-t.readDone
		return
	}
	t.closed = true
	t.running = false
	subs := t.snapshotSubscribersLocked()
	t.subscribers = make(map[*Subscription]struct{})
	t.mu.Unlock()

	_ = t.pty.Close()
	<-t.readDone

	t.mu.Lock()
	t.emu.Close()
	t.mu.Unlock()

	for _, sub := range subs {
		sub.closeEvents()
	}
	if t.onClose != nil {
		t.onClose(t.id)
	}
}

func (t *Terminal) removeSubscriber(sub *Subscription) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if _, ok := t.subscribers[sub]; ok {
		delete(t.subscribers, sub)
		sub.closeEvents()
	}
}

func (t *Terminal) snapshotSubscribersLocked() []*Subscription {
	out := make([]*Subscription, 0, len(t.subscribers))
	for sub := range t.subscribers {
		out = append(out, sub)
	}
	return out
}

func (t *Terminal) readLoop() {
	defer close(t.readDone)

	buf := make([]byte, ptyReadBufferSize)
	for {
		n, err := t.pty.Read(buf)
		if n > 0 {
			chunk := make([]byte, n)
			copy(chunk, buf[:n])
			t.handleOutput(chunk)
		}
		if err != nil {
			if !errors.Is(err, io.EOF) {
				// Expected when master fd closes on shutdown or child exit (EIO on Linux).
			}
			break
		}
	}

	code, _ := t.pty.Wait()

	t.mu.Lock()
	t.running = false
	t.exitStatus = &code
	meta := t.metadataLocked()
	subs := t.snapshotSubscribersLocked()
	t.mu.Unlock()

	broadcast(subs, Event{Kind: EventExit, Metadata: meta})
}

func (t *Terminal) handleOutput(chunk []byte) {
	t.mu.Lock()
	if t.closed {
		t.mu.Unlock()
		return
	}
	t.emu.Write(chunk)
	title := t.emu.Title()
	pwd := t.emu.Pwd()
	metaChanged := false
	if title != "" && title != t.title {
		t.title = title
		metaChanged = true
	}
	if pwd != "" && pwd != t.directory {
		t.directory = pwd
		metaChanged = true
	}
	meta := t.metadataLocked()
	subs := t.snapshotSubscribersLocked()
	t.mu.Unlock()

	broadcast(subs, Event{Kind: EventOutput, Data: chunk})
	if metaChanged {
		broadcast(subs, Event{Kind: EventMetadata, Metadata: meta})
	}
}

func broadcast(subs []*Subscription, ev Event) {
	for _, sub := range subs {
		sub.trySend(ev)
	}
}

type warmEntry struct {
	directory string
	term      *Terminal
}

// Manager tracks server-authoritative terminals scoped by Kit session ID.
type Manager struct {
	mu        sync.Mutex
	closed    bool
	queueSize int
	terminals map[string]*Terminal

	warmStarted    bool
	warmStop       chan struct{}
	warmWake       chan struct{}
	warmWG         sync.WaitGroup
	warmEpoch      uint64
	hasWarmTarget  bool
	desiredWarmDir string
	warmShell      string
	warm           *warmEntry
}

// NewManager creates a terminal manager. A zero queueSize uses DefaultSubscriberQueue.
func NewManager(queueSize int) *Manager {
	if queueSize <= 0 {
		queueSize = DefaultSubscriberQueue
	}
	return &Manager{
		queueSize: queueSize,
		terminals: make(map[string]*Terminal),
		warmStop:  make(chan struct{}),
		warmWake:  make(chan struct{}, 1),
	}
}

func cleanWarmDirectory(dir string) string {
	if dir == "" {
		return ""
	}
	return filepath.Clean(dir)
}

// Warm pre-spawns at most one unclaimed interactive login shell in directory so
// the next Create in that directory returns without waiting on cold shell
// initialization. Unclaimed warm shells are never returned by List.
func (m *Manager) Warm(directory string) error {
	return m.WarmWithShell(directory, "")
}

// WarmWithShell pre-spawns at most one unclaimed interactive shell in directory
// using shell (or the default user login shell when shell is empty).
func (m *Manager) WarmWithShell(directory, shell string) error {
	dir := cleanWarmDirectory(directory)
	if dir != "" {
		info, err := os.Stat(dir)
		if err != nil || !info.IsDir() {
			return nil
		}
	}

	var stale *Terminal
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return ErrClosed
	}
	if m.warm != nil && m.warm.directory == dir && m.warmShell == shell && m.warm.term.isWarmReusable() {
		m.hasWarmTarget = true
		m.desiredWarmDir = dir
		m.mu.Unlock()
		return nil
	}
	if m.warm != nil {
		stale = m.warm.term
		m.warm = nil
	}
	m.hasWarmTarget = true
	m.desiredWarmDir = dir
	m.warmShell = shell
	m.warmEpoch++
	m.ensureWarmWorkerLocked()
	m.signalWarmLocked()
	m.mu.Unlock()

	if stale != nil {
		stale.Close()
	}
	return nil
}

// HasWarm reports whether an unclaimed warm shell is currently ready for directory.
func (m *Manager) HasWarm(directory string) bool {
	dir := cleanWarmDirectory(directory)
	m.mu.Lock()
	var term *Terminal
	if m.warm != nil && m.warm.directory == dir {
		term = m.warm.term
	}
	m.mu.Unlock()
	return term != nil && term.isWarmReusable()
}

func (m *Manager) ensureWarmWorkerLocked() {
	if m.warmStarted {
		return
	}
	m.warmStarted = true
	m.warmWG.Add(1)
	go m.warmWorker()
}

func (m *Manager) signalWarmLocked() {
	select {
	case m.warmWake <- struct{}{}:
	default:
	}
}

func (m *Manager) warmWorker() {
	defer m.warmWG.Done()
	for {
		select {
		case <-m.warmStop:
			return
		case <-m.warmWake:
		}
		for {
			m.mu.Lock()
			if m.closed {
				m.mu.Unlock()
				return
			}
			if m.warm != nil && m.warm.directory == m.desiredWarmDir && m.warm.term.isWarmReusable() {
				m.mu.Unlock()
				break
			}
			var stale *Terminal
			if m.warm != nil {
				stale = m.warm.term
				m.warm = nil
			}
			hasTarget := m.hasWarmTarget
			dir := m.desiredWarmDir
			shell := m.warmShell
			epoch := m.warmEpoch
			m.mu.Unlock()

			if stale != nil {
				stale.Close()
			}
			if !hasTarget {
				break
			}

			term, err := m.spawnManagedTerminal(CreateOptions{
				Directory: dir,
				Shell:     shell,
				Columns:   120,
				Lines:     36,
			})
			if err != nil {
				break
			}

			m.mu.Lock()
			if m.closed || m.warmEpoch != epoch || !m.hasWarmTarget || m.desiredWarmDir != dir || m.warm != nil {
				retry := !m.closed && m.hasWarmTarget && m.warm == nil
				m.mu.Unlock()
				term.Close()
				if retry {
					continue
				}
				break
			}
			m.warm = &warmEntry{directory: dir, term: term}
			m.mu.Unlock()
			break
		}
	}
}

func (m *Manager) spawnManagedTerminal(opts CreateOptions) (*Terminal, error) {
	return newTerminal(opts, m.queueSize, func(id string) {
		m.mu.Lock()
		delete(m.terminals, id)
		if m.warm != nil && m.warm.term.id == id {
			m.warm = nil
		}
		m.mu.Unlock()
	})
}

// Create spawns a new PTY terminal owned by opts.SessionID, claiming a matching
// pre-warmed shell when available.
func (m *Manager) Create(opts CreateOptions) (*Terminal, error) {
	cleanDir := cleanWarmDirectory(opts.Directory)
	var claimed *Terminal

	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return nil, ErrClosed
	}
	if len(opts.Command) == 0 && (opts.Shell == "" || opts.Shell == m.warmShell) &&
		m.warm != nil && m.warm.directory == cleanDir {
		claimed = m.warm.term
		m.warm = nil
		if m.hasWarmTarget && m.desiredWarmDir == cleanDir {
			m.warmEpoch++
			m.ensureWarmWorkerLocked()
			m.signalWarmLocked()
		}
	}
	m.mu.Unlock()

	if claimed != nil {
		if claimed.adoptSession(opts.SessionID, opts.Columns, opts.Lines) {
			m.mu.Lock()
			if m.closed {
				m.mu.Unlock()
				claimed.Close()
				return nil, ErrClosed
			}
			m.terminals[claimed.id] = claimed
			m.mu.Unlock()
			return claimed, nil
		}
		claimed.Close()
	}

	term, err := m.spawnManagedTerminal(opts)
	if err != nil {
		return nil, err
	}

	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		term.Close()
		return nil, ErrClosed
	}
	m.terminals[term.id] = term
	if len(opts.Command) == 0 && m.hasWarmTarget && m.desiredWarmDir == cleanDir && m.warm == nil {
		m.warmEpoch++
		m.ensureWarmWorkerLocked()
		m.signalWarmLocked()
	}
	m.mu.Unlock()
	return term, nil
}

// List returns metadata snapshots for all terminals belonging to sessionID.
func (m *Manager) List(sessionID string) []Metadata {
	m.mu.Lock()
	terms := make([]*Terminal, 0, len(m.terminals))
	for _, t := range m.terminals {
		terms = append(terms, t)
	}
	m.mu.Unlock()

	out := make([]Metadata, 0, len(terms))
	for _, t := range terms {
		if t.SessionID() == sessionID {
			out = append(out, t.Metadata())
		}
	}
	return out
}

// Get returns a terminal belonging to sessionID, or ErrNotFound.
func (m *Manager) Get(sessionID, terminalID string) (*Terminal, error) {
	m.mu.Lock()
	t, ok := m.terminals[terminalID]
	m.mu.Unlock()
	if !ok || t.SessionID() != sessionID {
		return nil, ErrNotFound
	}
	return t, nil
}

// Close terminates and removes a single terminal belonging to sessionID.
func (m *Manager) Close(sessionID, terminalID string) error {
	term, err := m.Get(sessionID, terminalID)
	if err != nil {
		return err
	}
	term.Close()
	return nil
}

// CloseSession terminates all terminals belonging to sessionID.
func (m *Manager) CloseSession(sessionID string) {
	m.mu.Lock()
	all := make([]*Terminal, 0, len(m.terminals))
	for _, t := range m.terminals {
		all = append(all, t)
	}
	m.mu.Unlock()
	for _, t := range all {
		if t.SessionID() == sessionID {
			t.Close()
		}
	}
}

// CloseAll terminates every managed terminal and any unclaimed warm shell.
// Safe to call multiple times.
func (m *Manager) CloseAll(_ context.Context) {
	m.mu.Lock()
	if !m.closed {
		m.closed = true
		close(m.warmStop)
	}
	m.hasWarmTarget = false
	m.warmEpoch++
	var warmTerm *Terminal
	if m.warm != nil {
		warmTerm = m.warm.term
		m.warm = nil
	}
	terms := make([]*Terminal, 0, len(m.terminals))
	for _, t := range m.terminals {
		terms = append(terms, t)
	}
	m.terminals = make(map[string]*Terminal)
	m.mu.Unlock()

	m.warmWG.Wait()
	if warmTerm != nil {
		warmTerm.Close()
	}
	for _, t := range terms {
		t.Close()
	}
}

func newTerminalID() string {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return "term_" + hex.EncodeToString(b[:])
}
