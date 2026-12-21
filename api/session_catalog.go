package kit

import (
	"context"
	"errors"
	"io"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/clienttransport"
)

type sessionCatalogTransport interface {
	StreamSessionCatalogEvents(context.Context) (io.ReadCloser, error)
}

// WatchSessionCatalogChanges reports invalidations of the server's saved
// session catalog. The server sends an initial invalidation on every
// connection, including reconnects. Notifications may be coalesced; use
// ListSessions or ListSessionsByAttention to fetch current state.
//
// The watch calls changed synchronously and runs until ctx ends, the client
// closes, or a terminal failure occurs. Transient opens, idle timeouts, and
// disconnects reconnect with bounded backoff. A server that predates the
// operation returns an UnsupportedError. Malformed events and permanent
// server failures return a StreamWatchTerminalError.
func (c *Client) WatchSessionCatalogChanges(ctx context.Context, changed func()) error {
	if changed == nil {
		return errors.New("session catalog watch needs a changed callback")
	}
	operation, cancel, err := c.operationContext(ctx)
	if err != nil {
		return err
	}
	defer cancel()
	const capability = "watchSessionCatalogChanges"
	if c.sessionCatalog == nil {
		return &UnsupportedError{Capability: capability}
	}
	return watchLatestStream(operation, capability, c.sessionCatalog.StreamSessionCatalogEvents, func(ctx context.Context, body io.Reader) error {
		return clienttransport.ReadSessionCatalogEvents(body, func(protocol.SessionCatalogChanged) error {
			if err := ctx.Err(); err != nil {
				return err
			}
			changed()
			return nil
		})
	})
}
