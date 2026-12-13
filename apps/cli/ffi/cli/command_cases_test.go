package cli

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"reflect"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/spf13/cobra"
)

// commandCase is what the command line does with a list of arguments before
// any command runs: the exit code, the bytes written to stdout and stderr,
// and which command it ran with which options. ADR 0088 moves the command
// line into Ard; when a command moves, its cases move with it to the Ard
// tests unchanged, so the Ard command line prints the same bytes.
//
// stdin, when not empty, is piped; otherwise stdin is a terminal. Each ran
// line names a command and its options that are not zero, in field order,
// with strings quoted as Go quotes them. A generated session ID reads
// <generated>.
type commandCase struct {
	args   []string
	stdin  string
	exit   int
	ran    []string
	stdout string
	stderr string
}

var commandCases = []commandCase{
	{
		args: []string{"acp", "extra"},
		exit: 2,
		stderr: `kit: unknown command "extra" for "kit acp"
`,
	},
	{
		args:   []string{"acp", "--help"},
		stdout: "Serve the Agent Client Protocol (ACP) on stdin and stdout, so an ACP client such as an\neditor can run Kit as its agent. The client starts `kit acp` itself; stdout carries only\nprotocol messages and diagnostics go to stderr. Sessions are Kit sessions on the local\nserver, which kit acp starts when needed.\n\nUsage:\n  kit acp [flags]\n\nFlags:\n  -h, --help   help for acp\n      --temp   create temporary sessions, discarded when closed or when kit acp exits\n",
	},
	{
		args: []string{"acp", "--temp"},
		ran:  []string{`acp Temporary=true`},
	},
	{
		args: []string{"acp"},
		ran:  []string{`acp`},
	},
	{
		args: []string{"attach", "--help"},
		stdout: `Launch the TUI for a saved server, "local" for this home's server, a pairing link or URL
of a saved server, or a Kit home path. A pairing link re-pairs this device first. Without
SERVER, pick from the saved servers. Attaching never starts or stops a server.

Usage:
  kit attach [SERVER] [flags]

Flags:
      --annotation uint       with --view diff, file, or host-file, the annotation to reveal
      --conversation string   with --view subagent, the conversation to show
      --cwd string            working directory used for session lookup or creation
  -h, --help                  help for attach
      --line int              with --view file or host-file, the line to show
      --model string          override the startup provider/model
      --path string           with --view file or host-file, the file to show
  -s, --session string        open a long or unambiguous short session ID
      --temp                  use a temporary session discarded on exit
      --thinking string       override the startup reasoning level
      --view string           show only one view of the session: diff, file, host-file, subagent, or scratchpad
`,
	},
	{
		args: []string{"attach", "work", "extra"},
		exit: 2,
		stderr: `kit: accepts at most 1 arg(s), received 2
`,
	},
	{
		args: []string{"attach", "work"},
		ran:  []string{`attach Server="work"`},
	},
	{
		args: []string{"attach"},
		ran:  []string{`attach`},
	},
	{
		args: []string{"auth", "login", "openai-codex"},
		ran:  []string{`auth Args=["login","openai-codex"]`},
	},
	{
		args: []string{"auth", "login", "--help"},
		stdout: `Log in to OpenAI Codex

Usage:
  kit auth login openai-codex [flags]

Flags:
  -h, --help   help for login
`,
	},
	{
		args: []string{"auth", "login"},
		exit: 2,
		stderr: `kit: accepts 1 arg(s), received 0
`,
	},
	{
		args: []string{"auth", "logout", "anthropic"},
		ran:  []string{`auth Args=["logout","anthropic"]`},
	},
	{
		args: []string{"auth", "logout", "--help"},
		stdout: `Remove the server's saved credentials for a provider

Usage:
  kit auth logout PROVIDER [flags]

Flags:
  -h, --help   help for logout
`,
	},
	{
		args: []string{"auth", "logout"},
		exit: 2,
		stderr: `kit: accepts 1 arg(s), received 0
`,
	},
	{
		args: []string{"auth", "--help"},
		stdout: `Manage provider credentials

Usage:
  kit auth [flags]
  kit auth [command]

Available Commands:
  login       Log in to OpenAI Codex
  logout      Remove the server's saved credentials for a provider
  status      List providers and whether the server is logged in

Flags:
  -h, --help   help for auth

Use "kit auth [command] --help" for more information about a command.
`,
	},
	{
		args: []string{"auth", "status", "--help"},
		stdout: `List providers and whether the server is logged in

Usage:
  kit auth status [flags]

Flags:
  -h, --help   help for status
`,
	},
	{
		args: []string{"auth", "status"},
		ran:  []string{`auth Args=["status"]`},
	},
	{
		args: []string{"auth"},
		stdout: `Manage provider credentials

Usage:
  kit auth [flags]
  kit auth [command]

Available Commands:
  login       Log in to OpenAI Codex
  logout      Remove the server's saved credentials for a provider
  status      List providers and whether the server is logged in

Flags:
  -h, --help   help for auth

Use "kit auth [command] --help" for more information about a command.
`,
	},
	{
		args: []string{"bogus"},
		exit: 2,
		stderr: `kit: unknown command "bogus" for "kit"
`,
	},
	{
		args: []string{"help", "bogus"},
		exit: 2,
		stderr: `kit: unknown help topic "bogus"
`,
	},
	{
		args: []string{"help", "__server"},
		exit: 2,
		stderr: `kit: unknown help topic "__server"
`,
	},
	{
		args: []string{"help", "--help"},
		stdout: `Help about any command

Usage:
  kit help [command] [flags]

Flags:
  -h, --help   help for help
`,
	},
	{
		args: []string{"help", "print"},
		stdout: `Run one headless turn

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
`,
	},
	{
		args: []string{"help", "server", "devices", "revoke"},
		stdout: `Revoke a device's access

Usage:
  kit server devices revoke ID-OR-NAME [flags]

Flags:
  -h, --help   help for revoke
`,
	},
	{
		args: []string{"help"},
		stdout: `A native terminal coding agent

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
`,
	},
	{
		args: []string{"new", "extra"},
		exit: 2,
		stderr: `kit: unknown command "extra" for "kit new"
`,
	},
	{
		args: []string{"new", "--help"},
		stdout: `Create a persisted session and launch the TUI

Usage:
  kit new [flags]

Flags:
      --cwd string        working directory for the new session
  -h, --help              help for new
      --model string      startup provider/model
      --name string       initial session name
      --thinking string   startup reasoning level
`,
	},
	{
		args: []string{"new", "--name", "Focused work", "--cwd", ".", "--model", "test/echo", "--thinking", "high"},
		ran:  []string{`interactive NewSessionID="<generated>" CWD="." Name="Focused work" Model="test/echo" Thinking="high"`},
	},
	{
		args: []string{},
		ran:  []string{`interactive`},
	},
	{
		args: []string{"--bogus"},
		exit: 2,
		stderr: `kit: unknown flag: --bogus
`,
	},
	{
		args: []string{"--help"},
		stdout: `A native terminal coding agent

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
`,
	},
	{
		args: []string{"--model", "missing-slash"},
		exit: 2,
		stderr: `kit: --model expects PROVIDER/MODEL
`,
	},
	{
		args: []string{"--no-session"},
		exit: 2,
		stderr: `kit: unknown flag: --no-session
`,
	},
	{
		args: []string{"-p", "prompt"},
		exit: 2,
		stderr: `kit: unknown shorthand flag: 'p' in -p
`,
	},
	{
		args: []string{"--path", "a.go"},
		exit: 2,
		stderr: `kit: --path requires --view
`,
	},
	{
		args: []string{"--print", "prompt"},
		exit: 2,
		stderr: `kit: unknown flag: --print
`,
	},
	{
		args: []string{"-s", "0123", "--cwd", "/tmp/x", "--model", "test/echo", "--thinking", "high"},
		exit: 2,
		stderr: `kit: --cwd cannot be combined with --session
`,
	},
	{
		args: []string{"--session", "0123", "--view", "diff", "--annotation", "4"},
		ran:  []string{`interactive SessionID="0123" View.Kind="diff" View.Annotation=4`},
	},
	{
		args: []string{"--session", "0123", "--view", "file", "--path", "a.go", "--line", "3"},
		ran:  []string{`interactive SessionID="0123" View.Kind="file" View.Path="a.go" View.Line=3`},
	},
	{
		args: []string{"--session", "01234567"},
		ran:  []string{`interactive SessionID="01234567"`},
	},
	{
		args: []string{"--session", "abc", "new"},
		exit: 2,
		stderr: `kit: unknown flag: --session
`,
	},
	{
		args: []string{"--session", "abc", "--temp"},
		exit: 2,
		stderr: `kit: --session and --temp are mutually exclusive
`,
	},
	{
		args: []string{"--temp", "print", "prompt"},
		ran:  []string{`print Temporary=true Prompt="prompt"`},
	},
	{
		args: []string{"--temp", "sessions"},
		exit: 2,
		stderr: `kit: unknown flag: --temp
`,
	},
	{
		args: []string{"--temp"},
		ran:  []string{`interactive Temporary=true`},
	},
	{
		args: []string{"-v"},
		stdout: `kit dev (unknown)
`,
	},
	{
		args: []string{"--version"},
		stdout: `kit dev (unknown)
`,
	},
	{
		args: []string{"--view", "bogus"},
		exit: 2,
		stderr: `kit: --view must be diff, file, host-file, subagent, or scratchpad
`,
	},
	{
		args: []string{"--view", "diff"},
		exit: 2,
		stderr: `kit: --view requires --session
`,
	},
	{
		args: []string{"pair", "--help"},
		stdout: `Print a single-use pairing link that pairs another device with SERVER: a saved server,
a URL or Kit home path, or this home's server by default. The code expires after 5 minutes.

Usage:
  kit pair [SERVER] [flags]

Flags:
  -h, --help              help for pair
      --url stringArray   also print a link for this server URL, such as a reverse proxy's
`,
	},
	{
		args: []string{"pair", "work"},
		ran:  []string{`pair Server="work"`},
	},
	{
		args: []string{"pair"},
		ran:  []string{`pair`},
	},
	{
		args: []string{"print", "--", "--summarize", "this"},
		ran:  []string{`print Prompt="--summarize this"`},
	},
	{
		args: []string{"print", "--help"},
		stdout: `Run one headless turn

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
`,
	},
	{
		args: []string{"print", "--name", "named", "prompt"},
		exit: 2,
		stderr: `kit: --name requires --new
`,
	},
	{
		args: []string{"print", "--new", "--name", "named", "--model", "test/echo", "--thinking", "low", "--cwd", "/tmp", "prompt"},
		ran:  []string{`print CWD="/tmp" Name="named" Model="test/echo" ThinkingLevel="low" NewSession=true Prompt="prompt"`},
	},
	{
		args: []string{"print", "--session", "abc", "--new", "prompt"},
		exit: 2,
		stderr: `kit: --session, --new, and --temp are mutually exclusive
`,
	},
	{
		args: []string{"print", "--temp", "review", "this"},
		ran:  []string{`print Temporary=true Prompt="review this"`},
	},
	{
		args:  []string{"print", "review", "this"},
		stdin: "piped context",
		ran:   []string{`print Prompt="piped context\nreview this"`},
	},
	{
		args:  []string{"print"},
		stdin: "only piped\n",
		ran:   []string{`print Prompt="only piped\n"`},
	},
	{
		args:  []string{"print"},
		stdin: "   \n",
		exit:  2,
		stderr: `kit: print requires a prompt from arguments or stdin
`,
	},
	{
		args: []string{"print"},
		exit: 2,
		stderr: `kit: print requires a prompt from arguments or stdin
`,
	},
	{
		args: []string{"server", "devices", "list", "--help"},
		stdout: `List paired devices

Usage:
  kit server devices list [flags]

Aliases:
  list, ls

Flags:
  -h, --help   help for list
`,
	},
	{
		args: []string{"server", "devices", "ls"},
		ran:  []string{`devices Args=["list"]`},
	},
	{
		args: []string{"server", "devices", "--help"},
		stdout: `Manage paired devices

Usage:
  kit server devices [flags]
  kit server devices [command]

Available Commands:
  list        List paired devices
  revoke      Revoke a device's access

Flags:
  -h, --help   help for devices

Use "kit server devices [command] --help" for more information about a command.
`,
	},
	{
		args: []string{"server", "devices", "revoke", "laptop"},
		ran:  []string{`devices Args=["revoke","laptop"]`},
	},
	{
		args: []string{"server", "devices", "revoke", "--help"},
		stdout: `Revoke a device's access

Usage:
  kit server devices revoke ID-OR-NAME [flags]

Flags:
  -h, --help   help for revoke
`,
	},
	{
		args: []string{"server", "devices", "revoke"},
		exit: 2,
		stderr: `kit: accepts 1 arg(s), received 0
`,
	},
	{
		args: []string{"server", "devices"},
		ran:  []string{`devices Args=["list"]`},
	},
	{
		args: []string{"server", "expose", "--help"},
		stdout: `Serve this server on your tailnet over HTTPS with Tailscale Serve, then print a
pairing link. It fixes server.listen to a loopback port when none is set, adds
the machine's tailnet name to server.allowedHosts, and restarts the server when
those change. It never uses Tailscale Funnel, so only your tailnet can reach it.
--off removes the Serve handler and the settings it added.

Usage:
  kit server expose --tailscale [flags]

Flags:
      --force            with --off, remove the settings even if the Serve handler cannot be confirmed removed
  -h, --help             help for expose
      --https-port int   tailnet HTTPS port to serve on (default 443)
      --off              stop serving and remove the settings expose added
      --tailscale        serve with Tailscale Serve
`,
	},
	{
		args: []string{"server", "expose", "--off"},
		exit: 2,
		stderr: `kit: kit server expose requires --tailscale
`,
	},
	{
		args: []string{"server", "expose", "--tailscale"},
		ran:  []string{`expose HTTPSPort=443`},
	},
	{
		args: []string{"server", "expose"},
		exit: 2,
		stderr: `kit: kit server expose requires --tailscale
`,
	},
	{
		args: []string{"server", "--help"},
		stdout: `Manage the local Kit server

Usage:
  kit server [flags]
  kit server [command]

Available Commands:
  devices     Manage paired devices
  expose      Serve this server on your tailnet with Tailscale Serve
  pair        Print a pairing link for another device
  restart     Restart the server
  run         Run the server in the foreground, logging to stderr
  start       Start or discover the server
  status      Inspect server status
  stop        Stop the server
  update      Install a Kit Server update in this Kit home

Flags:
  -h, --help   help for server

Use "kit server [command] --help" for more information about a command.
`,
	},
	{
		args: []string{"server", "pair", "--help"},
		stdout: `Print a single-use pairing link for each URL that reaches the running server: each
server.allowedHosts entry, each --url, and the loopback URL. The code expires after
5 minutes. Redeeming it gives the other device a token for this server.

Usage:
  kit server pair [flags]

Flags:
  -h, --help              help for pair
      --url stringArray   also print a link for this server URL, such as a reverse proxy's
`,
	},
	{
		args: []string{"server", "pair"},
		ran:  []string{`pair`},
	},
	{
		args: []string{"server", "restart", "--help"},
		stdout: `Restart the server

Usage:
  kit server restart [flags]

Flags:
  -h, --help            help for restart
      --if-idle         restart only when no session is working or waiting on you; exit 3 and keep it running otherwise
      --listen string   listen on host:port instead of the server.listen setting
      --pid int         restart only the server running as this process; exit 3 and leave any other running
`,
	},
	{
		args: []string{"server", "restart", "--if-idle", "--listen", "127.0.0.1:7777"},
		exit: 2,
		stderr: `kit: --if-idle restarts the server with its own address; it doesn't take --listen
`,
	},
	{
		args: []string{"server", "restart", "--pid", "0"},
		exit: 2,
		stderr: `kit: --pid takes a process ID
`,
	},
	{
		args: []string{"server", "run", "--help"},
		stdout: `Run the server in the foreground, logging to stderr

Usage:
  kit server run [flags]

Flags:
  -h, --help            help for run
      --listen string   listen on host:port instead of the server.listen setting
`,
	},
	{
		args: []string{"server", "run"},
		ran:  []string{`server Args=["run"]`},
	},
	{
		args: []string{"server", "start", "--help"},
		stdout: `Start or discover the server

Usage:
  kit server start [flags]

Flags:
  -h, --help            help for start
      --listen string   listen on host:port instead of the server.listen setting
`,
	},
	{
		args: []string{"server", "start"},
		ran:  []string{`server Args=["start"]`},
	},
	{
		args: []string{"server", "status", "--help"},
		stdout: `Inspect server status

Usage:
  kit server status [flags]

Flags:
  -h, --help   help for status
      --json   print the status as JSON for programs, including the server's local token
`,
	},
	{
		args: []string{"server", "status", "--json"},
		ran:  []string{`server Args=["status","--json"]`},
	},
	{
		args: []string{"server", "stop", "--help"},
		stdout: `Stop the server

Usage:
  kit server stop [flags]

Flags:
  -h, --help      help for stop
      --if-idle   stop only when no session is working or waiting on you; exit 3 and keep it running otherwise
      --pid int   stop only the server running as this process; exit 3 and leave any other running
`,
	},
	{
		args: []string{"server", "stop", "--if-idle"},
		ran:  []string{`server Args=["stop","--if-idle"]`},
	},
	{
		args: []string{"server", "update", "--check", "--beta", "--json"},
		ran:  []string{`server-update Check=true Beta=true JSON=true`},
	},
	{
		args: []string{"server", "update", "--help"},
		stdout: `Install the newest Kit Server on this Kit home's session protocol as the version waiting
for the server to restart. The running server keeps running.

Usage:
  kit server update [flags]

Flags:
      --beta           also take release candidates
      --check          report an update without installing it
  -h, --help           help for update
      --json           print one JSON object per line for programs: progress, then the outcome
      --protocol int   offer nothing unless this home's next Kit Server speaks this session protocol
`,
	},
	{
		args: []string{"server", "update"},
		ran:  []string{`server-update`},
	},
	{
		args: []string{"server"},
		stdout: `Manage the local Kit server

Usage:
  kit server [flags]
  kit server [command]

Available Commands:
  devices     Manage paired devices
  expose      Serve this server on your tailnet with Tailscale Serve
  pair        Print a pairing link for another device
  restart     Restart the server
  run         Run the server in the foreground, logging to stderr
  start       Start or discover the server
  status      Inspect server status
  stop        Stop the server
  update      Install a Kit Server update in this Kit home

Flags:
  -h, --help   help for server

Use "kit server [command] --help" for more information about a command.
`,
	},
	{
		args: []string{"servers", "add", "--help"},
		stdout: `Save a Kit home's server or an SSH destination, or pair with a link and save its server

Usage:
  kit servers add NAME LOCATION [flags]

Flags:
  -h, --help   help for add
`,
	},
	{
		args: []string{"servers", "add", "work", "/tmp/home"},
		ran:  []string{`servers Args=["add","work","/tmp/home"]`},
	},
	{
		args: []string{"servers", "add", "work"},
		exit: 2,
		stderr: `kit: accepts 2 arg(s), received 1
`,
	},
	{
		args: []string{"servers", "list", "--help"},
		stdout: `List saved servers and their status

Usage:
  kit servers list [flags]

Aliases:
  list, ls

Flags:
  -h, --help   help for list
`,
	},
	{
		args: []string{"servers", "ls"},
		ran:  []string{`servers Args=["list"]`},
	},
	{
		args: []string{"servers", "--help"},
		stdout: `Manage the servers kit attach connects to

Usage:
  kit servers [flags]
  kit servers [command]

Available Commands:
  add         Save a Kit home's server or an SSH destination, or pair with a link and save its server
  list        List saved servers and their status
  remove      Forget a saved server

Flags:
  -h, --help   help for servers

Use "kit servers [command] --help" for more information about a command.
`,
	},
	{
		args: []string{"servers", "remove", "--help"},
		stdout: `Forget a saved server

Usage:
  kit servers remove NAME [flags]

Aliases:
  remove, rm

Flags:
  -h, --help   help for remove
`,
	},
	{
		args: []string{"servers", "remove", "work"},
		ran:  []string{`servers Args=["remove","work"]`},
	},
	{
		args: []string{"servers", "rm", "work"},
		ran:  []string{`servers Args=["remove","work"]`},
	},
	{
		args: []string{"servers"},
		ran:  []string{`servers Args=["list"]`},
	},
	{
		args: []string{"sessions", "extra"},
		exit: 2,
		stderr: `kit: unknown command "extra" for "kit sessions"
`,
	},
	{
		args: []string{"sessions", "--help"},
		stdout: `Manage and open saved sessions

Usage:
  kit sessions [flags]

Aliases:
  sessions, threads

Flags:
  -h, --help   help for sessions
`,
	},
	{
		args: []string{"sessions"},
		ran:  []string{`sessions`},
	},
	{
		args: []string{"threads"},
		ran:  []string{`sessions`},
	},
	{
		args: []string{"update", "--help"},
		stdout: `Install the newest Kit release: with Homebrew when Kit was installed with it, otherwise
from the release archive, checked against its digest on GitHub. Then offer to restart
this home's server when it runs an older Kit. Servers on other machines are not changed.
Kit for Mac updates the kit it includes, so for that kit this opens Kit for Mac instead.

Usage:
  kit update [flags]

Flags:
  -h, --help   help for update
  -y, --yes    install without asking, and restart the local server only if no session is working
`,
	},
	{
		args: []string{"update", "--yes"},
		ran:  []string{`update Yes=true`},
	},
	{
		args: []string{"update"},
		ran:  []string{`update`},
	},
	{
		args: []string{"version", "extra"},
		exit: 2,
		stderr: `kit: unknown command "extra" for "kit version"
`,
	},
	{
		args: []string{"version", "--help"},
		stdout: `Print version information

Usage:
  kit version [flags]

Flags:
  -h, --help   help for version
`,
	},
}

