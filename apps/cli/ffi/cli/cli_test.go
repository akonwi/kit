package cli

import (
	"bytes"
	"context"
	"io"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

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

func TestServerCommandRejectsUnreachableListenAddress(t *testing.T) {
	t.Setenv("KIT_HOME", t.TempDir())
	var stdout, stderr bytes.Buffer
	if code := RunServer(context.Background(), []string{"start", "--listen", "192.168.1.10:7777"}, &stdout, &stderr); code != 2 {
		t.Fatalf("exit = %d, want 2; stderr = %q", code, stderr.String())
	}
	if !strings.Contains(stderr.String(), "loopback address or 0.0.0.0/::") {
		t.Fatalf("stderr = %q, want the listen address rule", stderr.String())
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
	code := RunServer(context.Background(), []string{"status"}, &stdout, &stderr)
	if code != 1 {
		t.Fatalf("exit code = %d, want 1", code)
	}
	if !strings.Contains(stderr.String(), "server unavailable") {
		t.Fatalf("stderr = %q, want unavailable message", stderr.String())
	}
}

func TestAPickedSessionOpensInteractively(t *testing.T) {
	t.Parallel()
	picked := Open(PickSession(InteractiveOptions{}), "session_1")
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
