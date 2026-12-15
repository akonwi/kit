package kit

import (
	"context"
	"errors"
	"fmt"
	"io"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/clienttransport"
	"github.com/akonwi/kit/internal/httpapi"
)

func deletionTestID(n int) string { return fmt.Sprintf("session_%032x", n) }

// scriptedDeletionTransport serves one scripted connection per stream open.
type scriptedDeletionTransport struct {
	mu sync.Mutex
	// streams are the bodies of successive opens, or the errors they fail
	// with. Opens past the script block until their context ends.
	streams []any
	opens   int
	// lookup answers each lookup batch.
	lookup  func(call int, ids []string) (protocol.SessionDeletionLookupResult, error)
	lookups [][]string
}

func (t *scriptedDeletionTransport) StreamServerEvents(ctx context.Context) (io.ReadCloser, error) {
	t.mu.Lock()
	index := t.opens
	t.opens++
	t.mu.Unlock()
	if index >= len(t.streams) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	switch value := t.streams[index].(type) {
	case error:
		return nil, value
	case string:
		return io.NopCloser(strings.NewReader(value)), nil
	}
	panic("unscripted stream")
}

func (t *scriptedDeletionTransport) LookupSessionDeletions(_ context.Context, input protocol.SessionDeletionLookupInput) (protocol.SessionDeletionLookupResult, error) {
	t.mu.Lock()
	call := len(t.lookups)
	t.lookups = append(t.lookups, append([]string(nil), input.SessionIDs...))
	t.mu.Unlock()
	return t.lookup(call, input.SessionIDs)
}

func (t *scriptedDeletionTransport) lookedUp() [][]string {
	t.mu.Lock()
	defer t.mu.Unlock()
	return append([][]string(nil), t.lookups...)
}

func deletedRecord(id string) string {
	return "event: session.deleted\ndata: {\"sessionId\":\"" + id + "\"}\n\n"
}

type deletionWatch struct {
	reported chan []string
	done     chan error
	cancel   context.CancelFunc
}

func startDeletionWatch(t *testing.T, transport sessionDeletionTransport, known func() []string) deletionWatch {
	t.Helper()
	client := newClient(&fakeClientBackend{}, nil)
	client.deletions = transport
	t.Cleanup(func() { _ = client.Close() })
	ctx, cancel := context.WithCancel(t.Context())
	watch := deletionWatch{reported: make(chan []string, 16), done: make(chan error, 1), cancel: cancel}
	go func() {
		watch.done <- client.WatchSessionDeletions(ctx, known, func(ids []string) { watch.reported <- ids })
	}()
	t.Cleanup(func() {
		cancel()
		<-watch.done
	})
	return watch
}

func (w deletionWatch) next(t *testing.T) []string {
	t.Helper()
	select {
	case ids := <-w.reported:
		return ids
	case err := <-w.done:
		t.Fatalf("watch ended: %v", err)
	case <-time.After(5 * time.Second):
		t.Fatal("nothing reported")
	}
	return nil
}

func (w deletionWatch) result(t *testing.T) error {
	t.Helper()
	select {
	case err := <-w.done:
		w.done <- err
		return err
	case <-time.After(5 * time.Second):
		t.Fatal("watch did not end")
		return nil
	}
}

func TestSessionDeletionWatchLooksUpOnEveryConnectionThenFollowsLiveDeletions(t *testing.T) {
	missed, live, later := deletionTestID(1), deletionTestID(2), deletionTestID(3)
	transport := &scriptedDeletionTransport{
		streams: []any{deletedRecord(live), deletedRecord(later)},
		lookup: func(call int, ids []string) (protocol.SessionDeletionLookupResult, error) {
			if call == 0 {
				return protocol.SessionDeletionLookupResult{Deleted: []string{missed}}, nil
			}
			// The reconnect asks again and hears of the live deletion again.
			return protocol.SessionDeletionLookupResult{Deleted: []string{missed, live}}, nil
		},
	}
	watch := startDeletionWatch(t, transport, func() []string { return []string{missed, live, later, missed} })
	for _, want := range [][]string{{missed}, {live}, {missed, live}, {later}} {
		if got := watch.next(t); !reflect.DeepEqual(got, want) {
			t.Fatalf("reported %v, want %v", got, want)
		}
	}
	unique := []string{missed, live, later}
	if got := transport.lookedUp(); !reflect.DeepEqual(got, [][]string{unique, unique}) {
		t.Fatalf("lookups = %v, want the known sessions once per connection", got)
	}
}

