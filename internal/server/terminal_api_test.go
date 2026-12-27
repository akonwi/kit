//go:build unix

package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/terminal"
	"github.com/coder/websocket"
)

func readServerMessage(t *testing.T, ctx context.Context, conn *websocket.Conn) protocol.TerminalServerMessage {
	t.Helper()
	_, data, err := conn.Read(ctx)
	if err != nil {
		t.Fatalf("conn.Read: %v", err)
	}
	var msg protocol.TerminalServerMessage
	if err := json.Unmarshal(data, &msg); err != nil {
		t.Fatalf("json.Unmarshal(%q): %v", data, err)
	}
	return msg
}

func writeClientMessage(t *testing.T, ctx context.Context, conn *websocket.Conn, msg protocol.TerminalClientMessage) {
	t.Helper()
	data, err := json.Marshal(msg)
	if err != nil {
		t.Fatalf("json.Marshal: %v", err)
	}
	if err := conn.Write(ctx, websocket.MessageText, data); err != nil {
		t.Fatalf("conn.Write: %v", err)
	}
}

func TestTerminalAPILifecycleAndMultiClientAttach(t *testing.T) {
	mgr := terminal.NewManager(32)
	defer mgr.CloseAll(context.Background())

	mux := http.NewServeMux()
	registerTerminalRoutes(mux, mgr)
	srv := httptest.NewServer(mux)
	defer srv.Close()

	// Create terminal via REST.
	createBody, _ := json.Marshal(protocol.CreateTerminalInput{
		Directory: t.TempDir(),
		Command:   []string{"/bin/sh"},
		Columns:   80,
		Lines:     24,
	})
	resp, err := http.Post(srv.URL+"/v1/sessions/sess_ws/terminals", "application/json", bytes.NewReader(createBody))
	if err != nil {
		t.Fatalf("POST create: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("POST status = %d, want %d", resp.StatusCode, http.StatusCreated)
	}
	var created protocol.TerminalInfo
	if err := json.NewDecoder(resp.Body).Decode(&created); err != nil {
		t.Fatalf("decode created: %v", err)
	}

	// List terminal via REST.
	listResp, err := http.Get(srv.URL + "/v1/sessions/sess_ws/terminals")
	if err != nil {
		t.Fatalf("GET list: %v", err)
	}
	defer listResp.Body.Close()
	var list protocol.TerminalList
	if err := json.NewDecoder(listResp.Body).Decode(&list); err != nil {
		t.Fatalf("decode list: %v", err)
	}
	if len(list.Terminals) != 1 || list.Terminals[0].ID != created.ID {
		t.Fatalf("list = %+v, want %q", list.Terminals, created.ID)
	}

	// Attach Client A over WebSocket.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/v1/sessions/sess_ws/terminals/" + created.ID + "/attach"
	connA, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("Dial A: %v", err)
	}
	defer connA.CloseNow()

	if snapA := readServerMessage(t, ctx, connA); snapA.Type != protocol.TerminalServerSnapshot {
		t.Fatalf("initial A message = %s, want snapshot", snapA.Type)
	}

	// Send input from A and wait for output containing WS_ONE.
	writeClientMessage(t, ctx, connA, protocol.TerminalClientMessage{
		Type: protocol.TerminalClientInput,
		Data: []byte("echo WS_ONE\r\n"),
	})
	var sawOne bool
	for !sawOne {
		msg := readServerMessage(t, ctx, connA)
		if msg.Type == protocol.TerminalServerOutput && strings.Contains(string(msg.Data), "WS_ONE") {
			sawOne = true
		}
	}

	// Attach Client B late; initial snapshot must include WS_ONE.
	connB, _, err := websocket.Dial(ctx, wsURL, nil)
	if err != nil {
		t.Fatalf("Dial B: %v", err)
	}
	defer connB.CloseNow()

	snapB := readServerMessage(t, ctx, connB)
	if snapB.Type != protocol.TerminalServerSnapshot || !strings.Contains(string(snapB.Data), "WS_ONE") {
		t.Fatalf("B snapshot = type=%s data=%q, want WS_ONE", snapB.Type, string(snapB.Data))
	}

	// Resize from B updates metadata for A.
	writeClientMessage(t, ctx, connB, protocol.TerminalClientMessage{
		Type:    protocol.TerminalClientResize,
		Columns: 110,
		Lines:   36,
	})
	var sawResize bool
	for !sawResize {
		msg := readServerMessage(t, ctx, connA)
		if msg.Type == protocol.TerminalServerMetadata && msg.Metadata != nil &&
			msg.Metadata.Columns == 110 && msg.Metadata.Lines == 36 {
			sawResize = true
		}
	}

	// Delete terminal via REST.
	delReq, _ := http.NewRequest(http.MethodDelete, srv.URL+"/v1/sessions/sess_ws/terminals/"+created.ID, nil)
	delResp, err := http.DefaultClient.Do(delReq)
	if err != nil {
		t.Fatalf("DELETE: %v", err)
	}
	defer delResp.Body.Close()
	if delResp.StatusCode != http.StatusNoContent {
		t.Fatalf("DELETE status = %d, want %d", delResp.StatusCode, http.StatusNoContent)
	}

	// Warm endpoint returns 204 No Content without polluting ListTerminals.
	warmDir := t.TempDir()
	warmBody, _ := json.Marshal(protocol.WarmTerminalInput{Directory: warmDir})
	warmResp, err := http.Post(srv.URL+"/v1/sessions/sess_ws/terminals/warm", "application/json", bytes.NewReader(warmBody))
	if err != nil {
		t.Fatalf("POST warm: %v", err)
	}
	defer warmResp.Body.Close()
	if warmResp.StatusCode != http.StatusNoContent {
		t.Fatalf("POST warm status = %d, want %d", warmResp.StatusCode, http.StatusNoContent)
	}

	listAfterWarm, err := http.Get(srv.URL + "/v1/sessions/sess_ws/terminals")
	if err != nil {
		t.Fatalf("GET list after warm: %v", err)
	}
	defer listAfterWarm.Body.Close()
	var afterWarm protocol.TerminalList
	if err := json.NewDecoder(listAfterWarm.Body).Decode(&afterWarm); err != nil {
		t.Fatalf("decode list after warm: %v", err)
	}
	if len(afterWarm.Terminals) != 0 {
		t.Fatalf("list after warm = %+v, want empty", afterWarm.Terminals)
	}
}
