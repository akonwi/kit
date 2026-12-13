package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"strings"
	"time"

	kit "github.com/akonwi/kit/api"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/savedservers"
	"github.com/akonwi/kit/internal/settings"
	kittheme "github.com/akonwi/kit/internal/theme"
)

// The kinds of Invocation.
const (
	// InvocationExit is a command that already ran, or failed to parse; the
	// process exits with Invocation.ExitCode.
	InvocationExit = "exit"
	// InvocationInteractive runs the terminal client.
	InvocationInteractive = "interactive"
	// InvocationSessions picks a saved session, then runs the terminal client
	// attached to it.
	InvocationSessions = "sessions"
	// InvocationServers picks a saved server, then runs the terminal client
	// attached to it.
	InvocationServers = "servers"
)

// Invocation is a parsed command line. Headless commands run during Parse;
// interactive ones are left to the entry point.
type Invocation struct {
	Kind     string
	ExitCode int
	options  InteractiveOptions
	servers  []ServerChoice
}

// Servers lists the servers an InvocationServers picks from.
func (i Invocation) Servers() []ServerChoice { return i.servers }

// Parse runs Kit's command tree. Help, usage errors, and headless commands
// (print, auth, server, version) run here and report their exit code; the
// interactive commands are returned for the entry point to run.
func Parse(ctx context.Context, args []string, stdout, stderr io.Writer) Invocation {
	if !ForwardToInstalledKit(ctx, stderr) {
		return Invocation{Kind: InvocationExit, ExitCode: 1}
	}
	ReportIgnoredHome(args, stderr)
	invocation := Invocation{Kind: InvocationExit}
	deps := defaultCommandDependencies()
	deps.interactive = func(_ context.Context, options InteractiveOptions, _, _ io.Writer) int {
		invocation = Interactive(options)
		return 0
	}
	deps.sessions = func(_ context.Context, options InteractiveOptions, _, _ io.Writer) int {
		invocation = PickSession(options)
		return 0
	}
	deps.attach = func(ctx context.Context, options InteractiveOptions, server string, _, stderr io.Writer) int {
		invocation = AttachServer(ctx, options, server, stderr)
		return invocation.ExitCode
	}
	code := executeCommand(ctx, args, stdout, stderr, deps)
	if code != 0 || invocation.Kind == InvocationExit {
		return Invocation{Kind: InvocationExit, ExitCode: code}
	}
	return invocation
}

// Interactive is an invocation that runs the terminal client with options.
func Interactive(options InteractiveOptions) Invocation {
	return Invocation{Kind: InvocationInteractive, options: options}
}

// PickSession is an invocation that picks a saved session, then runs the
// terminal client attached to it with options.
func PickSession(options InteractiveOptions) Invocation {
	return Invocation{Kind: InvocationSessions, options: options}
}

// Exited is an invocation that already ran, or failed to, with code.
func Exited(code int) Invocation {
	return Invocation{Kind: InvocationExit, ExitCode: code}
}

// AttachServer is `kit attach SERVER` with options: the terminal client for
// the server named server, or, when server is empty, a pick of the saved
// servers. A server that can't be resolved, or no saved servers to pick
// from, is reported to stderr and yields an InvocationExit with its code.
func AttachServer(ctx context.Context, options InteractiveOptions, server string, stderr io.Writer) Invocation {
	if server == "" {
		choices, err := serverChoices(ctx)
		if err != nil {
			fmt.Fprintf(stderr, "kit: %v\n", err)
			return Exited(1)
		}
		if len(choices) == 0 {
			fmt.Fprintln(stderr, "kit: no saved servers; add one with `kit servers add NAME LOCATION`")
			return Exited(2)
		}
		return Invocation{Kind: InvocationServers, options: options, servers: choices}
	}
	target, err := resolveAttachTarget(ctx, server, stderr)
	if err != nil {
		return Exited(reportAttachError(stderr, err))
	}
	options.Server = target
	return Interactive(options)
}

// Open returns the invocation as an interactive one attached to sessionID,
// as chosen from the session picker.
func Open(invocation Invocation, sessionID string) Invocation {
	invocation.Kind = InvocationInteractive
	invocation.options.SessionID = sessionID
	return invocation
}