func TestSessionDeletionWatchInfersNothingFromAFailedLookup(t *testing.T) {
	known := make([]string, protocol.MaxSessionDeletionLookup+2)
	for index := range known {
		known[index] = deletionTestID(index + 1)
	}
	transport := &scriptedDeletionTransport{
		streams: []any{"", ""},
		lookup: func(call int, ids []string) (protocol.SessionDeletionLookupResult, error) {
			switch call {
			case 0:
				return protocol.SessionDeletionLookupResult{Deleted: []string{ids[0]}}, nil
			case 1:
				return protocol.SessionDeletionLookupResult{}, &clienttransport.APIError{StatusCode: 503, Code: "unavailable", Message: "unavailable"}
			case 2:
				return protocol.SessionDeletionLookupResult{Deleted: []string{}}, nil
			default:
				return protocol.SessionDeletionLookupResult{Deleted: []string{ids[1]}}, nil
			}
		},
	}
	watch := startDeletionWatch(t, transport, func() []string { return known })
	// The first batch proves one deletion; the second fails, so its sessions
	// are reported only once a later connection's lookup succeeds.
	if got := watch.next(t); !reflect.DeepEqual(got, []string{known[0]}) {
		t.Fatalf("first report = %v", got)
	}
	if got, want := watch.next(t), []string{known[protocol.MaxSessionDeletionLookup+1]}; !reflect.DeepEqual(got, want) {
		t.Fatalf("report after the failed batch = %v, want %v", got, want)
	}
	lookups := transport.lookedUp()
	if len(lookups) != 4 || len(lookups[0]) != protocol.MaxSessionDeletionLookup || len(lookups[1]) != 2 || len(lookups[3]) != 2 {
		t.Fatalf("lookup batch sizes = %v", lookups)
	}
}

func TestSessionDeletionWatchReportsAnOlderServerAsUnsupported(t *testing.T) {
	transport := &scriptedDeletionTransport{streams: []any{httpapi.ErrOperationNotServed}}
	watch := startDeletionWatch(t, transport, func() []string { return []string{deletionTestID(1)} })
	if err := watch.result(t); !errors.Is(err, ErrUnsupported) {
		t.Fatalf("watch against an older server = %v, want ErrUnsupported", err)
	}
	if lookups := transport.lookedUp(); len(lookups) != 0 {
		t.Fatalf("lookups against an older server = %v", lookups)
	}
}

func TestSessionDeletionWatchEndsWhenAnotherServerAnswers(t *testing.T) {
	transport := &scriptedDeletionTransport{streams: []any{fmt.Errorf("%w: expected a, found b", clienttransport.ErrServerChanged)}}
	watch := startDeletionWatch(t, transport, func() []string { return nil })
	var terminal *StreamWatchTerminalError
	if err := watch.result(t); !errors.As(err, &terminal) || !errors.Is(err, ErrServerChanged) {
		t.Fatalf("watch after the server changed = %v", err)
	}
}

func TestSessionDeletionWatchReportsNothingAfterCancellation(t *testing.T) {
	gate := make(chan struct{})
	transport := &scriptedDeletionTransport{
		streams: []any{""},
		lookup: func(int, []string) (protocol.SessionDeletionLookupResult, error) {
			<-gate
			return protocol.SessionDeletionLookupResult{Deleted: []string{deletionTestID(1)}}, nil
		},
	}
	watch := startDeletionWatch(t, transport, func() []string { return []string{deletionTestID(1)} })
	for len(transport.lookedUp()) == 0 {
		time.Sleep(time.Millisecond)
	}
	watch.cancel()
	close(gate)
	if err := watch.result(t); !errors.Is(err, context.Canceled) {
		t.Fatalf("watch after cancellation = %v", err)
	}
	select {
	case ids := <-watch.reported:
		t.Fatalf("reported %v after cancellation", ids)
	default:
	}
}
