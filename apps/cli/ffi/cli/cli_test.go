package cli

import (
	"bytes"
	"context"
	"io"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/clienttransport"
	"github.com/akonwi/kit/internal/daemonctl"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/serverstatus"
	"github.com/akonwi/kit/internal/version"
)

func TestServerStatusShowsDaemonAndClientCompatibility(t *testing.T) {
	const compatibleVerdict = "compatibility: compatible"
	for _, tc := range []struct {
		name     string
		protocol int
		release  string
		ready    bool
		verdict  string
	}{
		{name: "compatible", protocol: version.SessionProtocolVersion, release: version.Version, ready: true, verdict: compatibleVerdict},
		{name: "different release on the same protocol", protocol: version.SessionProtocolVersion, release: "0.0.1-other", ready: true, verdict: compatibleVerdict},
		{name: "older daemon", protocol: version.SessionProtocolVersion - 1, release: version.Version, ready: true, verdict: "compatibility: local daemon is incompatible (server_protocol_older)"},
		{name: "newer daemon", protocol: version.SessionProtocolVersion + 1, release: version.Version, ready: true, verdict: "compatibility: local daemon is incompatible (client_protocol_older)"},
		{name: "unready incompatible daemon", protocol: version.SessionProtocolVersion - 1, release: version.Version, verdict: "compatibility: local daemon is incompatible (server_protocol_older)"},
		{name: "unready compatible daemon", protocol: version.SessionProtocolVersion, release: version.Version, verdict: compatibleVerdict},
	} {
		t.Run(tc.name, func(t *testing.T) {
			home := t.TempDir()
			// The home an invocation uses is part of its status, so a dev
			// build's isolated state is never mistaken for production.
			t.Setenv("KIT_HOME", home)
			registry := localdiscovery.Registry{PID: 42, URL: "http://127.0.0.1:2345", KitVersion: tc.release, ProtocolVersion: tc.protocol}
			var output bytes.Buffer
			writeServerStatus(&output, registry, daemonctl.Health{DatabaseReady: tc.ready})
			readiness := "database: not ready\n"
			if tc.ready {
				readiness = "database: ready\n"
			}
			wantPrefix := "home: " + home + "\n" +
				"server running: pid 42, http://127.0.0.1:2345\n" +
				"daemon: version " + tc.release + ", protocol " + strconv.Itoa(tc.protocol) + "\n" +
				"client: version " + version.Version + ", protocol " + strconv.Itoa(version.SessionProtocolVersion) + "\n" + readiness
			if !strings.HasPrefix(output.String(), wantPrefix) || !strings.HasPrefix(strings.TrimPrefix(output.String(), wantPrefix), tc.verdict) {
				t.Fatalf("status = %q, want prefix %q and verdict %q", output.String(), wantPrefix, tc.verdict)
			}
		})
	}
}

func TestServerStatusJSONIsTheReportProgramsRead(t *testing.T) {
	paths := apphome.Paths{Home: "/home/me/.kit"}
	registry := localdiscovery.Registry{PID: 42, URL: "http://127.0.0.1:2345", KitVersion: "0.48.0", ProtocolVersion: 47, InstanceID: "instance_1"}
	var stdout bytes.Buffer
	code := writeServerStatusJSON(&stdout, io.Discard, paths, registry, clienttransport.Connection{Token: "secret"}, daemonctl.Health{DatabaseReady: true})
	want := `{"home":"/home/me/.kit","pid":42,"url":"http://127.0.0.1:2345","kitVersion":"0.48.0","protocolVersion":47,"instanceId":"instance_1","databaseReady":true,"token":"secret"}` + "\n"
	if code != 0 || stdout.String() != want {
		t.Fatalf("exit %d, output %q", code, stdout.String())
	}
	if _, err := serverstatus.Decode(stdout.Bytes()); err != nil {
		t.Fatalf("the report does not decode: %v", err)
	}
}

