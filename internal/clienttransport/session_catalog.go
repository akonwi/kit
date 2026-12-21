package clienttransport

import (
	"context"
	"io"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
)

// StreamSessionCatalogEvents opens the authenticated catalog invalidation stream.
func (c *Client) StreamSessionCatalogEvents(ctx context.Context) (io.ReadCloser, error) {
	return httpapi.OpenStream(ctx, c, httpapi.StreamSessionCatalogEvents, httpapi.ServerPath{})
}

// ReadSessionCatalogEvents validates bounded invalidations and delivers them in wire order.
func ReadSessionCatalogEvents(body io.Reader, receive func(protocol.SessionCatalogChanged) error) error {
	return httpapi.ReadStream(body, httpapi.StreamSessionCatalogEvents, func(record httpapi.StreamRecord[protocol.SessionCatalogChanged]) error {
		return receive(record.Payload)
	})
}
