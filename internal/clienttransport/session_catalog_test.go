package clienttransport

import (
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strconv"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/version"
)

func TestSessionCatalogStreamUsesAuthenticatedServerRoute(t *testing.T) {
	const (
		instanceID = "instance_test"
		sessionID  = "session_0123456789abcdef0123456789abcdef"
		session    = `{"id":"` + sessionID + `","cwd":"/project","model":"provider/model","thinkingLevel":"","configurationRevision":1,"createdAt":"2026-06-01T00:00:00Z","updatedAt":"2026-06-01T00:00:00Z"}`
	)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet || r.URL.RequestURI() != "/v1/session-catalog/events" {
			http.NotFound(w, r)
			return
		}
		if r.Header.Get("Authorization") != "Bearer secret" ||
			r.Header.Get(httpapi.InstanceHeader) != instanceID ||
			r.Header.Get(httpapi.ProtocolHeader) != strconv.Itoa(version.SessionProtocolVersion) {
			http.Error(w, "missing client credentials", http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = io.WriteString(w, "event: session.catalog.changed\ndata: {\"kind\":\"session.catalog.changed\",\"future\":1}\n\n"+
			": heartbeat\n\n"+
			"event: session.created\ndata: {\"kind\":\"session.created\",\"session\":"+session+"}\n\n"+
			"event: session.updated\ndata: {\"kind\":\"session.updated\",\"session\":"+session+"}\n\n"+
			"event: session.deleted\ndata: {\"kind\":\"session.deleted\",\"sessionId\":\""+sessionID+"\"}\n\n")
	}))
	defer server.Close()
	client := fixedEndpoint(server.URL, "secret", instanceID)
	body, err := client.StreamSessionCatalogEvents(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer body.Close()
	var kinds []string
	if err := ReadSessionCatalogEvents(body, func(event protocol.SessionCatalogEvent) error {
		kinds = append(kinds, event.Kind)
		switch event.Kind {
		case protocol.SessionCatalogEventCreated, protocol.SessionCatalogEventUpdated:
			if event.Session == nil || event.Session.ID != sessionID || event.Session.CWD != "/project" {
				t.Errorf("%s session = %+v, want metadata for %s", event.Kind, event.Session, sessionID)
			}
		case protocol.SessionCatalogEventDeleted:
			if event.SessionID != sessionID {
				t.Errorf("deleted session id = %q, want %q", event.SessionID, sessionID)
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	want := []string{protocol.SessionCatalogEventChanged, protocol.SessionCatalogEventCreated, protocol.SessionCatalogEventUpdated, protocol.SessionCatalogEventDeleted}
	if !slices.Equal(kinds, want) {
		t.Fatalf("received event kinds %v, want %v", kinds, want)
	}
}

func TestSessionCatalogStreamDistinguishesUnrouted404(t *testing.T) {
	for _, tc := range []struct {
		name    string
		handler http.Handler
		missing bool
	}{
		{name: "unrouted", handler: http.NotFoundHandler(), missing: true},
		{name: "declared", handler: http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusNotFound)
			_, _ = io.WriteString(w, `{"error":{"code":"not_found","message":"not found"}}`)
		})},
	} {
		t.Run(tc.name, func(t *testing.T) {
			server := httptest.NewServer(tc.handler)
			defer server.Close()
			client := fixedEndpoint(server.URL, "secret", "instance_test")
			body, err := client.StreamSessionCatalogEvents(t.Context())
			if body != nil {
				body.Close()
			}
			if tc.missing {
				if !errors.Is(err, httpapi.ErrOperationNotServed) {
					t.Fatalf("unrouted 404 = %v, want ErrOperationNotServed", err)
				}
				return
			}
			var apiErr *APIError
			if !errors.As(err, &apiErr) || apiErr.Code != "not_found" {
				t.Fatalf("declared 404 = %v, want not_found APIError", err)
			}
		})
	}
}
