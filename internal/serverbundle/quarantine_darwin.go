package serverbundle

import (
	"errors"
	"fmt"
	"io/fs"
	"path/filepath"
	"time"

	"golang.org/x/sys/unix"
)

// quarantineAttribute is the extended attribute macOS marks downloaded
// files with, which Gatekeeper reads.
const quarantineAttribute = "com.apple.quarantine"

// Quarantine marks the bundle at path as downloaded by agent, as a browser
// marks a download, so Gatekeeper assesses it as one.
func Quarantine(path, agent string) error {
	value := fmt.Sprintf("0081;%x;%s;", time.Now().Unix(), agent)
	if err := unix.Lsetxattr(path, quarantineAttribute, []byte(value), 0); err != nil {
		return fmt.Errorf("quarantine %s: %w", path, err)
	}
	return nil
}

// ClearQuarantine removes the quarantine flag from path and everything in
// it, without following links.
func ClearQuarantine(path string) error {
	return filepath.WalkDir(path, func(file string, _ fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if err := unix.Lremovexattr(file, quarantineAttribute); err != nil && !errors.Is(err, unix.ENOATTR) {
			return fmt.Errorf("clear the quarantine flag of %s: %w", file, err)
		}
		return nil
	})
}

// Quarantined returns the first file in path, or path itself, that carries
// a quarantine flag, or empty when none does.
func Quarantined(path string) (string, error) {
	found := ""
	err := filepath.WalkDir(path, func(file string, _ fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if _, err := unix.Lgetxattr(file, quarantineAttribute, nil); err == nil {
			found = file
			return filepath.SkipAll
		} else if !errors.Is(err, unix.ENOATTR) {
			return fmt.Errorf("read the quarantine flag of %s: %w", file, err)
		}
		return nil
	})
	return found, err
}