// Attach returns the invocation as an interactive one attached to the server
// named server, as chosen from the server picker. A server that cannot be
// resolved is reported to stderr and yields an InvocationExit.
func Attach(ctx context.Context, invocation Invocation, server string, stderr io.Writer) Invocation {
	target, err := resolveAttachTarget(ctx, server, stderr)
	if err != nil {
		return Invocation{Kind: InvocationExit, ExitCode: reportAttachError(stderr, err)}
	}
	invocation.Kind = InvocationInteractive
	invocation.options.Server = target
	invocation.servers = nil
	return invocation
}

func reportAttachError(stderr io.Writer, err error) int {
	fmt.Fprintf(stderr, "kit: %v\n", err)
	var usage usageError
	if errors.As(err, &usage) {
		return 2
	}
	return 1
}

// Environment is the local server connection and the user's settings that an
// interactive invocation runs with. A failed Open reports to stderr and sets
// ExitCode; Close releases the connection either way.
type Environment struct {
	ExitCode        int
	Client          *kit.Client
	ThemeDefinition kittheme.Definition
	// ServerHome is the server user's home directory, for abbreviating
	// server paths.
	ServerHome string

	// paths is this client's home, for settings and themes.
	paths apphome.Paths
	// serverPaths is the Kit home of an attached server on this machine, for
	// provider login; it is empty for a URL server.
	serverPaths apphome.Paths
	// server labels an attached server other than this home's own.
	server string
	// target is the attached server, for relaunching on it.
	target attachTarget
	// serverURL is the origin of a URL server.
	serverURL  string
	cwd        string
	settings   *settings.Store
	themeName  string
	diffWrap   bool
	diffLayout string
	// workspacePanes is where the client opens workspace views.
	workspacePanes string
}

// OpenEnvironment validates the working directory, connects to the server,
// and loads the user's settings and theme. This home's own server is started
// when needed; another server is only attached to.
func OpenEnvironment(ctx context.Context, invocation Invocation, stderr io.Writer) Environment {
	failed := func(code int) Environment { return Environment{ExitCode: interrupted(ctx, code)} }
	paths, err := apphome.Resolve("")
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return failed(1)
	}
	target := invocation.options.Server
	needsCWD := invocation.Kind == InvocationInteractive && invocation.options.SessionID == ""
	// A server attached by Kit home runs on this machine, so the shell's
	// working directory is meaningful to it. A URL or SSH server may not be,
	// so its directory is chosen once it reports where it runs.
	cwd := ""
	if needsCWD && !target.remote() {
		cwd, err = resolveCWD(invocation.options.CWD)
		if err != nil {
			fmt.Fprintf(stderr, "kit: %v\n", err)
			return failed(1)
		}
	}
	var serverPaths apphome.Paths
	var client *kit.Client
	switch {
	case target.own() && invocation.options.View.Kind != "":
		// A single view, from `kit --view` or `kit attach local --view`,
		// attaches to this home's server as it runs; it never starts or
		// replaces it.
		serverPaths = paths
		client, err = connectAttachTarget(ctx, attachTarget{Name: savedservers.LocalName, Home: paths.Home})
	case target.own():
		serverPaths = paths
		client, err = bootstrapLocalClient(ctx, paths)
	case target.Home != "":
		serverPaths = apphome.FromHome(target.Home)
		client, err = connectAttachTarget(ctx, target)
	default:
		client, err = connectAttachTarget(ctx, target)
	}
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return failed(1)
	}
	// A server attached by Kit home shares this machine and user. A URL or
	// SSH server reports its home, which places new sessions on another
	// machine.
	serverHome, _ := os.UserHomeDir()
	if target.remote() {
		infoContext, cancel := context.WithTimeout(ctx, 3*time.Second)
		info, err := client.Server(infoContext)
		cancel()
		if err == nil && needsCWD {
			cwd, err = serverCWD(info, target.Name, invocation.options.CWD)
		} else if err != nil {
			err = fmt.Errorf("inspect server %q: %w", target.Name, err)
		}
		if err != nil {
			client.Close()
			fmt.Fprintf(stderr, "kit: %v\n", err)
			return failed(1)
		}
		serverHome = info.Home
	}
	settingsStore, err := settings.NewStore(paths.Settings)
	if err != nil {
		client.Close()
		fmt.Fprintf(stderr, "kit: configure settings: %v\n", err)
		return failed(1)
	}
	loadedSettings, settingsWarnings, err := settingsStore.Load()
	if err != nil {
		fmt.Fprintf(stderr, "kit: load settings: %v; using system theme\n", err)
		loadedSettings.Theme = kittheme.SystemName
	}
	for _, warning := range settingsWarnings {
		fmt.Fprintf(stderr, "kit: %v\n", warning)
	}
	var themeDefinition kittheme.Definition
	if loadedSettings.Theme != kittheme.SystemName {
		var diagnostics []kittheme.Diagnostic
		themeDefinition, diagnostics, err = kittheme.Load(paths.Themes, loadedSettings.Theme)
		if err != nil {
			fmt.Fprintf(stderr, "kit: load theme %q: %v; using system theme\n", loadedSettings.Theme, err)
			loadedSettings.Theme = kittheme.SystemName
			themeDefinition = kittheme.Definition{}
		} else {
			for _, diagnostic := range diagnostics {
				fmt.Fprintf(stderr, "kit: theme %q: %v\n", loadedSettings.Theme, diagnostic)
			}
		}
	}
	return Environment{
		Client:          client,
		ThemeDefinition: themeDefinition,
		ServerHome:      serverHome,
		paths:           paths,
		serverPaths:     serverPaths,
		server:          target.Name,
		target:          target,
		serverURL:       target.URL,
		cwd:             cwd,
		settings:        settingsStore,
		themeName:       loadedSettings.Theme,
		diffWrap:        loadedSettings.DiffWrapLines,
		diffLayout:      loadedSettings.DiffLayout,
		workspacePanes:  loadedSettings.WorkspacePanes,
	}
}

