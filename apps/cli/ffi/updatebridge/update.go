// Package updatebridge projects update checks and installs for the terminal
// client into Ard-friendly shapes (ADR 0048).
package updatebridge

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/selfupdate"
	"github.com/akonwi/kit/internal/serverbundle"
	"github.com/akonwi/kit/internal/serverupdate"
	"github.com/akonwi/kit/internal/version"
)

// CheckIntervalMS is how often a running client checks for a newer release,
// in milliseconds.
func CheckIntervalMS() int { return int(selfupdate.CheckInterval.Milliseconds()) }

// Update is a newer release that this executable can install.
type Update struct {
	// Available reports a newer release; the other fields are empty without
	// one.
	Available bool
	// Current and Version are the running and newer versions, as "0.48.0".
	Current string
	Version string
	// Summary is the release notes' overview paragraph.
	Summary string
	// URL is the release's page on GitHub.
	URL string
	// Install is how it installs, such as "brew upgrade akonwi/tap/kit".
	Install string
	// Launcher runs the installed Kit once the update is installed.
	Launcher string
	// Server reports an update of this home's Kit Server, which this kit
	// runs from: it installs as the version waiting for the server to
	// restart (ADR 0079).
	Server bool

	release      selfupdate.Release
	installation selfupdate.Installation
}

// Checks reports whether this build checks for updates at all: only a
// release build does (ADR 0048).
func Checks() bool {
	_, err := selfupdate.Current(version.Version, version.Channel)
	return err == nil
}

// serverUpdate checks for or installs this home's Kit Server update.
type serverUpdate func(context.Context, serverupdate.Options, func(serverupdate.Progress)) serverupdate.Result

// homeServerUpdate updates the Kit Server of this kit's home.
func homeServerUpdate(ctx context.Context, options serverupdate.Options, progress func(serverupdate.Progress)) serverupdate.Result {
	paths, err := apphome.Resolve("")
	if err != nil {
		return serverupdate.Result{Outcome: serverupdate.Failed, Err: err}
	}
	executable, _ := os.Executable()
	updater := serverupdate.Updater{Paths: paths, Executable: executable, OwnProtocol: version.SessionProtocolVersion}
	return updater.Run(ctx, options, progress)
}

// Check returns the newest release when it is newer than this executable,
// or for a kit in a Kit Server bundle, its home's Kit Server update. It is
// unavailable for an up-to-date or development build.
func Check(ctx context.Context) (Update, error) {
	return check(ctx, selfupdate.Checker{}, version.Version, os.Executable, homeServerUpdate)
}

func check(ctx context.Context, checker selfupdate.Checker, current string, executable func() (string, error), server serverUpdate) (Update, error) {
	running, err := selfupdate.Current(current, version.Channel)
	if errors.Is(err, selfupdate.ErrNotRelease) {
		return Update{}, nil
	}
	path, err := executable()
	if err != nil {
		return Update{}, fmt.Errorf("resolve Kit executable: %w", err)
	}
	if bundle, ok := serverbundle.Enclosing(path); ok {
		return checkServer(ctx, bundle, server)
	}
	release, newer, err := checker.Newer(ctx, selfupdate.ArtifactCLI, running)
	if err != nil || !newer {
		return Update{}, err
	}
	installation, err := selfupdate.Locate(path)
	if err != nil {
		return Update{}, err
	}
	return Update{
		Available:    true,
		Current:      running.String(),
		Version:      release.Version.String(),
		Summary:      release.Summary(),
		URL:          release.URL,
		Install:      installation.Describe(release),
		Launcher:     installation.Launcher,
		release:      release,
		installation: installation,
	}, nil
}

// checkServer checks for a stable Kit Server update of the home whose Kit
// Server this kit, in bundle, runs from.
func checkServer(ctx context.Context, bundle serverbundle.Bundle, server serverUpdate) (Update, error) {
	result := server(ctx, serverupdate.Options{CheckOnly: true}, nil)
	switch result.Outcome {
	case serverupdate.Available:
	case serverupdate.Failed, serverupdate.FeedUnavailable:
		return Update{}, result.Err
	default:
		return Update{}, nil
	}
	// The home's current kit runs whichever version a restart made current.
	launcher := bundle.Executable()
	if home, err := apphome.Resolve(""); err == nil && serverbundle.InHome(bundle, home) {
		launcher = filepath.Join(home.ServerCurrent, serverbundle.InstalledName, "Contents", "MacOS", "kit")
	}
	return Update{
		Available: true,
		Current:   result.Next,
		Version:   result.Version,
		URL:       selfupdate.ReleaseURL(result.Tag),
		Install:   "kit server update",
		Launcher:  launcher,
		Server:    true,
	}, nil
}

