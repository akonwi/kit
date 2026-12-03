package cli

// Kit for Mac runs `kit server status --json`, `start`, `restart` and
// `update` from any newer kit on its session protocol (ADR 0079). Within a
// protocol these commands change only by adding flags, outcomes and fields;
// these tests pin what the app relies on, so a change that breaks it fails
// here and comes with a protocol change.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"reflect"
	"slices"
	"sort"
	"strings"
	"testing"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/serverbundle"
	"github.com/akonwi/kit/internal/serverstatus"
	"github.com/akonwi/kit/internal/serverupdate"
	"github.com/spf13/cobra"
	"github.com/spf13/pflag"
)

func serverSubcommand(t *testing.T, name string) *cobra.Command {
	t.Helper()
	command, _, err := newRootCommand(commandDependencies{}).Find([]string{"server", name})
	if err != nil || command.Name() != name {
		t.Fatalf("kit server %s: %v", name, err)
	}
	return command
}

func flagNames(command *cobra.Command) []string {
	var names []string
	command.Flags().VisitAll(func(flag *pflag.Flag) {
		if flag.Name != "help" {
			names = append(names, flag.Name+":"+flag.Value.Type())
		}
	})
	sort.Strings(names)
	return names
}

func TestTheServerCommandsKitForMacRunsKeepTheirFlags(t *testing.T) {
	for name, want := range map[string][]string{
		"status":  {"json:bool"},
		"start":   {"listen:string"},
		"restart": {"if-idle:bool", "listen:string", "pid:int"},
		"update":  {"beta:bool", "check:bool", "json:bool", "protocol:int"},
	} {
		got := flagNames(serverSubcommand(t, name))
		for _, flag := range want {
			if !slices.Contains(got, flag) {
				t.Errorf("kit server %s flags = %q; Kit for Mac needs %s", name, got, flag)
			}
		}
	}
}

func TestServerUpdateProjectsItsFlags(t *testing.T) {
	var captured []serverUpdateOptions
	deps := commandDependencies{serverUpdate: func(_ context.Context, options serverUpdateOptions, _, _ io.Writer) int {
		captured = append(captured, options)
		return 0
	}}
	for _, arguments := range [][]string{
		{"server", "update"},
		{"server", "update", "--json", "--protocol", "53", "--beta"},
		{"server", "update", "--check"},
	} {
		var stdout, stderr bytes.Buffer
		if code := executeCommand(context.Background(), arguments, &stdout, &stderr, deps); code != 0 {
			t.Fatalf("%q exit %d, stderr %q", arguments, code, stderr.String())
		}
	}
	want := []serverUpdateOptions{{}, {JSON: true, Protocol: 53, Beta: true}, {Check: true}}
	if !slices.Equal(captured, want) {
		t.Fatalf("options = %+v, want %+v", captured, want)
	}
	var stdout, stderr bytes.Buffer
	if code := executeCommand(context.Background(), []string{"server", "update", "--protocol", "0"}, &stdout, &stderr, deps); code != 2 {
		t.Fatalf("--protocol 0 exit %d", code)
	}
}

