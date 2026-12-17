package session

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/peer"
)

// A peer message is a context boundary in the recipient's droid (ADR 0080),
// and a reaction (reactions.go).

// SendPeerMessage delivers text from sender to recipient before it returns.
// It starts a turn when the recipient can start one now, and otherwise leaves
// the message pending in the recipient's droid. It never waits for the
// recipient's admission: the sending turn holds its own, and two sessions
// messaging each other would otherwise deadlock.
func (m *Manager) SendPeerMessage(ctx context.Context, sender string, call droids.ToolContext, recipient, text, inReplyTo string) (peer.Message, error) {
	if err := m.beginAdmission(); err != nil {
		return peer.Message{}, peer.ErrUnavailable
	}
	defer m.endAdmission()
	if call.TurnID == "" || call.ToolCallID == "" {
		return peer.Message{}, fmt.Errorf("%w: the send has no tool call identity", peer.ErrInvalid)
	}
	if err := validatePeerMessage(sender, recipient, text, inReplyTo); err != nil {
		return peer.Message{}, err
	}
	senderRecord, err := m.store.GetSession(ctx, sender)
	if err != nil {
		return peer.Message{}, fmt.Errorf("%w: sender: %v", peer.ErrUnavailable, err)
	}
	record, err := m.store.GetSession(ctx, recipient)
	switch {
	case errors.Is(err, ErrNotFound):
		return peer.Message{}, peer.ErrNotFound
	case err != nil:
		return peer.Message{}, fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	case !record.Persistent:
		return peer.Message{}, peer.ErrNotFound
	case record.ArchivedAt != nil:
		return peer.Message{}, peer.ErrArchived
	}
	if err := m.beginPeerDelivery(sender, recipient); err != nil {
		return peer.Message{}, err
	}
	defer m.endPeerDelivery(sender, recipient)
	loaded, err := m.runtime(ctx, recipient)
	switch {
	case errors.Is(err, ErrDeleteBusy):
		return peer.Message{}, peer.ErrDeleting
	case errors.Is(err, ErrNotFound):
		return peer.Message{}, peer.ErrNotFound
	case err != nil:
		return peer.Message{}, fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	}
	message := peer.Message{ID: peer.MessageID(sender, call), RecipientSessionID: recipient, InReplyTo: inReplyTo}
	boundary, err := peerMessageBoundary(message.ID, senderRecord, text, inReplyTo)
	if err != nil {
		return peer.Message{}, fmt.Errorf("%w: %v", peer.ErrInvalid, err)
	}
	started, err := m.startReactionTurn(ctx, loaded, recipient, boundary, nil)
	if err != nil {
		return peer.Message{}, err
	}
	if started {
		message.Delivery = peer.DeliveryStarted
		return message, nil
	}
	if err := m.informPeerMessage(ctx, loaded, recipient, boundary); err != nil {
		return peer.Message{}, err
	}
	message.Delivery = peer.DeliveryPending
	return message, nil
}

func validatePeerMessage(sender, recipient, text, inReplyTo string) error {
	switch {
	case !identifier.Valid(recipient, "session_"):
		return fmt.Errorf("%w: sessionId must be a session ID", peer.ErrInvalid)
	case recipient == sender:
		return fmt.Errorf("%w: a session can't message itself", peer.ErrInvalid)
	case strings.TrimSpace(text) == "":
		return fmt.Errorf("%w: the message is blank", peer.ErrInvalid)
	case len(text) > peer.MaxMessageBytes:
		return fmt.Errorf("%w: the message exceeds %d bytes", peer.ErrInvalid, peer.MaxMessageBytes)
	case !utf8.ValidString(text) || strings.IndexByte(text, 0) >= 0:
		return fmt.Errorf("%w: the message must be UTF-8 without NUL", peer.ErrInvalid)
	case inReplyTo != "" && !identifier.Valid(inReplyTo, peer.MessageIDPrefix):
		return fmt.Errorf("%w: inReplyTo must be a peer message ID", peer.ErrInvalid)
	}
	return nil
}

// peerMessageBoundary is the context the recipient's model reads, framed by
// droids as "[peer_message from <sender ID>]".
func peerMessageBoundary(id string, sender SessionRecord, text, inReplyTo string) (droids.BoundaryMessage, error) {
	name := rendererSafePeerName(sender.Name)
	from := "session " + sender.ID
	if name != "" {
		from = fmt.Sprintf("session %q (%s)", name, sender.ID)
	}
	heading := "Message " + id + " from " + from
	if inReplyTo != "" {
		heading += ", in reply to " + inReplyTo
	}
	details, err := droids.EncodeDetails(struct {
		Version         int    `json:"version"`
		MessageID       string `json:"messageId"`
		SenderSessionID string `json:"senderSessionId"`
		SenderName      string `json:"senderName,omitempty"`
		InReplyTo       string `json:"inReplyTo,omitempty"`
		Text            string `json:"text"`
	}{1, id, sender.ID, name, inReplyTo, text})
	if err != nil {
		return droids.BoundaryMessage{}, err
	}
	return droids.BoundaryMessage{
		ID: id, Kind: peer.BoundaryKind, Source: sender.ID,
		Content: []droids.InputContent{droids.TextInput{Text: heading + ":\n" + text}},
		Details: details,
	}, nil
}

