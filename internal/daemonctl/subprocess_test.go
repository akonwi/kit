package daemonctl

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/gofrs/flock"
)

func TestSubprocessRestartReplacesOlderDaemon(t *testing.T) {
	if testing.Short() {
		t.Skip("skipping subprocess build in short mode")
	}

	_, sourceFile, _, ok := runtime.Caller(0)
	if !ok {
		t.Fatal("resolve test source path")
	}
	root := filepath.Clean(filepath.Join(filepath.Dir(sourceFile), "..", ".."))
	binaryDirectory := t.TempDir()
	oldBinary := filepath.Join(binaryDirectory, "kit-old")
	newBinary := filepath.Join(binaryDirectory, "kit-new")
	buildKitBinary(t, root, oldBinary, "bootstrap-old")
	buildKitBinary(t, root, newBinary, "bootstrap-new")

	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	// The daemon reads the login shell of this HOME, which has no rc files.
	userHome := t.TempDir()
	runKit := func(binary string, args ...string) string {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), subprocessTimeout)
		defer cancel()
		command := exec.CommandContext(ctx, binary, args...)
		command.Dir = root
		command.Env = withEnvironment(os.Environ(), apphome.EnvHome+"="+paths.Home, "HOME="+userHome)
		output, err := command.CombinedOutput()
		if err != nil {
			t.Fatalf("%s %s: %v\n%s", binary, strings.Join(args, " "), err, output)
		}
		return string(output)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		for _, binary := range []string{newBinary, oldBinary} {
			command := exec.CommandContext(ctx, binary, "server", "stop")
			command.Env = withEnvironment(os.Environ(), apphome.EnvHome+"="+paths.Home, "HOME="+userHome)
			_ = command.Run()
		}
	})

	runKit(oldBinary, "server", "start")
	oldRegistry, err := localdiscovery.Load(paths)
	if err != nil {
		t.Fatalf("load old registry: %v", err)
	}
	if oldRegistry.KitVersion != "bootstrap-old" {
		t.Fatalf("old version = %q", oldRegistry.KitVersion)
	}

	runKit(newBinary, "server", "restart")
	newRegistry, err := localdiscovery.Load(paths)
	if err != nil {
		t.Fatalf("load new registry: %v", err)
	}
	if newRegistry.KitVersion != "bootstrap-new" {
		t.Fatalf("new version = %q", newRegistry.KitVersion)
	}
	if newRegistry.PID == oldRegistry.PID {
		t.Fatalf("restart retained pid %d", newRegistry.PID)
	}

	status := runKit(newBinary, "server", "status")
	if !strings.Contains(status, "version bootstrap-new") {
		t.Fatalf("status = %q", status)
	}
	runKit(newBinary, "server", "stop")

	lifetimeLock := flock.New(paths.ServerLock)
	locked, err := lifetimeLock.TryLock()
	if err != nil {
		t.Fatalf("inspect lifetime lock: %v", err)
	}
	if !locked {
		t.Fatal("daemon stop returned before lifetime lock was released")
	}
	if err := lifetimeLock.Unlock(); err != nil {
		t.Fatalf("release test lifetime lock: %v", err)
	}
}

// buildKitBinary builds a Kit executable labeled buildVersion from the source
// tree at root. It builds the headless command line in apps/cli, which runs
// every command but the interactive ones without the Ard toolchain.
// withEnvironment is environment with entries set, replacing any values it
// had for them.
func withEnvironment(environment []string, entries ...string) []string {
	replaced := map[string]bool{}
	for _, entry := range entries {
		key, _, _ := strings.Cut(entry, "=")
		replaced[key] = true
	}
	result := make([]string, 0, len(environment)+len(entries))
	for _, entry := range environment {
		if key, _, _ := strings.Cut(entry, "="); !replaced[key] {
			result = append(result, entry)
		}
	}
	return append(result, entries...)
}

// subprocessTimeout bounds one kit command a test runs: a restart stops a
// daemon and waits for a new one to become ready.
const subprocessTimeout = RestartTimeout + 10*time.Second

func buildKitBinary(t *testing.T, root, output, buildVersion string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	ldflag := fmt.Sprintf("-X github.com/akonwi/kit/internal/version.Version=%s", buildVersion)
	command := exec.CommandContext(ctx, "go", "build", "-ldflags", ldflag, "-o", output, "./ffi/cli/testdata/kit")
	command.Dir = filepath.Join(root, "apps", "cli")
	command.Env = append(os.Environ(), "GOTOOLCHAIN=auto")
	if result, err := command.CombinedOutput(); err != nil {
		t.Fatalf("build Kit test binary: %v\n%s", err, result)
	}
}
