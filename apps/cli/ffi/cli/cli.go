// Package cli holds the Go commands of Kit's command line that are not yet
// written in Ard: `kit server`'s lifecycle and the daemon role, `kit acp`,
// handing a command to an installed Kit Server, and the provider login
// services the terminal client runs. The command tree and every other
// command are Ard.
package cli

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"runtime"
	"strconv"
	"strings"
	"time"

	kit "github.com/akonwi/kit/api"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/clienttransport"
	"github.com/akonwi/kit/internal/daemonctl"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/localdiscovery"
	kitserver "github.com/akonwi/kit/internal/server"
	"github.com/akonwi/kit/internal/serverbundle"
	"github.com/akonwi/kit/internal/serverlisten"
	"github.com/akonwi/kit/internal/serverstatus"
	"github.com/akonwi/kit/internal/shellenv"
	"github.com/akonwi/kit/internal/version"
)

// ConnectLocalServer connects to this home's server, starting it as `kit`
// does.
func ConnectLocalServer(ctx context.Context) (*kit.Client, error) {
	paths, err := apphome.Resolve("")
	if err != nil {
		return nil, err
	}
	return bootstrapLocalClient(ctx, paths)
}

func bootstrapLocalClient(ctx context.Context, paths apphome.Paths) (*kit.Client, error) {
	client, err := bootstrapLocalClientWith(ctx,
		func(startContext context.Context) error {
			if _, err := daemonctl.NewManager(paths).Ensure(startContext); err != nil {
				return err
			}
			// A start may have made a newer installed version current.
			runCurrentKit(paths, os.Stderr)
			return nil
		},
		func(connectContext context.Context) (*kit.Client, error) {
			return kit.Connect(connectContext, kit.Local())
		},
	)
	if err != nil {
		return nil, err
	}
	return client, nil
}

func bootstrapLocalClientWith(
	ctx context.Context,
	ensure func(context.Context) error,
	connect func(context.Context) (*kit.Client, error),
) (*kit.Client, error) {
	startContext, startCancel := context.WithTimeout(ctx, daemonctl.EnsureTimeout+2*time.Second)
	err := ensure(startContext)
	startCancel()
	if err != nil {
		return nil, fmt.Errorf("start local server: %w", err)
	}
	connectContext, connectCancel := context.WithTimeout(ctx, 3*time.Second)
	defer connectCancel()
	client, err := connect(connectContext)
	if err != nil {
		return nil, fmt.Errorf("connect local client: %w", err)
	}
	return client, nil
}

// ReportIgnoredHome says when a build bound to a channel ignores a KIT_HOME
// that looks meant for it, such as a scratch home, since it reads
// KIT_DEV_HOME instead (ADR 0047). A server is given its home explicitly.
func ReportIgnoredHome(args []string, stderr io.Writer) {
	if len(args) > 0 && args[0] == "__server" {
		return
	}
	paths, err := apphome.Resolve("")
	if err != nil {
		return
	}
	if ignored, ok := apphome.IgnoredHome(paths); ok {
		fmt.Fprintf(stderr, "kit: ignoring %s=%s; a build for channel %s uses %s (set %s to choose another home)\n",
			apphome.EnvHome, ignored, version.Channel, paths.Home, apphome.EnvDevHome)
	}
}

// RunInternalServer runs the daemon as the hidden `kit __server` command,
// parsing its own flags from args.
func RunInternalServer(ctx context.Context, args []string, stderr io.Writer) int {
	flags := flag.NewFlagSet("__server", flag.ContinueOnError)
	flags.SetOutput(stderr)
	home := flags.String("home", "", "Kit home directory")
	listen := flags.String("listen", "", "listen address overriding server.listen")
	if err := flags.Parse(args); err != nil {
		return 2
	}
	if flags.NArg() != 0 {
		fmt.Fprintln(stderr, "kit: __server accepts no positional arguments")
		return 2
	}
	paths, err := apphome.Resolve(*home)
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return 1
	}
	logger := slog.New(slog.NewTextHandler(stderr, &slog.HandlerOptions{Level: slog.LevelInfo}))
	var environmentWarning string
	if runtime.GOOS == "darwin" {
		environmentWarning = useLoginShellEnvironment(ctx, logger)
	}
	if err := kitserver.Run(ctx, kitserver.RunOptions{Paths: paths, Logger: logger, Listen: *listen, RefreshModelCatalog: true, EnvironmentWarning: environmentWarning}); err != nil {
		if errors.Is(err, kitserver.ErrAlreadyRunning) {
			fmt.Fprintln(stderr, "kit: local daemon is already running")
			return 2
		}
		fmt.Fprintf(stderr, "kit: local daemon failed: %v\n", err)
		return 1
	}
	return 0
}