func TestServerStatusReportsActivityAndAnEnvironmentWarning(t *testing.T) {
	t.Setenv("KIT_HOME", t.TempDir())
	registry := localdiscovery.Registry{PID: 42, URL: "http://127.0.0.1:2345", KitVersion: version.Version, ProtocolVersion: version.SessionProtocolVersion, InstanceID: "instance_1"}
	health := daemonctl.Health{DatabaseReady: true, Activity: &httpapi.ServerActivity{Working: 2, Waiting: 1}, EnvironmentWarning: loginShellWarning}
	var output bytes.Buffer
	writeServerStatus(&output, registry, health)
	want := "database: ready\n" +
		"sessions: 2 working, 1 waiting on you\n" +
		"environment: " + loginShellWarning + "\n" +
		"compatibility: compatible\n"
	if !strings.HasSuffix(output.String(), want) {
		t.Fatalf("status = %q, want it to end %q", output.String(), want)
	}

	var stdout bytes.Buffer
	code := writeServerStatusJSON(&stdout, io.Discard, apphome.Paths{Home: "/home/me/.kit"}, registry, clienttransport.Connection{Token: "secret"}, health)
	report, err := serverstatus.Decode(stdout.Bytes())
	if code != 0 || err != nil {
		t.Fatalf("exit %d, %v: %q", code, err, stdout.String())
	}
	if report.Activity == nil || *report.Activity != (serverstatus.Activity{Working: 2, Waiting: 1}) || report.EnvironmentWarning != loginShellWarning {
		t.Fatalf("report = %+v, activity %+v", report, report.Activity)
	}
}

func TestRunVersion(t *testing.T) {
	// Resolving a home reads the environment, so this test owns it.
	var stdout bytes.Buffer
	var stderr bytes.Buffer
	code := Parse(context.Background(), []string{"version"}, &stdout, &stderr).ExitCode
	if code != 0 {
		t.Fatalf("exit code = %d, stderr = %q", code, stderr.String())
	}
	if !strings.HasPrefix(stdout.String(), "kit ") {
		t.Fatalf("stdout = %q, want version", stdout.String())
	}
}

func TestRunVersionNamesANonDefaultHome(t *testing.T) {
	// A home other than the shared one is worth naming, so nobody has to guess
	// which state a binary owns.
	isolated := t.TempDir()
	t.Setenv("KIT_HOME", isolated)

	var stdout bytes.Buffer
	code := Parse(context.Background(), []string{"version"}, &stdout, io.Discard).ExitCode
	if code != 0 {
		t.Fatalf("exit code = %d", code)
	}
	if want := "home: " + isolated + "\n"; !strings.HasSuffix(stdout.String(), want) {
		t.Fatalf("stdout = %q, want it to end with the resolved home %q", stdout.String(), isolated)
	}
}

func TestChannelBuildNamesTheKITHOMEItIgnores(t *testing.T) {
	// A channel-bound build reads KIT_DEV_HOME, so a scratch KIT_HOME meant
	// for it is ignored, and it says so; the shared one every agent shell
	// inherits is ignored quietly. Resolving a home reads version.Channel,
	// so this test owns it.
	fakeHome := t.TempDir()
	t.Setenv("HOME", fakeHome)
	t.Setenv("KIT_DEV_HOME", "")
	version.Channel = "dev"
	defer func() { version.Channel = "" }()
	channelHome := filepath.Join(fakeHome, ".local/state/kit/dev/home")
	scratch := filepath.Join(t.TempDir(), "scratch")

	for _, test := range []struct{ kitHome, stderr string }{
		{scratch, "kit: ignoring KIT_HOME=" + scratch + "; a build for channel dev uses " + channelHome +
			" (set KIT_DEV_HOME to choose another home)\n"},
		{filepath.Join(fakeHome, ".kit"), ""},
	} {
		t.Setenv("KIT_HOME", test.kitHome)
		var stdout, stderr bytes.Buffer
		if code := Parse(context.Background(), []string{"version"}, &stdout, &stderr).ExitCode; code != 0 {
			t.Fatalf("exit code = %d, stderr = %q", code, stderr.String())
		}
		// The notice goes to stderr alone, so output a program reads stays
		// exactly what it was.
		if want := "kit " + version.Version + " (" + version.Commit + ")\nhome: " + channelHome + "\n"; stdout.String() != want {
			t.Errorf("KIT_HOME=%s: stdout = %q, want %q", test.kitHome, stdout.String(), want)
		}
		if stderr.String() != test.stderr {
			t.Errorf("KIT_HOME=%s: stderr = %q, want %q", test.kitHome, stderr.String(), test.stderr)
		}
	}
}

