package kit

import (
	"context"
	"errors"
	"io"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/clienttransport"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/identifier"
)

type sessionDeletionTransport interface {
	StreamServerEvents(context.Context) (io.ReadCloser, error)
	LookupSessionDeletions(context.Context, protocol.SessionDeletionLookupInput) (protocol.SessionDeletionLookupResult, error)
}

// WatchSessionDeletions reports the persisted sessions this server deletes,
// so a client can let go of them (ADR 0089). It runs until ctx ends or a
// terminal failure.
//
// On every connection it first subscribes to the server's deletions, then
// asks which of the sessions known returns were deleted while it wasn't
// subscribed, and reports those before each live deletion. Only the server's
// durable record of deleted IDs proves a deletion: a session missing from a
// list may be archived, so it is never reported. When a lookup fails, nothing
// is inferred from it; the watch reconnects and asks again. Transient opens,
// idle timeouts, and disconnects reconnect with bounded backoff.
//
// deleted is called from the watch's goroutine, never after ctx ends, and may
// name a session more than once, as when a reconnect looks up a session whose
// deletion was already reported live; callers let go idempotently. known may
// be called on every connection.
//
// A server that predates the operations fails with an UnsupportedError, and
// a different server answering at the address with ErrServerChanged inside a
// StreamWatchTerminalError.
func (c *Client) WatchSessionDeletions(ctx context.Context, known func() []string, deleted func([]string)) error {
	if known == nil || deleted == nil {
		return errors.New("session deletion watch needs known and deleted callbacks")
	}
	transport := c.deletions
	if transport == nil {
		return &UnsupportedError{Capability: "watchSessionDeletions"}
	}
	operation, cancel, err := c.operationContext(ctx)
	if err != nil {
		return err
	}
	defer cancel()
	report := func(ids []string) {
		if len(ids) > 0 && operation.Err() == nil {
			deleted(ids)
		}
	}
	failure := 0
	for {
		err := c.watchSessionDeletionsOnce(operation, transport, known, report)
		if operation.Err() != nil {
			return operation.Err()
		}
		if errors.Is(err, httpapi.ErrOperationNotServed) {
			return &UnsupportedError{Capability: "watchSessionDeletions"}
		}
		err = classifyStreamWatchError(err)
		var terminal *StreamWatchTerminalError
		if errors.As(err, &terminal) {
			return err
		}
		failure++
		if err := waitForRetry(operation, failure); err != nil {
			return err
		}
	}
}

// watchSessionDeletionsOnce runs one connection: subscribe, look up what may
// have been missed, then follow live deletions until the stream ends.
func (c *Client) watchSessionDeletionsOnce(ctx context.Context, transport sessionDeletionTransport, known func() []string, report func([]string)) error {
	body, err := transport.StreamServerEvents(ctx)
	if err != nil {
		return err
	}
	defer body.Close()
	// The server subscribed before the stream opened, so a deletion this
	// lookup misses arrives on the stream.
	if err := lookupSessionDeletions(ctx, transport, known(), report); err != nil {
		return err
	}
	watched, stop := httpapi.WatchStreamIdle(ctx, body, vcsStreamIdleLimit)
	defer stop()
	return clienttransport.ReadServerEvents(watched, func(event protocol.SessionDeleted) error {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		report([]string{event.SessionID})
		return nil
	})
}

// lookupSessionDeletions asks about ids in bounded batches and reports the
// deleted ones of each batch that succeeds. The first failure ends it;
// sessions in that batch and later ones are not judged.
func lookupSessionDeletions(ctx context.Context, transport sessionDeletionTransport, ids []string, report func([]string)) error {
	unique := make([]string, 0, len(ids))
	seen := make(map[string]struct{}, len(ids))
	for _, id := range ids {
		if _, ok := seen[id]; ok || !identifier.Valid(id, "session_") {
			continue
		}
		seen[id] = struct{}{}
		unique = append(unique, id)
	}
	for start := 0; start < len(unique); start += protocol.MaxSessionDeletionLookup {
		batch := unique[start:min(start+protocol.MaxSessionDeletionLookup, len(unique))]
		result, err := transport.LookupSessionDeletions(ctx, protocol.SessionDeletionLookupInput{SessionIDs: batch})
		if err != nil {
			return err
		}
		report(result.Deleted)
	}
	return nil
}
