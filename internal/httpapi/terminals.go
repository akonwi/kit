package httpapi

import (
	"net/http"

	protocol "github.com/akonwi/kit/api/contract"
)

// TerminalPath addresses one terminal within a session.
type TerminalPath struct {
	SessionID  string `path:"sessionID"`
	TerminalID string `path:"terminalID"`
}

var (
	// ListTerminals lists server-authoritative terminals for a session.
	ListTerminals = Operation[SessionPath, NoBody, protocol.TerminalList]{
		ID: "listTerminals", Tag: "terminals", Method: http.MethodGet, Path: "/v1/sessions/{sessionID}/terminals", Success: http.StatusOK,
		Errors: []ErrorResponse{
			{Status: http.StatusBadRequest, Codes: []ErrorCode{ErrorInvalidRequest}},
			{Status: http.StatusNotFound, Codes: []ErrorCode{ErrorNotFound}},
			{Status: http.StatusInternalServerError, Codes: []ErrorCode{ErrorInternal}},
		},
	}
	// CreateTerminal spawns a new server-authoritative terminal in a session.
	CreateTerminal = Operation[SessionPath, protocol.CreateTerminalInput, protocol.TerminalInfo]{
		ID: "createTerminal", Tag: "terminals", Method: http.MethodPost, Path: "/v1/sessions/{sessionID}/terminals", Success: http.StatusCreated,
		Errors: []ErrorResponse{
			{Status: http.StatusBadRequest, Codes: []ErrorCode{ErrorInvalidRequest}},
			{Status: http.StatusNotFound, Codes: []ErrorCode{ErrorNotFound}},
			{Status: http.StatusInternalServerError, Codes: []ErrorCode{ErrorInternal}},
		},
	}
	// WarmTerminal pre-warms a single unclaimed login shell for the session's
	// working directory without exposing a terminal in ListTerminals.
	WarmTerminal = Operation[SessionPath, protocol.WarmTerminalInput, NoBody]{
		ID: "warmTerminal", Tag: "terminals", Method: http.MethodPost, Path: "/v1/sessions/{sessionID}/terminals/warm", Success: http.StatusNoContent,
		Errors: []ErrorResponse{
			{Status: http.StatusBadRequest, Codes: []ErrorCode{ErrorInvalidRequest}},
			{Status: http.StatusNotFound, Codes: []ErrorCode{ErrorNotFound}},
			{Status: http.StatusInternalServerError, Codes: []ErrorCode{ErrorInternal}},
		},
	}
	// DeleteTerminal terminates a server-authoritative terminal.
	DeleteTerminal = Operation[TerminalPath, NoBody, NoBody]{
		ID: "deleteTerminal", Tag: "terminals", Method: http.MethodDelete, Path: "/v1/sessions/{sessionID}/terminals/{terminalID}", Success: http.StatusNoContent,
		Errors: []ErrorResponse{
			{Status: http.StatusBadRequest, Codes: []ErrorCode{ErrorInvalidRequest}},
			{Status: http.StatusNotFound, Codes: []ErrorCode{ErrorNotFound}},
			{Status: http.StatusInternalServerError, Codes: []ErrorCode{ErrorInternal}},
		},
	}
	// AttachTerminal upgrades to a bidirectional WebSocket carrying a canonical
	// VT snapshot followed by live terminal output, input, resize, and metadata.
	AttachTerminal = Operation[TerminalPath, NoBody, NoBody]{
		ID: "attachTerminal", Tag: "terminals", Method: http.MethodGet, Path: "/v1/sessions/{sessionID}/terminals/{terminalID}/attach", Success: http.StatusSwitchingProtocols,
		Errors: []ErrorResponse{
			{Status: http.StatusBadRequest, Codes: []ErrorCode{ErrorInvalidRequest}},
			{Status: http.StatusNotFound, Codes: []ErrorCode{ErrorNotFound}},
			{Status: http.StatusInternalServerError, Codes: []ErrorCode{ErrorInternal}},
		},
	}
)
