package clienttransport

import (
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/version"
)

func TestSessionCatalogStreamUsesAuthenticatedServerRoute(t *testing.T) {
	const instanceID = "instance_test"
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
		_, _ = io.WriteString(w, ": heartbeat\n\nevent: session.catalog.changed\ndata: {\"changed\":true,\"future\":1}\n\n")
	}))
	defer server.Close()
	client := fixedEndpoint(server.URL, "secret", instanceID)
	body, err := client.StreamSessionCatalogEvents(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer body.Close()
	var received []protocol.SessionCatalogChanged
	if err := ReadSessionCatalogEvents(body, func(event protocol.SessionCatalogChanged) error {
		received = append(received, event)
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if len(received) != 1 || !received[0].Changed {
		t.Fatalf("received %v, want one invalidation", received)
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
