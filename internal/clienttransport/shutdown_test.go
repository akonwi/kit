package clienttransport

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/akonwi/kit/internal/httpapi"
)

func TestShutdownIfIdleIsNotServedByAnOlderServer(t *testing.T) {
	// An older server routes only POST /v1/shutdown.
	mux := http.NewServeMux()
	mux.HandleFunc(http.MethodPost+" "+httpapi.Shutdown.Path, func(http.ResponseWriter, *http.Request) {
		t.Error("the older server was asked to stop regardless")
	})
	server := httptest.NewServer(mux)
	t.Cleanup(server.Close)
	client := New(func() (Connection, error) {
		return Connection{URL: server.URL, Token: "test", InstanceID: "instance_test"}, nil
	})
	if err := client.RequestShutdownIfIdle(t.Context()); !errors.Is(err, httpapi.ErrOperationNotServed) {
		t.Fatalf("RequestShutdownIfIdle() = %v, want ErrOperationNotServed", err)
	}
}
