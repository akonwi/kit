package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/version"
	"github.com/gofrs/flock"
)

// TestServerStopWithPIDStopsOnlyThatServer runs `kit server stop` against
// a fake published server: it stops only the process --pid names, and only
// an idle one with --if-idle, exiting 3 with the server running otherwise.
func TestServerStopWithPIDStopsOnlyThatServer(t *testing.T) {
	const (
		token      = "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
		instanceID = "stop-instance"
	)
	var busy atomic.Bool
	var stops atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.Header.Get("Authorization") != "Bearer "+token || request.Header.Get(httpapi.InstanceHeader) != instanceID {
			http.Error(writer, "unauthorized", http.StatusUnauthorized)
			return
		}
		answer := func(status int, value any) {
			writer.Header().Set("Content-Type", "application/json")
			writer.WriteHeader(status)
			_ = json.NewEncoder(writer).Encode(value)
		}
		switch {
		case request.Method == http.MethodGet && request.URL.Path == "/v1/health":
			answer(http.StatusOK, map[string]any{
				"instanceId": instanceID, "pid": os.Getpid(), "kitVersion": "test",
				"protocolVersion": version.SessionProtocolVersion, "databaseReady": true,
			})
		case request.Method == http.MethodPost && request.URL.Path == httpapi.ShutdownIfIdle.Path && busy.Load():
			answer(http.StatusConflict, map[string]any{"error": map[string]any{
				"code": "conflict", "message": "sessions are working or waiting on their user",
				"details": map[string]int{"working": 2, "waiting": 0},
			}})
		case request.Method == http.MethodPost &&
			(request.URL.Path == httpapi.Shutdown.Path || request.URL.Path == httpapi.ShutdownIfIdle.Path):
			stops.Add(1)
			answer(http.StatusAccepted, map[string]bool{"stopping": true})
		default:
			http.NotFound(writer, request)
		}
	}))
	defer server.Close()

	home := filepath.Join(t.TempDir(), "kit")
	t.Setenv("KIT_HOME", home)
	paths := apphome.FromHome(home)
	if err := paths.Ensure(); err != nil {
		t.Fatal(err)
	}
	if err := localdiscovery.Publish(paths, token, localdiscovery.Registry{
		RegistryVersion: version.LocalRegistryVersion, ProtocolVersion: version.SessionProtocolVersion,
		KitVersion: "test", PID: os.Getpid(), InstanceID: instanceID, URL: server.URL, StartedAt: time.Now().UTC(),
	}); err != nil {
		t.Fatal(err)
	}
	// The running server holds its lifetime lock; a refused stop must not
	// wait for it.
	lifetime := flock.New(paths.ServerLock)
	if locked, err := lifetime.TryLock(); err != nil || !locked {
		t.Fatalf("hold lifetime lock: %v, %v", locked, err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
	defer cancel()
	stop := func(args ...string) (int, string) {
		var stdout, stderr bytes.Buffer
		code := runServerCommand(ctx, append([]string{"stop"}, args...), &stdout, &stderr)
		return code, stdout.String() + stderr.String()
	}
	published := func() bool {
		_, err := localdiscovery.Load(paths)
		return err == nil
	}

	other := strconv.Itoa(os.Getpid() + 1)
	if code, output := stop("--pid", other); code != refusedExit ||
		output != "kit: nothing was stopped: the server no longer runs as the expected process "+other+"\n" {
		t.Fatalf("stop --pid %s = %d, %q", other, code, output)
	}
	busy.Store(true)
	if code, output := stop("--if-idle", "--pid", strconv.Itoa(os.Getpid())); code != refusedExit ||
		output != "kit: the server keeps running: 2 sessions are working and 0 are waiting on you\n" {
		t.Fatalf("stop --if-idle on a busy server = %d, %q", code, output)
	}
	if stops.Load() != 0 || !published() {
		t.Fatalf("a refused stop stopped the server: %d stops, published = %t", stops.Load(), published())
	}

	busy.Store(false)
	_ = lifetime.Unlock()
	if code, output := stop("--if-idle", "--pid", strconv.Itoa(os.Getpid())); code != 0 || !strings.HasPrefix(output, "server stopped") {
		t.Fatalf("stop --if-idle --pid on the idle server = %d, %q", code, output)
	}
	if stops.Load() != 1 || published() {
		t.Fatalf("the matching stop: %d stops, published = %t", stops.Load(), published())
	}
}
