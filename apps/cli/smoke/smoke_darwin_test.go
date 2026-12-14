//go:build smoke && darwin

package smoke

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/serverbundle"
)

// launchdLabel is the label of paths's launchd agent, as daemonctl names
// it.
func launchdLabel(paths apphome.Paths) string {
	home := filepath.Clean(paths.Home)
	if resolved, err := filepath.EvalSymlinks(home); err == nil {
		home = resolved
	}
	sum := sha256.Sum256([]byte(home))
	return "com.akonwi.kit.server." + hex.EncodeToString(sum[:16])
}

// removeAgent boots out paths's launchd agent, if it is loaded.
func removeAgent(t *testing.T, paths apphome.Paths) {
	t.Helper()
	_ = exec.Command("/bin/launchctl", "bootout", "gui/"+strconv.Itoa(os.Getuid())+"/"+launchdLabel(paths)).Run()
}

// launchdJob prints paths's launchd agent, or fails when there is none.
func launchdJob(t *testing.T, paths apphome.Paths) string {
	t.Helper()
	job, err := exec.Command("/bin/launchctl", "print", "gui/"+strconv.Itoa(os.Getuid())+"/"+launchdLabel(paths)).CombinedOutput()
	if err != nil {
		t.Fatalf("no launchd agent: %v\n%s", err, job)
	}
	return string(job)
}

func freePort(t *testing.T) int {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	return listener.Addr().(*net.TCPAddr).Port
}

