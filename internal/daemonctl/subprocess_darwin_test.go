//go:build darwin

package daemonctl

import (
	"context"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/localdiscovery"
)

// TestSubprocessRestartMovesADetachedDaemonToLaunchd starts a daemon as Kit
// did before launchd, detached from a stripped-down environment like an
// agent's shell, then restarts it. One server must remain, owned by
// launchd, on the same address, with the login shell's PATH.
func TestSubprocessRestartMovesADetachedDaemonToLaunchd(t *testing.T) {
	if testing.Short() {
		t.Skip("skipping subprocess build in short mode")
	}
	_, sourceFile, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("resolve test source path")
	}
	root := filepath.Clean(filepath.Join(filepath.Dir(sourceFile), "..", ".."))
	binary := filepath.Join(t.TempDir(), "kit")
	buildKitBinary(t, root, binary, "launchd-move")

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
	stripped := []string{"PATH=/usr/bin:/bin", "HOME=" + userHome, apphome.EnvHome + "=" + paths.Home}
	runKit := func(args ...string) string {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), subprocessTimeout)
		defer cancel()
		command := exec.CommandContext(ctx, binary, args...)
		command.Env = stripped
		output, err := command.CombinedOutput()
		if err != nil {
			t.Fatalf("kit %s: %v\n%s", strings.Join(args, " "), err, output)
		}
		return string(output)
	}

	legacy := exec.Command(binary, "__server", "--home", paths.Home)
	legacy.Dir = paths.Home
	legacy.Env = stripped
	legacy.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), StopTimeout)
		defer cancel()
		command := exec.CommandContext(ctx, binary, "server", "stop")
		command.Env = stripped
		_ = command.Run()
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
	deadline := time.Now().Add(EnsureTimeout)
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

	runKit("server", "restart")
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
	job, err := exec.Command("/bin/launchctl", "print", "gui/"+strconv.Itoa(os.Getuid())+"/"+launchdLabel(paths)).CombinedOutput()
	if err != nil {
		t.Fatalf("the restarted server isn't a launchd agent: %v\n%s", err, job)
	}
	if !regexp.MustCompile(`(?m)^\s*pid = ` + strconv.Itoa(after.PID) + `$`).Match(job) {
		t.Fatalf("launchd's agent isn't the published server %d:\n%s", after.PID, job)
	}
	log, err := os.ReadFile(paths.ServerLog)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(string(log), "\n")
	var applied string
	for _, line := range lines {
		if strings.Contains(line, "using the login-shell environment") {
			applied = line
		}
	}
	if !strings.Contains(applied, marker) || !strings.Contains(applied, "/usr/bin") {
		t.Fatalf("the launchd server's PATH lacks the login shell's: %q\n%s", applied, log)
	}

	runKit("server", "stop")
	if _, err := exec.Command("/bin/launchctl", "print", "gui/"+strconv.Itoa(os.Getuid())+"/"+launchdLabel(paths)).CombinedOutput(); err == nil {
		t.Fatal("the agent is still loaded after kit server stop")
	}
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

