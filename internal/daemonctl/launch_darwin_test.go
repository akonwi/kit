//go:build darwin

package daemonctl

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/akonwi/kit/internal/apphome"
)

// fakeLaunchctl records launchctl commands. Targets in loaded answer print;
// anything else isn't loaded. bootstrap records the job it was given.
type fakeLaunchctl struct {
	mu       sync.Mutex
	calls    []string
	noDomain bool
	// failing makes every command fail without launchd's not-found answer.
	failing   bool
	loaded    map[string]bool
	submitted string
}

func (f *fakeLaunchctl) run(_ context.Context, arguments ...string) ([]byte, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, strings.Join(arguments, " "))
	if f.failing {
		return []byte("Bootstrap failed: 5: Input/output error"), errors.New("exit status 5")
	}
	switch arguments[0] {
	case "print":
		if !strings.Contains(arguments[1], "/") || strings.Count(arguments[1], "/") == 1 {
			if f.noDomain {
				return []byte("Could not find domain for user gui: 501"), errors.New("exit status 113")
			}
			return nil, nil
		}
		if f.loaded[arguments[1]] {
			return nil, nil
		}
		return []byte("Could not find service"), errors.New("exit status 113")
	case "bootstrap":
		job, err := os.ReadFile(arguments[2])
		if err != nil {
			return nil, err
		}
		f.submitted = string(job)
	}
	return nil, nil
}

func testLauncher(fake *fakeLaunchctl, environment []string, detached func(context.Context, daemonSpec) (stopLaunched, error)) launcher {
	if detached == nil {
		detached = func(context.Context, daemonSpec) (stopLaunched, error) {
			return nil, errors.New("unexpected detached start")
		}
	}
	return launcher{launchctl: fake.run, uid: 501, environment: environment, detached: detached}
}

func testSpec(t *testing.T, home string) daemonSpec {
	t.Helper()
	paths := apphome.FromHome(home)
	if err := paths.Ensure(); err != nil {
		t.Fatal(err)
	}
	return daemonSpec{Paths: paths, Executable: filepath.Join(paths.Run, "kit-daemon"), Arguments: []string{"__server", "--home", paths.Home}}
}

func TestLaunchdLabelIsScopedToTheHome(t *testing.T) {
	user, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}
	production := launchdLabel(apphome.FromHome(filepath.Join(user, ".kit")))
	first := launchdLabel(apphome.FromHome(t.TempDir()))
	second := launchdLabel(apphome.FromHome(t.TempDir()))
	if first == production || second == production || first == second {
		t.Fatalf("labels collide: production %s, first %s, second %s", production, first, second)
	}
	for _, label := range []string{production, first, second} {
		if !strings.HasPrefix(label, launchdLabelPrefix) || len(label) != len(launchdLabelPrefix)+32 {
			t.Errorf("label %q is not a home's server label", label)
		}
	}
	home := t.TempDir()
	if launchdLabel(apphome.FromHome(home)) != launchdLabel(apphome.FromHome(home+"/.")) {
		t.Error("one home has two labels")
	}
}

