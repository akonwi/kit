package clienttransport

import (
	"context"
	"io"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
)

// StreamServerEvents opens the authenticated server event stream (ADR 0089).
// The server has subscribed by the time it returns. A server that predates
// the operation fails with httpapi.ErrOperationNotServed; other pre-stream
// failures are typed *APIError values.
func (c *Client) StreamServerEvents(ctx context.Context) (io.ReadCloser, error) {
	return httpapi.OpenStream(ctx, c, httpapi.StreamServerEvents, httpapi.ServerPath{})
}

// ReadServerEvents validates bounded records and invokes receive in wire
// order.
func ReadServerEvents(body io.Reader, receive func(protocol.SessionDeleted) error) error {
	return httpapi.ReadStream(body, httpapi.StreamServerEvents, func(record httpapi.StreamRecord[protocol.SessionDeleted]) error {
		return receive(record.Payload)
	})
}

// LookupSessionDeletions reports which of the named sessions were
// permanently deleted. It rejects a result that names a session it didn't
// ask about. A server that predates the operation fails with
// httpapi.ErrOperationNotServed.
func (c *Client) LookupSessionDeletions(ctx context.Context, input protocol.SessionDeletionLookupInput) (protocol.SessionDeletionLookupResult, error) {
	if err := input.Validate(); err != nil {
		return protocol.SessionDeletionLookupResult{}, err
	}
	output, err := httpapi.Call(ctx, c, httpapi.LookupSessionDeletions, httpapi.ServerPath{}, input)
	if err != nil {
		return protocol.SessionDeletionLookupResult{}, err
	}
	if err := output.ValidateFor(input); err != nil {
		return protocol.SessionDeletionLookupResult{}, protocolErrorf("validate daemon session deletion lookup: %w", err)
	}
	return output, nil
}
