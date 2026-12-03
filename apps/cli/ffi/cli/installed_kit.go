package cli

import (
	"context"
	"fmt"
	"io"
	"os"
	"runtime"
	"syscall"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/serverbundle"
)

// forwardToInstalledKit runs this home's installed kit in place of the kit
// inside Kit.app (ADR 0076). The kit that Kit.app carries first installs its
// Kit Server into this home when it is newer, then runs the home's current
// version, which matches the running server, or the waiting one when no
// version is current yet. It returns true when this kit should run the
// command itself: it isn't inside Kit.app, or it is the installed version.
// It fails closed: when installing or running the installed version fails,
// which it reports, it returns false, so a Kit Server the home refused, such
// as a development build named at ~/.kit, never runs a command there.
func forwardToInstalledKit(ctx context.Context, stderr io.Writer) bool {
	if runtime.GOOS != "darwin" {
		return true
	}
	executable, err := os.Executable()
	if err != nil {
		return true
	}
	bundle, ok := serverbundle.Enclosing(executable)
	if !ok {
		return true
	}
	paths, err := apphome.Resolve("")
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return false
	}
	if serverbundle.InHome(bundle, paths) {
		// The file this process runs stays as it is while it runs, even
		// when a start removes or replaces its version.
		if info, err := os.Stat(executable); err == nil {
			startedAs = info
		}
		return true
	}
	// A release's installed copy must be Kit's Developer ID build and carry
	// no quarantine flag (serverbundle.VerifyInstalled).
	if _, err := (serverbundle.Installer{}).Install(ctx, paths, bundle); err != nil {
		fmt.Fprintf(stderr, "kit: install Kit Server %s: %v\n", bundle.Version, err)
		return false
	}
	installed, err := serverbundle.Inspect(paths)
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return false
	}
	target := installed.Current
	if target == nil {
		target = installed.Next()
	}
	if target == nil {
		fmt.Fprintf(stderr, "kit: no Kit Server is installed in %s\n", paths.Home)
		return false
	}
	runInstead(target.Executable(), stderr)
	return false
}

// startedAs is the executable this process started from when it started
// as a version installed in its Kit home, and nil otherwise. It is read when
// the process starts, while its version is certainly present: a start by
// another client may remove it.
var startedAs os.FileInfo

// currentKit returns the current kit of paths when it is another file than
// own, the executable a kit started from. Files, not versions, tell builds
// apart: development builds share a version and may carry no source commit.
func currentKit(paths apphome.Paths, own os.FileInfo) (string, bool) {
	installed, err := serverbundle.Inspect(paths)
	if err != nil || installed.Current == nil {
		return "", false
	}
	executable := installed.Current.Executable()
	current, err := os.Stat(executable)
	if err != nil || os.SameFile(current, own) {
		return "", false
	}
	return executable, true
}

// runCurrentKit runs this home's current kit in place of this one when this
// kit started as an installed version and a start since made another
// version current, so a client never stays attached to a server it doesn't
// match.
func runCurrentKit(paths apphome.Paths, stderr io.Writer) {
	if startedAs == nil {
		return
	}
	if executable, ok := currentKit(paths, startedAs); ok {
		runInstead(executable, stderr)
	}
}

// runInstead replaces this process with executable, given this process's
// arguments. It returns only when that fails.
func runInstead(executable string, stderr io.Writer) {
	arguments := append([]string{executable}, os.Args[1:]...)
	if err := syscall.Exec(executable, arguments, os.Environ()); err != nil {
		fmt.Fprintf(stderr, "kit: run %s: %v\n", executable, err)
	}
}
