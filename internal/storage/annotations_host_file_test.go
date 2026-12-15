package storage

import (
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"io/fs"
	"path/filepath"
	"reflect"
	"testing"
	"testing/fstest"

	protocol "github.com/akonwi/kit/api/contract"
	kitannotation "github.com/akonwi/kit/internal/annotation"
	"github.com/akonwi/kit/internal/session"
)

func hostFileTestRecord(sessionID, body string) kitannotation.Record {
	return kitannotation.Record{
		SessionID: sessionID,
		Anchor: protocol.AnnotationAnchor{Kind: protocol.AnnotationAnchorHostFile, HostFile: &kitannotation.HostFileAnchor{
			Path: "/var/log/kit/server.log", FileRevision: "hostfile_H3T9powiSBvNvpOX7c0rfRXfUK9elSR5ymvVeBfsi7A",
			StartLine: 4, EndLine: 5,
		}},
		Body:    body,
		Preview: kitannotation.Preview{StartLine: 4, EndLine: 5, Text: "four\nfive"},
	}
}

func TestHostFileAnnotationAnchorRoundTrips(t *testing.T) {
	store, sessionID := annotationTestStore(t)
	record := hostFileTestRecord(sessionID, "why does this repeat?")
	created, err := store.CreateAnnotation(t.Context(), record, 10)
	if err != nil {
		t.Fatal(err)
	}
	loaded, err := store.GetAnnotation(t.Context(), sessionID, created.ID)
	if err != nil || loaded.Anchor.HostFile == nil || *loaded.Anchor.HostFile != *record.Anchor.HostFile || loaded.Preview != record.Preview || loaded.DiffTarget != nil {
		t.Fatalf("loaded host file annotation = %+v, %v", loaded, err)
	}
	if _, err := store.db.ExecContext(t.Context(), `UPDATE annotations SET workspace_id = 'workspace_x' WHERE session_id = ? AND annotation_id = ?`, sessionID, created.ID); err == nil {
		t.Fatal("a host file annotation took a workspace")
	}
	if _, err := store.db.ExecContext(t.Context(), `UPDATE annotations SET side = 'old' WHERE session_id = ? AND annotation_id = ?`, sessionID, created.ID); err == nil {
		t.Fatal("a host file annotation took a diff side")
	}
}

