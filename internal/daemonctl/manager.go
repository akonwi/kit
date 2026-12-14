package daemonctl

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/clienttransport"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/securefs"
	"github.com/akonwi/kit/internal/selfupdate"
	"github.com/akonwi/kit/internal/serverbundle"
	"github.com/akonwi/kit/internal/serverlisten"
	"github.com/akonwi/kit/internal/version"
	"github.com/gofrs/flock"
)

// ErrListenMismatch indicates that the running daemon does not listen on the
// requested address.
var ErrListenMismatch = errors.New("running daemon does not listen on the requested address")

// StartTimeout is how long a launched daemon has to become ready. It covers
// reading the login-shell environment on macOS (the 10s timeout in
// apps/cli/command_line/shellenv.ard) and opening the database.
const StartTimeout = 25 * time.Second

// LaunchTimeout bounds handing a daemon to its launcher, such as launchd on
// macOS, before StartTimeout begins.
const LaunchTimeout = 10 * time.Second

// EnsureTimeout is the longest Ensure takes to start a daemon, including
// stopping one that didn't start in time.
const EnsureTimeout = LaunchTimeout + StartTimeout + abandonTimeout

// StopTimeout is the longest Stop takes: waiting for a starting daemon to
// publish itself, the daemon's shutdown, then removing its launcher's job.
const StopTimeout = StartTimeout + 10*time.Second + LaunchTimeout

// abandonTimeout bounds stopping a daemon that didn't start in time and
// waiting for it to exit.
const abandonTimeout = LaunchTimeout + 10*time.Second

// RestartTimeout is the longest a restart takes.
const RestartTimeout = StopTimeout + EnsureTimeout

// Manager discovers, starts, inspects, and stops the local daemon.
type Manager struct {
	paths  apphome.Paths
	client *Client
	listen *serverlisten.Address
	// startTimeout is how long a started daemon has to publish itself.
	startTimeout time.Duration
	// removeJob removes the home's launcher job, which stops its process.
	removeJob func(context.Context, apphome.Paths) error
	// start hands a daemon to its launcher.
	start func(context.Context, daemonSpec) (stopLaunched, error)
	// executable returns the kit this process runs, which a start runs as
	// the daemon or which decides the installed version it runs.
	executable func() (string, error)
}

// Option configures a Manager.
type Option func(*Manager)

// WithListen starts the daemon on address instead of its configured listener
// and requires an already running daemon to serve that address.
func WithListen(address serverlisten.Address) Option {
	return func(m *Manager) { m.listen = &address }
}

// NewManager creates a daemon lifecycle manager.
func NewManager(paths apphome.Paths, options ...Option) *Manager {
	manager := &Manager{paths: paths, client: NewClient(paths), startTimeout: StartTimeout, removeJob: removeLauncherJob, start: startDaemon, executable: os.Executable}
	for _, option := range options {
		option(manager)
	}
	return manager
}

// Ensure returns a compatible local daemon, starting one if needed.
//
// A daemon it starts that doesn't publish itself in time is stopped before
// Ensure fails, so a failed start never leaves one starting.
func (m *Manager) Ensure(ctx context.Context) (localdiscovery.Registry, error) {
	// Each Ensure stops only what it launched.
	var stop stopLaunched
	coordinator := Coordinator{
		Paths: m.paths,
		Probe: m.client.ProbeCompatible,
		Launch: func(ctx context.Context) error {
			var err error
			stop, err = m.launch(ctx)
			return err
		},
		Abandon: func(ctx context.Context) error {
			if stop == nil {
				return nil
			}
			return m.abandon(ctx, stop)
		},
		PollInterval: 50 * time.Millisecond,
		StartTimeout: m.startTimeout,
	}
	registry, err := coordinator.Ensure(ctx)
	if err != nil {
		return localdiscovery.Registry{}, err
	}
	if m.listen != nil && !m.listen.Serves(registry.URL) {
		return localdiscovery.Registry{}, fmt.Errorf("%w: it serves %s, not %s; restart it to change the address", ErrListenMismatch, registry.URL, m.listen)
	}
	return registry, nil
}

