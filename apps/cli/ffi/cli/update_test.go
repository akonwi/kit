package cli

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/akonwi/kit/internal/selfupdate"
	"github.com/akonwi/kit/internal/serverbundle"
	"github.com/akonwi/kit/internal/serverupdate"
)

// fakeUpdate records what `kit update` did with replaced effects.
type fakeUpdate struct {
	latest     selfupdate.Release
	checkErr   error
	installed  bool
	installErr error
	server     localServer
	running    bool
	restarted  bool
	// managed is the Kit Server bundle the kit runs from, when set.
	managed *serverbundle.Bundle
	// serverResults are what successive Kit Server updates report, and
	// serverOptions what each was asked.
	serverResults []serverupdate.Result
	serverOptions []serverupdate.Options
}

// bundledKit is the kit of a Kit Server installed in a home.
const bundledKit = "/Users/me/.kit/server/Versions/0.48.0/Kit Server.app/Contents/MacOS/kit"

func (f *fakeUpdate) updater(current, stdin string, interactive bool) updater {
	return updater{
		current:     current,
		stdin:       strings.NewReader(stdin),
		interactive: interactive,
		locate: func() (selfupdate.Installation, error) {
			return selfupdate.Installation{Method: selfupdate.MethodHomebrew, Executable: "/brew/Cellar/kit/0.48.0/bin/kit", Launcher: "/brew/bin/kit", Brew: "/brew/bin/brew"}, nil
		},
		newer: func(_ context.Context, current selfupdate.Version) (selfupdate.Release, bool, error) {
			if f.checkErr != nil {
				return selfupdate.Release{}, false, f.checkErr
			}
			return f.latest, f.latest.Version.Compare(current) > 0, nil
		},
		install: func(_ context.Context, installation selfupdate.Installation, release selfupdate.Release, output io.Writer, _ selfupdate.Progress) error {
			if installation.Launcher != "/brew/bin/kit" || release.Tag != f.latest.Tag {
				return errors.New("unexpected installation")
			}
			f.installed = f.installErr == nil
			return f.installErr
		},
		server: func(context.Context) (localServer, bool) { return f.server, f.running },
		restart: func(_ context.Context, launcher string, stdout, _ io.Writer) error {
			f.restarted = launcher == "/brew/bin/kit" || (f.managed != nil && launcher == bundledKit)
			io.WriteString(stdout, "server restarted\n")
			return nil
		},
		managed: func() (serverbundle.Bundle, bool) {
			if f.managed == nil {
				return serverbundle.Bundle{}, false
			}
			return *f.managed, true
		},
		serverUpdate: func(_ context.Context, options serverupdate.Options, progress func(serverupdate.Progress)) serverupdate.Result {
			f.serverOptions = append(f.serverOptions, options)
			if len(f.serverResults) == 0 {
				return serverupdate.Result{Outcome: serverupdate.Failed, Err: errors.New("unexpected server update")}
			}
			result := f.serverResults[0]
			f.serverResults = f.serverResults[1:]
			if progress != nil && result.Outcome == serverupdate.Installed {
				progress(serverupdate.Progress{Phase: serverupdate.Downloading, Version: result.Version, Total: 10})
				progress(serverupdate.Progress{Phase: serverupdate.Downloading, Version: result.Version, Received: 10, Total: 10})
			}
			return result
		},
		executable: func() (string, error) { return bundledKit, nil },
	}
}

var release049 = selfupdate.Release{
	Tag: "v0.49.0", Version: selfupdate.Version{Minor: 49},
	Notes: "# Kit 0.49.0\n\nKit tells you when an update is out.\n\n## What's changed\n",
	URL:   "https://github.com/akonwi/kit/releases/tag/v0.49.0",
}