// TestHostFileAnnotationMigrationPreservesEveryAnnotation migrates a database
// whose annotations predate host file anchors and checks that every live,
// reserved, and committed-target row survives with its sequence and owner.
func TestHostFileAnnotationMigrationPreservesEveryAnnotation(t *testing.T) {
	path := filepath.Join(t.TempDir(), "kit.db")
	legacyDB, err := sql.Open("sqlite", sqliteDSN(path))
	if err != nil {
		t.Fatal(err)
	}
	prefix := fstest.MapFS{}
	for i := 1; i <= 17; i++ {
		matches, err := fs.Glob(migrationFiles, fmt.Sprintf("migrations/%04d_*.sql", i))
		if err != nil || len(matches) != 1 {
			t.Fatalf("migration %d = %#v, %v", i, matches, err)
		}
		body, err := fs.ReadFile(migrationFiles, matches[0])
		if err != nil {
			t.Fatal(err)
		}
		prefix[matches[0]] = &fstest.MapFile{Data: body}
	}
	if err := migrateFS(t.Context(), legacyDB, prefix); err != nil {
		t.Fatal(err)
	}
	legacy := &Store{db: legacyDB}
	sessionID := testSessionID('e')
	if _, err := legacy.CreateSession(t.Context(), session.NewSession{ID: sessionID, ScratchpadOwnerID: sessionID, CWD: t.TempDir(), Persistent: true, ModelProvider: "test", ModelID: "model"}); err != nil {
		t.Fatal(err)
	}
	if _, err := legacy.CreateAnnotation(t.Context(), hostFileTestRecord(sessionID, "too early"), 10); err == nil {
		t.Fatal("the schema before the migration took a host file annotation")
	}
	token := base64.RawURLEncoding.EncodeToString(make([]byte, 32))
	diff := annotationTestRecord(sessionID, "committed diff")
	diff.Anchor = protocol.AnnotationAnchor{Kind: protocol.AnnotationAnchorWorkingTreeDiff, WorkingTreeDiff: &protocol.WorkingTreeDiffAnnotationAnchor{
		TargetID: "difftarget_" + token, TargetRevision: "diffrev_" + token, Path: "main.go",
		FileRevision: "diff_file_" + token, Side: "old", StartLine: 2, EndLine: 3,
	}}
	diff.DiffTarget = &protocol.PinnedDiffTarget{
		WorkspaceID: "workspace_" + token, Kind: protocol.DiffTargetCommit,
		Base: protocol.DiffEndpoint{Kind: "empty_tree"}, Head: protocol.DiffEndpoint{Kind: "commit", OID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
	}
	diff.Preview = kitannotation.Preview{StartLine: 2, EndLine: 3, Text: "old evidence"}
	var before []kitannotation.Record
	for _, record := range []kitannotation.Record{annotationTestRecord(sessionID, "workspace file"), diff, annotationTestRecord(sessionID, "reserved")} {
		created, err := legacy.CreateAnnotation(t.Context(), record, 10)
		if err != nil {
			t.Fatal(err)
		}
		before = append(before, created)
	}
	const submissionID = "annotation_submission_0123456789abcdef0123456789abcdef"
	if err := legacy.ReserveAnnotations(t.Context(), sessionID, submissionID, []uint64{before[2].ID}); err != nil {
		t.Fatal(err)
	}
	if err := legacyDB.Close(); err != nil {
		t.Fatal(err)
	}

	store, err := Open(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	live, err := store.ListAnnotations(t.Context(), sessionID, 0, 10)
	if err != nil || !reflect.DeepEqual(live, before[:2]) {
		t.Fatalf("live annotations after the migration = %+v, %v; want %+v", live, err, before[:2])
	}
	pending, err := store.PendingAnnotationSubmissions(t.Context(), sessionID)
	if err != nil || len(pending) != 1 || pending[0] != submissionID {
		t.Fatalf("pending submissions = %v, %v", pending, err)
	}
	if err := store.RollbackAnnotationSubmission(t.Context(), sessionID, submissionID); err != nil {
		t.Fatal(err)
	}
	if restored, err := store.GetAnnotation(t.Context(), sessionID, before[2].ID); err != nil || !reflect.DeepEqual(restored, before[2]) {
		t.Fatalf("restored reservation = %+v, %v", restored, err)
	}
	host, err := store.CreateAnnotation(t.Context(), hostFileTestRecord(sessionID, "after"), 10)
	if err != nil || host.ID != before[2].ID+1 {
		t.Fatalf("host file annotation after the migration = %+v, %v", host, err)
	}
	if _, err := store.db.ExecContext(t.Context(), `UPDATE annotations SET target_head_oid = NULL WHERE session_id = ? AND annotation_id = ?`, sessionID, before[1].ID); err == nil {
		t.Fatal("the rebuilt table lost its diff target trigger")
	}
	if _, err := store.DeleteSession(t.Context(), sessionID); err != nil {
		t.Fatal(err)
	}
	var remaining int
	if err := store.db.QueryRowContext(t.Context(), `SELECT COUNT(*) FROM annotations WHERE session_id = ?`, sessionID).Scan(&remaining); err != nil || remaining != 0 {
		t.Fatalf("annotations left after deleting their session = %d, %v", remaining, err)
	}
	if _, err := store.GetAnnotation(t.Context(), sessionID, host.ID); !errors.Is(err, kitannotation.ErrNotFound) {
		t.Fatalf("deleted session's annotation error = %v", err)
	}
}