func TestRunVersionLeavesTheSharedHomeUnnamed(t *testing.T) {
	// The familiar default needs no announcement; naming it on every run would
	// be noise.
	fakeHome := t.TempDir()
	t.Setenv("HOME", fakeHome)
	t.Setenv("KIT_HOME", filepath.Join(fakeHome, ".kit"))

	var stdout bytes.Buffer
	code := Parse(context.Background(), []string{"version"}, &stdout, io.Discard).ExitCode
	if code != 0 {
		t.Fatalf("exit code = %d", code)
	}
	if strings.Contains(stdout.String(), "home:") {
		t.Fatalf("stdout = %q, want no home line for the shared default", stdout.String())
	}
}

func TestRunHelp(t *testing.T) {
	t.Parallel()

	var stdout bytes.Buffer
	var stderr bytes.Buffer
	code := Parse(context.Background(), []string{"help"}, &stdout, &stderr).ExitCode
	if code != 0 {
		t.Fatalf("exit code = %d, stderr = %q", code, stderr.String())
	}
	const expected = `A native terminal coding agent

Usage:
  kit [flags]
  kit [command]

Available Commands:
  acp         Serve the Agent Client Protocol on stdin and stdout
  attach      Launch the TUI for another Kit server
  auth        Manage provider credentials
  help        Help about any command
  new         Create a persisted session and launch the TUI
  pair        Print a pairing link for another device
  print       Run one headless turn
  server      Manage the local Kit server
  servers     Manage the servers kit attach connects to
  sessions    Manage and open saved sessions
  update      Update Kit to the newest release
  version     Print version information

Flags:
      --annotation uint       with --view diff, file, or host-file, the annotation to reveal
      --conversation string   with --view subagent, the conversation to show
      --cwd string            working directory used for session lookup or creation
  -h, --help                  help for kit
      --line int              with --view file or host-file, the line to show
      --model string          override the startup provider/model
      --path string           with --view file or host-file, the file to show
  -s, --session string        open a long or unambiguous short session ID
      --temp                  use a temporary session discarded on exit
      --thinking string       override the startup reasoning level
  -v, --version               print version information
      --view string           show only one view of the session: diff, file, host-file, subagent, or scratchpad

Use "kit [command] --help" for more information about a command.
`
	if stdout.String() != expected || stderr.Len() != 0 {
		t.Fatalf("help output:\nstdout=%q\nstderr=%q", stdout.String(), stderr.String())
	}
}

