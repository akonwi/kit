package server

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"path/filepath"
	"reflect"
	"strconv"
	"strings"
	"testing"
	"time"

	kit "github.com/akonwi/kit/api"
	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/clienttransport"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/localdiscovery"
	"github.com/akonwi/kit/internal/version"
)

// deletionDaemon runs a daemon and returns its paths.
func deletionDaemon(t *testing.T) apphome.Paths {
	t.Helper()
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "kit"))
	ctx, cancel := context.WithCancel(t.Context())
	done := make(chan error, 1)
	go func() {
		done <- Run(ctx, RunOptions{Paths: paths, Providers: &daemonEchoProviders{}, Logger: slog.New(slog.NewTextHandler(io.Discard, nil))})
	}()
	t.Cleanup(func() {
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Error(err)
			}
		case <-time.After(10 * time.Second):
			t.Error("daemon shutdown blocked")
		}
	})
	probe := localTransport(paths)
	defer probe.CloseIdleConnections()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, _, err := probe.Probe(t.Context(), true); err == nil {
			return paths
		}
		if time.Now().After(deadline) {
			t.Fatal("daemon not ready")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func deletionClient(t *testing.T, paths apphome.Paths) *clienttransport.Client {
	t.Helper()
	client := localTransport(paths)
	t.Cleanup(client.CloseIdleConnections)
	return client
}

// watchServerEvents opens the server event stream and returns the deletions
// it carries. The stream is open, so the server has subscribed.
func watchServerEvents(t *testing.T, client *clienttransport.Client) <-chan string {
	t.Helper()
	body, err := client.StreamServerEvents(t.Context())
	if err != nil {
		t.Fatalf("StreamServerEvents() = %v", err)
	}
	deleted := make(chan string, 16)
	go func() {
		defer body.Close()
		defer close(deleted)
		_ = clienttransport.ReadServerEvents(body, func(event protocol.SessionDeleted) error {
			deleted <- event.SessionID
			return nil
		})
	}()
	t.Cleanup(func() { _ = body.Close() })
	return deleted
}

func nextServerDeletion(t *testing.T, deleted <-chan string) string {
	t.Helper()
	select {
	case id, ok := <-deleted:
		if !ok {
			t.Fatal("server event stream ended")
		}
		return id
	case <-time.After(5 * time.Second):
		t.Fatal("no session deletion arrived")
		return ""
	}
}

func createDeletionSession(t *testing.T, client *clienttransport.Client, temporary bool) string {
	t.Helper()
	input := protocol.CreateSessionInput{CWD: t.TempDir(), Model: "test/echo", Temporary: temporary}
	if temporary {
		id, err := identifier.New("session_")
		if err != nil {
			t.Fatal(err)
		}
		input.ID = id
	}
	created, err := client.CreateSession(t.Context(), input)
	if err != nil {
		t.Fatal(err)
	}
	return created.ID
}

func TestSessionDeletionReachesClientsNotWatchingTheSession(t *testing.T) {
	paths := deletionDaemon(t)
	deleter, bystander, other := deletionClient(t, paths), deletionClient(t, paths), deletionClient(t, paths)
	heardByDeleter := watchServerEvents(t, deleter)
	heardByBystander := watchServerEvents(t, bystander)
	deleted := createDeletionSession(t, deleter, false)
	kept := createDeletionSession(t, other, false)
	// other watches the kept session's own stream only, never the deleted one.
	if _, err := other.GetSessionSnapshot(t.Context(), kept); err != nil {
		t.Fatal(err)
	}

	if err := deleter.DeleteSession(t.Context(), deleted, false); err != nil {
		t.Fatal(err)
	}
	if got := nextServerDeletion(t, heardByDeleter); got != deleted {
		t.Fatalf("deleting client heard %q, want %q", got, deleted)
	}
	if got := nextServerDeletion(t, heardByBystander); got != deleted {
		t.Fatalf("bystander heard %q, want %q", got, deleted)
	}
	result, err := other.LookupSessionDeletions(t.Context(), protocol.SessionDeletionLookupInput{SessionIDs: []string{kept, deleted}})
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{deleted}; !reflect.DeepEqual(result.Deleted, want) {
		t.Fatalf("lookup = %v, want %v", result.Deleted, want)
	}
	if _, err := other.GetSessionSnapshot(t.Context(), kept); err != nil {
		t.Fatalf("unrelated session after deletion: %v", err)
	}
}

func TestFailedAndRepeatedSessionDeletionsAnnounceNothing(t *testing.T) {
	paths := deletionDaemon(t)
	client := deletionClient(t, paths)
	heard := watchServerEvents(t, client)
	deleted := createDeletionSession(t, client, false)
	temporary := createDeletionSession(t, client, true)
	sentinel := createDeletionSession(t, client, false)
	if err := client.DeleteSession(t.Context(), deleted, false); err != nil {
		t.Fatal(err)
	}
	if got := nextServerDeletion(t, heard); got != deleted {
		t.Fatalf("heard %q, want %q", got, deleted)
	}

	var apiError *clienttransport.APIError
	if err := client.DeleteSession(t.Context(), deleted, false); err != nil {
		t.Fatalf("repeated DeleteSession() = %v", err)
	}
	if err := client.DeleteSession(t.Context(), "session_"+strings.Repeat("0", 32), false); !errors.As(err, &apiError) || apiError.StatusCode != http.StatusNotFound {
		t.Fatalf("DeleteSession(unknown) = %v", err)
	}
	if err := client.DeleteSession(t.Context(), temporary, false); !errors.As(err, &apiError) || apiError.StatusCode != http.StatusBadRequest {
		t.Fatalf("DeleteSession(temporary) = %v", err)
	}
	if err := client.DisposeTemporarySession(t.Context(), temporary); err != nil {
		t.Fatal(err)
	}
	if err := client.DeleteSession(t.Context(), sentinel, false); err != nil {
		t.Fatal(err)
	}
	if got := nextServerDeletion(t, heard); got != sentinel {
		t.Fatalf("first deletion after failures heard = %q, want the sentinel %q", got, sentinel)
	}
	result, err := client.LookupSessionDeletions(t.Context(), protocol.SessionDeletionLookupInput{SessionIDs: []string{temporary}})
	if err != nil {
		t.Fatal(err)
	}
	if len(result.Deleted) != 0 {
		t.Fatalf("lookup of a disposed temporary session = %v, want none", result.Deleted)
	}
}

func TestSessionDeletionRoutesRequireCredentialAndProtocol(t *testing.T) {
	paths := deletionDaemon(t)
	connection, err := localdiscovery.Resolve(paths)
	if err != nil {
		t.Fatal(err)
	}
	// Each request checks a status in isolation. Disable connection reuse so
	// a spare connection from the client cannot keep daemon shutdown waiting.
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.DisableKeepAlives = true
	client := &http.Client{Transport: transport}
	t.Cleanup(client.CloseIdleConnections)
	for _, test := range []struct {
		name, method, path, token, protocol string
		body                                string
		want                                int
	}{
		{"catalog without credential", http.MethodGet, httpapi.StreamSessionCatalogEvents.Path, "", strconv.Itoa(version.SessionProtocolVersion), "", http.StatusUnauthorized},
		{"catalog with another protocol", http.MethodGet, httpapi.StreamSessionCatalogEvents.Path, connection.Token, "1", "", http.StatusUpgradeRequired},
		{"stream without credential", http.MethodGet, httpapi.StreamServerEvents.Path, "", strconv.Itoa(version.SessionProtocolVersion), "", http.StatusUnauthorized},
		{"lookup without credential", http.MethodPost, httpapi.LookupSessionDeletions.Path, "", strconv.Itoa(version.SessionProtocolVersion), `{"sessionIds":["session_` + strings.Repeat("0", 32) + `"]}`, http.StatusUnauthorized},
		{"stream with another protocol", http.MethodGet, httpapi.StreamServerEvents.Path, connection.Token, "1", "", http.StatusUpgradeRequired},
		{"lookup with another protocol", http.MethodPost, httpapi.LookupSessionDeletions.Path, connection.Token, "1", `{"sessionIds":["session_` + strings.Repeat("0", 32) + `"]}`, http.StatusUpgradeRequired},
		{"empty lookup", http.MethodPost, httpapi.LookupSessionDeletions.Path, connection.Token, strconv.Itoa(version.SessionProtocolVersion), `{"sessionIds":[]}`, http.StatusBadRequest},
	} {
		t.Run(test.name, func(t *testing.T) {
			request, err := http.NewRequestWithContext(t.Context(), test.method, connection.URL+test.path, strings.NewReader(test.body))
			if err != nil {
				t.Fatal(err)
			}
			if test.token != "" {
				request.Header.Set("Authorization", "Bearer "+test.token)
			}
			request.Header.Set(httpapi.InstanceHeader, connection.InstanceID)
			request.Header.Set(httpapi.ProtocolHeader, test.protocol)
			request.Header.Set("Content-Type", "application/json")
			response, err := client.Do(request)
			if err != nil {
				t.Fatal(err)
			}
			_ = response.Body.Close()
			if response.StatusCode != test.want {
				t.Fatalf("status = %d, want %d", response.StatusCode, test.want)
			}
		})
	}
}

func TestSessionDeletionWatchLooksUpWhatItMissed(t *testing.T) {
	paths := deletionDaemon(t)
	transport := deletionClient(t, paths)
	missed := createDeletionSession(t, transport, false)
	kept := createDeletionSession(t, transport, false)
	live := createDeletionSession(t, transport, false)
	if err := transport.DeleteSession(t.Context(), missed, false); err != nil {
		t.Fatal(err)
	}
	client, err := kit.Connect(t.Context(), kit.Home(paths.Home))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = client.Close() })
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	reported := make(chan []string, 4)
	done := make(chan error, 1)
	go func() {
		done <- client.WatchSessionDeletions(ctx, func() []string { return []string{missed, kept, live} }, func(ids []string) { reported <- ids })
	}()
	next := func() []string {
		t.Helper()
		select {
		case ids := <-reported:
			return ids
		case <-time.After(5 * time.Second):
			t.Fatal("no deletion reported")
			return nil
		}
	}
	if got, want := next(), []string{missed}; !reflect.DeepEqual(got, want) {
		t.Fatalf("lookup reported %v, want %v", got, want)
	}
	if err := transport.DeleteSession(t.Context(), live, false); err != nil {
		t.Fatal(err)
	}
	if got, want := next(), []string{live}; !reflect.DeepEqual(got, want) {
		t.Fatalf("live deletion reported %v, want %v", got, want)
	}
	cancel()
	if err := <-done; !errors.Is(err, context.Canceled) {
		t.Fatalf("WatchSessionDeletions() after cancel = %v", err)
	}
}
