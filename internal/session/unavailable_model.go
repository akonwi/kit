package session

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/akonwi/kit/droids"
)

// unavailableSessionModel binds the model a session saved even though the
// provider catalog no longer serves it. The session opens with its own model
// identity, and a turn that reaches the provider fails with a clear message
// instead, so the session stays accessible and can switch models.
func unavailableSessionModel(record SessionRecord) (droids.Model, error) {
	selector := record.ModelProvider + "/" + record.ModelID
	providerID, modelID, namespaced := strings.Cut(selector, "/")
	if !namespaced || providerID == "" || modelID == "" {
		return droids.Model{}, fmt.Errorf("%w: %w: unknown model %q", ErrInvalidInput, ErrModelUnavailable, selector)
	}
	levels := append([]string(nil), canonicalThinkingLevels...)
	if saved := strings.TrimSpace(record.ThinkingLevel); saved != "" && !slices.Contains(levels, saved) {
		// A saved level the placeholder doesn't know still belongs to the
		// session, and opening must not fail on it.
		levels = append(levels, saved)
	}
	model := droids.Model{
		ID: modelID, Name: modelID, Provider: providerID,
		API:           droids.ModelAPIOpenAIChat,
		ContextWindow: 128_000, MaxOutputTokens: 8_192,
		Reasoning: true, ReasoningLevels: levels,
	}
	detail := fmt.Sprintf("Model %s is no longer available. Choose another model to continue.", selector)
	message := droids.AssistantMessage{
		Provider: providerID, Model: modelID,
		StopReason: droids.StopReasonError, ErrorKind: droids.ProviderInvalidRequest,
		ErrorMessage: detail,
		Error:        &droids.ProviderError{Kind: droids.ProviderInvalidRequest, Message: detail, Detail: detail},
		Timestamp:    time.Now().UnixMilli(),
	}
	provider := droids.AdaptProvider(providerID, []droids.Model{model}, func(context.Context, droids.Model, droids.Request) droids.Stream {
		return &unavailableModelStream{message: message}
	})
	return droids.BindModel(provider, model)
}

// unavailableModelStream reports a model that can no longer answer a request.
type unavailableModelStream struct{ message droids.AssistantMessage }

func (s *unavailableModelStream) Events() <-chan droids.StreamEvent {
	events := make(chan droids.StreamEvent, 2)
	events <- droids.StreamStart{Partial: droids.AssistantMessage{Provider: s.message.Provider, Model: s.message.Model}}
	events <- droids.StreamError{Message: s.message}
	close(events)
	return events
}

func (s *unavailableModelStream) Result() droids.AssistantMessage { return s.message }