// A daemon started detached from a stripped-down environment, like an
// agent's shell, as Kit did before launchd, moves to launchd when
// restarted: one server remains, owned by launchd, on the same address,
// with the login shell's PATH, and stopping it removes the agent.
func TestARestartMovesADetachedDaemonToLaunchd(t *testing.T) {
	kit := kitUnderTest(t)
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	if err := paths.Ensure(); err != nil {
		t.Fatal(err)
	}
	port := freePort(t)
	settings := fmt.Sprintf(`{"server":{"listen":"127.0.0.1:%d"}}`, port)
	if err := os.WriteFile(paths.Settings, []byte(settings), 0o600); err != nil {
		t.Fatal(err)
	}
	// The login shell of this HOME adds a marker to PATH, whichever of zsh
	// and bash the account uses.
	userHome := t.TempDir()
	marker := filepath.Join(userHome, "login-shell-bin")
	for _, profile := range []string{".zprofile", ".bash_profile"} {
		line := "export PATH=" + marker + ":$PATH\n"
		if err := os.WriteFile(filepath.Join(userHome, profile), []byte(line), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	// What an agent's shell may have: no Homebrew, no user PATH.
	stripped := environment([]string{"PATH=/usr/bin:/bin"}, paths.Home, userHome)
	run := runner(t, stripped)

	legacy := exec.Command(kit, "__server", "--home", paths.Home)
	legacy.Dir = paths.Home
	legacy.Env = stripped
	legacy.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	stopWhenDone(t, kit, stripped, paths)
	t.Cleanup(func() {
		if legacy.Process != nil {
			_ = legacy.Process.Kill()
		}
	})
	if err := legacy.Start(); err != nil {
		t.Fatal(err)
	}
	exited := make(chan struct{})
	go func() { _ = legacy.Wait(); close(exited) }()
	want := fmt.Sprintf("http://127.0.0.1:%d", port)
	deadline := time.Now().Add(commandTimeout)
	var before localdiscovery.Registry
	for {
		registry, err := localdiscovery.Load(paths)
		if err == nil && registry.PID == legacy.Process.Pid {
			before = registry
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("the detached daemon didn't publish itself: %v", err)
		}
		time.Sleep(50 * time.Millisecond)
	}
	if before.URL != want {
		t.Fatalf("detached daemon serves %s, want %s", before.URL, want)
	}

	run(kit, "server", "restart")
	select {
	case <-exited:
	case <-time.After(5 * time.Second):
		t.Fatal("the detached daemon is still running after the restart")
	}
	after, err := localdiscovery.Load(paths)
	if err != nil {
		t.Fatal(err)
	}
	if after.PID == before.PID || after.URL != want {
		t.Fatalf("after the restart the server is pid %d at %s, want a new pid at %s", after.PID, after.URL, want)
	}
	if job := launchdJob(t, paths); !regexp.MustCompile(`(?m)^\s*pid = ` + strconv.Itoa(after.PID) + `$`).MatchString(job) {
		t.Fatalf("launchd's agent isn't the published server %d:\n%s", after.PID, job)
	}
	log, err := os.ReadFile(paths.ServerLog)
	if err != nil {
		t.Fatal(err)
	}
	var applied string
	for _, line := range strings.Split(string(log), "\n") {
		if strings.Contains(line, "using the login-shell environment") {
			applied = line
		}
	}
	if !strings.Contains(applied, marker) || !strings.Contains(applied, "/usr/bin") {
		t.Fatalf("the launchd server's PATH lacks the login shell's: %q\n%s", applied, log)
	}

	run(kit, "server", "stop")
	if _, err := exec.Command("/bin/launchctl", "print", "gui/"+strconv.Itoa(os.Getuid())+"/"+launchdLabel(paths)).CombinedOutput(); err == nil {
		t.Fatal("the agent is still loaded after kit server stop")
	}
}

// The kit Kit.app includes installs its Kit Server into the home before it
// runs a command, then runs the home's current kit in its place, which
// starts the home's server as a launchd agent. A newer Kit.app's kit
// installs its server to wait without disturbing the running one, and
// still runs the current kit, until a restart makes the newer one current.
func TestTheKitKitAppIncludesRunsTheKitServerItInstalls(t *testing.T) {
	kit, other := kitUnderTest(t), otherKit(t)
	app := filepath.Join(t.TempDir(), "Kit.app")
	included := filepath.Join(app, "Contents", "Helpers", "Server.kit")
	includedKit := filepath.Join(included, "Contents", "MacOS", "kit")
	// include puts binary into Kit.app as its Kit Server's build build, as
	// an update of Kit.app replaces it.
	include := func(binary, build string) {
		t.Helper()
		if err := os.RemoveAll(app); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Dir(includedKit), 0o755); err != nil {
			t.Fatal(err)
		}
		info := `<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>` +
			`<key>CFBundleIdentifier</key><string>com.akonwi.kit.server</string>` +
			`<key>CFBundleShortVersionString</key><string>dev</string>` +
			`<key>CFBundleVersion</key><string>` + build + `</string></dict></plist>`
		if err := os.WriteFile(filepath.Join(included, "Contents", "Info.plist"), []byte(info), 0o644); err != nil {
			t.Fatal(err)
		}
		data, err := os.ReadFile(binary)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(includedKit, data, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	env := environment([]string{"PATH=/usr/bin:/bin"}, paths.Home, t.TempDir())
	run := runner(t, env)
	kitLabel, otherLabel := label(t, run, kit), label(t, run, other)
	if kitLabel == otherLabel {
		t.Fatalf("both kits are labeled %s; build the other with --define version=…", kitLabel)
	}
	stopWhenDone(t, includedKit, env, paths)
	versions := func() string {
		t.Helper()
		entries, err := os.ReadDir(paths.ServerVersions)
		if err != nil {
			t.Fatal(err)
		}
		var names []string
		for _, entry := range entries {
			names = append(names, entry.Name())
		}
		target, _ := os.Readlink(paths.ServerCurrent)
		return strings.Join(names, ",") + " current=" + target
	}
	running := func() localdiscovery.Registry {
		t.Helper()
		registry, err := localdiscovery.Load(paths)
		if err != nil {
			t.Fatal(err)
		}
		return registry
	}
	program := func() string {
		t.Helper()
		match := regexp.MustCompile(`(?m)^\s*program = (.*)$`).FindStringSubmatch(launchdJob(t, paths))
		if match == nil {
			t.Fatal("launchd agent has no program")
		}
		return match[1]
	}
	installedKit := func(directory string) string {
		return filepath.Join(paths.ServerVersions, directory, serverbundle.InstalledName, "Contents", "MacOS", "kit")
	}

	include(kit, "a")
	run(includedKit, "server", "start")
	if got := versions(); got != "dev-a current=Versions/dev-a" {
		t.Fatalf("after the first start: %s", got)
	}
	before := running()
	if before.KitVersion != kitLabel {
		t.Fatalf("the server runs %s, want %s", before.KitVersion, kitLabel)
	}
	if got := program(); got != installedKit("dev-a") {
		t.Fatalf("launchd runs %s, want %s", got, installedKit("dev-a"))
	}

	include(other, "b")
	if got := label(t, run, includedKit); got != kitLabel {
		t.Fatalf("with a newer version waiting, kit is %s, want the running server's %s", got, kitLabel)
	}
	if got := versions(); got != "dev-a,dev-b current=Versions/dev-a" {
		t.Fatalf("with a newer version waiting: %s", got)
	}
	if running().InstanceID != before.InstanceID {
		t.Fatal("installing a newer version disturbed the running server")
	}
	if status := run(includedKit, "server", "status", "--json"); !strings.Contains(status, `"waitingVersion":"dev"`) {
		t.Fatalf("status doesn't report the waiting version: %s", status)
	}

	run(includedKit, "server", "restart")
	if got := versions(); got != "dev-b current=Versions/dev-b" {
		t.Fatalf("after the restart: %s", got)
	}
	if got := running().KitVersion; got != otherLabel {
		t.Fatalf("after the restart the server runs %s, want %s", got, otherLabel)
	}
	if got := program(); got != installedKit("dev-b") {
		t.Fatalf("after the restart launchd runs %s, want %s", got, installedKit("dev-b"))
	}
	if got := label(t, run, includedKit); got != otherLabel {
		t.Fatalf("after the restart kit is %s, want %s", got, otherLabel)
	}
}