// Status returns the currently registered daemon, including an older version or
// one whose database is not ready.
func (m *Manager) Status(ctx context.Context) (localdiscovery.Registry, Health, error) {
	return m.client.ProbeLifecycle(ctx)
}

// StatusConnection is Status that also returns the published connection,
// including the daemon's local token.
func (m *Manager) StatusConnection(ctx context.Context) (localdiscovery.Registry, clienttransport.Connection, Health, error) {
	return m.client.ProbeConnection(ctx)
}

// Restart reloads daemon-owned provider configuration from its durable sources.
func (m *Manager) Restart(ctx context.Context) error {
	if err := m.CheckStart(); err != nil {
		return err
	}
	if err := m.Stop(ctx); err != nil {
		return err
	}
	_, err := m.Ensure(ctx)
	return err
}

// Stop asks the local daemon to shut down and waits until all daemon-owned
// resources and its lifetime lock have been released. It is idempotent when no
// daemon is registered or the registered process exits during the request.
func (m *Manager) Stop(ctx context.Context) error {
	return m.StopWhen(ctx, StopConditions{})
}

// StopIfIdle stops the published daemon as Stop does, but only when no
// session is working or waiting on its user (ADR 0076). A busy daemon keeps
// running and the error is a *clienttransport.ServerBusyError; a daemon that
// predates stopping only when idle keeps running and the error is
// httpapi.ErrOperationNotServed. With no daemon running it does what Stop
// does.
func (m *Manager) StopIfIdle(ctx context.Context) error {
	return m.StopWhen(ctx, StopConditions{IfIdle: true})
}

// StopConditions limits which published daemon a stop stops. A daemon that
// doesn't meet them keeps running.
type StopConditions struct {
	// IfIdle stops the daemon only when no session is working or waiting on
	// its user, as StopIfIdle does.
	IfIdle bool
	// PID, when positive, stops the daemon only while the one published runs
	// as this process; otherwise the error is ErrServerReplaced. It lets a
	// caller that checked a daemon stop that daemon and no other.
	PID int
}

// ErrServerReplaced reports that the published daemon isn't the process a
// stop expected, or that none is published. Nothing was stopped.
var ErrServerReplaced = errors.New("the server no longer runs as the expected process")

// StopWhen stops the published daemon as Stop does, but only when it meets
// conditions.
func (m *Manager) StopWhen(ctx context.Context, conditions StopConditions) error {
	request := m.client.Stop
	if conditions.IfIdle {
		request = m.client.StopIfIdle
	}
	return m.stop(ctx, request, conditions)
}

