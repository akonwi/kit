package daemonctl

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/serverbundle"
)

// The kit Kit.app includes runs the Kit Server installed in the home: its
// first start activates the version it installed, a newer version waits
// without disturbing the running server, and a restart makes that one
// current and runs it.
func TestAStartRunsTheKitServerInstalledInTheHome(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	app := filepath.Join(t.TempDir(), "Kit.app")
	included := filepath.Join(app, "Contents", "Helpers", "Server.kit")
	// install puts development build build of Kit Server into Kit.app, as
	// an update of Kit.app does, then installs it into the home, as the kit
	// in Kit.app does before it runs a command.
	install := func(build string) {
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
		bundle, err := serverbundle.Read(included)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := (serverbundle.Installer{}).Install(ctx, paths, bundle); err != nil {
			t.Fatalf("install build %s: %v", build, err)
		}
	}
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
	installedKit := func(directory string) string {
		return filepath.Join(paths.ServerVersions, directory, serverbundle.InstalledName, "Contents", "MacOS", "kit")
	}
	manager, daemons := inProcessManager(t, paths, filepath.Join(included, "Contents", "MacOS", "kit"), "dev", "dev")

	install("a")
	before, err := manager.Ensure(ctx)
	if err != nil {
		t.Fatalf("start: %v", err)
	}
	if got := versions(); got != "dev-a current=Versions/dev-a" {
		t.Fatalf("after the first start: %s", got)
	}
	if got, want := daemons.spec(0).Executable, installedKit("dev-a"); got != want {
		t.Fatalf("the first start ran %s, want %s", got, want)
	}

	install("b")
	if got := versions(); got != "dev-a,dev-b current=Versions/dev-a" {
		t.Fatalf("with a newer version waiting: %s", got)
	}
	if running, _, err := manager.Status(ctx); err != nil || running.InstanceID != before.InstanceID {
		t.Fatalf("installing a newer version disturbed the running server: %+v, %v", running, err)
	}
	if installed, err := serverbundle.Inspect(paths); err != nil || installed.Waiting == nil || installed.Waiting.Build != "b" {
		t.Fatalf("waiting version = %+v, %v", installed.Waiting, err)
	}

	if err := manager.Restart(ctx); err != nil {
		t.Fatalf("restart: %v", err)
	}
	if got := versions(); got != "dev-b current=Versions/dev-b" {
		t.Fatalf("after the restart: %s", got)
	}
	if got, want := daemons.spec(1).Executable, installedKit("dev-b"); got != want {
		t.Fatalf("the restart ran %s, want %s", got, want)
	}
	if err := daemons.exited(0); err != nil {
		t.Fatalf("the first server stopped with %v", err)
	}
}
