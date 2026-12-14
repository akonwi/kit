package daemonctl

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/localdiscovery"
	kitserver "github.com/akonwi/kit/internal/server"
	"github.com/akonwi/kit/internal/version"
)

// inProcessDaemons runs the daemons a manager starts as Kit servers in this
// process, as `kit __server` runs one, so a test drives a real server's
// lifecycle without building Kit. Each reports the next of labels as its
// version, standing in for the build that started it.
type inProcessDaemons struct {
	t      *testing.T
	labels []string

	mu    sync.Mutex
	specs []daemonSpec
	runs  []*inProcessRun
}

// inProcessRun is one daemon's server.
type inProcessRun struct {
	cancel context.CancelFunc
	exited chan struct{}
	// err is what the server returned, set before exited closes.
	err error
}

// inProcessManager returns a manager of paths that starts its daemons in
// this process and runs as executable, the kit a start runs or uses to find
// an installed version.
func inProcessManager(t *testing.T, paths apphome.Paths, executable string, labels ...string) (*Manager, *inProcessDaemons) {
	t.Helper()
	daemons := &inProcessDaemons{t: t, labels: labels}
	manager := NewManager(paths)
	manager.executable = func() (string, error) { return executable, nil }
	manager.start = daemons.start
	// No daemon here is a launcher's job.
	manager.removeJob = func(context.Context, apphome.Paths) error { return nil }
	t.Cleanup(daemons.stopAll)
	return manager, daemons
}