// describeRun is a ran line: the command and the options that are not zero.
func describeRun(command string, options ...any) string {
	parts := []string{command}
	for _, option := range options {
		parts = appendFields(parts, "", reflect.ValueOf(option))
	}
	return strings.Join(parts, " ")
}

func appendFields(parts []string, prefix string, value reflect.Value) []string {
	switch value.Kind() {
	case reflect.Struct:
		for index := range value.NumField() {
			field := value.Type().Field(index)
			parts = appendFields(parts, prefix+field.Name+".", value.Field(index))
		}
		return parts
	case reflect.Func, reflect.Interface, reflect.Pointer:
		return parts
	}
	if value.IsZero() {
		return parts
	}
	name := strings.TrimSuffix(prefix, ".")
	switch value.Kind() {
	case reflect.String:
		text := value.String()
		if name == "NewSessionID" {
			text = "<generated>"
		}
		return append(parts, name+"="+strconv.Quote(text))
	case reflect.Slice:
		items := make([]string, value.Len())
		for index := range value.Len() {
			items[index] = strconv.Quote(value.Index(index).String())
		}
		return append(parts, name+"=["+strings.Join(items, ",")+"]")
	case reflect.Map:
		keys := make([]string, 0, value.Len())
		for _, key := range value.MapKeys() {
			keys = append(keys, fmt.Sprintf("%v:%v", key, value.MapIndex(key)))
		}
		sort.Strings(keys)
		return append(parts, name+"={"+strings.Join(keys, ",")+"}")
	default:
		return append(parts, fmt.Sprintf("%s=%v", name, value))
	}
}

