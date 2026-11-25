package daemonctl

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/clienttransport"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/version"
	"github.com/gofrs/flock"
)

func TestStopIfIdleLeavesABusyOrOlderServerRunning(t *testing.T) {
	const (
		token      = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
		instanceID = "idle-instance"
	)
	// 409 while busy, 404 as an older server, then 202.
	var answer atomic.Int32
	answer.Store(http.StatusConflict)
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if request.Header.Get("Authorization") != "Bearer "+token || request.Header.Get(instanceHeader) != instanceID {
			http.Error(writer, "unauthorized", http.StatusUnauthorized)
			return
		}
		switch {
		case request.Method == http.MethodGet && request.URL.Path == "/v1/health":
			writeJSON(writer, http.StatusOK, map[string]any{
				"instanceId": instanceID, "pid": os.Getpid(), "kitVersion": "test",
				"protocolVersion": version.SessionProtocolVersion, "databaseReady": true,
			})
		case request.Method == http.MethodPost && request.URL.Path == httpapi.ShutdownIfIdle.Path:
			switch answer.Load() {
			case http.StatusConflict:
				writeJSON(writer, http.StatusConflict, map[string]any{"error": map[string]any{
					"code": "conflict", "message": "sessions are working or waiting on their user",
					"details": map[string]int{"working": 2, "waiting": 1},
				}})
			case http.StatusNotFound:
				http.NotFound(writer, request)
			default:
				writeJSON(writer, http.StatusAccepted, map[string]bool{"stopping": true})
			}
		default:
			http.NotFound(writer, request)
		}
	}))
	defer server.Close()

	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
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
	manager := NewManager(paths)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	var busy *clienttransport.ServerBusyError
	if err := manager.StopIfIdle(ctx); !errors.As(err, &busy) || busy.Activity != (httpapi.ServerActivity{Working: 2, Waiting: 1}) {
		t.Fatalf("StopIfIdle() on a busy server = %v, want its counts", err)
	}
	answer.Store(http.StatusNotFound)
	if err := manager.StopIfIdle(ctx); !errors.Is(err, httpapi.ErrOperationNotServed) {
		t.Fatalf("StopIfIdle() on an older server = %v, want ErrOperationNotServed", err)
	}
	if _, err := localdiscovery.Load(paths); err != nil {
		t.Fatalf("a refused stop cleared the registry: %v", err)
	}

	answer.Store(http.StatusAccepted)
	if err := manager.StopWhen(ctx, StopConditions{IfIdle: true, PID: os.Getpid() + 1}); !errors.Is(err, ErrServerReplaced) {
		t.Fatalf("StopWhen() for another process = %v, want ErrServerReplaced", err)
	}
	if _, err := localdiscovery.Load(paths); err != nil {
		t.Fatalf("a stop for another process cleared the registry: %v", err)
	}

	_ = lifetime.Unlock()
	if err := manager.StopWhen(ctx, StopConditions{IfIdle: true, PID: os.Getpid()}); err != nil {
		t.Fatalf("StopWhen() on the expected idle server = %v", err)
	}
	if _, err := localdiscovery.Load(paths); err == nil {
		t.Fatal("an idle server's registry remains after it stopped")
	}
	if err := manager.StopWhen(ctx, StopConditions{IfIdle: true, PID: os.Getpid()}); !errors.Is(err, ErrServerReplaced) {
		t.Fatalf("StopWhen() for a process with no server published = %v, want ErrServerReplaced", err)
	}
}