// useLoginShellEnvironment gives the daemon the user's login-shell
// environment, which its tools, shell commands, and MCP servers inherit,
// whoever started it (ADR 0076). When the shell can't be read, the daemon
// runs with what it inherited plus Homebrew's directories on PATH, and
// returns a warning for clients to show. The warning names no detail, which
// may include what the user's shell printed; the server log has it.
func useLoginShellEnvironment(ctx context.Context, logger *slog.Logger) string {
	var warning string
	environment, err := shellenv.Resolve(ctx, os.Environ())
	if err != nil {
		logger.Warn("couldn't read the login-shell environment; using the inherited one with Homebrew on PATH", "error", err)
		warning = loginShellWarning
	} else {
		logger.Info("using the login-shell environment", "path", lookupEnvironment(environment, "PATH"))
	}
	if err := shellenv.Replace(environment); err != nil {
		logger.Warn("couldn't apply the login-shell environment", "error", err)
		warning = loginShellWarning
	}
	return warning
}

// loginShellWarning tells clients the server runs without the login-shell
// environment.
const loginShellWarning = "Kit couldn't read your login shell's environment, so commands may not find programs your terminal does. The server log says why."

// lookupEnvironment returns the last value of name in environment.
func lookupEnvironment(environment []string, name string) string {
	for i := len(environment) - 1; i >= 0; i-- {
		if key, value, ok := strings.Cut(environment[i], "="); ok && key == name {
			return value
		}
	}
	return ""
}

// errForegroundRestart explains why Kit does not restart a foreground server.
const errForegroundRestart = "the server runs in the foreground with `kit server run`; restart it with whatever started it, such as its service manager"

// runningInForeground reports whether this home's running server was started
// with `kit server run`.
func runningInForeground(ctx context.Context, paths apphome.Paths) bool {
	registry, _, err := daemonctl.NewManager(paths).Status(ctx)
	return err == nil && registry.Foreground
}

// runForegroundServer runs this home's server in the foreground until ctx
// ends, logging to stderr, for containers and service managers. Clients
// discover it as they do a daemon, and `kit server stop` ends it.
func runForegroundServer(ctx context.Context, paths apphome.Paths, listen string, stderr io.Writer) int {
	if listen != "" {
		if _, err := serverlisten.Parse(listen); err != nil {
			fmt.Fprintf(stderr, "kit: %v\n", err)
			return 2
		}
	}
	logger := slog.New(slog.NewTextHandler(stderr, &slog.HandlerOptions{Level: slog.LevelInfo}))
	err := kitserver.Run(ctx, kitserver.RunOptions{Paths: paths, Logger: logger, Listen: listen, Foreground: true, RefreshModelCatalog: true})
	switch {
	case errors.Is(err, kitserver.ErrAlreadyRunning):
		fmt.Fprintln(stderr, "kit: a server is already running for this Kit home; stop it with `kit server stop`")
		return 1
	case err != nil:
		fmt.Fprintf(stderr, "kit: server failed: %v\n", err)
		return 1
	}
	return 0
}

