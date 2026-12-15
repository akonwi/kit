package clienttransport

import (
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
)

const (
	lookupAsked    = "session_0123456789abcdef0123456789abcdef"
	lookupNotAsked = "session_fedcba9876543210fedcba9876543210"
)

func TestSessionDeletionOperationsReportAnOlderServerAsNotServed(t *testing.T) {
	server := httptest.NewServer(http.NotFoundHandler())
	defer server.Close()
	client := fixedEndpoint(server.URL, "secret", "instance_test")
	if _, err := client.StreamServerEvents(t.Context()); !errors.Is(err, httpapi.ErrOperationNotServed) {
		t.Fatalf("stream from an older server = %v, want ErrOperationNotServed", err)
	}
	_, err := client.LookupSessionDeletions(t.Context(), protocol.SessionDeletionLookupInput{SessionIDs: []string{lookupAsked}})
	if !errors.Is(err, httpapi.ErrOperationNotServed) {
		t.Fatalf("lookup from an older server = %v, want ErrOperationNotServed", err)
	}
}

func TestSessionDeletionLookupRejectsSessionsItDidNotAskAbout(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(response http.ResponseWriter, request *http.Request) {
		response.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(response, `{"deleted":["`+lookupNotAsked+`"]}`)
	}))
	defer server.Close()
	client := fixedEndpoint(server.URL, "secret", "instance_test")
	_, err := client.LookupSessionDeletions(t.Context(), protocol.SessionDeletionLookupInput{SessionIDs: []string{lookupAsked}})
	var protocolErr *ProtocolError
	if !errors.As(err, &protocolErr) {
		t.Fatalf("lookup naming an unasked session = %v, want a protocol error", err)
	}
}
