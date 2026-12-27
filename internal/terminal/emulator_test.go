package terminal

import (
	"bytes"
	"strings"
	"testing"
)

func TestGhosttyEmulatorSnapshotAndMetadata(t *testing.T) {
	emu, err := newGhosttyEmulator(80, 24)
	if err != nil {
		t.Fatalf("newGhosttyEmulator: %v", err)
	}
	defer emu.Close()

	emu.Write([]byte("\x1b]0;kit-shell\x07"))
	emu.Write([]byte("\x1b]7;file://host/tmp/work\x07"))
	emu.Write([]byte("Hello, \x1b[1;32mworld\x1b[0m!\r\n"))

	if got := emu.Title(); got != "kit-shell" {
		t.Fatalf("Title() = %q, want %q", got, "kit-shell")
	}
	if got := emu.Pwd(); got != "file://host/tmp/work" {
		t.Fatalf("Pwd() = %q, want %q", got, "file://host/tmp/work")
	}

	plain, err := emu.PlainText()
	if err != nil {
		t.Fatalf("PlainText: %v", err)
	}
	if plain != "Hello, world!" {
		t.Fatalf("PlainText() = %q, want %q", plain, "Hello, world!")
	}

	vt, err := emu.SnapshotVT()
	if err != nil {
		t.Fatalf("SnapshotVT: %v", err)
	}
	if !bytes.Contains(vt, []byte("Hello,")) || !bytes.Contains(vt, []byte("world")) {
		t.Fatalf("SnapshotVT() missing expected text: %q", vt)
	}
	if bytes.Contains(vt, []byte("]4;")) {
		t.Fatalf("SnapshotVT() must not emit OSC 4 palette overrides: %q", vt)
	}

	// Replaying the VT snapshot into a fresh emulator reproduces the visible text.
	replay, err := newGhosttyEmulator(80, 24)
	if err != nil {
		t.Fatalf("newGhosttyEmulator replay: %v", err)
	}
	defer replay.Close()
	replay.Write(vt)
	replayedPlain, err := replay.PlainText()
	if err != nil {
		t.Fatalf("replay.PlainText: %v", err)
	}
	if strings.TrimSpace(replayedPlain) != "Hello, world!" {
		t.Fatalf("replayed PlainText() = %q, want %q", replayedPlain, "Hello, world!")
	}
}

func TestGhosttyEmulatorResizeAndCloseIdempotent(t *testing.T) {
	emu, err := newGhosttyEmulator(80, 24)
	if err != nil {
		t.Fatalf("newGhosttyEmulator: %v", err)
	}
	if err := emu.Resize(100, 30); err != nil {
		t.Fatalf("Resize: %v", err)
	}
	emu.Close()
	emu.Close()
	if _, err := emu.SnapshotVT(); err != errEmulatorClosed {
		t.Fatalf("SnapshotVT after Close = %v, want %v", err, errEmulatorClosed)
	}
	if err := emu.Resize(80, 24); err != errEmulatorClosed {
		t.Fatalf("Resize after Close = %v, want %v", err, errEmulatorClosed)
	}
}
