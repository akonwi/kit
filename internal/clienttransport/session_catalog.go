package clienttransport

import (
	"context"
	"errors"
	"io"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
)

// StreamSessionCatalogEvents opens the authenticated session catalog stream.
func (c *Client) StreamSessionCatalogEvents(ctx context.Context) (io.ReadCloser, error) {
	return httpapi.OpenStream(ctx, c, httpapi.StreamSessionCatalogEvents, httpapi.ServerPath{})
}

// ReadSessionCatalogEvents validates bounded catalog events and delivers them in wire order.
func ReadSessionCatalogEvents(body io.Reader, receive func(protocol.SessionCatalogEvent) error) error {
	initial := true
	return httpapi.ReadStream(body, httpapi.StreamSessionCatalogEvents, func(record httpapi.StreamRecord[protocol.SessionCatalogEvent]) error {
		if initial && record.Name != httpapi.SessionCatalogChangedRecord {
			return &httpapi.StreamError{Err: errors.New("missing initial catalog reload")}
		}
		initial = false
		return receive(record.Payload)
	})
}