// jsonKeys returns the keys of a JSON object.
func jsonKeys(t *testing.T, data []byte) []string {
	t.Helper()
	var object map[string]any
	if err := json.Unmarshal(data, &object); err != nil {
		t.Fatalf("%s: %v", data, err)
	}
	var keys []string
	for key := range object {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	return keys
}

func TestServerStatusJSONKeepsTheFieldsKitForMacReads(t *testing.T) {
	encoded, err := json.Marshal(serverstatus.Report{
		Home: "/h", PID: 1, URL: "http://127.0.0.1:1", KitVersion: "0.71.0", ProtocolVersion: 53, InstanceID: "i",
		DatabaseReady: true, Token: "t", WaitingVersion: "0.71.1", EnvironmentWarning: "w",
		Activity: &serverstatus.Activity{Working: 1, Waiting: 2},
	})
	if err != nil {
		t.Fatal(err)
	}
	want := []string{"activity", "databaseReady", "environmentWarning", "home", "instanceId", "kitVersion", "pid", "protocolVersion", "token", "url", "waitingVersion"}
	if got := jsonKeys(t, encoded); !isSuperset(got, want) {
		t.Fatalf("status fields = %q; Kit for Mac reads %q", got, want)
	}
	if !strings.Contains(string(encoded), `"activity":{"working":1,"waiting":2}`) {
		t.Fatalf("activity = %s", encoded)
	}
}

func isSuperset(got, want []string) bool {
	for _, key := range want {
		if !slices.Contains(got, key) {
			return false
		}
	}
	return true
}

func TestServerUpdateJSONAndExitCodesAreAContract(t *testing.T) {
	type outcome struct {
		result serverupdate.Result
		lines  []string
		exit   int
	}
	progress := []serverupdate.Progress{
		{Phase: serverupdate.Checking},
		{Phase: serverupdate.Downloading, Version: "0.71.1", Total: 200},
		{Phase: serverupdate.Downloading, Version: "0.71.1", Received: 1, Total: 200},
		{Phase: serverupdate.Downloading, Version: "0.71.1", Received: 2, Total: 200},
		{Phase: serverupdate.Downloading, Version: "0.71.1", Received: 200, Total: 200},
		{Phase: serverupdate.Verifying, Version: "0.71.1"},
		{Phase: serverupdate.Installing, Version: "0.71.1"},
	}
	for name, c := range map[string]outcome{
		"installed": {
			serverupdate.Result{Outcome: serverupdate.Installed, Next: "0.71.0", Protocol: 53, Version: "0.71.1", Tag: "v0.71.1", NeedsApp: "0.72.0"},
			[]string{
				`{"type":"progress","phase":"checking"}`,
				`{"type":"progress","phase":"downloading","total":200,"version":"0.71.1"}`,
				`{"type":"progress","phase":"downloading","received":2,"total":200,"version":"0.71.1"}`,
				`{"type":"progress","phase":"downloading","received":200,"total":200,"version":"0.71.1"}`,
				`{"type":"progress","phase":"verifying","version":"0.71.1"}`,
				`{"type":"progress","phase":"installing","version":"0.71.1"}`,
				`{"type":"result","outcome":"installed","next":"0.71.0","protocol":53,"version":"0.71.1","needsApp":"0.72.0"}`,
			},
			0,
		},
		"available":       {serverupdate.Result{Outcome: serverupdate.Available, Next: "0.71.0", Protocol: 53, Version: "0.71.1"}, []string{`{"type":"result","outcome":"available","next":"0.71.0","protocol":53,"version":"0.71.1"}`}, 0},
		"up to date":      {serverupdate.Result{Outcome: serverupdate.UpToDate, Next: "0.71.1", Protocol: 53}, []string{`{"type":"result","outcome":"up-to-date","next":"0.71.1","protocol":53}`}, 0},
		"needs a new app": {serverupdate.Result{Outcome: serverupdate.NeedsNewerApp, Next: "0.71.1", Protocol: 53, NeedsApp: "0.72.0"}, []string{`{"type":"result","outcome":"needs-newer-app","next":"0.71.1","protocol":53,"needsApp":"0.72.0"}`}, 0},
		"other protocol":  {serverupdate.Result{Outcome: serverupdate.OtherProtocol, Next: "0.71.1", Protocol: 53}, []string{`{"type":"result","outcome":"other-protocol","next":"0.71.1","protocol":53}`}, 0},
		"in progress":     {serverupdate.Result{Outcome: serverupdate.InProgress}, []string{`{"type":"result","outcome":"in-progress"}`}, 3},
		"feed":            {serverupdate.Result{Outcome: serverupdate.FeedUnavailable, Next: "0.71.1", Protocol: 53, Err: errors.New("offline")}, []string{`{"type":"result","outcome":"feed-unavailable","next":"0.71.1","protocol":53,"error":"offline"}`}, 1},
		"failed":          {serverupdate.Result{Outcome: serverupdate.Failed, Next: "0.71.1", Protocol: 53, Version: "0.71.2", Err: errors.New("bad signature"), Reason: serverupdate.ReasonSignature}, []string{`{"type":"result","outcome":"failed","next":"0.71.1","protocol":53,"version":"0.71.2","error":"bad signature","reason":"signature"}`}, 1},
		"not installed":   {serverupdate.Result{Outcome: serverupdate.Failed, Err: serverbundle.ErrNotInstalled}, []string{`{"type":"result","outcome":"not-installed","error":"no Kit Server is installed in this Kit home"}`}, 1},
	} {
		t.Run(name, func(t *testing.T) {
			var asked []serverupdate.Options
			command := serverUpdateCommand{
				paths: apphome.FromHome("/tmp/kit-home"), release: true,
				update: func(_ context.Context, options serverupdate.Options, report func(serverupdate.Progress)) serverupdate.Result {
					asked = append(asked, options)
					if c.result.Outcome == serverupdate.Installed {
						for _, step := range progress {
							report(step)
						}
					}
					return c.result
				},
			}
			var stdout, stderr bytes.Buffer
			code := command.run(context.Background(), serverUpdateOptions{JSON: true, Beta: true, Protocol: 53}, &stdout, &stderr)
			lines := strings.Split(strings.TrimSuffix(stdout.String(), "\n"), "\n")
			if code != c.exit || stderr.Len() != 0 || !slices.Equal(lines, c.lines) {
				t.Fatalf("exit %d, stderr %q, stdout:\n%s\nwant exit %d, stdout:\n%s", code, stderr.String(), stdout.String(), c.exit, strings.Join(c.lines, "\n"))
			}
			if want := []serverupdate.Options{{Beta: true, Protocol: 53}}; !reflect.DeepEqual(asked, want) {
				t.Fatalf("asked %+v", asked)
			}
		})
	}
	// A development build never checks.
	var stdout, stderr bytes.Buffer
	command := serverUpdateCommand{release: false, update: func(context.Context, serverupdate.Options, func(serverupdate.Progress)) serverupdate.Result {
		t.Fatal("a development build checked")
		return serverupdate.Result{}
	}}
	if code := command.run(context.Background(), serverUpdateOptions{JSON: true}, &stdout, &stderr); code != 0 || stdout.String() != `{"type":"result","outcome":"development-build"}`+"\n" {
		t.Fatalf("development build: exit %d, stdout %q", code, stdout.String())
	}
}

func TestServerUpdateSaysWhatHappened(t *testing.T) {
	paths := apphome.FromHome("/tmp/kit-home")
	for _, c := range []struct {
		name           string
		options        serverUpdateOptions
		result         serverupdate.Result
		stdout, stderr string
	}{
		{"installed", serverUpdateOptions{}, serverupdate.Result{Outcome: serverupdate.Installed, Next: "0.71.0", Version: "0.71.1"},
			"Downloading Kit Server 0.71.1…\nKit Server 0.71.1 is installed. It runs when the server restarts: `kit server restart`.\n", ""},
		{"available", serverUpdateOptions{Check: true}, serverupdate.Result{Outcome: serverupdate.Available, Next: "0.71.0", Version: "0.71.1", NeedsApp: "0.72.0"},
			"Kit Server 0.71.0 → 0.71.1\nInstall it with `kit server update`.\nKit Server 0.72.0 needs a newer Kit for Mac.\n", ""},
		{"up to date", serverUpdateOptions{}, serverupdate.Result{Outcome: serverupdate.UpToDate, Next: "0.71.1"}, "Kit Server 0.71.1 is up to date.\n", ""},
		{"other protocol", serverUpdateOptions{Protocol: 54}, serverupdate.Result{Outcome: serverupdate.OtherProtocol, Next: "0.71.1", Protocol: 53},
			"Kit Server 0.71.1 speaks session protocol 53, not 54, so it isn't updated.\n", ""},
		{"in progress", serverUpdateOptions{}, serverupdate.Result{Outcome: serverupdate.InProgress}, "", "kit: another update of /tmp/kit-home's Kit Server is in progress\n"},
		{"not installed", serverUpdateOptions{}, serverupdate.Result{Outcome: serverupdate.Failed, Err: serverbundle.ErrNotInstalled}, "", "kit: no Kit Server is installed in /tmp/kit-home; Kit for Mac installs it\n"},
		{"feed", serverUpdateOptions{}, serverupdate.Result{Outcome: serverupdate.FeedUnavailable, Err: errors.New("offline")}, "", "kit: check for a Kit Server update: offline\n"},
		{"failed", serverUpdateOptions{}, serverupdate.Result{Outcome: serverupdate.Failed, Err: errors.New("bad signature")}, "", "kit: Kit Server update failed: bad signature\n"},
	} {
		t.Run(c.name, func(t *testing.T) {
			command := serverUpdateCommand{paths: paths, release: true, update: func(_ context.Context, _ serverupdate.Options, report func(serverupdate.Progress)) serverupdate.Result {
				if c.result.Outcome == serverupdate.Installed {
					report(serverupdate.Progress{Phase: serverupdate.Downloading, Version: c.result.Version, Total: 2})
					report(serverupdate.Progress{Phase: serverupdate.Downloading, Version: c.result.Version, Received: 2, Total: 2})
				}
				return c.result
			}}
			var stdout, stderr bytes.Buffer
			command.run(context.Background(), c.options, &stdout, &stderr)
			if stdout.String() != c.stdout || stderr.String() != c.stderr {
				t.Fatalf("stdout %q, stderr %q; want %q, %q", stdout.String(), stderr.String(), c.stdout, c.stderr)
			}
		})
	}
}
