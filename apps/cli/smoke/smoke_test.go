//go:build smoke

// Package smoke runs a built kit the way people and programs run it, for
// what only a real process shows: the daemon a start leaves behind, the
// launcher that owns it, and what reaches a process's stdout. Everything
// else is tested in process. It starts real daemons, each in a temporary
// Kit home, and stops them when a test ends.
//
// Run it against a kit built with `ard build`, and a second build labeled
// with another version:
//
//	KIT_SMOKE_KIT=/path/to/kit KIT_SMOKE_OTHER_KIT=/path/to/other-kit \
//	  go test -tags smoke -count=1 ./smoke
package smoke

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/gofrs/flock"
)

// commandTimeout bounds one kit command: a restart stops a daemon and waits
// for a new one to become ready.
const commandTimeout = 90 * time.Second

// kitUnderTest is the kit the smoke tests run, from KIT_SMOKE_KIT.
func kitUnderTest(t *testing.T) string {
	t.Helper()
	return builtKit(t, "KIT_SMOKE_KIT")
}

// otherKit is a build of the same source labeled with another version,
// from KIT_SMOKE_OTHER_KIT.
func otherKit(t *testing.T) string {
	t.Helper()
	return builtKit(t, "KIT_SMOKE_OTHER_KIT")
}

func builtKit(t *testing.T, variable string) string {
	t.Helper()
	path := os.Getenv(variable)
	if path == "" {
		t.Fatalf("%s names no kit; build one with `ard build main.ard`", variable)
	}
	absolute, err := filepath.Abs(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(absolute); err != nil {
		t.Fatalf("%s: %v", variable, err)
	}
	return absolute
}

// environment is what a kit runs with: home as its Kit home under either
// variable a build reads, and userHome as HOME, whose login shell the
// daemon reads, on top of base.
func environment(base []string, home, userHome string) []string {
	kept := make([]string, 0, len(base)+3)
	for _, entry := range base {
		key, _, _ := strings.Cut(entry, "=")
		if key == apphome.EnvHome || key == apphome.EnvDevHome || key == "HOME" {
			continue
		}
		kept = append(kept, entry)
	}
	return append(kept, apphome.EnvHome+"="+home, apphome.EnvDevHome+"="+home, "HOME="+userHome)
}

// runner runs kits with env and fails the test when one fails.
func runner(t *testing.T, env []string) func(kit string, args ...string) string {
	return func(kit string, args ...string) string {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), commandTimeout)
		defer cancel()
		command := exec.CommandContext(ctx, kit, args...)
		command.Env = env
		command.Dir = t.TempDir()
		output, err := command.CombinedOutput()
		if err != nil {
			t.Fatalf("%s %s: %v\n%s", filepath.Base(kit), strings.Join(args, " "), err, output)
		}
		return string(output)
	}
}

// stopWhenDone stops paths's server with kit when the test ends, whatever
// happened to it. A stop that fails is reported, its launcher's job is
// removed, and a daemon that still holds the home is killed, so a broken
// stop never leaves one running.
func stopWhenDone(t *testing.T, kit string, env []string, paths apphome.Paths) {
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), commandTimeout)
		defer cancel()
		command := exec.CommandContext(ctx, kit, "server", "stop")
		command.Env = env
		if output, err := command.CombinedOutput(); err != nil {
			t.Errorf("stop the test's server: %v\n%s", err, output)
		}
		removeAgent(t, paths)
		deadline := time.Now().Add(5 * time.Second)
		for !released(t, paths) {
			if time.Now().After(deadline) {
				// Only a daemon still published in this temporary home holds
				// its lock, so its PID is the daemon's, not a recycled one.
				registry, err := localdiscovery.Load(paths)
				if err != nil || registry.PID <= 0 {
					t.Errorf("a daemon still holds %s and none is published: %v", paths.Home, err)
					return
				}
				if process, err := os.FindProcess(registry.PID); err == nil {
					_ = process.Kill()
				}
				t.Errorf("killed the test's daemon %d, which kit server stop left running", registry.PID)
				return
			}
			time.Sleep(25 * time.Millisecond)
		}
	})
}

// syncBuffer is a bytes.Buffer safe for a writer and a concurrent reader.
type syncBuffer struct {
	mu     sync.Mutex
	buffer bytes.Buffer
}

func (b *syncBuffer) Write(data []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buffer.Write(data)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buffer.String()
}

// label is kit's version, as `kit version` prints it.
func label(t *testing.T, run func(string, ...string) string, kit string) string {
	t.Helper()
	fields := strings.Fields(run(kit, "version"))
	if len(fields) < 2 {
		t.Fatalf("%s version printed %q", kit, fields)
	}
	return fields[1]
}

// released reports whether no process holds paths's lifetime lock.
func released(t *testing.T, paths apphome.Paths) bool {
	t.Helper()
	lock := flock.New(paths.ServerLock)
	locked, err := lock.TryLock()
	if err != nil {
		t.Fatal(err)
	}
	if locked {
		_ = lock.Unlock()
	}
	return locked
}