func TestUpdateInstallsAndOffersToRestartAnOlderLocalServer(t *testing.T) {
	fake := &fakeUpdate{latest: release049, running: true, server: localServer{Version: "0.48.0", Active: 2}}
	var stdout, stderr bytes.Buffer
	code := fake.updater("0.48.0", "\ny\n", true).run(context.Background(), updateOptions{}, &stdout, &stderr)
	if code != 0 || stderr.Len() != 0 {
		t.Fatalf("exit %d, stderr %q", code, stderr.String())
	}
	const want = "Kit 0.48.0 → 0.49.0\n\n" +
		"Kit tells you when an update is out.\n\n" +
		"Release notes: https://github.com/akonwi/kit/releases/tag/v0.49.0\n" +
		"Update with `brew upgrade akonwi/tap/kit`? [Y/n] " +
		"Kit 0.49.0 is installed.\n\n" +
		"The local server still runs 0.48.0. Restarting it interrupts 2 sessions that are working or waiting on you.\n" +
		"Restart it now? [y/N] server restarted\n"
	if stdout.String() != want {
		t.Fatalf("stdout =\n%s\nwant\n%s", stdout.String(), want)
	}
	if !fake.installed || !fake.restarted {
		t.Fatalf("installed %v, restarted %v", fake.installed, fake.restarted)
	}
}

var bundled = serverbundle.Bundle{Path: "/Users/me/.kit/server/Versions/0.48.0/Kit Server.app", Version: "0.48.0"}

func TestUpdateOfAKitServerInstallsItsHomesServerUpdateAndOffersARestart(t *testing.T) {
	fake := &fakeUpdate{
		latest: release049, running: true, server: localServer{Version: "0.48.0", Active: 0}, managed: &bundled,
		serverResults: []serverupdate.Result{
			{Outcome: serverupdate.Available, Next: "0.48.0", Protocol: 52, Version: "0.48.1", Tag: "v0.48.1"},
			{Outcome: serverupdate.Installed, Next: "0.48.0", Protocol: 52, Version: "0.48.1", Tag: "v0.48.1"},
		},
	}
	var stdout, stderr bytes.Buffer
	code := fake.updater("0.48.0", "\n\n", true).run(context.Background(), updateOptions{}, &stdout, &stderr)
	if code != 0 || stderr.Len() != 0 {
		t.Fatalf("exit %d, stderr %q", code, stderr.String())
	}
	const want = "Kit Server 0.48.0 → 0.48.1\n\n" +
		"Release notes: https://github.com/akonwi/kit/releases/tag/v0.48.1\n" +
		"Install it as the server's next version? [Y/n] " +
		"Downloading Kit Server 0.48.1…\n" +
		"Kit Server 0.48.1 is installed.\n\n" +
		"The local server still runs 0.48.0. No sessions are working, so restarting it interrupts nothing.\n" +
		"Restart it now? [Y/n] server restarted\n"
	if stdout.String() != want {
		t.Fatalf("stdout =\n%s\nwant\n%s", stdout.String(), want)
	}
	if fake.installed || !fake.restarted {
		t.Fatalf("installed the kit %v, restarted %v; want only the server restarted", fake.installed, fake.restarted)
	}
	// Stable releases only, on whatever protocol the home speaks.
	if want := []serverupdate.Options{{CheckOnly: true}, {Version: "0.48.1"}}; !slices.Equal(fake.serverOptions, want) {
		t.Fatalf("server updates asked %+v, want %+v", fake.serverOptions, want)
	}
}

func TestUpdateOfAnUpToDateKitServerStillOffersToRestartOntoAWaitingVersion(t *testing.T) {
	fake := &fakeUpdate{
		running: true, server: localServer{Version: "0.48.0", Active: 1}, managed: &bundled,
		serverResults: []serverupdate.Result{{Outcome: serverupdate.NeedsNewerApp, Next: "0.48.1", Protocol: 52, NeedsApp: "0.50.0"}},
	}
	var stdout, stderr bytes.Buffer
	code := fake.updater("0.48.0", "", false).run(context.Background(), updateOptions{Yes: true}, &stdout, &stderr)
	if code != 0 || stderr.Len() != 0 {
		t.Fatalf("exit %d, stderr %q", code, stderr.String())
	}
	const want = "Kit Server 0.48.1 is up to date.\n" +
		"Kit Server 0.50.0 needs a newer Kit for Mac.\n\n" +
		"The local server still runs 0.48.0. Restarting it interrupts 1 session that is working or waiting on you.\n" +
		"Restart it later with `kit server restart`.\n"
	if stdout.String() != want {
		t.Fatalf("stdout =\n%s\nwant\n%s", stdout.String(), want)
	}
	if fake.restarted || len(fake.serverOptions) != 1 {
		t.Fatalf("restarted %v, server updates %+v", fake.restarted, fake.serverOptions)
	}
}

