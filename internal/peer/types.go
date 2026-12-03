// Package peer owns messages between persistent top-level sessions
// (ADR 0080).
package peer

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"

	"github.com/akonwi/kit/droids"
)

// BoundaryKind identifies a peer message in conversation history.
const BoundaryKind = "peer_message"

// MessageIDPrefix starts every peer message ID.
const MessageIDPrefix = "peermsg_"

// MaxMessageBytes bounds one message's text.
const MaxMessageBytes = 16 << 10

// Delivery says how a recipient received a message.
type Delivery string

const (
	// DeliveryStarted means the recipient began a turn to read the message.
	DeliveryStarted Delivery = "started"
	// DeliveryPending means the recipient was busy and reads the message at
	// its next model boundary or turn.
	DeliveryPending Delivery = "pending"
)

// Errors a refused send reports. Each names a reason the sender can act on.
var (
	ErrInvalid     = errors.New("invalid peer message")
	ErrNotFound    = errors.New("peer session not found")
	ErrArchived    = errors.New("peer session is archived")
	ErrDeleting    = errors.New("peer session is being deleted")
	ErrFull        = errors.New("peer session is full: it has too many unread messages")
	ErrUnavailable = errors.New("peer session is unavailable")
)

// Message is one delivered peer message.
type Message struct {
	ID                 string
	RecipientSessionID string
	InReplyTo          string
	Delivery           Delivery
}

// Session is one session discovery lists.
type Session struct {
	ID              string `json:"id"`
	Name            string `json:"name"`
	CWD             string `json:"cwd"`
	ParentSessionID string `json:"parentSessionId,omitempty"`
	Availability    string `json:"availability"`
	// Descendants counts the session's children, their children, and so on.
	// Only a discover of child sessions reports it.
	Descendants *int `json:"descendants,omitempty"`
}

// Service is the server-owned capability exposed to one session's model tool.
type Service interface {
	DiscoverPeers(context.Context, string, int) ([]Session, error)
	// DiscoverChildSessions lists the sender's direct child sessions, most
	// recently active first, each with its number of descendants.
	DiscoverChildSessions(context.Context, string, int) ([]Session, error)
	// SendPeerMessage delivers text from sender to recipient within the call.
	// call identifies the sending tool call, from which the message ID is
	// derived.
	SendPeerMessage(ctx context.Context, sender string, call droids.ToolContext, recipient, text, inReplyTo string) (Message, error)
}

// MessageID derives the ID of the message one tool call sends, so delivering
// the same call twice records it once.
func MessageID(sender string, call droids.ToolContext) string {
	digest := sha256.Sum256([]byte("peer-message\x00" + sender + "\x00" + string(call.TurnID) + "\x00" + string(call.ToolCallID)))
	return MessageIDPrefix + hex.EncodeToString(digest[:16])
}