// Close releases the server connection.
func (e Environment) Close() {
	if e.Client != nil {
		e.Client.Close()
	}
}

// Prepared is an interactive invocation ready to run as Options. A failed
// Prepare reports to stderr and sets ExitCode.
type Prepared struct {
	ExitCode int
	Options  TUIOptions

	client      *kit.Client
	temporaryID string
	target      attachTarget
}

// Prepare resolves the session to attach, reads the server's providers, and
// configures login, producing the terminal client's options.
func (e Environment) Prepare(ctx context.Context, invocation Invocation, stderr io.Writer) Prepared {
	failed := func(code int) Prepared { return Prepared{ExitCode: interrupted(ctx, code)} }
	options := invocation.options
	cwd := e.cwd
	var err error
	if options.Temporary && options.NewSessionID == "" {
		options.NewSessionID, err = identifier.New("session_")
		if err != nil {
			fmt.Fprintf(stderr, "kit: prepare temporary session: %v\n", err)
			return failed(1)
		}
	}
	if options.SessionID != "" {
		resolveContext, resolveCancel := context.WithTimeout(ctx, 3*time.Second)
		selected, resolveErr := e.Client.ResolveSession(resolveContext, options.SessionID)
		resolveCancel()
		if resolveErr != nil {
			fmt.Fprintf(stderr, "kit: resolve session: %v\n", resolveErr)
			return failed(1)
		}
		options.SessionID = selected.ID
		cwd = selected.CWD
	}

	probeContext, probeCancel := context.WithTimeout(ctx, 3*time.Second)
	info, err := e.Client.Server(probeContext)
	probeCancel()
	if err != nil {
		fmt.Fprintf(stderr, "kit: inspect server providers: %v\n", err)
		return failed(1)
	}
	providers := providerSet(info.Providers)
	authenticated := len(providers) > 0
	if options.Model != "" {
		provider, _, _ := strings.Cut(options.Model, "/")
		authenticated = authenticated && providers[provider]
	}
	// Logins run on the server, which stores their credentials.
	return e.prepared(ctx, options, cwd, providers, authenticated,
		serverDeviceLogin{client: e.Client}, serverBrowserLogin{client: e.Client}, serverAPIKeyLogin{client: e.Client},
		serverLogout{client: e.Client})
}