func TestUpdateOfAKitServerWithoutItsFeedSaysSoAndChangesNothing(t *testing.T) {
	// As before the feed is published, or offline: the check fails plainly,
	// nothing installs, and a version Kit for Mac left waiting can still run.
	fake := &fakeUpdate{
		running: true, server: localServer{Version: "0.48.0", Active: 0}, managed: &bundled,
		serverResults: []serverupdate.Result{{
			Outcome: serverupdate.FeedUnavailable, Next: "0.48.1", Protocol: 52,
			Err: errors.New("read the Kit Server feed: https://akonwi.io/kit/server.json responded 404 Not Found"),
		}},
	}
	var stdout, stderr bytes.Buffer
	code := fake.updater("0.48.0", "", false).run(context.Background(), updateOptions{Yes: true}, &stdout, &stderr)
	if code != 1 {
		t.Fatalf("exit %d", code)
	}
	if want := "kit: couldn't check for a Kit Server update: read the Kit Server feed: https://akonwi.io/kit/server.json responded 404 Not Found\n"; stderr.String() != want {
		t.Fatalf("stderr = %q, want %q", stderr.String(), want)
	}
	const want = "\nThe local server still runs 0.48.0. No sessions are working, so restarting it interrupts nothing.\n" +
		"server restarted\n"
	if stdout.String() != want {
		t.Fatalf("stdout =\n%s\nwant\n%s", stdout.String(), want)
	}
	if !slices.Equal(fake.serverOptions, []serverupdate.Options{{CheckOnly: true}}) || fake.installed {
		t.Fatalf("server updates %+v, kit installed %v; want one check and nothing installed", fake.serverOptions, fake.installed)
	}
	// Up to date with its server, it only reports the failed check.
	fake = &fakeUpdate{
		running: true, server: localServer{Version: "0.48.1"}, managed: &bundled,
		serverResults: []serverupdate.Result{{Outcome: serverupdate.FeedUnavailable, Next: "0.48.1", Err: errors.New("offline")}},
	}
	stdout.Reset()
	stderr.Reset()
	if code := fake.updater("0.48.0", "", false).run(context.Background(), updateOptions{}, &stdout, &stderr); code != 1 ||
		stdout.Len() != 0 || stderr.String() != "kit: couldn't check for a Kit Server update: offline\n" || fake.restarted {
		t.Fatalf("exit %d, stdout %q, stderr %q, restarted %v", code, stdout.String(), stderr.String(), fake.restarted)
	}
}

func TestUpdateOfAKitServerAsksOrFails(t *testing.T) {
	available := serverupdate.Result{Outcome: serverupdate.Available, Next: "0.48.0", Version: "0.48.1", Tag: "v0.48.1"}
	for _, c := range []struct {
		name    string
		results []serverupdate.Result
		stdin   string
		code    int
		stderr  string
		asked   int
	}{
		{"unattended", []serverupdate.Result{available}, "", 2, "kit: kit update asks before installing; run it in a terminal or pass --yes\n", 1},
		{"declined", []serverupdate.Result{available}, "n\n", 0, "", 1},
		{"in progress", []serverupdate.Result{{Outcome: serverupdate.InProgress}}, "", 1, "kit: another update of this Kit home's Kit Server is in progress\n", 1},
		{"install fails", []serverupdate.Result{available, {Outcome: serverupdate.Failed, Err: errors.New("bad signature")}}, "y\n", 1, "kit: update failed: bad signature\n", 2},
	} {
		t.Run(c.name, func(t *testing.T) {
			fake := &fakeUpdate{managed: &bundled, serverResults: c.results}
			var stdout, stderr bytes.Buffer
			code := fake.updater("0.48.0", c.stdin, c.stdin != "").run(context.Background(), updateOptions{}, &stdout, &stderr)
			if code != c.code || stderr.String() != c.stderr || len(fake.serverOptions) != c.asked {
				t.Fatalf("exit %d, stderr %q, asked %d; want %d, %q, %d", code, stderr.String(), len(fake.serverOptions), c.code, c.stderr, c.asked)
			}
		})
	}
}

