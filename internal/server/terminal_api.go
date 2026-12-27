//go:build unix

package server

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"sync"
	"time"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/httpapi"
	"github.com/akonwi/kit/internal/terminal"
	"github.com/coder/websocket"
)

func projectTerminalInfo(meta terminal.Metadata) protocol.TerminalInfo {
	return protocol.TerminalInfo{
		ID:                   meta.ID,
		SessionID:            meta.SessionID,
		Title:                meta.Title,
		Directory:            meta.Directory,
		Columns:              meta.Columns,
		Lines:                meta.Lines,
		HasForegroundProcess: meta.HasForegroundProcess,
		Running:              meta.Running,
		ExitStatus:           meta.ExitStatus,
		CreatedAt:            meta.CreatedAt.UTC().Format(time.RFC3339),
	}
}

func registerTerminalRoutes(mux *http.ServeMux, manager *terminal.Manager) {
	httpapi.Handle(mux, httpapi.ServeOptions{}, httpapi.ListTerminals, func(_ context.Context, params httpapi.SessionPath, _ httpapi.NoBody) (protocol.TerminalList, error) {
		items := manager.List(params.SessionID)
		out := make([]protocol.TerminalInfo, 0, len(items))
		for _, item := range items {
			out = append(out, projectTerminalInfo(item))
		}
		return protocol.TerminalList{Terminals: out}, nil
	})

	httpapi.Handle(mux, httpapi.ServeOptions{}, httpapi.CreateTerminal, func(_ context.Context, params httpapi.SessionPath, input protocol.CreateTerminalInput) (protocol.TerminalInfo, error) {
		term, err := manager.Create(terminal.CreateOptions{
			SessionID: params.SessionID,
			Directory: input.Directory,
			Command:   input.Command,
			Columns:   input.Columns,
			Lines:     input.Lines,
		})
		if err != nil {
			return protocol.TerminalInfo{}, err
		}
		return projectTerminalInfo(term.Metadata()), nil
	})

	httpapi.Handle(mux, httpapi.ServeOptions{}, httpapi.WarmTerminal, func(_ context.Context, _ httpapi.SessionPath, input protocol.WarmTerminalInput) (httpapi.NoBody, error) {
		if err := manager.Warm(input.Directory); err != nil && !errors.Is(err, terminal.ErrClosed) {
			return httpapi.NoBody{}, err
		}
		return httpapi.NoBody{}, nil
	})

	httpapi.Handle(mux, httpapi.ServeOptions{}, httpapi.DeleteTerminal, func(_ context.Context, params httpapi.TerminalPath, _ httpapi.NoBody) (httpapi.NoBody, error) {
		if err := manager.Close(params.SessionID, params.TerminalID); err != nil {
			if errors.Is(err, terminal.ErrNotFound) {
				return httpapi.NoBody{}, httpapi.NewAPIError(http.StatusNotFound, httpapi.ErrorNotFound, "terminal not found", nil)
			}
			return httpapi.NoBody{}, err
		}
		return httpapi.NoBody{}, nil
	})

	httpapi.HandleRaw(mux, httpapi.AttachTerminal, func(w http.ResponseWriter, r *http.Request) {
		sessionID := r.PathValue("sessionID")
		terminalID := r.PathValue("terminalID")
		term, err := manager.Get(sessionID, terminalID)
		if err != nil {
			http.Error(w, "terminal not found", http.StatusNotFound)
			return
		}
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer func() { _ = conn.Close(websocket.StatusNormalClosure, "") }()

		serveTerminalWebSocket(r.Context(), conn, term)
	})
}

func serveTerminalWebSocket(ctx context.Context, conn *websocket.Conn, term *terminal.Terminal) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	attachment, err := term.Attach()
	if err != nil {
		return
	}
	defer attachment.Subscription.Close()

	var writeMu sync.Mutex
	writeJSON := func(msg protocol.TerminalServerMessage) error {
		payload, err := json.Marshal(msg)
		if err != nil {
			return err
		}
		writeMu.Lock()
		defer writeMu.Unlock()
		return conn.Write(ctx, websocket.MessageText, payload)
	}

	initMeta := projectTerminalInfo(attachment.Metadata)
	if err := writeJSON(protocol.TerminalServerMessage{
		Type:     protocol.TerminalServerSnapshot,
		Data:     attachment.Snapshot,
		Metadata: &initMeta,
	}); err != nil {
		return
	}

	sendDone := make(chan struct{})
	go func() {
		defer close(sendDone)
		defer cancel()
		for {
			select {
			case <-ctx.Done():
				return
			case ev, ok := <-attachment.Subscription.Events():
				if !ok {
					return
				}
				if attachment.Subscription.NeedsResync() {
					snap, meta, err := term.Snapshot()
					if err != nil {
						return
					}
					attachment.Subscription.ClearResync()
					info := projectTerminalInfo(meta)
					if err := writeJSON(protocol.TerminalServerMessage{
						Type:     protocol.TerminalServerResync,
						Data:     snap,
						Metadata: &info,
					}); err != nil {
						return
					}
					continue
				}
				var msg protocol.TerminalServerMessage
				switch ev.Kind {
				case terminal.EventOutput:
					msg = protocol.TerminalServerMessage{Type: protocol.TerminalServerOutput, Data: ev.Data}
				case terminal.EventMetadata:
					info := projectTerminalInfo(ev.Metadata)
					msg = protocol.TerminalServerMessage{Type: protocol.TerminalServerMetadata, Metadata: &info}
				case terminal.EventExit:
					info := projectTerminalInfo(ev.Metadata)
					msg = protocol.TerminalServerMessage{Type: protocol.TerminalServerExit, Metadata: &info}
				default:
					continue
				}
				if err := writeJSON(msg); err != nil {
					return
				}
			}
		}
	}()

	for {
		msgType, payload, err := conn.Read(ctx)
		if err != nil {
			break
		}
		if msgType != websocket.MessageText {
			continue
		}
		var msg protocol.TerminalClientMessage
		if err := json.Unmarshal(payload, &msg); err != nil {
			continue
		}
		switch msg.Type {
		case protocol.TerminalClientInput:
			if len(msg.Data) > 0 {
				_ = term.WriteInput(msg.Data)
			}
		case protocol.TerminalClientResize:
			if msg.Columns > 0 && msg.Lines > 0 {
				_ = term.Resize(msg.Columns, msg.Lines)
			}
		case protocol.TerminalClientSnapshot:
			snap, meta, err := term.Snapshot()
			if err != nil {
				continue
			}
			attachment.Subscription.ClearResync()
			info := projectTerminalInfo(meta)
			if err := writeJSON(protocol.TerminalServerMessage{
				Type:     protocol.TerminalServerSnapshot,
				Data:     snap,
				Metadata: &info,
			}); err != nil {
				cancel()
				<-sendDone
				return
			}
		}
	}

	cancel()
	<-sendDone
}
