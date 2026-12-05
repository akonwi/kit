package subagent

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/identifier"
)

// PostKind is a plain message boundary, distinct from an inbox request.
const PostKind = "subagent_message"

const postPrefix = "submsg_"

// Post identifies a plain message. Sender is set by the host, never the caller.
// Text is included in boundary details when it fits.
type Post struct {
	Version   int    `json:"version"`
	ID        string `json:"messageId"`
	Sender    string `json:"sender"`
	Text      string `json:"text,omitempty"`
	InReplyTo string `json:"inReplyTo,omitempty"`
}

// PostResult reports delivery, not an obligation to reply.
type PostResult struct {
	MessageID string `json:"messageId,omitempty"`
	Delivery  string `json:"delivery,omitempty"`
}

type postArguments struct {
	Agent     string `json:"agent,omitempty"`
	Message   string `json:"message"`
	InReplyTo string `json:"inReplyTo,omitempty"`
}

func newPost(senderID string, call droids.ToolContext, args postArguments) (Post, error) {
	if call.TurnID == "" || call.ToolCallID == "" || strings.TrimSpace(args.Message) == "" || len(args.Message) > 16<<10 || !utf8.ValidString(args.Message) || strings.ContainsRune(args.Message, 0) {
		return Post{}, fmt.Errorf("%w: a post needs a tool call identity and nonblank UTF-8 text without NUL, up to 16 KiB", ErrInvalidInput)
	}
	if args.InReplyTo != "" && !identifier.Valid(args.InReplyTo, postPrefix) {
		return Post{}, fmt.Errorf("%w: inReplyTo must be a subagent message ID", ErrInvalidInput)
	}
	sum := sha256.Sum256(fmt.Appendf(nil, "%q/%q/%q", senderID, call.TurnID, call.ToolCallID))
	return Post{Version: 1, ID: postPrefix + hex.EncodeToString(sum[:16]), InReplyTo: args.InReplyTo}, nil
}

// TaskID derives the durable child queue identity from the message identity.
func (p Post) TaskID() TaskID { return TaskID("task_" + strings.TrimPrefix(p.ID, postPrefix)) }

// Valid reports whether post metadata may be admitted to the child queue.
func (p Post) Valid() bool {
	return p.Version == 1 && identifier.Valid(p.ID, postPrefix) && p.Text == "" && (p.InReplyTo == "" || identifier.Valid(p.InReplyTo, postPrefix))
}

// Boundary renders a post as lower-trust context. Correlation framing is in a
// separate block so renderers can use the body even when live details are bounded.
func (p Post) Boundary(text string) (droids.BoundaryMessage, error) {
	p.Text = text
	details, err := json.Marshal(p)
	if len(details) > 48<<10 {
		p.Text = ""
		details, err = json.Marshal(p)
	}
	if err != nil {
		return droids.BoundaryMessage{}, err
	}
	heading := "Message " + p.ID + " from " + p.Sender
	if p.InReplyTo != "" {
		heading += ", in reply to " + p.InReplyTo
	}
	return droids.BoundaryMessage{ID: p.ID, Kind: PostKind, Source: p.Sender, Details: details, Content: []droids.InputContent{droids.TextInput{Text: heading + ":"}, droids.TextInput{Text: text}}}, nil
}

func (s *Supervisor) postToChild(ctx context.Context, ownerID string, sender ConversationID, name, text string, post Post, resolve func() (Definition, Owner, string, string, error)) (PostResult, error) {
	if name == "" {
		return PostResult{}, fmt.Errorf("%w: an agent is required", ErrInvalidInput)
	}
	admission := Admission{OwnerSessionID: ownerID, Message: text, Post: &post, PostSender: sender}
	existing, err := s.ConversationByAgent(ctx, ownerID, name)
	if err == nil {
		admission.ConversationID, admission.ExpectedGeneration = existing.ID, existing.Generation
		admission.Definition, admission.CWD, admission.Model, admission.ThinkingLevel = existing.Agent, existing.CWD, existing.Model, existing.ThinkingLevel
	} else if errors.Is(err, ErrNotFound) {
		definition, owner, model, thinking, err := resolve()
		if err != nil {
			return PostResult{}, err
		}
		admission.Definition, admission.CWD, admission.Model, admission.ThinkingLevel = definition, owner.CWD, model, thinking
	} else {
		return PostResult{}, err
	}
	_, _, err = s.Admit(ctx, admission)
	if err != nil {
		return PostResult{}, err
	}
	return PostResult{MessageID: post.ID, Delivery: "queued"}, nil
}

// tryParentPostFence serializes a child's admission to Main with its own
// dismissal. Neither operation waits for the other or holds mu during I/O.
func (s *Supervisor) tryParentPostFence(child ConversationID) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, held := s.parentPostFences[child]; held {
		return false
	}
	s.parentPostFences[child] = struct{}{}
	return true
}

func (s *Supervisor) releaseParentPostFence(child ConversationID) {
	s.mu.Lock()
	defer s.mu.Unlock()
	delete(s.parentPostFences, child)
}
