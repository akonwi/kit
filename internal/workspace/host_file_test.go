package workspace

import (
	"context"
	"errors"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
)

func hostDownloadError(t *testing.T, service *Service, path string) *Error {
	t.Helper()
	download, err := service.OpenHostDownload(t.Context(), "session_test", protocol.DownloadFileInput{Path: path})
	if err == nil {
		download.Close()
	}
	var typed *Error
	if !errors.As(err, &typed) {
		t.Fatalf("download %q error = %v, want a workspace error", path, err)
	}
	if err := typed.Validate(); err != nil {
		t.Fatalf("download %q error %+v is not a valid wire error: %v", path, typed, err)
	}
	return typed
}

func TestHostDownloadUsesTheServerHome(t *testing.T) {
	t.Parallel()
	home := t.TempDir()
	if err := os.WriteFile(filepath.Join(home, ".profile"), []byte("export A=1\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	service := NewService()
	service.home = func() (string, error) { return home, nil }
	download, err := service.OpenHostDownload(t.Context(), "session_test", protocol.DownloadFileInput{Path: "~/.profile"})
	if err != nil {
		t.Fatal(err)
	}
	defer download.Close()
	if download.Info.Path != filepath.Join(home, ".profile") {
		t.Fatalf("path = %q", download.Info.Path)
	}
	service.home = func() (string, error) { return "", errors.New("no home") }
	if got := hostDownloadError(t, service, "~/.profile"); got.Code != Unavailable {
		t.Fatalf("unknown home = %+v", got)
	}
}

func TestHostDownloadCleansPathsAndFollowsSymlinks(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	target := filepath.Join(root, "target.txt")
	if err := os.WriteFile(target, []byte("linked"), 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "link.txt")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	download, err := NewService().OpenHostDownload(t.Context(), "session_test", protocol.DownloadFileInput{Path: root + "/sub/../link.txt"})
	if err != nil {
		t.Fatal(err)
	}
	defer download.Close()
	body, err := io.ReadAll(download.Section(0, download.Info.Size))
	if err != nil || download.Info.Path != link || string(body) != "linked" {
		t.Fatalf("download = %+v %q, %v", download.Info, body, err)
	}
}

func TestHostDownloadRefusesWhatIsNotAFile(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	service := NewService()
	if got := hostDownloadError(t, service, root); got.Code != NotFile {
		t.Fatalf("directory = %+v", got)
	}
	if got := hostDownloadError(t, service, filepath.Join(root, "missing.txt")); got.Code != NotFound {
		t.Fatalf("missing = %+v", got)
	}
	for _, path := range []string{"relative.txt", "/a\nb"} {
		if got := hostDownloadError(t, service, path); got.Code != InvalidPath {
			t.Fatalf("%q = %+v", path, got)
		}
	}
	if got := hostDownloadError(t, service, "/"+strings.Repeat("a", protocol.MaxWorkspacePathBytes)); got.Code != LimitExceeded || got.Details["limit"] != "path_bytes" {
		t.Fatalf("long path = %+v", got)
	}
}

func TestHostDownloadDoesNotBlockOnFIFOs(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("no FIFOs")
	}
	t.Parallel()
	name := filepath.Join(t.TempDir(), "pipe")
	if err := syscall.Mkfifo(name, 0o600); err != nil {
		t.Skip(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	_, err := NewService().OpenHostDownload(ctx, "session_test", protocol.DownloadFileInput{Path: name})
	var typed *Error
	if !errors.As(err, &typed) || typed.Code != NotFile {
		t.Fatalf("fifo = %v", err)
	}
}

func TestHostDownloadRefusesSocketsWithoutOpeningThem(t *testing.T) {
	t.Parallel()
	directory, err := os.MkdirTemp("", "kit-sock")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(directory) })
	name := filepath.Join(directory, "s")
	listener, err := net.Listen("unix", name)
	if err != nil {
		t.Skip(err)
	}
	defer listener.Close()
	if got := hostDownloadError(t, NewService(), name); got.Code != NotFile {
		t.Fatalf("socket = %+v", got)
	}
}

func TestReadHostLineRangeReadsTheDownloadedRevision(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	target := filepath.Join(root, "target.txt")
	if err := os.WriteFile(target, []byte("one\ntwo\r\nthree"), 0o600); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(root, "link.txt")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	service := NewService()
	download, err := service.OpenHostDownload(t.Context(), "session_test", protocol.DownloadFileInput{Path: link})
	if err != nil {
		t.Fatal(err)
	}
	revision := download.Info.Revision
	download.Close()

	read, err := service.ReadHostLineRange(t.Context(), "session_test", HostLineRangeInput{Path: link, ExpectedFileRevision: revision, StartLine: 2, EndLine: 3})
	if err != nil || read != (LineRangeRead{Content: "two\r\nthree\n", Revision: revision}) {
		t.Fatalf("read = %+v, %v", read, err)
	}
	read, err = service.ReadHostLineRange(t.Context(), "session_test", HostLineRangeInput{Path: link, ExpectedFileRevision: revision, StartLine: 3, EndLine: 4})
	if typed := (*Error)(nil); !errors.As(err, &typed) || typed.Code != NotFound {
		t.Fatalf("past the end = %+v, %v", read, err)
	}

	// Retargeting the link names another file, whose revision differs.
	other := filepath.Join(root, "other.txt")
	if err := os.WriteFile(other, []byte("one\ntwo\r\nthree"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(link); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(other, link); err != nil {
		t.Fatal(err)
	}
	read, err = service.ReadHostLineRange(t.Context(), "session_test", HostLineRangeInput{Path: link, ExpectedFileRevision: revision, StartLine: 1, EndLine: 1})
	if typed := (*Error)(nil); !errors.As(err, &typed) || typed.Code != StaleFile {
		t.Fatalf("retargeted link = %+v, %v", read, err)
	}
}

func TestReadHostLineRangeRefusesWhatADownloadCantAnchor(t *testing.T) {
	t.Parallel()
	root := t.TempDir()
	empty := filepath.Join(root, "empty.txt")
	if err := os.WriteFile(empty, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	revision := "hostfile_" + strings.Repeat("A", 43)
	for name, test := range map[string]struct {
		input HostLineRangeInput
		code  protocol.WorkspaceErrorCode
	}{
		"a relative path":     {HostLineRangeInput{Path: "empty.txt", ExpectedFileRevision: revision, StartLine: 1, EndLine: 1}, InvalidPath},
		"a home path":         {HostLineRangeInput{Path: "~/empty.txt", ExpectedFileRevision: revision, StartLine: 1, EndLine: 1}, InvalidPath},
		"no revision":         {HostLineRangeInput{Path: empty, StartLine: 1, EndLine: 1}, InvalidPath},
		"too many lines":      {HostLineRangeInput{Path: empty, ExpectedFileRevision: revision, StartLine: 1, EndLine: 201}, InvalidPath},
		"a file with no size": {HostLineRangeInput{Path: empty, ExpectedFileRevision: revision, StartLine: 1, EndLine: 1}, NotFile},
		"a directory":         {HostLineRangeInput{Path: root, ExpectedFileRevision: revision, StartLine: 1, EndLine: 1}, NotFile},
		"a missing file":      {HostLineRangeInput{Path: filepath.Join(root, "missing"), ExpectedFileRevision: revision, StartLine: 1, EndLine: 1}, NotFound},
	} {
		_, err := NewService().ReadHostLineRange(t.Context(), "session_test", test.input)
		if typed := (*Error)(nil); !errors.As(err, &typed) || typed.Code != test.code {
			t.Errorf("%s error = %v, want %s", name, err, test.code)
		}
	}
}
