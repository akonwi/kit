package session_test

import (
	"context"
	"testing"

	"github.com/akonwi/kit/internal/session"
)

// bindingClientPluginHost exposes its tools on bind but never delivers the
// asynchronous catalog notification. The binding must make them available itself.
type bindingClientPluginHost struct{ mockPluginHost }

func (*bindingClientPluginHost) AttachClientPlugin(session.ClientPluginAttachment) error { return nil }
func (*bindingClientPluginHost) DetachClientPlugin(string) error                         { return nil }
func (h *bindingClientPluginHost) BindClientPluginStream(id string) (session.ClientPluginBinding, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.tools = browserClientTools()
	return session.ClientPluginBinding{InstanceID: id, Token: 1}, nil
}
func (*bindingClientPluginHost) ReleaseClientPluginStream(session.ClientPluginBinding) {}
func (*bindingClientPluginHost) PendingClientPluginCalls(string) []session.ClientPluginCall {
	return nil
}
func (*bindingClientPluginHost) ClientPluginCallDeliverable(session.ClientPluginBinding, string) bool {
	return false
}
func (*bindingClientPluginHost) CompleteClientPluginCall(string, string, session.ClientPluginCallResult) error {
	return nil
}
func (*bindingClientPluginHost) SetClientPluginCallObserver(func(context.Context, session.ClientPluginCall) error, func(session.ClientPluginCall)) {
}

func TestClientPluginBindingInstallsToolsBeforeReturning(t *testing.T) {
	providers := &authorityProviders{}
	host := &bindingClientPluginHost{}
	manager := pluginTestManagerWithProviders(t, providers, func(context.Context, session.PluginSession, func()) session.PluginHost {
		return host
	})
	record, err := manager.Create(t.Context(), session.CreateInput{CWD: t.TempDir(), Model: "test/echo"})
	if err != nil {
		t.Fatal(err)
	}
	stream, err := manager.BindClientPluginStream(t.Context(), record.ID, "clientplugin_0123456789abcdef0123456789abcdef")
	if err != nil {
		t.Fatal(err)
	}
	defer stream.Release()
	if _, err := manager.RunPrompt(t.Context(), record.ID, "inspect the browser"); err != nil {
		t.Fatal(err)
	}
	providers.mu.Lock()
	defer providers.mu.Unlock()
	if len(providers.requests) != 1 {
		t.Fatalf("model requests = %d, want 1", len(providers.requests))
	}
	for _, tool := range providers.requests[0].Tools {
		if tool.Name == "browser__snapshot" {
			return
		}
	}
	t.Fatal("the prompt immediately after binding was not offered browser__snapshot")
}