// recordingDependencies run nothing: each records its command and options.
func recordingDependencies(stdin string, ran *[]string) commandDependencies {
	record := func(line string) int {
		*ran = append(*ran, line)
		return 0
	}
	input := io.Reader(strings.NewReader(""))
	terminal := true
	if stdin != "" {
		input = strings.NewReader(stdin)
		terminal = false
	}
	return commandDependencies{
		stdin:           input,
		stdinIsTerminal: func() bool { return terminal },
		interactive: func(_ context.Context, options interactiveOptions, _, _ io.Writer) int {
			return record(describeRun("interactive", options))
		},
		print: func(_ context.Context, options printOptions, _, _ io.Writer) int {
			return record(describeRun("print", options))
		},
		sessions: func(_ context.Context, options interactiveOptions, _, _ io.Writer) int {
			return record(describeRun("sessions", options))
		},
		internalServer: func(_ context.Context, args []string, _ io.Writer) int {
			return record(describeRun("internal-server", struct{ Args []string }{args}))
		},
		auth: func(_ context.Context, args []string, _, _ io.Writer) int {
			return record(describeRun("auth", struct{ Args []string }{args}))
		},
		server: func(_ context.Context, args []string, _, _ io.Writer) int {
			return record(describeRun("server", struct{ Args []string }{args}))
		},
		servers: func(_ context.Context, args []string, _, _ io.Writer) int {
			return record(describeRun("servers", struct{ Args []string }{args}))
		},
		pair: func(_ context.Context, server string, urls []string, _, _ io.Writer) int {
			return record(describeRun("pair", struct {
				Server string
				URLs   []string
			}{server, urls}))
		},
		devices: func(_ context.Context, args []string, _, _ io.Writer) int {
			return record(describeRun("devices", struct{ Args []string }{args}))
		},
		expose: func(_ context.Context, options exposeOptions, off bool, _, _ io.Writer) int {
			// Whether stdout is a terminal comes from the process, not the
			// arguments, so it isn't recorded.
			return record(describeRun("expose", struct {
				HTTPSPort int
				Force     bool
				Off       bool
			}{options.httpsPort, options.force, off}))
		},
		attach: func(_ context.Context, options interactiveOptions, server string, _, _ io.Writer) int {
			return record(describeRun("attach", options, struct{ Server string }{server}))
		},
		update: func(_ context.Context, options updateOptions, _, _ io.Writer) int {
			return record(describeRun("update", options))
		},
		serverUpdate: func(_ context.Context, options serverUpdateOptions, _, _ io.Writer) int {
			return record(describeRun("server-update", options))
		},
		acp: func(_ context.Context, options acpOptions, _ io.Reader, _, _ io.Writer) int {
			return record(describeRun("acp", options))
		},
	}
}