// stop asks the published daemon to stop with request and waits for its
// resources to close. A daemon that doesn't meet conditions, or refuses a
// conditional request, keeps running.
func (m *Manager) stop(ctx context.Context, request func(context.Context) error, conditions StopConditions) error {
	if err := m.paths.Ensure(); err != nil {
		return err
	}
	startupLock := flock.New(m.paths.StartupLock)
	locked, err := startupLock.TryLockContext(ctx, 50*time.Millisecond)
	if err != nil {
		return fmt.Errorf("wait for daemon startup lock before stopping: %w", err)
	}
	if !locked {
		return errors.New("daemon startup lock was not acquired")
	}
	defer startupLock.Unlock()

	registry, registryErr := localdiscovery.Load(m.paths)
	// The startup lock keeps another start from publishing a daemon until
	// this stop ends, so the daemon checked here is the one asked to stop.
	if conditions.PID > 0 && (registryErr != nil || registry.PID != conditions.PID) {
		return fmt.Errorf("%w %d", ErrServerReplaced, conditions.PID)
	}
	lifetimeLock := flock.New(m.paths.ServerLock)
	stalled := false
	if registryErr != nil {
		// No daemon is published, but one may be starting: it holds the
		// lifetime lock before it publishes itself.
		published, err := m.awaitPublished(ctx, lifetimeLock)
		switch {
		case err == nil:
			registry, registryErr = published, nil
		case errors.Is(err, errDaemonStalled):
			stalled = true
		case !errors.Is(err, errNoDaemon):
			return err
		}
	}
	var lifecycleErr error
	if stalled {
		// A daemon that never publishes itself is stopped through its
		// launcher; a detached one is left to its own timeout.
		lifecycleErr = m.removeJob(ctx, m.paths)
	}
	if registryErr == nil {
		_, _, healthErr := m.client.ProbeLifecycle(ctx)
		shutdownErr := request(ctx)
		if shutdownErr != nil && (conditions.IfIdle || conditions.PID > 0) {
			return shutdownErr
		}
		if shutdownErr != nil {
			lifecycleErr = shutdownErr
			if healthErr != nil {
				lifecycleErr = fmt.Errorf("health check failed (%v); shutdown request failed: %w", healthErr, shutdownErr)
			}
		}
	}

	// Whether shutdown was acknowledged or the process died independently, this
	// lock becomes available only after daemon-owned resources are closed.
	locked, waitErr := lifetimeLock.TryLockContext(ctx, 50*time.Millisecond)
	if waitErr != nil {
		if lifecycleErr != nil {
			return fmt.Errorf("stop daemon (%v), then wait for resources: %w", lifecycleErr, waitErr)
		}
		return fmt.Errorf("wait for daemon resources to close: %w", waitErr)
	}
	if !locked {
		return errors.New("daemon lifetime lock was not acquired")
	}
	defer lifetimeLock.Unlock()

	if registryErr == nil {
		current, err := localdiscovery.Load(m.paths)
		if err == nil && current.InstanceID != registry.InstanceID {
			return fmt.Errorf("another daemon replaced instance %s while stopping", registry.InstanceID)
		}
	}
	// The startup and lifetime locks prove no process can own any remaining
	// files, and that the launcher's job has nothing left to run. A job left
	// behind is removed again before the next start.
	return errors.Join(localdiscovery.Clear(m.paths), m.removeJob(ctx, m.paths))
}

var (
	errNoDaemon      = errors.New("no daemon is running")
	errDaemonStalled = errors.New("the daemon didn't publish itself in time")
)

// awaitPublished waits, while no daemon is published, for the one that
// holds the lifetime lock to publish itself, and returns its registry. A
// daemon holds the lock from before it publishes itself until after it
// unpublishes, so it is starting or stopping. The error is errNoDaemon,
// with lifetimeLock held, once the lock is free, or errDaemonStalled when
// nothing is published within the start timeout.
func (m *Manager) awaitPublished(ctx context.Context, lifetimeLock *flock.Flock) (localdiscovery.Registry, error) {
	deadline := time.Now().Add(m.startTimeout)
	ticker := time.NewTicker(50 * time.Millisecond)
	defer ticker.Stop()
	for {
		locked, err := lifetimeLock.TryLock()
		if err != nil {
			return localdiscovery.Registry{}, fmt.Errorf("check daemon lifetime lock: %w", err)
		}
		if locked {
			return localdiscovery.Registry{}, errNoDaemon
		}
		if registry, err := localdiscovery.Load(m.paths); err == nil {
			return registry, nil
		}
		if time.Now().After(deadline) {
			return localdiscovery.Registry{}, errDaemonStalled
		}
		select {
		case <-ctx.Done():
			return localdiscovery.Registry{}, fmt.Errorf("wait for the starting daemon to publish itself: %w", ctx.Err())
		case <-ticker.C:
		}
	}
}