// TestSubprocessIncludedKitInstallsAndUpgradesItsServer runs the kit that
// Kit.app carries as a user's terminal would: it installs its Kit Server into
// the home and runs the installed version, a newer Kit.app's kit waits
// until a restart, and the restart makes it current.
func TestSubprocessIncludedKitInstallsAndUpgradesItsServer(t *testing.T) {
	if testing.Short() {
		t.Skip("skipping subprocess build in short mode")
	}
	_, sourceFile, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("resolve test source path")
	}
	root := filepath.Clean(filepath.Join(filepath.Dir(sourceFile), "..", ".."))
	builds := t.TempDir()
	const firstCommit, secondCommit = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	buildCommit := func(commit string) string {
		t.Helper()
		output := filepath.Join(builds, commit[:1])
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		defer cancel()
		command := exec.CommandContext(ctx, "go", "build", "-ldflags", "-X github.com/akonwi/kit/internal/version.Commit="+commit, "-o", output, "./ffi/cli/testdata/kit")
		command.Dir = filepath.Join(root, "apps", "cli")
		command.Env = append(os.Environ(), "GOTOOLCHAIN=auto")
		if result, err := command.CombinedOutput(); err != nil {
			t.Fatalf("build kit: %v\n%s", err, result)
		}
		return output
	}
	first, second := buildCommit(firstCommit), buildCommit(secondCommit)

	app := filepath.Join(t.TempDir(), "Kit.app")
	included := filepath.Join(app, "Contents", "Helpers", "Server.kit")
	includedKit := filepath.Join(included, "Contents", "MacOS", "kit")
	// include puts a Kit Server built from binary into Kit.app, as an update
	// of Kit.app replaces it.
	include := func(binary, build string) {
		t.Helper()
		if err := os.RemoveAll(app); err != nil {
			t.Fatal(err)
		}
		writeServerBundle(t, included, "dev")
		info := filepath.Join(included, "Contents", "Info.plist")
		data, err := os.ReadFile(info)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(info, []byte(strings.Replace(string(data), "<string>1</string>", "<string>"+build+"</string>", 1)), 0o644); err != nil {
			t.Fatal(err)
		}
		data, err = os.ReadFile(binary)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(includedKit, data, 0o755); err != nil {
			t.Fatal(err)
		}
	}

	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	environment := []string{"PATH=/usr/bin:/bin", "HOME=" + t.TempDir(), apphome.EnvHome + "=" + paths.Home}
	runKit := func(args ...string) string {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), subprocessTimeout)
		defer cancel()
		command := exec.CommandContext(ctx, includedKit, args...)
		command.Env = environment
		output, err := command.CombinedOutput()
		if err != nil {
			t.Fatalf("kit %s: %v\n%s", strings.Join(args, " "), err, output)
		}
		return string(output)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), StopTimeout)
		defer cancel()
		command := exec.CommandContext(ctx, includedKit, "server", "stop")
		command.Env = environment
		_ = command.Run()
	})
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
		job, err := exec.Command("/bin/launchctl", "print", "gui/"+strconv.Itoa(os.Getuid())+"/"+launchdLabel(paths)).CombinedOutput()
		if err != nil {
			t.Fatalf("no launchd agent: %v\n%s", err, job)
		}
		match := regexp.MustCompile(`(?m)^\s*program = (.*)$`).FindSubmatch(job)
		if match == nil {
			t.Fatalf("launchd agent has no program:\n%s", job)
		}
		return string(match[1])
	}

	include(first, "a")
	runKit("server", "start")
	if got := versions(); got != "dev-a current=Versions/dev-a" {
		t.Fatalf("after the first start: %s", got)
	}
	if got := running().Commit; got != firstCommit {
		t.Fatalf("the server runs commit %s, want %s", got, firstCommit)
	}
	if want := filepath.Join(paths.ServerVersions, "dev-a", "Kit Server.app", "Contents", "MacOS", "kit"); program() != want {
		t.Fatalf("launchd runs %s, want %s", program(), want)
	}

	include(second, "b")
	if got := runKit("version"); !strings.HasPrefix(got, "kit dev ("+firstCommit+")") {
		t.Fatalf("with a newer version waiting, kit is %q, want the running server's", got)
	}
	if got := versions(); got != "dev-a,dev-b current=Versions/dev-a" {
		t.Fatalf("with a newer version waiting: %s", got)
	}
	if got := running().Commit; got != firstCommit {
		t.Fatal("installing a newer version disturbed the running server")
	}
	if status := runKit("server", "status", "--json"); !strings.Contains(status, `"waitingVersion":"dev"`) {
		t.Fatalf("status doesn't report the waiting version: %s", status)
	}

	runKit("server", "restart")
	if got := versions(); got != "dev-b current=Versions/dev-b" {
		t.Fatalf("after the restart: %s", got)
	}
	if got := running().Commit; got != secondCommit {
		t.Fatalf("after the restart the server runs commit %s, want %s", got, secondCommit)
	}
	if got := runKit("version"); !strings.HasPrefix(got, "kit dev ("+secondCommit+")") {
		t.Fatalf("after the restart kit is %q", got)
	}
}
