// Package servertest runs a Kit server in the test's process for an isolated
// home, for tests of the commands that talk to one. Release builds don't
// import it.
package servertest

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"os"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/daemonctl"
	"github.com/akonwi/kit/internal/providerlogin"
	kitserver "github.com/akonwi/kit/internal/server"
)

// CodexCredential is a saved OpenAI Codex credential, as a login stores it.
const CodexCredential = `{"openai-codex": {"type": "oauth", "access": "secret-access", "accountId": "account", "revision": "v1:test"}}`

// CodexInstructions are what a CodexLogins device login tells the user.
var CodexInstructions = providerlogin.DeviceInstructions{
	VerificationURI: "https://auth.openai.com/codex/device",
	UserCode:        "ABCD-1234",
}

// Server is a server running in this process. Stop it when the test ends.
type Server struct {
	cancel    context.CancelFunc
	result    chan error
	approvals chan error
	// received carries what each scripted login received.
	received chan string
}

// Start runs home's server with provider login flows, the real ones when
// flows is nil, and returns once it accepts connections.
func Start(home string, flows *providerlogin.Flows) (*Server, error) {
	return start(home, flows, nil)
}

// StartHome runs home's server with the real provider login flows.
func StartHome(home string) (*Server, error) { return start(home, nil, nil) }

// StartWithCodexLogins runs home's server with OpenAI Codex device logins
// that show CodexInstructions and then wait for Approve or Deny.
func StartWithCodexLogins(home string) (*Server, error) {
	approvals := make(chan error, 1)
	paths := apphome.FromHome(home)
	flows := &providerlogin.Flows{
		Device: func(ctx context.Context, _ string, notify func(providerlogin.DeviceInstructions)) error {
			instructions := CodexInstructions
			instructions.ExpiresAt = time.Now().Add(15 * time.Minute)
			notify(instructions)
			select {
			case err := <-approvals:
				if err != nil {
					return err
				}
				return os.WriteFile(paths.Auth, []byte(CodexCredential), 0o600)
			case <-ctx.Done():
				return ctx.Err()
			}
		},
	}
	return start(home, flows, approvals)
}

// ScriptedAuthorizationURL is the page a scripted browser login asks the
// user to open.
const ScriptedAuthorizationURL = "https://claude.ai/oauth/authorize?state=s3cret"

// StartWithScriptedLogins runs home's server with scripted provider
// logins. A browser login redirects to redirectURI and succeeds with an
// authorization in accepted, failing with "Anthropic OAuth state mismatch"
// with any other. A device login waits until it is stopped. Received
// reports what each received.
func StartWithScriptedLogins(home, redirectURI string, accepted []string) (*Server, error) {
	received := make(chan string, 1)
	flows := &providerlogin.Flows{
		Browser: func(ctx context.Context, _ string, authorization <-chan string, notify func(providerlogin.BrowserInstructions)) error {
			notify(providerlogin.BrowserInstructions{AuthorizationURL: ScriptedAuthorizationURL, RedirectURI: redirectURI})
			select {
			case input := <-authorization:
				received <- input
				for _, want := range accepted {
					if input == want {
						return nil
					}
				}
				return errors.New("Anthropic OAuth state mismatch")
			case <-ctx.Done():
				received <- "stopped: " + ctx.Err().Error()
				return ctx.Err()
			}
		},
		Device: func(ctx context.Context, _ string, notify func(providerlogin.DeviceInstructions)) error {
			notify(providerlogin.DeviceInstructions{VerificationURI: CodexInstructions.VerificationURI, UserCode: "CODE", ExpiresAt: time.Now().Add(time.Minute)})
			<-ctx.Done()
			received <- "stopped: " + ctx.Err().Error()
			return ctx.Err()
		},
	}
	server, err := start(home, flows, nil)
	if server != nil {
		server.received = received
	}
	return server, err
}

// Received waits up to ten seconds for what the next scripted login
// received: its authorization, or "stopped: " and why it stopped.
func (s *Server) Received() (string, bool) {
	if s.received == nil {
		panic("servertest: only a server started with StartWithScriptedLogins has scripted logins")
	}
	select {
	case got := <-s.received:
		return got, true
	case <-time.After(10 * time.Second):
		return "", false
	}
}

func start(home string, flows *providerlogin.Flows, approvals chan error) (*Server, error) {
	paths := apphome.FromHome(home)
	ctx, cancel := context.WithCancel(context.Background())
	server := &Server{cancel: cancel, result: make(chan error, 1), approvals: approvals}
	go func() {
		server.result <- kitserver.Run(ctx, kitserver.RunOptions{
			Paths: paths, Logger: slog.New(slog.NewTextHandler(io.Discard, nil)), LoginFlows: flows,
		})
	}()
	manager := daemonctl.NewManager(paths)
	deadline := time.Now().Add(5 * time.Second)
	for {
		if _, _, err := manager.Status(context.Background()); err == nil {
			return server, nil
		}
		select {
		case err := <-server.result:
			cancel()
			if err == nil {
				err = errors.New("server stopped before it was ready")
			}
			return nil, err
		default:
		}
		if time.Now().After(deadline) {
			return nil, errors.Join(errors.New("server did not become ready"), server.Stop())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

// Approve lets the next Codex device login save CodexCredential.
func (s *Server) Approve() { s.decide(nil) }

// Deny fails the next Codex device login with reason.
func (s *Server) Deny(reason string) { s.decide(errors.New(reason)) }

func (s *Server) decide(err error) {
	if s.approvals == nil {
		panic("servertest: only a server started with StartWithCodexLogins has logins to decide")
	}
	s.approvals <- err
}

// Stop stops the server and waits up to five seconds for it to finish.
func (s *Server) Stop() error {
	s.cancel()
	select {
	case err := <-s.result:
		if errors.Is(err, context.Canceled) {
			return nil
		}
		return err
	case <-time.After(5 * time.Second):
		return errors.New("server did not stop")
	}
}
