package server

import (
	"context"

	"github.com/akonwi/kit/internal/auth"
	"github.com/akonwi/kit/internal/providerlogin"
)

// refreshModelsAfterLogin makes a successful OpenAI Codex login, whose account
// decides which Codex models are listed, drop the previous account's listing
// and ask for a model catalog refresh.
func refreshModelsAfterLogin(flows providerlogin.Flows, resetModels func(string), refreshNow func()) providerlogin.Flows {
	device := flows.Device
	if device == nil {
		return flows
	}
	flows.Device = func(ctx context.Context, provider string, notify func(providerlogin.DeviceInstructions)) error {
		err := device(ctx, provider, notify)
		if err == nil && provider == auth.OpenAICodexProviderID {
			resetModels(provider)
			refreshNow()
		}
		return err
	}
	return flows
}
