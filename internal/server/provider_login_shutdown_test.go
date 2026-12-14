package server

import (
	"context"
	"io"
	"log/slog"
	"path/filepath"
	"testing"
	"time"

	kit "github.com/akonwi/kit/api"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/providerlogin"
)

// A client following a pending login does not hold the server open: stopping
// fails the login, and the server stops cleanly within its shutdown window.
func TestAPendingLoginDoesNotStallShutdown(t *testing.T) {
	home := filepath.Join(t.TempDir(), "kit")
	ctx, stopServer := context.WithCancel(context.Background())
	defer stopServer()
	result := make(chan error, 1)
	go func() {
		result <- Run(ctx, RunOptions{
			Paths: apphome.FromHome(home), Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
			LoginFlows: &providerlogin.Flows{Device: func(ctx context.Context, _ string, notify func(providerlogin.DeviceInstructions)) error {
				notify(providerlogin.DeviceInstructions{VerificationURI: "https://auth.openai.com/codex/device", UserCode: "CODE", ExpiresAt: time.Now().Add(time.Minute)})
				<-ctx.Done()
				return ctx.Err()
			}},
		})
	}()
	var client *kit.Client
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		connected, err := kit.Connect(t.Context(), kit.Home(home))
		if err == nil {
			client = connected
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("server did not become ready: %v", err)
		}
	}
	defer client.Close()
	login, err := client.StartProviderLogin(t.Context(), "openai-codex", kit.LoginMethodDevice)
	if err != nil {
		t.Fatal(err)
	}
	followed := make(chan kit.ProviderLogin, 1)
	go func() {
		next, _ := client.WaitProviderLogin(context.Background(), login.ID, kit.MaxLoginWait)
		followed <- next
	}()
	time.Sleep(50 * time.Millisecond) // let the long poll reach the server
	stopServer()
	select {
	case err := <-result:
		if err != nil {
			t.Fatalf("Run() = %v", err)
		}
	case <-time.After(4 * time.Second):
		t.Fatal("a pending login stalled server shutdown")
	}
	if next := <-followed; next.State != kit.LoginStateFailed || next.Failure != "the server stopped" {
		t.Fatalf("follower saw %+v", next)
	}
}