func TestPrintHelpIsExactAndDoesNotRunPrint(t *testing.T) {
	t.Parallel()
	deps := commandDependencies{print: func(context.Context, printOptions, io.Writer, io.Writer) int {
		t.Fatal("print ran while rendering help")
		return 1
	}}
	var stdout, stderr bytes.Buffer
	code := executeCommand(context.Background(), []string{"print", "--help"}, &stdout, &stderr, deps)
	if code != 0 {
		t.Fatalf("exit code = %d, stderr = %q", code, stderr.String())
	}
	const expected = `Run one headless turn

Usage:
  kit print [--] PROMPT... [flags]

Flags:
      --cwd string        working directory used for session lookup or creation
  -h, --help              help for print
      --model string      provider/model to use
      --name string       initial name when --new creates a session
      --new               create a persisted session instead of resuming
  -s, --session string    continue a long or unambiguous short session ID
      --temp              use a temporary session discarded on exit
      --thinking string   reasoning level to use
`
	if stdout.String() != expected || stderr.Len() != 0 {
		t.Fatalf("print help:\nstdout=%q\nstderr=%q", stdout.String(), stderr.String())
	}
	stdout.Reset()
	stderr.Reset()
	code = executeCommand(context.Background(), []string{"help", "print"}, &stdout, &stderr, deps)
	if code != 0 || stdout.String() != expected || stderr.Len() != 0 {
		t.Fatalf("help print output: exit=%d stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
}

func TestPrintCommandBuildsPromptFromStdinAndPositionals(t *testing.T) {
	t.Parallel()
	var captured printOptions
	deps := commandDependencies{
		stdin: strings.NewReader("piped context"), stdinIsTerminal: func() bool { return false },
		print: func(_ context.Context, options printOptions, _, _ io.Writer) int {
			captured = options
			return 0
		},
	}
	var stdout, stderr bytes.Buffer
	code := executeCommand(context.Background(), []string{"print", "--temp", "review", "this"}, &stdout, &stderr, deps)
	if code != 0 || stderr.Len() != 0 {
		t.Fatalf("exit code = %d, stderr = %q", code, stderr.String())
	}
	if captured.Prompt != "piped context\nreview this" || !captured.Temporary {
		t.Fatalf("print options = %+v", captured)
	}
}

func TestInteractiveCommandsProjectValidatedOptions(t *testing.T) {
	t.Parallel()
	var captured []interactiveOptions
	deps := commandDependencies{interactive: func(_ context.Context, options interactiveOptions, _, _ io.Writer) int {
		captured = append(captured, options)
		return 0
	}}
	var stdout, stderr bytes.Buffer
	if code := executeCommand(context.Background(), []string{"--session", "01234567"}, &stdout, &stderr, deps); code != 0 {
		t.Fatalf("session startup exit = %d, stderr = %q", code, stderr.String())
	}
	stdout.Reset()
	stderr.Reset()
	if code := executeCommand(context.Background(), []string{"new", "--name", "Focused work", "--cwd", ".", "--model", "test/echo", "--thinking", "high"}, &stdout, &stderr, deps); code != 0 {
		t.Fatalf("new startup exit = %d, stderr = %q", code, stderr.String())
	}
	if len(captured) != 2 || captured[0].SessionID != "01234567" {
		t.Fatalf("captured startup options = %+v", captured)
	}
	created := captured[1]
	if created.NewSessionID == "" || created.Name != "Focused work" || created.CWD != "." || created.Model != "test/echo" || created.Thinking != "high" {
		t.Fatalf("new options = %+v", created)
	}
}

func TestPrintCommandAcceptsItsOptionsBeforeSubcommand(t *testing.T) {
	t.Parallel()
	var captured printOptions
	deps := commandDependencies{
		stdinIsTerminal: func() bool { return true },
		print: func(_ context.Context, options printOptions, _, _ io.Writer) int {
			captured = options
			return 0
		},
	}
	var stdout, stderr bytes.Buffer
	if code := executeCommand(context.Background(), []string{"--temp", "print", "prompt"}, &stdout, &stderr, deps); code != 0 {
		t.Fatalf("exit = %d, stderr = %q", code, stderr.String())
	}
	if !captured.Temporary {
		t.Fatalf("print options = %+v", captured)
	}
}

func TestPrintCommandRejectsOversizedPipedInput(t *testing.T) {
	t.Parallel()
	called := false
	deps := commandDependencies{
		stdin: strings.NewReader(strings.Repeat("x", maxPrintPromptBytes+1)), stdinIsTerminal: func() bool { return false },
		print: func(context.Context, printOptions, io.Writer, io.Writer) int {
			called = true
			return 0
		},
	}
	var stdout, stderr bytes.Buffer
	if code := executeCommand(context.Background(), []string{"print"}, &stdout, &stderr, deps); code != 2 {
		t.Fatalf("oversized input exit = %d, stderr = %q", code, stderr.String())
	}
	if called || !strings.Contains(stderr.String(), "exceeds 128 KiB") {
		t.Fatalf("called = %t stderr = %q", called, stderr.String())
	}
}

func TestPrintCommandAcceptsOptionLikePromptAfterSeparator(t *testing.T) {
	t.Parallel()
	var prompt string
	deps := commandDependencies{
		stdinIsTerminal: func() bool { return true },
		print: func(_ context.Context, options printOptions, _, _ io.Writer) int {
			prompt = options.Prompt
			return 0
		},
	}
	var stdout, stderr bytes.Buffer
	if code := executeCommand(context.Background(), []string{"print", "--", "--summarize", "this"}, &stdout, &stderr, deps); code != 0 {
		t.Fatalf("exit = %d, stderr = %q", code, stderr.String())
	}
	if prompt != "--summarize this" {
		t.Fatalf("prompt = %q", prompt)
	}
}

func TestCommandSelectionValidationPrecedesExecution(t *testing.T) {
	t.Parallel()
	called := false
	deps := commandDependencies{
		stdinIsTerminal: func() bool { return true },
		interactive: func(context.Context, interactiveOptions, io.Writer, io.Writer) int {
			called = true
			return 0
		},
		print: func(context.Context, printOptions, io.Writer, io.Writer) int {
			called = true
			return 0
		},
	}
	for _, arguments := range [][]string{
		{"--session", "abc", "--temp"},
		{"print", "--session", "abc", "--new", "prompt"},
		{"print", "--name", "named", "prompt"},
		{"-p", "prompt"},
		{"--print", "prompt"},
		{"--no-session"},
		{"--model", "missing-slash"},
		{"--session", "abc", "new"},
		{"--temp", "sessions"},
	} {
		called = false
		var stdout, stderr bytes.Buffer
		if code := executeCommand(context.Background(), arguments, &stdout, &stderr, deps); code != 2 {
			t.Fatalf("executeCommand(%q) exit = %d, stderr = %q", arguments, code, stderr.String())
		}
		if called {
			t.Fatalf("executeCommand(%q) invoked application dependency", arguments)
		}
	}
}

func TestCanceledRuntimeFailureUsesInterruptExitCode(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	deps := commandDependencies{interactive: func(context.Context, interactiveOptions, io.Writer, io.Writer) int { return 1 }}
	var stdout, stderr bytes.Buffer
	if code := executeCommand(ctx, nil, &stdout, &stderr, deps); code != 130 {
		t.Fatalf("canceled exit = %d, stderr = %q", code, stderr.String())
	}
}

func TestDeadlineRuntimeFailureIsNotReportedAsSignal(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(-time.Second))
	defer cancel()
	deps := commandDependencies{interactive: func(context.Context, interactiveOptions, io.Writer, io.Writer) int { return 1 }}
	var stdout, stderr bytes.Buffer
	if code := executeCommand(ctx, nil, &stdout, &stderr, deps); code != 1 {
		t.Fatalf("deadline exit = %d, stderr = %q", code, stderr.String())
	}
}

func TestThreadsAliasRunsSessionPicker(t *testing.T) {
	t.Parallel()
	called := false
	deps := commandDependencies{sessions: func(context.Context, interactiveOptions, io.Writer, io.Writer) int {
		called = true
		return 0
	}}
	var stdout, stderr bytes.Buffer
	if code := executeCommand(context.Background(), []string{"threads"}, &stdout, &stderr, deps); code != 0 || !called {
		t.Fatalf("threads exit = %d called = %t stderr = %q", code, called, stderr.String())
	}
}

func TestServerCommandsDispatchLifecycleActions(t *testing.T) {
	t.Parallel()
	for _, action := range []string{"start", "status", "stop", "restart"} {
		t.Run(action, func(t *testing.T) {
			var got []string
			deps := commandDependencies{server: func(_ context.Context, args []string, _, _ io.Writer) int {
				got = args
				return 0
			}}
			var stdout, stderr bytes.Buffer
			code := executeCommand(context.Background(), []string{"server", action}, &stdout, &stderr, deps)
			if code != 0 || len(got) != 1 || got[0] != action {
				t.Fatalf("server %s: exit = %d, dispatched = %q, stderr = %q", action, code, got, stderr.String())
			}
		})
	}
}

func TestServerRestartIfIdleForwardsAndKeepsTheBusyExit(t *testing.T) {
	t.Parallel()
	var got []string
	deps := commandDependencies{server: func(_ context.Context, args []string, _, _ io.Writer) int {
		got = args
		return refusedExit
	}}
	var stdout, stderr bytes.Buffer
	code := executeCommand(context.Background(), []string{"server", "restart", "--if-idle"}, &stdout, &stderr, deps)
	if code != refusedExit || strings.Join(got, " ") != "restart --if-idle" {
		t.Fatalf("server restart --if-idle: exit = %d, dispatched = %q, stderr = %q", code, got, stderr.String())
	}
	got = nil
	if code := executeCommand(context.Background(), []string{"server", "restart", "--if-idle", "--listen", "127.0.0.1:7777"}, &stdout, &stderr, deps); code != 2 || got != nil {
		t.Fatalf("server restart --if-idle --listen: exit = %d, dispatched = %q", code, got)
	}
	got = nil
	if code := executeCommand(context.Background(), []string{"server", "stop", "--if-idle", "--pid", "4242"}, &stdout, &stderr, deps); code != refusedExit || strings.Join(got, " ") != "stop --if-idle --pid 4242" {
		t.Fatalf("server stop --if-idle --pid: exit = %d, dispatched = %q", code, got)
	}
	got = nil
	for _, pid := range []string{"0", "-1"} {
		if code := executeCommand(context.Background(), []string{"server", "stop", "--pid", pid}, &stdout, &stderr, deps); code != 2 || got != nil {
			t.Fatalf("server stop --pid %s: exit = %d, dispatched = %q", pid, code, got)
		}
	}
	if code := executeCommand(context.Background(), []string{"server", "restart", "--if-idle", "--pid", "4242"}, &stdout, &stderr, deps); code != refusedExit || strings.Join(got, " ") != "restart --if-idle --pid 4242" {
		t.Fatalf("server restart --if-idle --pid: exit = %d, dispatched = %q", code, got)
	}
	got = nil
	if code := executeCommand(context.Background(), []string{"server", "restart", "--pid", "4242", "--listen", "127.0.0.1:7777"}, &stdout, &stderr, deps); code != 2 || got != nil {
		t.Fatalf("server restart --pid --listen: exit = %d, dispatched = %q", code, got)
	}
	for _, pid := range []string{"0", "-1"} {
		if code := executeCommand(context.Background(), []string{"server", "restart", "--pid", pid}, &stdout, &stderr, deps); code != 2 || got != nil {
			t.Fatalf("server restart --pid %s: exit = %d, dispatched = %q", pid, code, got)
		}
	}
}

func TestParseStopConditions(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		args []string
		want daemonctl.StopConditions
		ok   bool
	}{
		{args: nil, ok: true},
		{args: []string{"--if-idle"}, want: daemonctl.StopConditions{IfIdle: true}, ok: true},
		{args: []string{"--if-idle", "--pid", "42"}, want: daemonctl.StopConditions{IfIdle: true, PID: 42}, ok: true},
		{args: []string{"--pid", "42", "--if-idle"}, want: daemonctl.StopConditions{IfIdle: true, PID: 42}, ok: true},
		{args: []string{"--pid"}},
		{args: []string{"--pid", "0"}},
		{args: []string{"--pid", "x"}},
		{args: []string{"--if-idle", "--if-idle"}},
		{args: []string{"--json"}},
	} {
		got, ok := parseStopConditions(test.args)
		if ok != test.ok || (ok && got != test.want) {
			t.Errorf("parseStopConditions(%q) = %+v, %v; want %+v, %v", test.args, got, ok, test.want, test.ok)
		}
	}
}