func (c commandCase) run() commandCase {
	var stdout, stderr bytes.Buffer
	got := commandCase{args: c.args, stdin: c.stdin}
	deps := recordingDependencies(c.stdin, &got.ran)
	got.exit = executeCommand(context.Background(), c.args, &stdout, &stderr, deps)
	got.stdout = stdout.String()
	got.stderr = stderr.String()
	return got
}

func TestCommandLineCases(t *testing.T) {
	for _, want := range commandCases {
		got := want.run()
		if got.exit != want.exit || !reflect.DeepEqual(got.ran, want.ran) || got.stdout != want.stdout || got.stderr != want.stderr {
			t.Errorf("kit %q:\ngot  exit %d, ran %q\nstdout:\n%s\nstderr:\n%s\nwant exit %d, ran %q\nstdout:\n%s\nstderr:\n%s",
				want.args, got.exit, got.ran, got.stdout, got.stderr, want.exit, want.ran, want.stdout, want.stderr)
		}
	}
}

// Every visible command's help is a case, so a command that moves to Ard
// has its help to match.
func TestEveryCommandHasAHelpCase(t *testing.T) {
	recorded := map[string]bool{}
	for _, c := range commandCases {
		recorded[strings.Join(c.args, " ")] = true
	}
	var missing []string
	var visit func(*cobra.Command, []string)
	visit = func(command *cobra.Command, path []string) {
		if command.Hidden {
			return
		}
		help := strings.Join(append(append([]string{}, path...), "--help"), " ")
		if !recorded[help] {
			missing = append(missing, help)
		}
		for _, child := range command.Commands() {
			visit(child, append(append([]string{}, path...), child.Name()))
		}
	}
	visit(newRootCommand(commandDependencies{}), nil)
	if len(missing) != 0 {
		t.Fatalf("commands without a help case:\n%s", strings.Join(missing, "\n"))
	}
}
