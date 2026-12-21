package kit

import (
	"context"
	"errors"
	"io"
	"slices"
	"strings"
	"testing"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
)

const (
	catalogChangedRecord = "event: session.catalog.changed\ndata: {\"kind\":\"session.catalog.changed\"}\n\n"
	catalogDeletedID     = "session_0123456789abcdef0123456789abcdef"
	catalogDeletedRecord = "event: session.deleted\ndata: {\"kind\":\"session.deleted\",\"sessionId\":\"" + catalogDeletedID + "\"}\n\n"
)

type catalogStreamFunc func(context.Context) (io.ReadCloser, error)

func (f catalogStreamFunc) StreamSessionCatalogEvents(ctx context.Context) (io.ReadCloser, error) {
	return f(ctx)
}

func TestSessionCatalogWatchReportsInitialLiveAndReconnectEvents(t *testing.T) {
	client := newClient(nil, nil)
	t.Cleanup(func() { _ = client.Close() })
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()

	var opens int
	client.sessionCatalog = catalogStreamFunc(func(ctx context.Context) (io.ReadCloser, error) {
		opens++
		switch opens {
		case 1:
			return nil, io.ErrUnexpectedEOF
		case 2:
			return io.NopCloser(strings.NewReader(catalogChangedRecord + ": heartbeat\n\n" + catalogDeletedRecord)), nil
		case 3:
			// Only the first event on this connection should be delivered:
			// the callback cancels before the next buffered record.
			return io.NopCloser(strings.NewReader(catalogChangedRecord + catalogDeletedRecord)), nil
		default:
			return nil, ErrServerChanged
		}
	})
	type delivery struct {
		connection int
		kind       string
		sessionID  string
	}
	var reported []delivery
	err := client.WatchSessionCatalogChanges(ctx, func(event protocol.SessionCatalogEvent) {
		reported = append(reported, delivery{opens, event.Kind, event.SessionID})
		if opens == 3 {
			cancel()
		}
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("watch ended with %v, want context.Canceled", err)
	}
	want := []delivery{
		{2, protocol.SessionCatalogEventChanged, ""},
		{2, protocol.SessionCatalogEventDeleted, catalogDeletedID},
		{3, protocol.SessionCatalogEventChanged, ""},
	}
	if !slices.Equal(reported, want) {
		t.Fatalf("events on connections %v, want %v", reported, want)
	}
}

func TestSessionCatalogWatchTerminalErrors(t *testing.T) {
	for _, tc := range []struct {
		name    string
		openErr error
		body    string
		check   func(error) bool
	}{
		{
			name: "older server", openErr: &httpapi.StreamError{Err: httpapi.ErrOperationNotServed},
			check: func(err error) bool {
				var unsupported *UnsupportedError
				return errors.As(err, &unsupported) && unsupported.Capability == "watchSessionCatalogChanges"
			},
		},
		{
			name: "different server", openErr: ErrServerChanged,
			check: func(err error) bool {
				var terminal *StreamWatchTerminalError
				return errors.As(err, &terminal) && errors.Is(err, ErrServerChanged)
			},
		},
		{
			name: "missing initial reload", body: catalogDeletedRecord,
			check: func(err error) bool {
				var protocolErr *ProtocolError
				return errors.As(err, &protocolErr)
			},
		},
		{
			name: "mismatched event name", body: "event: session.updated\ndata: {\"kind\":\"session.catalog.changed\"}\n\n",
			check: func(err error) bool {
				var terminal *StreamWatchTerminalError
				var protocolErr *ProtocolError
				return errors.As(err, &terminal) && errors.As(err, &protocolErr)
			},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			client := newClient(nil, nil)
			defer client.Close()
			ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			client.sessionCatalog = catalogStreamFunc(func(context.Context) (io.ReadCloser, error) {
				if tc.openErr != nil {
					return nil, tc.openErr
				}
				return io.NopCloser(strings.NewReader(tc.body)), nil
			})
			err := client.WatchSessionCatalogChanges(ctx, func(protocol.SessionCatalogEvent) { t.Error("unexpected event") })
			if !tc.check(err) {
				t.Fatalf("unexpected watch error: %v", err)
			}
		})
	}
}

func TestClientCloseDetachesSessionCatalogWatch(t *testing.T) {
	client := newClient(nil, nil)
	t.Cleanup(func() { _ = client.Close() })
	reader, writer := io.Pipe()
	defer writer.Close()
	client.sessionCatalog = catalogStreamFunc(func(context.Context) (io.ReadCloser, error) { return reader, nil })
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	reported := make(chan struct{}, 1)
	done := make(chan error, 1)
	go func() {
		done <- client.WatchSessionCatalogChanges(ctx, func(protocol.SessionCatalogEvent) { reported <- struct{}{} })
	}()
	if _, err := io.WriteString(writer, catalogChangedRecord); err != nil {
		t.Fatal(err)
	}
	select {
	case <-reported:
	case <-ctx.Done():
		t.Fatal("initial invalidation was not reported")
	}
	if err := client.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-done:
		if !errors.Is(err, context.Canceled) || ctx.Err() != nil {
			t.Fatalf("watch returned %v after Close, caller context error %v", err, ctx.Err())
		}
	case <-ctx.Done():
		t.Fatal("watch did not detach on Close")
	}
}