func TestServerStartAndRestartForwardListen(t *testing.T) {
	t.Parallel()
	for _, action := range []string{"start", "restart"} {
		var got []string
		deps := commandDependencies{server: func(_ context.Context, args []string, _, _ io.Writer) int {
			got = args
			return 0
		}}
		var stdout, stderr bytes.Buffer
		code := executeCommand(context.Background(), []string{"server", action, "--listen", "127.0.0.1:7777"}, &stdout, &stderr, deps)
		want := []string{action, "--listen", "127.0.0.1:7777"}
		if code != 0 || strings.Join(got, " ") != strings.Join(want, " ") {
			t.Fatalf("server %s --listen: exit = %d, dispatched = %q, want %q, stderr = %q", action, code, got, want, stderr.String())
		}
	}
	var stdout, stderr bytes.Buffer
	deps := commandDependencies{server: func(context.Context, []string, io.Writer, io.Writer) int { return 0 }}
	if code := executeCommand(context.Background(), []string{"server", "stop", "--listen", "127.0.0.1:7777"}, &stdout, &stderr, deps); code == 0 {
		t.Fatal("server stop accepted --listen")
	}
}

func TestServerCommandRejectsUnreachableListenAddress(t *testing.T) {
	t.Setenv("KIT_HOME", t.TempDir())
	var stdout, stderr bytes.Buffer
	if code := runServerCommand(context.Background(), []string{"start", "--listen", "192.168.1.10:7777"}, &stdout, &stderr); code != 2 {
		t.Fatalf("exit = %d, want 2; stderr = %q", code, stderr.String())
	}
	if !strings.Contains(stderr.String(), "loopback address or 0.0.0.0/::") {
		t.Fatalf("stderr = %q, want the listen address rule", stderr.String())
	}
}