// RunServer runs `kit server` with args after `server`: start, status, stop,
// restart, or run, and their flags.
func RunServer(ctx context.Context, args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		fmt.Fprintln(stderr, "usage: kit server <start|status|stop|restart|run|update>")
		return 2
	}
	paths, err := apphome.Resolve("")
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return 1
	}
	if args[0] == "run" {
		switch {
		case len(args) == 1:
			return runForegroundServer(ctx, paths, "", stderr)
		case len(args) == 3 && args[1] == "--listen":
			return runForegroundServer(ctx, paths, args[2], stderr)
		default:
			return serverUsage(stderr)
		}
	}
	var options []daemonctl.Option
	if (args[0] == "start" || args[0] == "restart") && len(args) == 3 && args[1] == "--listen" {
		address, err := serverlisten.Parse(args[2])
		if err != nil {
			fmt.Fprintf(stderr, "kit: %v\n", err)
			return 2
		}
		options = append(options, daemonctl.WithListen(address))
		args = args[:1]
	}
	manager := daemonctl.NewManager(paths, options...)

	switch args[0] {
	case "start":
		if len(args) != 1 {
			return serverUsage(stderr)
		}
		operationContext, cancel := context.WithTimeout(ctx, daemonctl.EnsureTimeout+2*time.Second)
		defer cancel()
		registry, err := manager.Ensure(operationContext)
		if err != nil {
			fmt.Fprintf(stderr, "kit: start server: %v\n", err)
			return 1
		}
		fmt.Fprintf(stdout, "server running: pid %d, %s\n", registry.PID, registry.URL)
		return 0
	case "status":
		asJSON := len(args) == 2 && args[1] == "--json"
		if len(args) != 1 && !asJSON {
			return serverUsage(stderr)
		}
		operationContext, cancel := context.WithTimeout(ctx, 3*time.Second)
		defer cancel()
		registry, connection, health, err := manager.StatusConnection(operationContext)
		if err != nil {
			fmt.Fprintf(stderr, "server unavailable: %v\n", err)
			return 1
		}
		if asJSON {
			return writeServerStatusJSON(stdout, stderr, paths, registry, connection, health)
		}
		writeServerStatus(stdout, registry, health)
		return 0
	case "stop":
		conditions, ok := parseStopConditions(args[1:])
		if !ok {
			return serverUsage(stderr)
		}
		operationContext, cancel := context.WithTimeout(ctx, daemonctl.StopTimeout)
		defer cancel()
		if err := manager.StopWhen(operationContext, conditions); err != nil {
			return reportRefusedStop(stderr, err, "stop", "stopped")
		}
		fmt.Fprintln(stdout, "server stopped")
		return 0
	case "restart":
		conditions, ok := parseStopConditions(args[1:])
		if !ok {
			return serverUsage(stderr)
		}
		operationContext, cancel := context.WithTimeout(ctx, daemonctl.RestartTimeout+2*time.Second)
		defer cancel()
		if runningInForeground(operationContext, paths) {
			fmt.Fprintln(stderr, "kit: "+errForegroundRestart)
			return 1
		}
		if err := manager.CheckStart(); err != nil {
			fmt.Fprintf(stderr, "kit: restart server: %v\n", err)
			return 1
		}
		if err := manager.StopWhen(operationContext, conditions); err != nil {
			return reportRefusedStop(stderr, err, "restart", "restarted")
		}
		registry, err := manager.Ensure(operationContext)
		if err != nil {
			fmt.Fprintf(stderr, "kit: restart server: %v\n", err)
			return 1
		}
		fmt.Fprintf(stdout, "server restarted: pid %d, %s\n", registry.PID, registry.URL)
		return 0
	default:
		return serverUsage(stderr)
	}
}

func writeServerStatus(output io.Writer, registry localdiscovery.Registry, health daemonctl.Health) {
	// A dev build's home is not the familiar default, so name it wherever a
	// daemon is described.
	if paths, err := apphome.Resolve(""); err == nil {
		fmt.Fprintf(output, "home: %s\n", paths.Home)
	}
	fmt.Fprintf(output, "server running: pid %d, %s\n", registry.PID, registry.URL)
	fmt.Fprintf(output, "daemon: version %s, protocol %d\n", registry.KitVersion, registry.ProtocolVersion)
	fmt.Fprintf(output, "client: version %s, protocol %d\n", version.Version, version.SessionProtocolVersion)
	if health.DatabaseReady {
		fmt.Fprintln(output, "database: ready")
	} else {
		fmt.Fprintln(output, "database: not ready")
	}
	if activity := health.Activity; activity != nil {
		fmt.Fprintf(output, "sessions: %d working, %d waiting on you\n", activity.Working, activity.Waiting)
	}
	if health.EnvironmentWarning != "" {
		fmt.Fprintf(output, "environment: %s\n", health.EnvironmentWarning)
	}
	if err := clienttransport.CheckCompatibility(registry.ProtocolVersion, registry.KitVersion); err != nil {
		fmt.Fprintf(output, "compatibility: %v\n", err)
	} else {
		fmt.Fprintln(output, "compatibility: compatible")
	}
	if paths, err := apphome.Resolve(""); err == nil {
		if waiting := waitingVersion(paths); waiting != "" {
			fmt.Fprintf(output, "waiting: Kit Server %s, which `kit server restart` runs\n", waiting)
		}
	}
}

