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
// version is current yet. It returns only when there is nothing to run in
// its place, or when installing or running fails, which it reports.
func forwardToInstalledKit(ctx context.Context, stderr io.Writer) {
	if runtime.GOOS != "darwin" {
		return
	}
	executable, err := os.Executable()
	if err != nil {
		return
	}
	bundle, ok := serverbundle.Enclosing(executable)
	if !ok {
		return
	}
	paths, err := apphome.Resolve("")
	if err != nil || serverbundle.InHome(bundle, paths) {
		return
	}
	installer := serverbundle.Installer{Verify: serverbundle.VerifyDeveloperID}
	if _, err := installer.Install(ctx, paths, bundle); err != nil {
		fmt.Fprintf(stderr, "kit: install Kit Server %s: %v\n", bundle.Version, err)
		return
	}
	installed, err := serverbundle.Inspect(paths)
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return
	}
	target := installed.Current
	if target == nil {
		target = installed.Next()
	}
	if target == nil {
		return
	}
	runInstead(target.Executable(), stderr)
}

// installedVersion returns the version of paths this kit is installed as,
// or false when it isn't an installed version. Take it before a start: a
// start that activates another version removes this one.
func installedVersion(paths apphome.Paths) (string, bool) {
	executable, err := os.Executable()
	if err != nil {
		return "", false
	}
	own, ok := serverbundle.Enclosing(executable)
	if !ok {
		return "", false
	}
	return serverbundle.VersionDirectory(paths, own)
}

// currentKit returns the current kit of paths when it isn't the version
// named own, which this kit was installed as before a start.
func currentKit(paths apphome.Paths, own string) (string, bool) {
	installed, err := serverbundle.Inspect(paths)
	if err != nil || installed.Current == nil {
		return "", false
	}
	current, ok := serverbundle.VersionDirectory(paths, *installed.Current)
	if !ok || current == own {
		return "", false
	}
	return installed.Current.Executable(), true
}

// runCurrentKit runs this home's current kit in place of this one when this
// kit, installed as version own, is no longer current after a start, so a
// client never stays attached to a server it doesn't match.
func runCurrentKit(paths apphome.Paths, own string, stderr io.Writer) {
	if executable, ok := currentKit(paths, own); ok {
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