func TestAuthAndServerCommandTreesExposeHelp(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		arguments []string
		contains  []string
	}{
		{arguments: []string{"auth", "--help"}, contains: []string{"login", "logout", "status"}},
		{arguments: []string{"auth", "login", "--help"}, contains: []string{"openai-codex"}},
		{arguments: []string{"server", "--help"}, contains: []string{"start", "status", "stop", "restart"}},
		{arguments: []string{"server", "restart", "--help"}, contains: []string{"Restart the server"}},
	} {
		var stdout, stderr bytes.Buffer
		if code := executeCommand(context.Background(), test.arguments, &stdout, &stderr, commandDependencies{}); code != 0 {
			t.Fatalf("help %q exit = %d, stderr = %q", test.arguments, code, stderr.String())
		}
		for _, expected := range test.contains {
			if !strings.Contains(stdout.String(), expected) {
				t.Fatalf("help %q missing %q:\n%s", test.arguments, expected, stdout.String())
			}
		}
	}
}

func TestHiddenServerHasNoPublicHelpTopic(t *testing.T) {
	t.Parallel()
	var stdout, stderr bytes.Buffer
	if code := Parse(context.Background(), []string{"help", "__server"}, &stdout, &stderr).ExitCode; code != 2 {
		t.Fatalf("hidden help exit = %d, stdout = %q stderr = %q", code, stdout.String(), stderr.String())
	}
	if stdout.Len() != 0 || strings.Contains(stderr.String(), "Usage:") {
		t.Fatalf("hidden help leaked command surface: stdout = %q stderr = %q", stdout.String(), stderr.String())
	}
}

