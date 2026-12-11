package server

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/droids"
	kitannotation "github.com/akonwi/kit/internal/annotation"
	kitsession "github.com/akonwi/kit/internal/session"
	kitworkspace "github.com/akonwi/kit/internal/workspace"
)

func hostAnchor(path, revision string, start, end int) protocol.AnnotationAnchor {
	return protocol.AnnotationAnchor{Kind: protocol.AnnotationAnchorHostFile, HostFile: &protocol.HostFileAnnotationAnchor{
		Path: path, FileRevision: revision, StartLine: start, EndLine: end,
	}}
}

func hostRevision(t *testing.T, workspaces *kitworkspace.Service, sessionID, path string) string {
	t.Helper()
	download, err := workspaces.OpenHostDownload(t.Context(), sessionID, protocol.DownloadFileInput{Path: path})
	if err != nil {
		t.Fatal(err)
	}
	defer download.Close()
	return download.Info.Revision
}

func TestHostFileAnnotationsAnchorToTheFileTheDownloadServes(t *testing.T) {
	const sessionID = "session_0123456789abcdef0123456789abcdef"
	cwd := t.TempDir()
	outside := t.TempDir()
	notes := filepath.Join(outside, "notes.md")
	if err := os.WriteFile(notes, []byte("# Notes\n\nfirst\r\nsecond\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	workspaces := kitworkspace.NewService()
	annotations, err := kitannotation.NewService(kitannotation.NewMemoryRepository(), annotationWorkspaceReader{service: workspaces})
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	registerSessionRoutes(mux, annotationRouteService{annotations: annotations, cwd: cwd})
	revision := hostRevision(t, workspaces, sessionID, notes)

	response := postAnnotation(t, mux, sessionID, hostAnchor(notes, revision, 2, 4))
	var created protocol.Annotation
	if response.Code != http.StatusCreated || json.Unmarshal(response.Body.Bytes(), &created) != nil {
		t.Fatalf("create response = %d %s", response.Code, response.Body.String())
	}
	if created.Preview != (protocol.AnnotationPreview{StartLine: 2, EndLine: 4, Text: "\nfirst\nsecond"}) || created.Anchor.HostFile == nil || created.Anchor.HostFile.Path != notes {
		t.Fatalf("created = %+v", created)
	}

	// The anchor belongs to the file, not the working directory.
	records, stale, err := annotations.List(t.Context(), sessionID, t.TempDir(), 0, 10)
	if err != nil || len(records) != 1 || len(stale) != 0 {
		t.Fatalf("listed after a cwd change = %+v %v, %v", records, stale, err)
	}

	if err := os.WriteFile(notes, []byte("# Notes\n\nedited\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, stale, err = annotations.List(t.Context(), sessionID, cwd, 0, 10); err != nil || stale[created.ID] != protocol.AnnotationStaleFile {
		t.Fatalf("stale after an edit = %v, %v", stale, err)
	}
	response = postAnnotation(t, mux, sessionID, hostAnchor(notes, revision, 1, 1))
	wantStale := `{"error":{"code":"stale_file","message":"the file changed; refresh it and try again"}}`
	if response.Code != http.StatusConflict || strings.TrimSpace(response.Body.String()) != wantStale {
		t.Fatalf("old revision response = %d %s", response.Code, response.Body.String())
	}
	if err := os.Remove(notes); err != nil {
		t.Fatal(err)
	}
	if _, stale, err = annotations.List(t.Context(), sessionID, cwd, 0, 10); err != nil || stale[created.ID] != protocol.AnnotationStaleFile {
		t.Fatalf("stale after removal = %v, %v", stale, err)
	}
}

func TestHostFileAnnotationsRefuseWhatADownloadCantAnchor(t *testing.T) {
	const sessionID = "session_0123456789abcdef0123456789abcdef"
	outside := t.TempDir()
	empty := filepath.Join(outside, "empty.txt")
	if err := os.WriteFile(empty, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	binary := filepath.Join(outside, "image.bin")
	if err := os.WriteFile(binary, []byte("a\x00b\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	workspaces := kitworkspace.NewService()
	annotations, err := kitannotation.NewService(kitannotation.NewMemoryRepository(), annotationWorkspaceReader{service: workspaces})
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	registerSessionRoutes(mux, annotationRouteService{annotations: annotations, cwd: t.TempDir()})
	revision := hostRevision(t, workspaces, sessionID, binary)
	invalid := `{"error":{"code":"invalid_evidence","message":"that range cannot be annotated; select lines shown in the current file or diff"}}`
	for name, anchor := range map[string]protocol.AnnotationAnchor{
		"a file that reports no size": hostAnchor(empty, revision, 1, 1),
		"a binary file":               hostAnchor(binary, revision, 1, 1),
		"a directory":                 hostAnchor(outside, revision, 1, 1),
	} {
		response := postAnnotation(t, mux, sessionID, anchor)
		if response.Code != http.StatusBadRequest || strings.TrimSpace(response.Body.String()) != invalid {
			t.Errorf("%s response = %d %s", name, response.Code, response.Body.String())
		}
	}
	for name, anchor := range map[string]protocol.AnnotationAnchor{
		"a relative path":      hostAnchor("notes.md", revision, 1, 1),
		"a home path":          hostAnchor("~/notes.md", revision, 1, 1),
		"an uncleaned path":    hostAnchor(outside+"/../x/notes.md", revision, 1, 1),
		"a workspace revision": hostAnchor(binary, "file_"+strings.TrimPrefix(revision, "hostfile_"), 1, 1),
	} {
		if response := postAnnotation(t, mux, sessionID, anchor); response.Code != http.StatusBadRequest {
			t.Errorf("%s response = %d %s", name, response.Code, response.Body.String())
		}
	}
}

func TestSentHostFileAnnotationsProjectTheirAnchor(t *testing.T) {
	submitted := droids.SubmittedAnnotation{
		ID: 9, Kind: string(protocol.AnnotationAnchorHostFile), Path: "/var/log/kit/server.log", FileRevision: "hostfile_H3T9powiSBvNvpOX7c0rfRXfUK9elSR5ymvVeBfsi7A",
		StartLine: 4, EndLine: 5, Preview: "four\nfive", Body: "Why does this repeat?",
	}
	projected := projectTranscriptContent([]kitsession.TranscriptContent{{Kind: kitsession.TranscriptContentAnnotations, Annotations: []droids.SubmittedAnnotation{submitted}}})
	if len(projected) != 1 {
		t.Fatalf("projected = %+v", projected)
	}
	content, ok := projected[0].Payload.(protocol.AnnotationsContent)
	want := protocol.SubmittedAnnotation{
		OriginalAnnotationID: 9, Anchor: hostAnchor(submitted.Path, submitted.FileRevision, 4, 5), Body: submitted.Body,
		Preview: protocol.AnnotationPreview{StartLine: 4, EndLine: 5, Text: "four\nfive"},
	}
	if !ok || len(content.Annotations) != 1 || !reflect.DeepEqual(content.Annotations[0], want) || content.Annotations[0].Validate() != nil {
		t.Fatalf("projected annotations = %+v", projected[0].Payload)
	}
}
