package contract

// TerminalInfo describes a server-authoritative interactive terminal scoped
// to a Kit session.
type TerminalInfo struct {
	ID                   string `json:"id"`
	SessionID            string `json:"sessionId"`
	Title                string `json:"title,omitempty"`
	Directory            string `json:"directory,omitempty"`
	Columns              uint16 `json:"columns"`
	Lines                uint16 `json:"lines"`
	HasForegroundProcess bool   `json:"hasForegroundProcess"`
	Running              bool   `json:"running"`
	ExitStatus           *int   `json:"exitStatus,omitempty"`
	CreatedAt            string `json:"createdAt"`
}

// TerminalList lists active terminals for a session.
type TerminalList struct {
	Terminals []TerminalInfo `json:"terminals"`
}

// CreateTerminalInput requests a new server-authoritative terminal.
type CreateTerminalInput struct {
	Directory string   `json:"directory,omitempty"`
	Command   []string `json:"command,omitempty"`
	Columns   uint16   `json:"columns,omitempty"`
	Lines     uint16   `json:"lines,omitempty"`
}

// WarmTerminalInput requests that the server pre-warm a spare interactive login
// shell in Directory so the next CreateTerminal in that directory attaches
// without waiting on cold shell initialization.
type WarmTerminalInput struct {
	Directory string `json:"directory,omitempty"`
}

// TerminalServerMessageType identifies a server-to-client WebSocket frame.
type TerminalServerMessageType string

const (
	TerminalServerSnapshot TerminalServerMessageType = "snapshot"
	TerminalServerOutput   TerminalServerMessageType = "output"
	TerminalServerMetadata TerminalServerMessageType = "metadata"
	TerminalServerExit     TerminalServerMessageType = "exit"
	TerminalServerResync   TerminalServerMessageType = "resync"
)

// TerminalServerMessage is a single JSON text frame sent from the server to
// an attached terminal client.
type TerminalServerMessage struct {
	Type     TerminalServerMessageType `json:"type"`
	Data     []byte                    `json:"data,omitempty"`
	Metadata *TerminalInfo             `json:"metadata,omitempty"`
}

// TerminalClientMessageType identifies a client-to-server WebSocket frame.
type TerminalClientMessageType string

const (
	TerminalClientInput    TerminalClientMessageType = "input"
	TerminalClientResize   TerminalClientMessageType = "resize"
	TerminalClientSnapshot TerminalClientMessageType = "snapshot"
)

// TerminalClientMessage is a single JSON text frame sent from an attached
// client to the server.
type TerminalClientMessage struct {
	Type    TerminalClientMessageType `json:"type"`
	Data    []byte                    `json:"data,omitempty"`
	Columns uint16                    `json:"columns,omitempty"`
	Lines   uint16                    `json:"lines,omitempty"`
}