// installs tracks installs in progress, which the process waits for before
// it exits: exiting while Homebrew relinks Kit could leave none on PATH.
var installs struct {
	sync.Mutex
	running int
	stopped chan struct{}
}

func beginInstall() {
	installs.Lock()
	defer installs.Unlock()
	if installs.running == 0 {
		installs.stopped = make(chan struct{})
	}
	installs.running++
}

func endInstall() {
	installs.Lock()
	defer installs.Unlock()
	installs.running--
	if installs.running == 0 {
		close(installs.stopped)
	}
}

// Install installs update, reporting download progress as a percentage, or
// -1 while the progress is unknown, as when Homebrew installs it. Cancelling
// ctx stops the install, leaving the previous Kit installed.
func Install(ctx context.Context, update Update, progress func(int)) error {
	beginInstall()
	defer endInstall()
	if update.Server {
		return installServer(ctx, homeServerUpdate, update.Version, progress)
	}
	return install(ctx, selfupdate.Installer{}, update, progress)
}

// installServer installs the home's stable Kit Server update, which must
// still be version, as the waiting version.
func installServer(ctx context.Context, server serverUpdate, version string, progress func(int)) error {
	if progress == nil {
		progress = func(int) {}
	}
	progress(-1)
	last := -1
	result := server(ctx, serverupdate.Options{Version: version}, func(step serverupdate.Progress) {
		if step.Phase != serverupdate.Downloading || step.Total <= 0 {
			return
		}
		if percent := int(step.Received * 100 / step.Total); percent != last {
			last = percent
			progress(percent)
		}
	})
	switch result.Outcome {
	case serverupdate.Installed, serverupdate.UpToDate:
		return nil
	case serverupdate.InProgress:
		return errors.New("another update of this Kit home's Kit Server is in progress")
	case serverupdate.NeedsNewerApp:
		return fmt.Errorf("Kit Server %s needs a newer Kit for Mac", result.NeedsApp)
	default:
		if result.Err != nil {
			return result.Err
		}
		return fmt.Errorf("the Kit Server update ended %s", result.Outcome)
	}
}

// Settle waits for any install still stopping after the terminal client
// exits, telling stderr why the exit waits.
func Settle(stderr io.Writer) {
	installs.Lock()
	running, stopped := installs.running, installs.stopped
	installs.Unlock()
	if running == 0 {
		return
	}
	fmt.Fprintln(stderr, "Stopping the update…")
	<-stopped
}

// Restarts reports whether finishing an update to installed restarts a
// server running serverVersion: only when that is an older release. An
// unknown or development version is left running.
func Restarts(serverVersion, installed string) bool {
	server, ok := selfupdate.ParseVersion(serverVersion)
	if !ok {
		return false
	}
	target, ok := selfupdate.ParseVersion(installed)
	return ok && server.Compare(target) < 0
}

func install(ctx context.Context, installer selfupdate.Installer, update Update, progress func(int)) error {
	if update.Server {
		return errors.New("a Kit Server update installs in its home")
	}
	if update.installation.Method == "" {
		return errors.New("no update to install")
	}
	if progress == nil {
		progress = func(int) {}
	}
	progress(-1)
	last := -1
	return installer.Install(ctx, update.installation, update.release, func(received, total int64) {
		if total <= 0 {
			return
		}
		percent := int(received * 100 / total)
		if percent != last {
			last = percent
			progress(percent)
		}
	})
}

// ReleaseNotesURL is the GitHub page of this build's release, or the
// releases list for a development build.
func ReleaseNotesURL() string {
	return selfupdate.CurrentReleaseURL(selfupdate.ArtifactCLI, version.Version, version.Channel)
}