func TestLauncherSubmitsTheHomesAgent(t *testing.T) {
	home := filepath.Join(t.TempDir(), "kit & <home>")
	spec := testSpec(t, home)
	label := launchdLabel(spec.Paths)
	fake := &fakeLaunchctl{}
	environment := []string{
		"HOME=/Users/me", "USER=me", "LOGNAME=me", "SHELL=/bin/zsh", "TMPDIR=/var/folders/me/T/",
		"KIT_HOME=" + home, "KIT_DEV_HOME=" + home, "KIT_SESSION_ID=session_123", "OPENAI_API_KEY=exported", "PATH=/opt/homebrew/bin:/usr/bin",
		"PWD=/Users/me/project", "SHLVL=2", "XPC_SERVICE_NAME=0",
	}
	if _, err := testLauncher(fake, environment, nil).start(context.Background(), spec); err != nil {
		t.Fatal(err)
	}
	jobPath := filepath.Join(spec.Paths.Run, label+".plist")
	wantCalls := []string{"print gui/501", "print gui/501/" + label, "bootstrap gui/501 " + jobPath}
	if !slices.Equal(fake.calls, wantCalls) {
		t.Fatalf("launchctl calls = %q, want %q", fake.calls, wantCalls)
	}
	if _, err := os.Stat(jobPath); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("job description left at %s: %v", jobPath, err)
	}
	escapedHome := strings.NewReplacer("&", "&amp;", "<", "&lt;", ">", "&gt;").Replace(home)
	want := `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>` +
		`<key>Label</key><string>` + label + `</string>` +
		`<key>ProgramArguments</key><array><string>` + escapedHome + `/run/kit-daemon</string><string>__server</string><string>--home</string><string>` + escapedHome + `</string></array>` +
		`<key>WorkingDirectory</key><string>` + escapedHome + `</string>` +
		`<key>StandardInPath</key><string>/dev/null</string>` +
		`<key>StandardOutPath</key><string>` + escapedHome + `/logs/server.log</string>` +
		`<key>StandardErrorPath</key><string>` + escapedHome + `/logs/server.log</string>` +
		`<key>RunAtLoad</key><true/><key>KeepAlive</key><false/>` +
		`<key>ProcessType</key><string>Interactive</string>` +
		`<key>EnvironmentVariables</key><dict>` +
		`<key>HOME</key><string>/Users/me</string>` +
		`<key>KIT_HOME</key><string>` + escapedHome + `</string>` +
		`<key>LOGNAME</key><string>me</string>` +
		`<key>OPENAI_API_KEY</key><string>exported</string>` +
		`<key>PATH</key><string>/opt/homebrew/bin:/usr/bin</string>` +
		`<key>SHELL</key><string>/bin/zsh</string>` +
		`<key>TMPDIR</key><string>/var/folders/me/T/</string>` +
		`<key>USER</key><string>me</string>` +
		"</dict></dict></plist>\n"
	if fake.submitted != want {
		t.Fatalf("job description =\n%s\nwant\n%s", fake.submitted, want)
	}
	lint := filepath.Join(t.TempDir(), "job.plist")
	if err := os.WriteFile(lint, []byte(fake.submitted), 0o600); err != nil {
		t.Fatal(err)
	}
	if output, err := exec.Command("/usr/bin/plutil", "-lint", lint).CombinedOutput(); err != nil {
		t.Fatalf("plutil -lint: %v\n%s", err, output)
	}
}

func TestLauncherRemovesAStaleJobBeforeSubmitting(t *testing.T) {
	spec := testSpec(t, t.TempDir())
	label := launchdLabel(spec.Paths)
	fake := &fakeLaunchctl{loaded: map[string]bool{"gui/501/" + label: true}}
	if _, err := testLauncher(fake, nil, nil).start(context.Background(), spec); err != nil {
		t.Fatal(err)
	}
	want := []string{
		"print gui/501", "print gui/501/" + label, "bootout gui/501/" + label,
		"bootstrap gui/501 " + filepath.Join(spec.Paths.Run, label+".plist"),
	}
	if !slices.Equal(fake.calls, want) {
		t.Fatalf("launchctl calls = %q, want %q", fake.calls, want)
	}
}

func TestLauncherStartsADetachedServerWithoutAGUIDomain(t *testing.T) {
	spec := testSpec(t, t.TempDir())
	fake := &fakeLaunchctl{noDomain: true}
	var detached []daemonSpec
	start := func(_ context.Context, spec daemonSpec) (stopLaunched, error) {
		detached = append(detached, spec)
		return func(context.Context) error { return nil }, nil
	}
	if _, err := testLauncher(fake, nil, start).start(context.Background(), spec); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(fake.calls, []string{"print gui/501"}) {
		t.Fatalf("launchctl calls = %q", fake.calls)
	}
	if len(detached) != 1 || detached[0].Executable != spec.Executable {
		t.Fatalf("detached starts = %+v", detached)
	}
}

func TestRemovingAJobTouchesOnlyItsHomesLabel(t *testing.T) {
	user, err := os.UserHomeDir()
	if err != nil {
		t.Fatal(err)
	}
	production := "gui/501/" + launchdLabel(apphome.FromHome(filepath.Join(user, ".kit")))
	paths := apphome.FromHome(t.TempDir())
	own := "gui/501/" + launchdLabel(paths)
	fake := &fakeLaunchctl{loaded: map[string]bool{production: true, own: true}}
	if err := testLauncher(fake, nil, nil).remove(context.Background(), paths); err != nil {
		t.Fatal(err)
	}
	want := []string{"print gui/501", "print " + own, "bootout " + own}
	if !slices.Equal(fake.calls, want) {
		t.Fatalf("launchctl calls = %q, want %q", fake.calls, want)
	}
}

func TestLauncherReportsLaunchdFailuresInsteadOfStartingDetached(t *testing.T) {
	spec := testSpec(t, t.TempDir())
	fake := &fakeLaunchctl{failing: true}
	_, err := testLauncher(fake, nil, nil).start(context.Background(), spec)
	if err == nil || err.Error() != "launchctl print gui/501: exit status 5: Bootstrap failed: 5: Input/output error" {
		t.Fatalf("start error = %v", err)
	}
	if err := testLauncher(fake, nil, nil).remove(context.Background(), spec.Paths); err == nil {
		t.Fatal("remove reported success though launchd failed")
	}
}