// abandon stops a daemon this manager launched that didn't publish itself
// in time, waits for it to exit, and removes what it left. The caller holds
// the startup lock.
func (m *Manager) abandon(ctx context.Context, stop stopLaunched) error {
	stopErr := stop(ctx)
	lifetimeLock := flock.New(m.paths.ServerLock)
	locked, err := lifetimeLock.TryLockContext(ctx, 50*time.Millisecond)
	if err != nil || !locked {
		return errors.Join(stopErr, fmt.Errorf("wait for the starting daemon to exit: %w", err))
	}
	defer lifetimeLock.Unlock()
	return errors.Join(localdiscovery.Clear(m.paths), m.removeJob(ctx, m.paths))
}

func (m *Manager) launch(ctx context.Context) (stopLaunched, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	executable, err := m.executable()
	if err != nil {
		return nil, fmt.Errorf("resolve Kit executable: %w", err)
	}
	if err := m.paths.Ensure(); err != nil {
		return nil, err
	}
	daemonExecutable, err := m.daemonExecutable(ctx, executable)
	if err != nil {
		return nil, err
	}
	// The log is created here, private, so a launcher that opens it by path
	// appends to a file only the user can read.
	logFile, err := os.OpenFile(m.paths.ServerLog, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open daemon log: %w", err)
	}
	_ = logFile.Close()
	if err := securefs.ProtectFile(m.paths.ServerLog); err != nil {
		return nil, fmt.Errorf("protect daemon log: %w", err)
	}

	arguments := []string{"__server", "--home", m.paths.Home}
	if m.listen != nil {
		arguments = append(arguments, "--listen", m.listen.String())
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return m.start(ctx, daemonSpec{
		Paths:      m.paths,
		Executable: daemonExecutable,
		Arguments:  arguments,
	})
}

// ErrInstalledServerOlder reports a kit newer than the Kit Server that Kit for
// Mac installed in its home, which it never replaces (ADR 0076).
var ErrInstalledServerOlder = errors.New("this Kit home's server is older than this kit")

// daemonExecutable returns what a start runs. In a home with installed Kit
// Server versions, that is the version a start activates, unless this kit
// is a release newer than it: an older server never replaces a newer one,
// so this kit refuses to start one. A development build outside the
// installed versions runs itself, as does any kit in a home with none.
func (m *Manager) daemonExecutable(ctx context.Context, executable string) (string, error) {
	installsCurrent, err := m.startsInstalled(executable)
	if err != nil {
		return "", err
	}
	if !installsCurrent {
		return m.stage(executable)
	}
	current, err := serverbundle.Activate(ctx, m.paths)
	if err != nil {
		return "", fmt.Errorf("activate Kit Server: %w", err)
	}
	return current.Executable(), nil
}

// CheckStart reports whether this kit may start this home's server, without
// starting it, so a restart never stops a server it can't replace.
func (m *Manager) CheckStart() error {
	executable, err := m.executable()
	if err != nil {
		return fmt.Errorf("resolve Kit executable: %w", err)
	}
	_, err = m.startsInstalled(executable)
	return err
}

// startsInstalled reports whether a start by executable runs an installed
// Kit Server version, or why executable may not start one.
func (m *Manager) startsInstalled(executable string) (bool, error) {
	installed, err := serverbundle.Inspect(m.paths)
	if err != nil {
		return false, err
	}
	next := installed.Next()
	if next == nil {
		return false, nil
	}
	own, bundled := serverbundle.Enclosing(executable)
	if bundled && serverbundle.InHome(own, m.paths) {
		return true, nil
	}
	ownRelease, release := selfupdate.ParseVersion(version.Version)
	theirs, theirRelease := next.Release()
	switch {
	case release && theirRelease && ownRelease.Compare(theirs) > 0:
		return false, fmt.Errorf("%w: Kit for Mac installed Kit Server %s in %s, and this is kit %s; update Kit for Mac, or start this kit's server in another Kit home",
			ErrInstalledServerOlder, theirs, m.paths.Home, ownRelease)
	case !release && !bundled:
		return false, nil
	}
	return true, nil
}

func (m *Manager) stage(executable string) (string, error) {
	daemonExecutable, err := stageDaemonExecutable(executable, m.paths.ServerExecutable)
	if err != nil {
		return "", fmt.Errorf("stage daemon executable: %w", err)
	}
	return daemonExecutable, nil
}

// daemonSpec is the daemon process a launcher starts.
type daemonSpec struct {
	Paths      apphome.Paths
	Executable string
	Arguments  []string
}

// startDetached starts spec as a detached process in its own session, with
// output appended to the home's server log.
// stopLaunched stops a daemon process a launch started.
type stopLaunched func(context.Context) error

func startDetached(ctx context.Context, spec daemonSpec) (stopLaunched, error) {
	logFile, err := os.OpenFile(spec.Paths.ServerLog, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open daemon log: %w", err)
	}
	defer logFile.Close()
	input, err := os.Open(os.DevNull)
	if err != nil {
		return nil, fmt.Errorf("open null input: %w", err)
	}
	defer input.Close()

	command := exec.Command(spec.Executable, spec.Arguments...)
	command.Dir = spec.Paths.Home
	command.Stdin = input
	command.Stdout = logFile
	command.Stderr = logFile
	configureDetached(command)
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if err := command.Start(); err != nil {
		return nil, fmt.Errorf("start daemon process: %w", err)
	}
	// Reap an early daemon exit while this client remains alive. If the client
	// exits first, the detached session is adopted by the platform's process reaper.
	exited := make(chan struct{})
	go func() {
		_ = command.Wait()
		close(exited)
	}()
	process := command.Process
	// The daemon is asked to stop, then killed if it hasn't after a grace
	// period.
	return func(ctx context.Context) error {
		if err := process.Signal(syscall.SIGTERM); err != nil && !errors.Is(err, os.ErrProcessDone) {
			return fmt.Errorf("stop daemon process %d: %w", process.Pid, err)
		}
		grace := time.NewTimer(detachedStopGrace)
		defer grace.Stop()
		select {
		case <-exited:
			return nil
		case <-grace.C:
		case <-ctx.Done():
		}
		if err := process.Kill(); err != nil && !errors.Is(err, os.ErrProcessDone) {
			return fmt.Errorf("kill daemon process %d: %w", process.Pid, err)
		}
		return nil
	}, nil
}

// detachedStopGrace is how long a detached daemon that didn't start in time
// has to exit after SIGTERM before it is killed.
var detachedStopGrace = 5 * time.Second

func stageDaemonExecutable(source, destination string) (string, error) {
	if filepath.Clean(source) == filepath.Clean(destination) {
		return destination, nil
	}
	input, err := os.Open(source)
	if err != nil {
		return "", fmt.Errorf("open source: %w", err)
	}
	defer input.Close()
	info, err := input.Stat()
	if err != nil {
		return "", fmt.Errorf("inspect source: %w", err)
	}
	if !info.Mode().IsRegular() {
		return "", fmt.Errorf("source %q is not a regular file", source)
	}

	temporary, err := os.CreateTemp(filepath.Dir(destination), ".kit-daemon-*")
	if err != nil {
		return "", fmt.Errorf("create temporary executable: %w", err)
	}
	temporaryPath := temporary.Name()
	closed := false
	defer func() {
		if !closed {
			_ = temporary.Close()
		}
		_ = os.Remove(temporaryPath)
	}()
	if _, err := io.Copy(temporary, input); err != nil {
		return "", fmt.Errorf("copy executable: %w", err)
	}
	if err := temporary.Chmod(0o700); err != nil {
		return "", fmt.Errorf("protect executable: %w", err)
	}
	if err := temporary.Sync(); err != nil {
		return "", fmt.Errorf("sync executable: %w", err)
	}
	if err := temporary.Close(); err != nil {
		closed = true
		return "", fmt.Errorf("close executable: %w", err)
	}
	closed = true
	if err := os.Rename(temporaryPath, destination); err != nil {
		return "", fmt.Errorf("publish executable: %w", err)
	}
	return destination, nil
}