// A daemon started by a build with another version label serves this
// kit's clients, which share it rather than replace it; this kit's restart
// replaces it, and its stop returns once the daemon has released the home.
func TestKitsOfAnyBuildShareADaemonUntilARestartReplacesIt(t *testing.T) {
	kit, other := kitUnderTest(t), otherKit(t)
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	env := environment(os.Environ(), paths.Home, t.TempDir())
	run := runner(t, env)
	stopWhenDone(t, kit, env, paths)
	kitLabel, otherLabel := label(t, run, kit), label(t, run, other)
	if kitLabel == otherLabel {
		t.Fatalf("both kits are labeled %s; build the other with --define version=…", kitLabel)
	}

	run(other, "server", "start")
	before, err := localdiscovery.Load(paths)
	if err != nil || before.KitVersion != otherLabel {
		t.Fatalf("the other build's daemon: %+v, %v", before, err)
	}
	if started := run(kit, "server", "start"); started != fmt.Sprintf("server running: pid %d, %s\n", before.PID, before.URL) {
		t.Fatalf("this kit's start = %q, want the other build's daemon", started)
	}
	if status := run(kit, "server", "status"); !strings.Contains(status, "daemon: version "+otherLabel+",") || !strings.Contains(status, "compatibility: compatible\n") {
		t.Fatalf("status = %q", status)
	}

	run(kit, "server", "restart")
	after, err := localdiscovery.Load(paths)
	if err != nil || after.KitVersion != kitLabel || after.PID == before.PID {
		t.Fatalf("after the restart: %+v, %v; before %+v", after, err, before)
	}
	run(kit, "server", "stop")
	if !released(t, paths) {
		t.Fatal("kit server stop returned before the daemon released its lifetime lock")
	}
	if _, err := localdiscovery.Load(paths); err == nil {
		t.Fatal("the stopped daemon is still published")
	}
}

// `kit acp` runs as an editor runs it, against a Kit home that does not
// exist yet, so the first request creates the home and starts its server.
// Every line on stdout must be a JSON-RPC record answering the client;
// whatever else the process or the server it starts writes belongs on
// stderr.
func TestACPStdoutCarriesOnlyProtocolRecordsFromAnEmptyHome(t *testing.T) {
	kit := kitUnderTest(t)
	home := filepath.Join(t.TempDir(), "home")
	env := environment(os.Environ(), home, t.TempDir())
	stopWhenDone(t, kit, env, apphome.FromHome(home))

	ctx, cancel := context.WithTimeout(context.Background(), commandTimeout)
	defer cancel()
	command := exec.CommandContext(ctx, kit, "acp")
	command.Env = env
	command.Dir = t.TempDir()
	stdin, err := command.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdoutPipe, err := command.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	var stderr syncBuffer
	command.Stderr = &stderr
	if err := command.Start(); err != nil {
		t.Fatal(err)
	}

	lines := make(chan string)
	go func() {
		defer close(lines)
		scanner := bufio.NewScanner(stdoutPipe)
		scanner.Buffer(make([]byte, 0, 64*1024), 16<<20)
		for scanner.Scan() {
			lines <- scanner.Text()
		}
	}()
	var stdout []string
	// await reads stdout until the response to id arrives.
	await := func(id int) map[string]any {
		t.Helper()
		for {
			select {
			case line, open := <-lines:
				if !open {
					t.Fatalf("stdout closed before response %d\nstdout:\n%s\nstderr:\n%s", id, strings.Join(stdout, "\n"), stderr.String())
				}
				stdout = append(stdout, line)
				var record map[string]any
				if err := json.Unmarshal([]byte(line), &record); err != nil {
					t.Fatalf("stdout line is not JSON: %q\nstderr:\n%s", line, stderr.String())
				}
				if record["jsonrpc"] != "2.0" {
					t.Fatalf("stdout line is not a JSON-RPC 2.0 record: %q", line)
				}
				if value, ok := record["id"].(float64); ok && int(value) == id && record["method"] == nil {
					return record
				}
			case <-ctx.Done():
				t.Fatalf("no response %d: %v\nstdout:\n%s\nstderr:\n%s", id, ctx.Err(), strings.Join(stdout, "\n"), stderr.String())
			}
		}
	}
	send := func(id int, method string, params any) {
		t.Helper()
		record, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": id, "method": method, "params": params})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := fmt.Fprintf(stdin, "%s\n", record); err != nil {
			t.Fatalf("write %s: %v", method, err)
		}
	}

	send(1, "initialize", map[string]any{"protocolVersion": 1, "clientCapabilities": map[string]any{}})
	if result, _ := await(1)["result"].(map[string]any); result["protocolVersion"] != float64(1) {
		t.Fatalf("initialize result = %v", result)
	}
	// A new home has no provider logged in, which the client hears as the
	// error that asks for authentication.
	send(2, "session/new", map[string]any{"cwd": command.Dir, "mcpServers": []any{}})
	if failure, _ := await(2)["error"].(map[string]any); failure["code"] != float64(-32000) {
		t.Fatalf("session/new error = %v, want code -32000", failure)
	}
	send(3, "session/list", map[string]any{})
	if result, _ := await(3)["result"].(map[string]any); result == nil || len(result["sessions"].([]any)) != 0 {
		t.Fatalf("session/list result = %v, want no sessions", result)
	}

	if err := stdin.Close(); err != nil {
		t.Fatal(err)
	}
	for line := range lines {
		stdout = append(stdout, line)
		if !json.Valid([]byte(line)) {
			t.Fatalf("stdout line is not JSON: %q", line)
		}
	}
	if err := command.Wait(); err != nil {
		t.Fatalf("kit acp: %v\nstderr:\n%s", err, stderr.String())
	}
	if _, err := os.Stat(apphome.FromHome(home).ServerRegistry); err != nil {
		t.Fatalf("kit acp did not start the home's server: %v", err)
	}
}
