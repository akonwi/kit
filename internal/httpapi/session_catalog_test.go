package httpapi

import (
	"errors"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
)

func TestSessionCatalogChangedStreamRecord(t *testing.T) {
	const frame = "event: session.catalog.changed\ndata: {\"changed\":true}\n\n"
	op := StreamSessionCatalogEvents
	want := StreamRecord[protocol.SessionCatalogChanged]{
		Name: SessionCatalogChangedRecord, Payload: protocol.SessionCatalogChanged{Changed: true},
	}
	if data, err := encodeStreamRecord(op, want); err != nil || string(data) != frame {
		t.Fatalf("encoded record = %q, %v; want %q", data, err, frame)
	}
	count := 0
	err := ReadStream(strings.NewReader(frame), op, func(got StreamRecord[protocol.SessionCatalogChanged]) error {
		count++
		if got != want {
			t.Errorf("record = %+v, want %+v", got, want)
		}
		return nil
	})
	if err != nil || count != 1 {
		t.Fatalf("read records = %d, %v; want one", count, err)
	}

	for _, body := range []string{
		"event: session.catalog.changed\ndata: {\"changed\":false}\n\n",
		"event: session.catalog.changed\nid: 1\ndata: {\"changed\":true}\n\n",
	} {
		err := ReadStream(strings.NewReader(body), op, func(StreamRecord[protocol.SessionCatalogChanged]) error {
			t.Errorf("unexpected record from %q", body)
			return nil
		})
		var streamErr *StreamError
		if !errors.As(err, &streamErr) {
			t.Errorf("reading %q: got %v, want *StreamError", body, err)
		}
	}
}