// informPeerMessage leaves boundary pending in loaded's droid, where a
// running turn reads it at its next model boundary, and makes sure a turn
// starts for it if the session is or becomes idle.
func (m *Manager) informPeerMessage(ctx context.Context, loaded *runtime, sessionID string, boundary droids.BoundaryMessage) error {
	loaded.mu.Lock()
	err := informBoundary(ctx, loaded.droid, loaded.events, sessionID, boundary)
	if err != nil && boundaryReceived(context.WithoutCancel(ctx), loaded.droid, boundary) {
		err = nil
	}
	if err == nil {
		loaded.reactionsPending.Store(true)
	}
	loaded.mu.Unlock()
	switch {
	case errors.Is(err, droids.ErrBusy):
		return peer.ErrFull
	case err != nil:
		return fmt.Errorf("%w: %v", peer.ErrUnavailable, err)
	}
	m.wakeReactions(sessionID)
	return nil
}

// beginPeerDelivery counts a delivery between sender and recipient, which
// neither can be deleted during. It fails when the server is stopping or
// either session is being deleted.
func (m *Manager) beginPeerDelivery(sender, recipient string) error {
	m.mu.Lock()
	defer m.mu.Unlock()
	switch {
	case m.closed:
		return peer.ErrUnavailable
	case m.deleting[recipient]:
		return peer.ErrDeleting
	case m.deleting[sender]:
		return fmt.Errorf("%w: the sending session is being deleted", peer.ErrUnavailable)
	}
	m.boundaryDeliveries[sender]++
	m.boundaryDeliveries[recipient]++
	return nil
}

func (m *Manager) endPeerDelivery(sender, recipient string) {
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, sessionID := range []string{sender, recipient} {
		if m.boundaryDeliveries[sessionID]--; m.boundaryDeliveries[sessionID] <= 0 {
			delete(m.boundaryDeliveries, sessionID)
		}
	}
}

func rendererSafePeerName(value string) string {
	value = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			return ' '
		}
		return r
	}, strings.ToValidUTF8(value, "�"))
	value = strings.Join(strings.Fields(value), " ")
	if len(value) <= 256 {
		return value
	}
	end := 256
	for end > 0 && !utf8.RuneStart(value[end]) {
		end--
	}
	return value[:end]
}

// DiscoverPeers lists the persistent sessions sender can message.
func (m *Manager) DiscoverPeers(ctx context.Context, sender string, limit int) ([]peer.Session, error) {
	if limit <= 0 || limit > 20 {
		limit = 20
	}
	records, err := m.store.ListSessions(ctx, "")
	if err != nil {
		return nil, err
	}
	out := make([]peer.Session, 0, min(limit, len(records)))
	for _, r := range records {
		if r.ID == sender || !r.Persistent || r.ArchivedAt != nil {
			continue
		}
		availability, deleting := m.peerAvailability(r.ID)
		if deleting {
			continue
		}
		out = append(out, peer.Session{ID: r.ID, Name: rendererSafePeerName(r.Name), CWD: r.CWD, ParentSessionID: r.ParentSessionID, Availability: availability})
		if len(out) == limit {
			break
		}
	}
	return out, nil
}

// DiscoverChildSessions lists the persistent sessions whose stored parent is
// sender, most recently active first, each with its number of descendants.
func (m *Manager) DiscoverChildSessions(ctx context.Context, sender string, limit int) ([]peer.Session, error) {
	if limit <= 0 || limit > 50 {
		limit = 50
	}
	records, err := m.store.ListSessions(ctx, "")
	if err != nil {
		return nil, err
	}
	children := map[string][]SessionRecord{}
	for _, r := range records {
		if r.Persistent && r.ArchivedAt == nil && r.ParentSessionID != "" {
			children[r.ParentSessionID] = append(children[r.ParentSessionID], r)
		}
	}
	var descendants func(string, map[string]bool) int
	descendants = func(id string, seen map[string]bool) int {
		count := 0
		for _, child := range children[id] {
			if seen[child.ID] {
				continue
			}
			seen[child.ID] = true
			count += 1 + descendants(child.ID, seen)
		}
		return count
	}
	direct := append([]SessionRecord(nil), children[sender]...)
	sort.Slice(direct, func(i, j int) bool {
		if !direct[i].UpdatedAt.Equal(direct[j].UpdatedAt) {
			return direct[i].UpdatedAt.After(direct[j].UpdatedAt)
		}
		return direct[i].ID < direct[j].ID
	})
	out := make([]peer.Session, 0, min(limit, len(direct)))
	for _, r := range direct {
		if r.ID == sender {
			continue
		}
		availability, deleting := m.peerAvailability(r.ID)
		if deleting {
			continue
		}
		count := descendants(r.ID, map[string]bool{sender: true, r.ID: true})
		out = append(out, peer.Session{ID: r.ID, Name: rendererSafePeerName(r.Name), CWD: r.CWD, ParentSessionID: r.ParentSessionID, Availability: availability, Descendants: &count})
		if len(out) == limit {
			break
		}
	}
	return out, nil
}

// peerAvailability reports whether a session is running a turn and whether
// it is being deleted.
func (m *Manager) peerAvailability(sessionID string) (availability string, deleting bool) {
	m.mu.Lock()
	loaded := m.runtimes[sessionID]
	deleting = m.deleting[sessionID]
	m.mu.Unlock()
	availability = "idle"
	if loaded != nil {
		loaded.mu.Lock()
		if loaded.activeRun != "" {
			availability = "busy"
		}
		loaded.mu.Unlock()
	}
	return availability, deleting
}

var _ peer.Service = (*Manager)(nil)
