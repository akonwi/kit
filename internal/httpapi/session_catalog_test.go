package httpapi

import (
	"errors"
	"reflect"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
)

func TestSessionCatalogStreamRecords(t *testing.T) {
	session := &protocol.SessionInfo{
		ID: "session_00000000000000000000000000000001", CWD: "/tmp", Model: "provider/model", ConfigurationRevision: 1,
		CreatedAt: "2026-01-01T00:00:00Z", UpdatedAt: "2026-01-01T00:00:00Z",
	}
	op := StreamSessionCatalogEvents
	for _, want := range []StreamRecord[protocol.SessionCatalogEvent]{
		{Name: SessionCreatedRecord, Payload: protocol.SessionCatalogEvent{Kind: "session.created", Session: session}},
		{Name: SessionUpdatedRecord, Payload: protocol.SessionCatalogEvent{Kind: "session.updated", Session: session}},
		{Name: SessionDeletedRecord, Payload: protocol.SessionCatalogEvent{Kind: "session.deleted", SessionID: session.ID}},
		{Name: SessionCatalogChangedRecord, Payload: protocol.SessionCatalogEvent{Kind: "session.catalog.changed"}},
	} {
		t.Run(want.Name, func(t *testing.T) {
			frame, err := encodeStreamRecord(op, want)
			if err != nil {
				t.Fatal(err)
			}
			if want.Name == SessionCatalogChangedRecord && string(frame) != "event: session.catalog.changed\ndata: {\"kind\":\"session.catalog.changed\"}\n\n" {
				t.Fatalf("reload frame = %q", frame)
			}
			count := 0
			err = ReadStream(strings.NewReader(string(frame)), op, func(got StreamRecord[protocol.SessionCatalogEvent]) error {
				count++
				if !reflect.DeepEqual(got, want) {
					t.Errorf("record = %+v, want %+v", got, want)
				}
				return nil
			})
			if err != nil || count != 1 {
				t.Fatalf("read records = %d, %v; want one", count, err)
			}
		})
	}
	temporary, invalid := *session, *session
	temporary.Temporary = true
	invalid.ID = "bad"
	for _, row := range []*protocol.SessionInfo{&temporary, &invalid} {
		if err := op.Validate(protocol.SessionCatalogEvent{Kind: SessionCreatedRecord, Session: row}); err == nil {
			t.Fatal("accepted a session that cannot be removed by a catalog deletion")
		}
	}
	// Use a small bound so only the reload notice fits.
	op.MaxRecordBytes = 100
	frame, err := encodeStreamRecord(op, StreamRecord[protocol.SessionCatalogEvent]{
		Name: SessionUpdatedRecord, Payload: protocol.SessionCatalogEvent{Kind: SessionUpdatedRecord, Session: session},
	})
	if err != nil || !strings.HasPrefix(string(frame), "event: session.catalog.changed\n") {
		t.Fatalf("oversized update = %q, %v", frame, err)
	}
}

func TestSessionCatalogStreamRejectsMalformedRecords(t *testing.T) {
	op := StreamSessionCatalogEvents
	for name, body := range map[string]string{
		"missing kind":            "event: session.catalog.changed\ndata: {}\n\n",
		"unknown kind":            "event: session.catalog.changed\ndata: {\"kind\":\"unknown\"}\n\n",
		"wrong kind":              "event: session.deleted\ndata: {\"kind\":\"session.catalog.changed\"}\n\n",
		"unwanted session ID":     "event: session.catalog.changed\ndata: {\"kind\":\"session.catalog.changed\",\"sessionId\":\"session_one\"}\n\n",
		"missing created session": "event: session.created\ndata: {\"kind\":\"session.created\"}\n\n",
		"missing updated session": "event: session.updated\ndata: {\"kind\":\"session.updated\"}\n\n",
		"missing deleted ID":      "event: session.deleted\ndata: {\"kind\":\"session.deleted\"}\n\n",
		"resume ID":               "event: session.catalog.changed\nid: 1\ndata: {\"kind\":\"session.catalog.changed\"}\n\n",
	} {
		t.Run(name, func(t *testing.T) {
			err := ReadStream(strings.NewReader(body), op, func(StreamRecord[protocol.SessionCatalogEvent]) error {
				t.Errorf("unexpected record from %q", body)
				return nil
			})
			var streamErr *StreamError
			if !errors.As(err, &streamErr) {
				t.Errorf("reading %q: got %v, want *StreamError", body, err)
			}
		})
	}
	wrongKind := StreamRecord[protocol.SessionCatalogEvent]{
		Name: SessionDeletedRecord, Payload: protocol.SessionCatalogEvent{Kind: protocol.SessionCatalogEventChanged},
	}
	if _, err := encodeStreamRecord(op, wrongKind); err == nil {
		t.Fatal("writer accepted a record name that did not match its payload kind")
	}
}