func TestUpdateKeepsABusyServerRunningUnlessTheUserAgrees(t *testing.T) {
	fake := &fakeUpdate{latest: release049, running: true, server: localServer{Version: "0.48.0", Active: 1}}
	var stdout, stderr bytes.Buffer
	code := fake.updater("0.48.0", "y\n\n", true).run(context.Background(), updateOptions{}, &stdout, &stderr)
	if code != 0 || fake.restarted {
		t.Fatalf("exit %d, restarted %v", code, fake.restarted)
	}
	const tail = "The local server still runs 0.48.0. Restarting it interrupts 1 session that is working or waiting on you.\n" +
		"Restart it now? [y/N] Restart it later with `kit server restart`.\n"
	if !strings.HasSuffix(stdout.String(), tail) {
		t.Fatalf("stdout = %q", stdout.String())
	}
}

func TestUpdateYesRestartsOnlyAnIdleServer(t *testing.T) {
	for _, c := range []struct {
		active  int
		restart bool
		tail    string
	}{
		{0, true, "The local server still runs 0.48.0. No sessions are working, so restarting it interrupts nothing.\nserver restarted\n"},
		{3, false, "The local server still runs 0.48.0. Restarting it interrupts 3 sessions that are working or waiting on you.\nRestart it later with `kit server restart`.\n"},
		{-1, false, "The local server still runs 0.48.0. Restarting it interrupts any session that is working.\nRestart it later with `kit server restart`.\n"},
	} {
		fake := &fakeUpdate{latest: release049, running: true, server: localServer{Version: "0.48.0", Active: c.active}}
		var stdout, stderr bytes.Buffer
		code := fake.updater("0.48.0", "", false).run(context.Background(), updateOptions{Yes: true}, &stdout, &stderr)
		if code != 0 || !fake.installed || fake.restarted != c.restart {
			t.Fatalf("active %d: exit %d, installed %v, restarted %v, stderr %q", c.active, code, fake.installed, fake.restarted, stderr.String())
		}
		if !strings.HasSuffix(stdout.String(), c.tail) {
			t.Fatalf("active %d: stdout = %q", c.active, stdout.String())
		}
	}
}

func TestUpdateWhenUpToDateStillOffersToRestartAnOlderServer(t *testing.T) {
	fake := &fakeUpdate{latest: release049, running: true, server: localServer{Version: "0.48.0", Active: 0}}
	var stdout, stderr bytes.Buffer
	code := fake.updater("0.49.0", "\n", true).run(context.Background(), updateOptions{}, &stdout, &stderr)
	const want = "Kit 0.49.0 is up to date.\n\n" +
		"The local server still runs 0.48.0. No sessions are working, so restarting it interrupts nothing.\n" +
		"Restart it now? [Y/n] server restarted\n"
	if code != 0 || stdout.String() != want || fake.installed {
		t.Fatalf("exit %d, installed %v, stdout %q", code, fake.installed, stdout.String())
	}

	current := &fakeUpdate{latest: release049, running: true, server: localServer{Version: "0.49.0"}}
	stdout.Reset()
	code = current.updater("0.49.0", "", true).run(context.Background(), updateOptions{}, &stdout, &stderr)
	if code != 0 || stdout.String() != "Kit 0.49.0 is up to date.\n" || current.restarted {
		t.Fatalf("exit %d, restarted %v, stdout %q", code, current.restarted, stdout.String())
	}
}

func TestUpdateWithRedirectedStdin(t *testing.T) {
	for _, source := range []string{"null device", "pipe"} {
		t.Run(source, func(t *testing.T) {
			t.Setenv("KIT_HOME", t.TempDir())
			var stdin *os.File
			var err error
			if source == "null device" {
				stdin, err = os.Open(os.DevNull)
			} else {
				var writer *os.File
				stdin, writer, err = os.Pipe()
				if err == nil {
					_ = writer.Close() // deliver EOF without writing any input
				}
			}
			if err != nil {
				t.Fatal(err)
			}
			defer stdin.Close()

			// Use the real standard-input wiring with a fixture release and
			// fake installation and server effects.
			originalStdin := os.Stdin
			os.Stdin = stdin
			defer func() { os.Stdin = originalStdin }()
			streams := defaultUpdater()

			for _, yes := range []bool{false, true} {
				args := []string{"update"}
				wantCode := 2
				wantStderr := "kit: kit update asks before installing; run it in a terminal or pass --yes\n"
				if yes {
					args = append(args, "--yes")
					wantCode, wantStderr = 0, ""
				}
				fake := &fakeUpdate{latest: release049}
				u := fake.updater("0.48.0", "", false)
				u.stdin, u.interactive = streams.stdin, streams.interactive
				var stdout, stderr bytes.Buffer
				code := executeCommand(t.Context(), args, &stdout, &stderr, commandDependencies{update: u.run})
				if code != wantCode || stderr.String() != wantStderr || fake.installed != yes {
					t.Errorf("%v: exit %d, installed %v, stderr %q, stdout %q; want exit %d, installed %v, stderr %q",
						args, code, fake.installed, stderr.String(), stdout.String(), wantCode, yes, wantStderr)
				}
				if strings.Contains(stdout.String(), "[Y/n]") {
					t.Errorf("%v: unexpected interactive prompt in %q", args, stdout.String())
				}
			}
		})
	}
}

