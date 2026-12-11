package workspace

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	protocol "github.com/akonwi/kit/api/contract"
)

// expandHome returns the absolute, cleaned path a request names.
func (s *Service) expandHome(requested string) (string, error) {
	if requested != "~" && !strings.HasPrefix(requested, "~/") {
		return filepath.Clean(requested), nil
	}
	home, err := s.home()
	if err != nil || !filepath.IsAbs(home) {
		return "", &Error{Code: Unavailable, Message: "the server's home directory is unknown"}
	}
	name := filepath.Clean(filepath.Join(home, strings.TrimPrefix(requested, "~")))
	if protocol.ValidateHostFilePath(name, false) != nil {
		return "", hostInputError(errors.New("host file path is invalid"), name)
	}
	return name, nil
}

func hostInputError(err error, value string) *Error {
	if len(value) > protocol.MaxWorkspacePathBytes {
		return &Error{Code: LimitExceeded, Message: err.Error(), Details: map[string]string{"limit": "path_bytes"}}
	}
	return &Error{Code: InvalidPath, Message: err.Error()}
}

func classifyHost(err error) *Error {
	switch {
	case errors.Is(err, os.ErrNotExist):
		return &Error{Code: NotFound, Message: "file does not exist"}
	case errors.Is(err, os.ErrPermission):
		return &Error{Code: PermissionDenied, Message: "permission denied"}
	case errors.Is(err, syscall.ENAMETOOLONG):
		return &Error{Code: LimitExceeded, Message: "path is too long", Details: map[string]string{"limit": "path_bytes"}}
	case errors.Is(err, syscall.ENOTDIR), errors.Is(err, syscall.EISDIR), errors.Is(err, syscall.ELOOP),
		errors.Is(err, syscall.ENXIO), errors.Is(err, syscall.EOPNOTSUPP), errors.Is(err, syscall.ENODEV):
		return &Error{Code: NotFile, Message: "path is not a regular file"}
	default:
		return &Error{Code: Unavailable, Message: "the file is temporarily unavailable"}
	}
}

// HostLineRangeInput requests complete inclusive lines of one revision of a
// file on this machine.
type HostLineRangeInput struct {
	// Path is the cleaned absolute path a host download reports.
	Path                 string
	ExpectedFileRevision string
	StartLine            int
	EndLine              int
}

// ReadHostLineRange reads complete requested lines of a host file at the
// expected revision, for annotation evidence. It reads what a host download
// of the same path may read and nothing more (ADR 0050): the path is
// followed through symbolic links, only a regular file is opened, and a file
// that reports a size of zero has no revision and fails as not a file. The
// read shares the admission of other workspace reads.
func (s *Service) ReadHostLineRange(ctx context.Context, sessionID string, input HostLineRangeInput) (LineRangeRead, error) {
	if !protocol.ValidHostFileAnnotationPath(input.Path) || input.ExpectedFileRevision == "" ||
		input.StartLine <= 0 || input.EndLine < input.StartLine || input.EndLine-input.StartLine+1 > protocol.MaxAnnotationRangeLines {
		return LineRangeRead{}, hostInputError(errors.New("host line range is invalid"), input.Path)
	}
	release, err := s.acquire(ctx, sessionID)
	if err != nil {
		return LineRangeRead{}, err
	}
	defer release()
	name := input.Path
	// As a download does, only a regular file is opened: opening a device or
	// socket can have side effects, or block.
	initial, err := os.Stat(name)
	if err != nil {
		return LineRangeRead{}, classifyHost(err)
	}
	if !initial.Mode().IsRegular() {
		return LineRangeRead{}, &Error{Code: NotFile, Message: "path is not a regular file"}
	}
	file, err := os.OpenFile(name, os.O_RDONLY|syscall.O_NONBLOCK|syscall.O_NOCTTY, 0)
	if err != nil {
		return LineRangeRead{}, classifyHost(err)
	}
	defer file.Close()
	before, err := file.Stat()
	if err != nil {
		return LineRangeRead{}, classifyHost(err)
	}
	if !before.Mode().IsRegular() || !os.SameFile(initial, before) {
		return LineRangeRead{}, &Error{Code: StaleFile, Message: "host file changed while it was opened"}
	}
	if before.Size() <= 0 {
		// Its download has no revision to anchor lines to.
		return LineRangeRead{}, &Error{Code: NotFile, Message: "the file reports no size, so it has no revision"}
	}
	revision := hostFileRevision(name, before)
	if input.ExpectedFileRevision != revision {
		return LineRangeRead{}, &Error{Code: StaleFile, Message: "host file changed"}
	}
	selected, err := readLineRange(ctx, file, input.StartLine, input.EndLine, func(err error) error { return classifyHost(err) })
	if err != nil {
		return LineRangeRead{}, err
	}
	after, err := file.Stat()
	if err != nil || hostFileRevision(name, after) != revision {
		return LineRangeRead{}, &Error{Code: StaleFile, Message: "host file changed while it was read"}
	}
	current, err := os.Stat(name)
	if err != nil || !os.SameFile(before, current) || hostFileRevision(name, current) != revision {
		return LineRangeRead{}, &Error{Code: StaleFile, Message: "host file path changed while it was read"}
	}
	return LineRangeRead{Content: selected, Revision: revision}, nil
}