// waitingVersion is the version of a newer Kit Server waiting for this
// home's server to restart, or empty.
func waitingVersion(paths apphome.Paths) string {
	installed, err := serverbundle.Inspect(paths)
	if err != nil || installed.Waiting == nil {
		return ""
	}
	return installed.Waiting.Version
}

// writeServerStatusJSON prints the status report programs read, such as the
// SSH connector on another machine. It includes the local token.
func writeServerStatusJSON(stdout, stderr io.Writer, paths apphome.Paths, registry localdiscovery.Registry, connection clienttransport.Connection, health daemonctl.Health) int {
	report := serverstatus.Report{
		Home: paths.Home, PID: registry.PID, URL: registry.URL,
		KitVersion: registry.KitVersion, ProtocolVersion: registry.ProtocolVersion, InstanceID: registry.InstanceID,
		DatabaseReady: health.DatabaseReady, Token: connection.Token,
		WaitingVersion: waitingVersion(paths), EnvironmentWarning: health.EnvironmentWarning,
	}
	if activity := health.Activity; activity != nil {
		report.Activity = &serverstatus.Activity{Working: activity.Working, Waiting: activity.Waiting}
	}
	encoded, err := json.Marshal(report)
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return 1
	}
	fmt.Fprintln(stdout, string(encoded))
	return 0
}

func serverUsage(output io.Writer) int {
	fmt.Fprintln(output, "usage: kit server <start|status [--json]|stop [--if-idle] [--pid N]|restart [--if-idle] [--pid N]|run> [--listen host:port]")
	return 2
}

// reportRefusedStop says why the stop of `kit server <verb>` failed, where
// verb is stop or restart and done its past tense, and returns the exit
// code: refusedExit when the server didn't meet --if-idle or --pid and keeps
// running.
func reportRefusedStop(stderr io.Writer, err error, verb, done string) int {
	var busy *clienttransport.ServerBusyError
	switch {
	case errors.As(err, &busy):
		fmt.Fprintf(stderr, "kit: the server keeps running: %d sessions are working and %d are waiting on you\n", busy.Activity.Working, busy.Activity.Waiting)
		return refusedExit
	case errors.Is(err, daemonctl.ErrServerReplaced):
		fmt.Fprintf(stderr, "kit: nothing was %s: %v\n", done, err)
		return refusedExit
	case errors.Is(err, httpapi.ErrOperationNotServed):
		fmt.Fprintf(stderr, "kit: the server keeps running: it is too old to %s only when idle; %s it with `kit server %s`\n", verb, verb, verb)
		return 1
	}
	fmt.Fprintf(stderr, "kit: stop server: %v\n", err)
	return 1
}

// parseStopConditions reads `kit server stop`'s and `restart`'s --if-idle
// and --pid.
func parseStopConditions(args []string) (daemonctl.StopConditions, bool) {
	var conditions daemonctl.StopConditions
	for index := 0; index < len(args); index++ {
		switch {
		case args[index] == "--if-idle" && !conditions.IfIdle:
			conditions.IfIdle = true
		case args[index] == "--pid" && conditions.PID == 0 && index+1 < len(args):
			pid, err := strconv.Atoi(args[index+1])
			if err != nil || pid < 1 {
				return conditions, false
			}
			conditions.PID = pid
			index++
		default:
			return conditions, false
		}
	}
	return conditions, true
}

// refusedExit is how `kit server stop` and `restart` exit when the server
// doesn't meet --if-idle or --pid and keeps running, so programs such as Kit
// for Mac and the Homebrew cask can tell it from a failure.
const refusedExit = 3
