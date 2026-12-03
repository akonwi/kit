package server

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/akonwi/kit/internal/auth"
	"github.com/akonwi/kit/internal/providerlogin"
)

func TestCodexLoginDropsThePreviousListingAndRefreshes(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name     string
		provider string
		err      error
		want     string
	}{
		{"Codex login", auth.OpenAICodexProviderID, nil, "reset openai-codex, refresh"},
		{"failed Codex login", auth.OpenAICodexProviderID, errors.New("denied"), ""},
		{"another provider", "other", nil, ""},
	} {
		var calls []string
		flows := refreshModelsAfterLogin(providerlogin.Flows{
			Device: func(context.Context, string, func(providerlogin.DeviceInstructions)) error { return test.err },
		}, func(providerID string) {
			calls = append(calls, "reset "+providerID)
		}, func() { calls = append(calls, "refresh") })
		if err := flows.Device(t.Context(), test.provider, nil); err != test.err {
			t.Fatalf("%s: Device() = %v, want %v", test.name, err, test.err)
		}
		if got := strings.Join(calls, ", "); got != test.want {
			t.Errorf("%s: calls = %q, want %q", test.name, got, test.want)
		}
	}
}