// prepared assembles the terminal client's options.
func (e Environment) prepared(
	ctx context.Context, options InteractiveOptions, cwd string,
	providers map[string]bool, authenticated bool,
	login DeviceLogin, browserLogin BrowserLogin, apiKeyLogin APIKeyLogin,
	logout ProviderLogout,
) Prepared {
	prepared := Prepared{
		Options: TUIOptions{
			Context:               ctx,
			Client:                e.Client,
			Server:                e.server,
			PairingURLs:           e.pairingURLs(),
			CWD:                   cwd,
			ServerHome:            e.ServerHome,
			Location:              homeRelative(e.ServerHome, cwd),
			ResolveLocation:       func(_ context.Context, cwd string) string { return homeRelative(e.ServerHome, cwd) },
			Model:                 options.Model,
			Thinking:              options.Thinking,
			AvailableProviders:    providers,
			Authenticated:         authenticated,
			SessionID:             options.SessionID,
			NewSessionID:          options.NewSessionID,
			NewSessionName:        options.Name,
			TemporarySession:      options.Temporary,
			Login:                 login,
			BrowserLogin:          browserLogin,
			APIKeyLogin:           apiKeyLogin,
			Logout:                logout,
			ThemeName:             e.themeName,
			ThemeDefinition:       e.ThemeDefinition,
			ThemeService:          interactiveThemeService{directory: e.paths.Themes, settings: e.settings},
			DiffWrapLines:         e.diffWrap,
			DiffLayout:            e.diffLayout,
			DiffPreferenceService: interactiveDiffPreferenceService{settings: e.settings},
			Relaunch:              &Relaunch{},
		},
		client: e.Client,
		target: e.target,
	}
	prepared.Options.View = options.View
	prepared.Options.WorkspacePanes = e.workspacePanes
	prepared.Options.WorkspacePaneService = interactiveWorkspacePaneService{settings: e.settings}
	if executable, err := os.Executable(); err == nil {
		prepared.Options.Views = &ViewLauncher{executable: executable, home: e.paths.Home, target: e.target}
	}
	if options.Temporary {
		prepared.temporaryID = options.NewSessionID
	}
	return prepared
}

// pairingURLs lists the URLs that reach the attached server.
func (e Environment) pairingURLs() []string {
	if e.serverURL != "" {
		return []string{e.serverURL}
	}
	return homeServedURLs(e.serverPaths, nil)
}

// serverCWD chooses the working directory of a new session on a URL server:
// the requested or shell directory when the server shares this machine,
// otherwise the requested directory on the server, or its home by default.
func serverCWD(info kit.ServerInfo, server, requested string) (string, error) {
	if info.SameMachine {
		return resolveCWD(requested)
	}
	if requested == "" || requested == "~" || strings.HasPrefix(requested, "~/") {
		if info.Home == "" {
			return "", fmt.Errorf("server %q did not report its home directory; pass --cwd with an absolute path on that machine", server)
		}
		requested = info.Home + strings.TrimPrefix(requested, "~")
	}
	if !path.IsAbs(requested) {
		return "", usagef("--cwd %q must be an absolute path on server %q, or start with ~/", requested, server)
	}
	return path.Clean(requested), nil
}

// Finish disposes a temporary session and returns the process exit code for
// a terminal client that ended with failure, or with no failure when empty.
// A client that asked to relaunch after an update is replaced by the newly
// installed Kit instead of returning.
func (p Prepared) Finish(ctx context.Context, failure string, stderr io.Writer) int {
	if p.temporaryID != "" {
		cleanupContext, cleanupCancel := context.WithTimeout(context.Background(), 10*time.Second)
		cleanupErr := cleanupTemporarySession(cleanupContext, p.client, p.temporaryID)
		cleanupCancel()
		if cleanupErr != nil {
			fmt.Fprintf(stderr, "kit: dispose temporary session: %v\n", cleanupErr)
			if failure == "" {
				return interrupted(ctx, 1)
			}
		}
	}
	if failure != "" {
		fmt.Fprintf(stderr, "kit: terminal UI: %s\n", failure)
		return interrupted(ctx, 1)
	}
	if ctx.Err() != nil {
		return 130
	}
	if request, requested := p.Options.Relaunch.take(); requested {
		return p.relaunch(ctx, request, stderr)
	}
	return 0
}

// PickerFailure reports a session or server picker that could not run and
// returns the exit code.
func PickerFailure(ctx context.Context, failure string, stderr io.Writer) int {
	if ctx.Err() != nil {
		return 130
	}
	fmt.Fprintf(stderr, "kit: picker: %s\n", failure)
	return 1
}

// interrupted reports a failure caused by a cancelled command as an
// interruption, as Parse does for headless commands.
func interrupted(ctx context.Context, code int) int {
	if code == 1 && errors.Is(ctx.Err(), context.Canceled) {
		return 130
	}
	return code
}
