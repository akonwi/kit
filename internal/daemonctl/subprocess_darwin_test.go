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
