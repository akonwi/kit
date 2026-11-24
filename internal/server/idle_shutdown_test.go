package server

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http/httptest"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/clienttransport"
	"github.com/akonwi/kit/internal/daemonctl"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/serveraccess"
	kitsession "github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/storage"
	"github.com/akonwi/kit/internal/version"
)

func TestShutdownIfIdleStopsOnlyAnIdleServer(t *testing.T) {
	store, err := storage.Open(t.Context(), filepath.Join(t.TempDir(), "kit.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	var (
		busy  atomic.Pointer[kitsession.ActivityCount]
		fail  atomic.Pointer[error]
		stops atomic.Int32
	)
	busy.Store(&kitsession.ActivityCount{Working: 2, Waiting: 1})
	count := func(context.Context) (kitsession.ActivityCount, error) {
		if err := fail.Load(); err != nil {
			return kitsession.ActivityCount{}, *err
		}
		return *busy.Load(), nil
	}
	handler := newHandler(localHandlerOptions{
		access: serveraccess.NewPolicy(nil, nil), token: "test",
		registry: localdiscovery.Registry{InstanceID: "instance_test"}, store: store,
		providers: func(context.Context) []string { return []string{} },
		activity:  count, stopIfIdle: count,
		environmentWarning: "couldn't read the login shell's environment",
		requestStop:        func() { stops.Add(1) },
	})
	server := httptest.NewServer(contractConformanceMiddleware(t, handler, func(err error) { t.Errorf("contract violation: %v", err) }))
	t.Cleanup(server.Close)
	client := clienttransport.New(func() (clienttransport.Connection, error) {
		return clienttransport.Connection{URL: server.URL, Token: "test", InstanceID: "instance_test", ProtocolVersion: version.SessionProtocolVersion}, nil
	})

	_, health, err := client.Probe(t.Context(), true)
	if err != nil {
		t.Fatal(err)
	}
	if health.Activity == nil || *health.Activity != (httpapi.ServerActivity{Working: 2, Waiting: 1}) {
		t.Fatalf("health activity = %+v, want 2 working and 1 waiting", health.Activity)
	}
	if health.EnvironmentWarning != "couldn't read the login shell's environment" {
		t.Fatalf("health environment warning = %q", health.EnvironmentWarning)
	}

	var refused *clienttransport.ServerBusyError
	if err := client.RequestShutdownIfIdle(t.Context()); !errors.As(err, &refused) || refused.Activity != (httpapi.ServerActivity{Working: 2, Waiting: 1}) {
		t.Fatalf("RequestShutdownIfIdle() on a busy server = %v, want the busy count", err)
	}
	if stops.Load() != 0 {
		t.Fatal("a busy server was asked to stop")
	}

	// A count the server can't take leaves it out of health, and the server
	// running.
	unavailable := errors.New("database is locked")
	fail.Store(&unavailable)
	if _, health, err = client.Probe(t.Context(), true); err != nil || health.Activity != nil {
		t.Fatalf("health activity without a count = %+v, %v; want none", health.Activity, err)
	}
	if err := client.RequestShutdownIfIdle(t.Context()); err == nil || stops.Load() != 0 {
		t.Fatalf("RequestShutdownIfIdle() without a count = %v, stops %d; want an error and no stop", err, stops.Load())
	}
	fail.Store(nil)

	busy.Store(&kitsession.ActivityCount{})
	if err := client.RequestShutdownIfIdle(t.Context()); err != nil {
		t.Fatalf("RequestShutdownIfIdle() on an idle server = %v", err)
	}
	if stops.Load() != 1 {
		t.Fatalf("stops = %d, want 1", stops.Load())
	}
	// A server already stopping answers that it is.
	closed := kitsession.ErrClosed
	fail.Store(&closed)
	if err := client.RequestShutdownIfIdle(t.Context()); err != nil {
		t.Fatalf("RequestShutdownIfIdle() while stopping = %v", err)
	}
}

func TestRunStopsWhenIdleAndReportsItsEnvironmentWarning(t *testing.T) {
	t.Parallel()
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	result := make(chan error, 1)
	go func() {
		result <- Run(context.Background(), RunOptions{
			Paths: paths, Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
			EnvironmentWarning: "zsh didn't print its environment\x1b[31m within 10s\n",
		})
	}()
	client := daemonctl.NewClient(paths)
	probeContext, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	var health daemonctl.Health
	for {
		var err error
		if _, health, err = client.Probe(probeContext); err == nil {
			break
		}
		select {
		case <-probeContext.Done():
			t.Fatalf("daemon did not become ready: %v", err)
		case <-time.After(10 * time.Millisecond):
		}
	}
	if health.Activity == nil || *health.Activity != (httpapi.ServerActivity{}) {
		t.Fatalf("health activity = %+v, want none working or waiting", health.Activity)
	}
	if health.EnvironmentWarning != "zsh didn't print its environment [31m within 10s" {
		t.Fatalf("health environment warning = %q", health.EnvironmentWarning)
	}
	if err := client.StopIfIdle(t.Context()); err != nil {
		t.Fatalf("StopIfIdle() = %v", err)
	}
	select {
	case err := <-result:
		if err != nil {
			t.Fatalf("Run() = %v", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("an idle server didn't stop")
	}
}