func TestRunNewHelpAndArgumentValidation(t *testing.T) {
	t.Parallel()

	var stdout, stderr bytes.Buffer
	code := Parse(context.Background(), []string{"new", "--help"}, &stdout, &stderr).ExitCode
	if code != 0 || !strings.Contains(stdout.String(), "kit new") || stderr.Len() != 0 {
		t.Fatalf("new help exit=%d stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}

	stdout.Reset()
	stderr.Reset()
	code = Parse(context.Background(), []string{"new", "unexpected"}, &stdout, &stderr).ExitCode
	if code != 2 || stdout.Len() != 0 || !strings.Contains(stderr.String(), "unexpected") {
		t.Fatalf("new argument exit=%d stdout=%q stderr=%q", code, stdout.String(), stderr.String())
	}
}

func TestInteractiveLocationLeavesGitPresentationToSessionStatus(t *testing.T) {
	directory := t.TempDir()
	location := interactiveLocation(context.Background(), directory)
	if location != directory {
		t.Fatalf("location = %q, want %q", location, directory)
	}
}

func TestServerStatusWhenUnavailable(t *testing.T) {
	t.Setenv(apphome.EnvHome, filepath.Join(t.TempDir(), "kit"))

	var stdout bytes.Buffer
	var stderr bytes.Buffer
	code := Parse(context.Background(), []string{"server", "status"}, &stdout, &stderr).ExitCode
	if code != 1 {
		t.Fatalf("exit code = %d, want 1", code)
	}
	if !strings.Contains(stderr.String(), "server unavailable") {
		t.Fatalf("stderr = %q, want unavailable message", stderr.String())
	}
}

func TestParseLeavesInteractiveCommandsToTheEntryPoint(t *testing.T) {
	t.Parallel()
	var stdout, stderr bytes.Buffer
	for _, test := range []struct {
		args []string
		kind string
	}{
		{nil, InvocationInteractive},
		{[]string{"--session", "01234567"}, InvocationInteractive},
		{[]string{"new", "--name", "Focused work"}, InvocationInteractive},
		{[]string{"sessions"}, InvocationSessions},
		{[]string{"threads"}, InvocationSessions},
		{[]string{"version"}, InvocationExit},
	} {
		invocation := Parse(context.Background(), test.args, &stdout, &stderr)
		if invocation.Kind != test.kind || invocation.ExitCode != 0 {
			t.Fatalf("Parse(%q) = %s exit %d, want %s; stderr = %q", test.args, invocation.Kind, invocation.ExitCode, test.kind, stderr.String())
		}
	}
	invocation := Parse(context.Background(), []string{"new", "--name", "Focused work"}, &stdout, &stderr)
	if invocation.options.Name != "Focused work" || invocation.options.NewSessionID == "" {
		t.Fatalf("kit new options = %+v", invocation.options)
	}
	if usage := Parse(context.Background(), []string{"sessions", "extra"}, &stdout, &stderr); usage.Kind != InvocationExit || usage.ExitCode != 2 {
		t.Fatalf("usage error = %+v", usage)
	}
}

func TestAPickedSessionOpensInteractively(t *testing.T) {
	t.Parallel()
	var stdout, stderr bytes.Buffer
	picked := Open(Parse(context.Background(), []string{"sessions"}, &stdout, &stderr), "session_1")
	if picked.Kind != InvocationInteractive || picked.options.SessionID != "session_1" {
		t.Fatalf("picked = %+v", picked)
	}
}

func TestFinishReportsTheTerminalClientResult(t *testing.T) {
	t.Parallel()
	var stderr bytes.Buffer
	if code := (Prepared{}).Finish(context.Background(), "", &stderr); code != 0 || stderr.Len() != 0 {
		t.Fatalf("clean exit = %d, stderr = %q", code, stderr.String())
	}
	if code := (Prepared{}).Finish(context.Background(), "terminal lost", &stderr); code != 1 || stderr.String() != "kit: terminal UI: terminal lost\n" {
		t.Fatalf("failure exit = %d, stderr = %q", code, stderr.String())
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if code := (Prepared{}).Finish(ctx, "", &stderr); code != 130 {
		t.Fatalf("interrupted exit = %d", code)
	}
}
