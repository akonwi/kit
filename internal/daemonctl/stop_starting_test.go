package daemonctl

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/version"
	"github.com/gofrs/flock"
)

// startingDaemon stands in for a daemon that holds the home's lifetime lock
// while it starts, before it publishes itself, as a real one does while it
// opens its database.
type startingDaemon struct {
	t        *testing.T
	paths    apphome.Paths
	lifetime *flock.Flock
	server   *httptest.Server
	stopped  atomic.Bool
	release  sync.Once
}

const (
	startingToken    = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
	startingInstance = "starting-instance"
)

func newStartingDaemon(t *testing.T) *startingDaemon {
	t.Helper()
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	if err := paths.Ensure(); err != nil {
		t.Fatal(err)
	}
	daemon := &startingDaemon{t: t, paths: paths, lifetime: flock.New(paths.ServerLock)}
	if locked, err := daemon.lifetime.TryLock(); err != nil || !locked {
		t.Fatalf("hold lifetime lock: %v, %v", locked, err)
	}
	daemon.server = httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.Header.Get("Authorization") != "Bearer "+startingToken || request.Header.Get(instanceHeader) != startingInstance {
			http.Error(writer, "unauthorized", http.StatusUnauthorized)
			return
		}
		switch {
		case request.Method == http.MethodGet && request.URL.Path == "/v1/health":
			writeJSON(writer, http.StatusOK, map[string]any{
				"instanceId": startingInstance, "pid": os.Getpid(), "kitVersion": "test",
				"protocolVersion": version.SessionProtocolVersion, "databaseReady": true,
			})
		case request.Method == http.MethodPost && request.URL.Path == httpapi.Shutdown.Path:
			writeJSON(writer, http.StatusAccepted, map[string]bool{"stopping": true})
			go daemon.exit()
		default:
			http.NotFound(writer, request)
		}
	}))
	t.Cleanup(daemon.server.Close)
	t.Cleanup(daemon.exit)
	return daemon
}

// publish makes the daemon reachable, as a started daemon does.
func (d *startingDaemon) publish() {
	if err := localdiscovery.Publish(d.paths, startingToken, localdiscovery.Registry{
		RegistryVersion: version.LocalRegistryVersion, ProtocolVersion: version.SessionProtocolVersion,
		KitVersion: "test", PID: os.Getpid(), InstanceID: startingInstance, URL: d.server.URL, StartedAt: time.Now().UTC(),
	}); err != nil {
		d.t.Error(err)
	}
}

// exit releases the lifetime lock, as the daemon's process ending does.
func (d *startingDaemon) exit() {
	d.release.Do(func() {
		d.stopped.Store(true)
		_ = d.lifetime.Unlock()
	})
}

// running reports whether a daemon still holds the home's lifetime lock.
func running(t *testing.T, paths apphome.Paths) bool {
	t.Helper()
	probe := flock.New(paths.ServerLock)
	locked, err := probe.TryLock()
	if err != nil {
		t.Fatal(err)
	}
	if locked {
		_ = probe.Unlock()
	}
	return !locked
}

// A stop that arrives while a daemon starts stops it once it publishes
// itself, rather than waiting for it to exit on its own.
func TestStopStopsADaemonThatIsStillStarting(t *testing.T) {
	daemon := newStartingDaemon(t)
	time.AfterFunc(300*time.Millisecond, daemon.publish)
	manager := NewManager(daemon.paths)
	manager.removeJob = func(context.Context, apphome.Paths) error { return nil }
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	if err := manager.Stop(ctx); err != nil {
		t.Fatalf("Stop() = %v", err)
	}
	if !daemon.stopped.Load() || running(t, daemon.paths) {
		t.Fatal("the starting daemon still runs")
	}
	if _, err := localdiscovery.Load(daemon.paths); err == nil {
		t.Fatal("the stopped daemon is still published")
	}
}

// A daemon that never publishes itself is stopped through its launcher.
func TestStopRemovesTheJobOfADaemonThatNeverFinishesStarting(t *testing.T) {
	daemon := newStartingDaemon(t)
	manager := NewManager(daemon.paths)
	manager.startTimeout = 200 * time.Millisecond
	var removals atomic.Int32
	manager.removeJob = func(context.Context, apphome.Paths) error {
		removals.Add(1)
		daemon.exit()
		return nil
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	if err := manager.Stop(ctx); err != nil {
		t.Fatalf("Stop() = %v", err)
	}
	if removals.Load() == 0 || running(t, daemon.paths) {
		t.Fatalf("the stalled daemon still runs; its job was removed %d times", removals.Load())
	}
}

// A start that gives up stops the daemon it launched, so no server comes up
// after `kit server start` reported that it failed.
func TestAStartThatGivesUpStopsTheDaemonItLaunched(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	manager := NewManager(paths)
	manager.startTimeout = 300 * time.Millisecond
	manager.removeJob = func(context.Context, apphome.Paths) error { return nil }
	var daemon *startingDaemon
	manager.start = func(context.Context, daemonSpec) (stopLaunched, error) {
		daemon = &startingDaemon{t: t, paths: paths, lifetime: flock.New(paths.ServerLock)}
		if locked, err := daemon.lifetime.TryLock(); err != nil || !locked {
			t.Fatalf("hold lifetime lock: %v, %v", locked, err)
		}
		t.Cleanup(daemon.exit)
		return func(context.Context) error {
			daemon.exit()
			return nil
		}, nil
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	_, err := manager.Ensure(ctx)
	if err == nil || !strings.Contains(err.Error(), "the daemon that was starting was stopped") {
		t.Fatalf("Ensure() = %v, want a failure that stopped the daemon", err)
	}
	if daemon == nil || !daemon.stopped.Load() || running(t, paths) {
		t.Fatal("the daemon Ensure launched is still starting")
	}
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("Ensure() = %v, want the start timeout", err)
	}
}

// A detached daemon that doesn't stop when asked is killed.
func TestStoppingADetachedDaemonKillsOneThatIgnoresSIGTERM(t *testing.T) {
	grace := detachedStopGrace
	detachedStopGrace = 200 * time.Millisecond
	t.Cleanup(func() { detachedStopGrace = grace })
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	if err := paths.Ensure(); err != nil {
		t.Fatal(err)
	}
	marker := filepath.Join(t.TempDir(), "ready")
	stop, err := startDetached(t.Context(), daemonSpec{
		Paths: paths, Executable: "/bin/sh",
		Arguments: []string{"-c", "trap '' TERM; echo $$ > " + marker + ".tmp; mv " + marker + ".tmp " + marker + "; while :; do sleep 1; done"},
	})
	if err != nil {
		t.Fatal(err)
	}
	var pid int
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		if data, err := os.ReadFile(marker); err == nil {
			pid, _ = strconv.Atoi(strings.TrimSpace(string(data)))
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the daemon didn't start")
		}
	}
	started := time.Now()
	if err := stop(t.Context()); err != nil {
		t.Fatalf("stop() = %v", err)
	}
	if elapsed := time.Since(started); elapsed > 3*time.Second {
		t.Fatalf("stopping took %v", elapsed)
	}
	for deadline := time.Now().Add(2 * time.Second); syscall.Kill(pid, 0) == nil; time.Sleep(10 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("daemon process %d still runs", pid)
		}
	}
}
