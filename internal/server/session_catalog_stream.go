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

type catalogStream struct {
	service      runtimeSessionService
	subscription *kitsession.CatalogSubscription
	initial      bool
}

// SubscribeCatalog captures the head before sending the initial refresh. Any
// mutation racing the client's list read will also arrive as an upsert or delete.
func (s runtimeSessionService) SubscribeCatalog() httpapi.StreamSource[protocol.SessionCatalogEvent] {
	return &catalogStream{service: s, subscription: s.manager.SubscribeCatalog(), initial: true}
}

func (*catalogStream) Close() {}

func (s *catalogStream) Next(ctx context.Context) (httpapi.StreamRecord[protocol.SessionCatalogEvent], error) {
	var record httpapi.StreamRecord[protocol.SessionCatalogEvent]
	if err := ctx.Err(); err != nil {
		return record, err
	}
	event := protocol.SessionCatalogEvent{Kind: httpapi.SessionCatalogChangedRecord}
	if !s.initial {
		change, err := s.subscription.Next(ctx)
		if errors.Is(err, kitsession.ErrClosed) {
			return record, io.EOF
		}
		if err != nil {
			return record, err
		}
		switch change.Kind {
		case httpapi.SessionCreatedRecord, httpapi.SessionUpdatedRecord:
			// Read the latest committed summary, not an out-of-order copy from
			// the writer. A row that disappeared meanwhile requires reconciliation.
			// A heartbeat deadline during lookup must still deliver the
			// reload notice: Next already advanced the subscription.
			row, err := s.service.manager.CatalogRecord(ctx, change.ID)
			if err == nil {
				summary := s.service.projectSession(row)
				event = protocol.SessionCatalogEvent{Kind: change.Kind, Session: &summary}
			} else if errors.Is(ctx.Err(), context.Canceled) {
				return record, ctx.Err()
			}
		case httpapi.SessionDeletedRecord:
			event = protocol.SessionCatalogEvent{Kind: change.Kind, SessionID: change.ID}
		}
	}
	s.initial = false
	return httpapi.StreamRecord[protocol.SessionCatalogEvent]{Name: event.Kind, Payload: event}, nil
}

func registerSessionCatalogStream(mux *http.ServeMux, options httpapi.ServeOptions, service sessionService) {
	httpapi.HandleStream(mux, options, httpapi.StreamSessionCatalogEvents, func(context.Context, httpapi.ServerPath) (httpapi.StreamSource[protocol.SessionCatalogEvent], error) {
		return service.SubscribeCatalog(), nil
	})
}