func TestUpdateRedirectedStdoutDoesNotRedrawProgress(t *testing.T) {
	stdout, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer stdout.Close()
	originalStdout := os.Stdout
	os.Stdout = stdout
	defer func() { os.Stdout = originalStdout }()

	if defaultUpdater().progressLine {
		t.Fatal("the null device cannot redraw progress")
	}
}

func TestUpdateDeclinedDoesNotInstall(t *testing.T) {
	fake := &fakeUpdate{latest: release049}
	var stdout, stderr bytes.Buffer
	if code := fake.updater("0.48.0", "n\n", true).run(context.Background(), updateOptions{}, &stdout, &stderr); code != 0 || fake.installed {
		t.Fatalf("declined: exit %d, installed %v", code, fake.installed)
	}
}

func TestUpdateRefusesDevelopmentBuildsAndReportsFailures(t *testing.T) {
	var stdout, stderr bytes.Buffer
	fake := &fakeUpdate{latest: release049}
	if code := fake.updater("dev", "", true).run(context.Background(), updateOptions{}, &stdout, &stderr); code != 1 ||
		stderr.String() != "kit: this is a development build (dev); kit update updates release builds\n" {
		t.Fatalf("dev build: exit %d, stderr %q", code, stderr.String())
	}
	channel := fake.updater("0.48.0", "", true)
	channel.channel = "dev"
	stderr.Reset()
	if code := channel.run(context.Background(), updateOptions{}, &stdout, &stderr); code != 1 ||
		stderr.String() != "kit: this is a development build (0.48.0, channel dev); kit update updates release builds\n" {
		t.Fatalf("channel build: exit %d, stderr %q", code, stderr.String())
	}

	stderr.Reset()
	failing := &fakeUpdate{checkErr: errors.New("list releases: GitHub responded 403 Forbidden")}
	if code := failing.updater("0.48.0", "", true).run(context.Background(), updateOptions{}, &stdout, &stderr); code != 1 ||
		stderr.String() != "kit: check for updates: list releases: GitHub responded 403 Forbidden\n" {
		t.Fatalf("check failure: exit %d, stderr %q", code, stderr.String())
	}

	stderr.Reset()
	broken := &fakeUpdate{latest: release049, installErr: errors.New("brew upgrade failed: Error: no space left on device")}
	if code := broken.updater("0.48.0", "", true).run(context.Background(), updateOptions{Yes: true}, &stdout, &stderr); code != 1 ||
		stderr.String() != "kit: update failed: brew upgrade failed: Error: no space left on device\n" {
		t.Fatalf("install failure: exit %d, stderr %q", code, stderr.String())
	}
}

func TestUpdateCommandParsesYes(t *testing.T) {
	var got updateOptions
	deps := commandDependencies{update: func(_ context.Context, options updateOptions, _, _ io.Writer) int {
		got = options
		return 0
	}}
	var stdout, stderr bytes.Buffer
	if code := executeCommand(context.Background(), []string{"update", "--yes"}, &stdout, &stderr, deps); code != 0 || !got.Yes {
		t.Fatalf("exit %d, options %+v, stderr %q", code, got, stderr.String())
	}
}

func TestWrapWords(t *testing.T) {
	if got := wrapWords("one two three four", 9); got != "one two\nthree\nfour" {
		t.Fatalf("wrapWords() = %q", got)
	}
}
