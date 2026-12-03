package peer

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/akonwi/kit/droids"
)

// maxDiscoveredChildren bounds one discover of child sessions.
const maxDiscoveredChildren = 50

// maxDiscoveredPeers bounds one discover of peer sessions.
const maxDiscoveredPeers = 20

// ToolFactory constructs the peer_session tool for one session.
type ToolFactory interface {
	Tool(string) (droids.AnyTool, error)
}

// ToolService adapts the server capability to bounded model-facing operations.
type ToolService struct{ Service Service }

// toolDescription tells the model what a send does and when to reply.
const toolDescription = "Message other persistent top-level sessions. Actions: discover, send. " +
	"Discover lists sessions you can message; with children=true it lists only this session's child sessions, each with its number of descendants. " +
	"Send delivers a message and returns at once. The recipient reads it as context: it starts a turn when idle, or reads it at its next model boundary when busy. " +
	"An answer, if the recipient sends one, arrives later as a peer message in this conversation; don't poll or wait for it. " +
	"To answer a peer message, send to its sender with inReplyTo set to its message ID. " +
	"Replies are optional: reply only when a message asks for something or its sender needs the information. Never reply to an acknowledgement, and don't send a message only to say you have nothing to add."

// Tool returns the peer_session tool bound to senderSessionID.
func (s *ToolService) Tool(senderSessionID string) (droids.AnyTool, error) {
	if s == nil || s.Service == nil {
		return nil, errors.New("peer session tool service is not initialized")
	}
	return droids.NewTool(droids.Tool[toolArguments]{
		Name:        "peer_session",
		Description: toolDescription,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"action":    map[string]any{"type": "string", "enum": []string{"discover", "send"}},
				"sessionId": map[string]any{"type": "string", "description": "Recipient session ID for send."},
				"message":   map[string]any{"type": "string", "description": "Message text for send, at most 16 KiB."},
				"inReplyTo": map[string]any{"type": "string", "description": "For send: the ID of the peer message this answers, if any."},
				"children":  map[string]any{"type": "boolean", "description": "For discover: list only this session's child sessions."},
			},
			"required": []string{"action"}, "additionalProperties": false,
		},
		Mode: droids.ModeSequential,
		Execute: func(ctx context.Context, call droids.ToolContext, args toolArguments, _ droids.ToolUpdate) (droids.ToolResult, error) {
			return s.execute(ctx, senderSessionID, call, args), nil
		},
	})
}

type toolArguments struct {
	Action    string `json:"action"`
	SessionID string `json:"sessionId,omitempty"`
	Message   string `json:"message,omitempty"`
	InReplyTo string `json:"inReplyTo,omitempty"`
	Children  bool   `json:"children,omitempty"`
}

type toolResponse struct {
	Action   string    `json:"action"`
	Sessions []Session `json:"sessions,omitempty"`
	Message  *message  `json:"message,omitempty"`
	Error    string    `json:"error,omitempty"`
}

type message struct {
	ID                 string   `json:"id"`
	RecipientSessionID string   `json:"recipientSessionId"`
	InReplyTo          string   `json:"inReplyTo,omitempty"`
	Delivery           Delivery `json:"delivery"`
}

func (s *ToolService) execute(ctx context.Context, sender string, call droids.ToolContext, args toolArguments) droids.ToolResult {
	response := toolResponse{Action: args.Action}
	var err error
	switch args.Action {
	case "discover":
		if args.Children {
			response.Sessions, err = s.Service.DiscoverChildSessions(ctx, sender, maxDiscoveredChildren)
		} else {
			response.Sessions, err = s.Service.DiscoverPeers(ctx, sender, maxDiscoveredPeers)
		}
	case "send":
		var sent Message
		sent, err = s.Service.SendPeerMessage(ctx, sender, call, strings.TrimSpace(args.SessionID), args.Message, strings.TrimSpace(args.InReplyTo))
		if err == nil {
			response.Message = &message{ID: sent.ID, RecipientSessionID: sent.RecipientSessionID, InReplyTo: sent.InReplyTo, Delivery: sent.Delivery}
		}
	default:
		err = fmt.Errorf("%w: unsupported action %q", ErrInvalid, args.Action)
	}
	if err != nil {
		response.Error = err.Error()
	}
	raw, marshalErr := json.Marshal(response)
	if marshalErr != nil {
		return droids.ToolResult{Content: []droids.ResultContent{droids.TextContent{Text: marshalErr.Error()}}, IsError: true}
	}
	result := droids.ToolText(string(raw))
	result.IsError = err != nil
	if details, detailsErr := droids.EncodeDetails(response); detailsErr == nil {
		result.Details = details
	}
	return result
}

var _ ToolFactory = (*ToolService)(nil)
