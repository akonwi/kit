package cli

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/selfupdate"
	"github.com/akonwi/kit/internal/serverbundle"
	"github.com/akonwi/kit/internal/serverupdate"
	"github.com/akonwi/kit/internal/version"
)

// serverUpdateOptions are `kit server update`'s flags (ADR 0079).
type serverUpdateOptions struct {
	// Check reports an update without installing it.
	Check bool
	// Beta also takes release candidates.
	Beta bool
	// Protocol, when not zero, offers nothing unless the home's next
	// version speaks it.
	Protocol int
	// JSON prints one JSON object per line: progress, then the outcome.
	JSON bool
}

// Outcomes `kit server update` reports besides serverupdate's. Kit for Mac
// reads them; within a session protocol they are only added to.
const (
	// serverUpdateNotRelease reports a development or channel build, which
	// never checks.
	serverUpdateNotRelease serverupdate.Outcome = "development-build"
	// serverUpdateNotInstalled reports a home with no Kit Server installed.
	serverUpdateNotInstalled serverupdate.Outcome = "not-installed"
)

// serverUpdateLine is a line `kit server update --json` prints. Kit for Mac
// reads its fields; within a session protocol they are only added to.
type serverUpdateLine struct {
	// Type is "progress" or "result".
	Type string `json:"type"`
	// Phase is a progress line's step: checking, downloading, verifying or
	// installing.
	Phase string `json:"phase,omitempty"`
	// Received and Total count a download's bytes.
	Received int64 `json:"received,omitempty"`
	Total    int64 `json:"total,omitempty"`
	// Outcome is a result line's outcome.
	Outcome string `json:"outcome,omitempty"`
	// Next is the home's next version when the update began, and Protocol
	// its session protocol.
	Next     string `json:"next,omitempty"`
	Protocol int    `json:"protocol,omitempty"`
	// Version is the update's version: downloading, installed or available.
	Version string `json:"version,omitempty"`
	// NeedsApp is a newer Kit Server that only a newer Kit for Mac brings.
	NeedsApp string `json:"needsApp,omitempty"`
	// Error says why the update failed.
	Error string `json:"error,omitempty"`
	// Reason is the step a failed update of Version stopped at: download,
	// digest, release, signature, changed or install.
	Reason string `json:"reason,omitempty"`
}

// serverUpdateExit is how `kit server update` exits with outcome: 0 when it
// ran to an answer, 1 when it failed, and refusedExit when another update
// of the home is in progress.
func serverUpdateExit(outcome serverupdate.Outcome) int {
	switch outcome {
	case serverupdate.Failed, serverupdate.FeedUnavailable, serverUpdateNotInstalled:
		return 1
	case serverupdate.InProgress:
		return refusedExit
	default:
		return 0
	}
}

// homeServerUpdater updates paths's Kit Server as this kit.
func homeServerUpdater(paths apphome.Paths) serverupdate.Updater {
	executable, _ := os.Executable()
	return serverupdate.Updater{Paths: paths, Executable: executable, OwnProtocol: version.SessionProtocolVersion}
}

// runServerUpdateCommand updates this home's Kit Server, as `kit server
// update`.
func runServerUpdateCommand(ctx context.Context, options serverUpdateOptions, stdout, stderr io.Writer) int {
	paths, err := apphome.Resolve("")
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return 1
	}
	return serverUpdateCommand{
		paths:        paths,
		release:      isReleaseBuild(),
		progressLine: stdoutIsTerminal(),
		update:       homeServerUpdater(paths).Run,
	}.run(ctx, options, stdout, stderr)
}

// isReleaseBuild reports whether this kit is a release build, which alone
// checks for updates (ADR 0048).
func isReleaseBuild() bool {
	_, err := selfupdate.Current(version.Version, version.Channel)
	return err == nil
}

// serverUpdateCommand carries `kit server update`'s effects so tests can
// replace them.
type serverUpdateCommand struct {
	paths   apphome.Paths
	release bool
	// progressLine reports whether stdout can redraw a progress line.
	progressLine bool
	update       func(context.Context, serverupdate.Options, func(serverupdate.Progress)) serverupdate.Result
}

func (c serverUpdateCommand) run(ctx context.Context, options serverUpdateOptions, stdout, stderr io.Writer) int {
	var result serverupdate.Result
	if !c.release {
		result = serverupdate.Result{Outcome: serverUpdateNotRelease}
	} else {
		redrawn := false
		progress := c.humanProgress(stdout, &redrawn)
		if options.JSON {
			progress = jsonProgress(stdout)
		}
		result = c.update(ctx, serverupdate.Options{CheckOnly: options.Check, Beta: options.Beta, Protocol: options.Protocol}, progress)
		if result.Outcome == serverupdate.Failed && errors.Is(result.Err, serverbundle.ErrNotInstalled) {
			result.Outcome = serverUpdateNotInstalled
		}
		if redrawn {
			// End the download's progress line.
			fmt.Fprintln(stdout)
		}
	}
	if options.JSON {
		writeServerUpdateResult(stdout, result)
	} else {
		c.describe(stdout, stderr, options, result)
	}
	return interrupted(ctx, serverUpdateExit(result.Outcome))
}