// start runs spec's daemon in this process. Its arguments must be the ones
// `kit __server` takes.
func (d *inProcessDaemons) start(_ context.Context, spec daemonSpec) (stopLaunched, error) {
	d.mu.Lock()
	index := len(d.specs)
	d.specs = append(d.specs, spec)
	d.mu.Unlock()
	if index >= len(d.labels) {
		return nil, fmt.Errorf("start %d of a test that expects %d", index+1, len(d.labels))
	}
	arguments := spec.Arguments
	if len(arguments) < 3 || arguments[0] != "__server" || arguments[1] != "--home" || arguments[2] != spec.Paths.Home {
		return nil, fmt.Errorf("daemon arguments %q", arguments)
	}
	listen := ""
	switch {
	case len(arguments) == 5 && arguments[3] == "--listen":
		listen = arguments[4]
	case len(arguments) != 3:
		return nil, fmt.Errorf("daemon arguments %q", arguments)
	}
	ctx, cancel := context.WithCancel(context.Background())
	run := &inProcessRun{cancel: cancel, exited: make(chan struct{})}
	d.mu.Lock()
	d.runs = append(d.runs, run)
	d.mu.Unlock()
	go func() {
		defer close(run.exited)
		run.err = kitserver.Run(ctx, kitserver.RunOptions{
			Paths: apphome.FromHome(arguments[2]), Listen: listen, KitVersion: d.labels[index],
			Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		})
	}()
	return func(ctx context.Context) error {
		cancel()
		select {
		case <-run.exited:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	}, nil
}

// spec returns the spec of the index'th start.
func (d *inProcessDaemons) spec(index int) daemonSpec {
	d.t.Helper()
	d.mu.Lock()
	defer d.mu.Unlock()
	if index >= len(d.specs) {
		d.t.Fatalf("%d daemons started, want at least %d", len(d.specs), index+1)
	}
	return d.specs[index]
}

// exited waits for the index'th daemon to exit and returns what its server
// returned.
func (d *inProcessDaemons) exited(index int) error {
	d.t.Helper()
	d.mu.Lock()
	if index >= len(d.runs) {
		d.mu.Unlock()
		d.t.Fatalf("%d daemons started, want at least %d", len(d.runs), index+1)
	}
	run := d.runs[index]
	d.mu.Unlock()
	select {
	case <-run.exited:
		return run.err
	case <-time.After(10 * time.Second):
		d.t.Fatalf("daemon %d is still running", index)
		return nil
	}
}

// stopAll stops every daemon still running and waits for each to exit.
func (d *inProcessDaemons) stopAll() {
	d.mu.Lock()
	runs := slices.Clone(d.runs)
	d.mu.Unlock()
	for _, run := range runs {
		run.cancel()
		select {
		case <-run.exited:
		case <-time.After(10 * time.Second):
			d.t.Error("a daemon didn't stop")
		}
	}
}

// writeKit writes a stand-in for a kit executable and returns its path.
func writeKit(t *testing.T) string {
	t.Helper()
	kit := filepath.Join(t.TempDir(), "kit")
	if err := os.WriteFile(kit, []byte("#!/bin/sh\necho kit\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return kit
}

// A newer kit's restart stops the daemon an older kit started, once it has
// released the home, and starts its own from the copy of itself it stages in
// the home.
func TestARestartReplacesTheDaemonAnotherKitStarted(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
	defer cancel()
	olderKit, newerKit := writeKit(t), writeKit(t)
	older, olderDaemons := inProcessManager(t, paths, olderKit, "bootstrap-old")
	newer, newerDaemons := inProcessManager(t, paths, newerKit, "bootstrap-new")

	before, err := older.Ensure(ctx)
	if err != nil {
		t.Fatalf("start: %v", err)
	}
	if before.KitVersion != "bootstrap-old" {
		t.Fatalf("started version %q", before.KitVersion)
	}
	started := olderDaemons.spec(0)
	if want := []string{"__server", "--home", paths.Home}; started.Executable != paths.ServerExecutable || !slices.Equal(started.Arguments, want) {
		t.Fatalf("started %s %q, want %s %q", started.Executable, started.Arguments, paths.ServerExecutable, want)
	}
	if staged, err := os.ReadFile(paths.ServerExecutable); err != nil || string(staged) != "#!/bin/sh\necho kit\n" {
		t.Fatalf("staged kit = %q, %v", staged, err)
	}

	if err := newer.Restart(ctx); err != nil {
		t.Fatalf("restart: %v", err)
	}
	if err := olderDaemons.exited(0); err != nil {
		t.Fatalf("the older daemon stopped with %v", err)
	}
	after, health, err := newer.Status(ctx)
	if err != nil {
		t.Fatalf("status: %v", err)
	}
	if after.KitVersion != "bootstrap-new" || after.InstanceID == before.InstanceID || !health.DatabaseReady {
		t.Fatalf("after the restart: %+v, %+v", after, health)
	}
	if restarted := newerDaemons.spec(0); restarted.Executable != paths.ServerExecutable {
		t.Fatalf("restarted %s, want %s", restarted.Executable, paths.ServerExecutable)
	}

	if err := newer.Stop(ctx); err != nil {
		t.Fatalf("stop: %v", err)
	}
	if running(t, paths) {
		t.Fatal("stop returned before the daemon released its lifetime lock")
	}
	if err := newerDaemons.exited(0); err != nil {
		t.Fatalf("the newer daemon stopped with %v", err)
	}
	if _, err := localdiscovery.Load(paths); err == nil {
		t.Fatal("the stopped daemon is still published")
	}
}

// A daemon serves the clients of every build on its session protocol,
// whatever version each reports, and they share it rather than replacing it:
// one created and changed a session over real HTTP while another attached to
// watch its active work.
func TestClientsOfAnyBuildOnTheProtocolShareTheDaemon(t *testing.T) {
	// The dummy credential exposes a local model catalog; no test sends a
	// model request.
	t.Setenv("OPENAI_API_KEY", "protocol-test-only")
	t.Setenv("HOME", t.TempDir())
	for _, label := range []string{"release-a", version.Version} {
		t.Run(label, func(t *testing.T) {
			paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			manager, _ := inProcessManager(t, paths, writeKit(t), label)
			before, err := manager.Ensure(ctx)
			if err != nil {
				t.Fatalf("start: %v", err)
			}
			if before.KitVersion != label || before.ProtocolVersion != version.SessionProtocolVersion {
				t.Fatalf("daemon registry = %+v", before)
			}

			exerciseSessionProtocol(t, ctx, paths, t.TempDir())

			after, err := localdiscovery.Load(paths)
			if err != nil || after.InstanceID != before.InstanceID || after.KitVersion != before.KitVersion {
				t.Fatalf("a client replaced the daemon: before=%+v after=%+v err=%v", before, after, err)
			}
			if err := manager.Stop(ctx); err != nil {
				t.Fatalf("stop: %v", err)
			}
		})
	}
}

// attachedClient attaches to paths's running daemon as a client does, and
// fails the test if attaching would start another.
func attachedClient(t *testing.T, ctx context.Context, paths apphome.Paths) *Client {
	t.Helper()
	manager := NewManager(paths)
	manager.start = func(context.Context, daemonSpec) (stopLaunched, error) {
		return nil, fmt.Errorf("a client started a daemon instead of attaching")
	}
	registry, err := manager.Ensure(ctx)
	if err != nil {
		t.Fatalf("attach: %v", err)
	}
	if registry.ProtocolVersion != version.SessionProtocolVersion {
		t.Fatalf("attached protocol = %d", registry.ProtocolVersion)
	}
	return NewClient(paths)
}
