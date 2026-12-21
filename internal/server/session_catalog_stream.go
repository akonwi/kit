package server

import (
	"context"
	"io"
	"net/http"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
)

// CatalogChanges returns the current invalidation generation, or nil on shutdown.
func (s runtimeSessionService) CatalogChanges() <-chan struct{} { return s.manager.CatalogChanges() }

type catalogStream struct {
	service sessionService
	changed <-chan struct{}
}

func (*catalogStream) Close() {}

// Next arms the next generation *before* the client can start its list
// request. Any writes racing that read cause another notice, not a lost wake.
// The first read is unconditional, including after reconnect.
func (s *catalogStream) Next(ctx context.Context) (httpapi.StreamRecord[protocol.SessionCatalogChanged], error) {
	var record httpapi.StreamRecord[protocol.SessionCatalogChanged]
	if s.changed != nil {
		select {
		case <-s.changed:
		case <-ctx.Done():
			return record, ctx.Err()
		}
	}
	if err := ctx.Err(); err != nil {
		return record, err
	}
	s.changed = s.service.CatalogChanges()
	if s.changed == nil {
		return record, io.EOF
	}
	record.Name = httpapi.SessionCatalogChangedRecord
	record.Payload = protocol.SessionCatalogChanged{Changed: true}
	return record, nil
}

func registerSessionCatalogStream(mux *http.ServeMux, options httpapi.ServeOptions, service sessionService) {
	httpapi.HandleStream(mux, options, httpapi.StreamSessionCatalogEvents, func(context.Context, httpapi.ServerPath) (httpapi.StreamSource[protocol.SessionCatalogChanged], error) {
		return &catalogStream{service: service}, nil
	})
}