func jsonProgress(stdout io.Writer) func(serverupdate.Progress) {
	lastPhase, lastPercent := serverupdate.Phase(""), int64(-1)
	encoder := json.NewEncoder(stdout)
	return func(progress serverupdate.Progress) {
		percent := int64(-1)
		if progress.Total > 0 {
			percent = progress.Received * 100 / progress.Total
		}
		if progress.Phase == lastPhase && percent == lastPercent {
			return
		}
		lastPhase, lastPercent = progress.Phase, percent
		_ = encoder.Encode(serverUpdateLine{
			Type: "progress", Phase: string(progress.Phase), Version: progress.Version,
			Received: progress.Received, Total: progress.Total,
		})
	}
}

// humanProgress reports a download, setting redrawn once it draws a
// progress line that a newline must end.
func (c serverUpdateCommand) humanProgress(stdout io.Writer, redrawn *bool) func(serverupdate.Progress) {
	lastPhase, lastPercent := serverupdate.Phase(""), int64(-1)
	return func(progress serverupdate.Progress) {
		if progress.Phase != serverupdate.Downloading {
			lastPhase = progress.Phase
			return
		}
		if !c.progressLine {
			if lastPhase != serverupdate.Downloading {
				fmt.Fprintf(stdout, "Downloading Kit Server %s…\n", progress.Version)
			}
			lastPhase = progress.Phase
			return
		}
		lastPhase = progress.Phase
		if progress.Total <= 0 {
			return
		}
		if percent := progress.Received * 100 / progress.Total; percent != lastPercent {
			lastPercent = percent
			*redrawn = true
			fmt.Fprintf(stdout, "\rDownloading Kit Server %s… %d%%", progress.Version, percent)
		}
	}
}

func writeServerUpdateResult(stdout io.Writer, result serverupdate.Result) {
	line := serverUpdateLine{
		Type: "result", Outcome: string(result.Outcome), Next: result.Next, Protocol: result.Protocol,
		Version: result.Version, NeedsApp: result.NeedsApp, Reason: string(result.Reason),
	}
	if result.Err != nil {
		line.Error = result.Err.Error()
	}
	_ = json.NewEncoder(stdout).Encode(line)
}

func (c serverUpdateCommand) describe(stdout, stderr io.Writer, options serverUpdateOptions, result serverupdate.Result) {
	needsApp := func() {
		if result.NeedsApp != "" {
			fmt.Fprintf(stdout, "Kit Server %s needs a newer Kit for Mac.\n", result.NeedsApp)
		}
	}
	switch result.Outcome {
	case serverupdate.Installed:
		fmt.Fprintf(stdout, "Kit Server %s is installed. It runs when the server restarts: `kit server restart`.\n", result.Version)
		needsApp()
	case serverupdate.Available:
		fmt.Fprintf(stdout, "Kit Server %s → %s\nInstall it with `kit server update`.\n", result.Next, result.Version)
		needsApp()
	case serverupdate.UpToDate, serverupdate.NeedsNewerApp:
		fmt.Fprintf(stdout, "Kit Server %s is up to date.\n", result.Next)
		needsApp()
	case serverupdate.OtherProtocol:
		fmt.Fprintf(stdout, "Kit Server %s speaks session protocol %d, not %d, so it isn't updated.\n", result.Next, result.Protocol, options.Protocol)
	case serverupdate.InProgress:
		fmt.Fprintf(stderr, "kit: another update of %s's Kit Server is in progress\n", c.paths.Home)
	case serverUpdateNotRelease:
		fmt.Fprintf(stdout, "This is a development build (%s), which doesn't update Kit Server.\n", describeBuild(version.Version, version.Channel))
	case serverUpdateNotInstalled:
		fmt.Fprintf(stderr, "kit: no Kit Server is installed in %s; Kit for Mac installs it\n", c.paths.Home)
	case serverupdate.FeedUnavailable:
		fmt.Fprintf(stderr, "kit: check for a Kit Server update: %v\n", result.Err)
	default:
		fmt.Fprintf(stderr, "kit: Kit Server update failed: %v\n", result.Err)
	}
}

// describeBuild names a build's version and channel.
func describeBuild(current, channel string) string {
	if channel != "" {
		return current + ", channel " + channel
	}
	return current
}
