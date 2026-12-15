package server

import (
	"context"
	"errors"
	"io"
	"net/http"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
	kitsession "github.com/akonwi/kit/internal/session"
)

// sessionDeletionSource yields the persisted sessions deleted after it
// started, in order.
type sessionDeletionSource interface {
	Next(context.Context) (protocol.SessionDeleted, error)
	Close()
}

type runtimeSessionDeletionSource struct {
	subscription *kitsession.DeletionSubscription
}

func (runtimeSessionDeletionSource) Close() {}

// Next ends the stream when the manager shuts down or the subscriber falls
// behind; the client then reconnects and looks up what it missed.
func (s runtimeSessionDeletionSource) Next(ctx context.Context) (protocol.SessionDeleted, error) {
	id, err := s.subscription.Next(ctx)
	if errors.Is(err, kitsession.ErrClosed) || errors.Is(err, kitsession.ErrDeletionsBehind) {
		return protocol.SessionDeleted{}, io.EOF
	}
	if err != nil {
		return protocol.SessionDeleted{}, err
	}
	deleted := protocol.SessionDeleted{SessionID: id}
	return deleted, deleted.Validate()
}

// SubscribeDeletions starts a subscription to persisted session deletions.
func (s runtimeSessionService) SubscribeDeletions(context.Context) (sessionDeletionSource, error) {
	subscription, err := s.manager.SubscribeDeletions()
	if err != nil {
		return nil, err
	}
	return runtimeSessionDeletionSource{subscription: subscription}, nil
}

// DeletedSessions reports which of the named sessions were deleted.
func (s runtimeSessionService) DeletedSessions(ctx context.Context, input protocol.SessionDeletionLookupInput) (protocol.SessionDeletionLookupResult, error) {
	deleted, err := s.manager.DeletedSessions(ctx, input.SessionIDs)
	if err != nil {
		return protocol.SessionDeletionLookupResult{}, err
	}
	return protocol.SessionDeletionLookupResult{Deleted: deleted}, nil
}

type sessionDeletionStreamSource struct{ source sessionDeletionSource }

func (s sessionDeletionStreamSource) Close() { s.source.Close() }
func (s sessionDeletionStreamSource) Next(ctx context.Context) (httpapi.StreamRecord[protocol.SessionDeleted], error) {
	value, err := s.source.Next(ctx)
	return httpapi.StreamRecord[protocol.SessionDeleted]{Name: httpapi.SessionDeletedRecord, Payload: value}, err
}

// registerSessionDeletionRoutes serves server-scoped session deletion
// notices and the lookup of missed deletions (ADR 0089). Both sit behind the
// same credential as every session route.
func registerSessionDeletionRoutes(mux *http.ServeMux, options httpapi.ServeOptions, service sessionService) {
	httpapi.HandleStream(mux, options, httpapi.StreamServerEvents, func(ctx context.Context, _ httpapi.ServerPath) (httpapi.StreamSource[protocol.SessionDeleted], error) {
		// Subscribing before the response starts means a client that sees
		// the stream open hears of every deletion that commits afterwards.
		source, err := service.SubscribeDeletions(ctx)
		if err != nil {
			return nil, lifecycleAPIError(err)
		}
		return sessionDeletionStreamSource{source}, nil
	})
	httpapi.Handle(mux, options, httpapi.LookupSessionDeletions, func(ctx context.Context, _ httpapi.ServerPath, input protocol.SessionDeletionLookupInput) (protocol.SessionDeletionLookupResult, error) {
		if err := input.Validate(); err != nil {
			return protocol.SessionDeletionLookupResult{}, invalidAPIError()
		}
		result, err := service.DeletedSessions(ctx, input)
		if err != nil {
			return protocol.SessionDeletionLookupResult{}, lifecycleAPIError(err)
		}
		if err := result.ValidateFor(input); err != nil {
			return protocol.SessionDeletionLookupResult{}, internalAPIError()
		}
		return result, nil
	})
}
