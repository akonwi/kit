package sessionbridge

import (
	"encoding/json"
	"regexp"
	"strings"
)

// peerMessageBoundaryKind identifies a message another session sent (ADR 0080).
const peerMessageBoundaryKind = "peer_message"

var peerSessionID = regexp.MustCompile(`^session_[0-9a-f]{32}$`)

// Peer is a message another session sent to this one.
type Peer struct {
	// MessageID is the boundary's ID, which a message keeps from creation.
	MessageID       string
	SenderSessionID string
	// SenderName is the sender's name when it had one.
	SenderName string
	// Text is the message as the sender wrote it, in Markdown.
	Text string
}

// Sender is the sender as a row names it: its name, or its ID when it has none.
func (p Peer) Sender() string {
	if p.SenderName != "" {
		return p.SenderName
	}
	return p.SenderSessionID
}

// peerBoundary projects a peer message boundary from its details. A boundary
// of another kind, or whose details this client doesn't read, has no row.
// The details repeat the boundary's identity, which must agree.
func peerBoundary(id, kind, source string, raw json.RawMessage) (Peer, bool) {
	var details struct {
		Version         int    `json:"version"`
		MessageID       string `json:"messageId"`
		SenderSessionID string `json:"senderSessionId"`
		SenderName      string `json:"senderName"`
		Text            string `json:"text"`
	}
	if kind != peerMessageBoundaryKind || id == "" || len(raw) == 0 || json.Unmarshal(raw, &details) != nil ||
		details.Version != 1 || details.MessageID != id || details.SenderSessionID != source || !peerSessionID.MatchString(details.SenderSessionID) || strings.TrimSpace(details.Text) == "" {
		return Peer{}, false
	}
	return Peer{
		MessageID: id, SenderSessionID: details.SenderSessionID,
		SenderName: strings.TrimSpace(details.SenderName), Text: details.Text,
	}, true
}
