package session

import (
	"context"
	"fmt"
	"net"
	"net/url"
	"strconv"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/mcp"
)

const maxRedirectURIBytes = 2 << 10

// attachInteractions gives a session runtime bundle the session's interaction
// tools and its MCP asker.
func attachInteractions(bundle *RuntimeBundle, sessionID string, interactions *sessionInteractions) {
	bundle.Prompt.Prompt += interactionPromptGuidance
	bundle.Tools = append(bundle.Tools, interactionTools()...)
	if bundle.MCP != nil {
		// Subagents borrow these namespaces but run in other conversations,
		// which no user is watching, so only the session's own can ask.
		bundle.MCP.SetAsker(droids.ConversationID(sessionID), mcpAsker(interactions))
	}
}

// mcpAsker asks the session's user an MCP server's question, such as
// authorizing it, as a question on the tool call. The question belongs to
// the call's turn: steering declines it and the turn ending cancels it.
func mcpAsker(interactions *sessionInteractions) mcp.Asker {
	return func(ctx context.Context, call droids.ToolContext, question droids.Question) (droids.Settlement, error) {
		if question.Kind == droids.QuestionAuthorize && (!validAuthorizationURL(question.URL) || !validRedirectURI(question.RedirectURI)) {
			return droids.Settlement{}, fmt.Errorf("%w: authorization request is invalid", ErrInvalidInput)
		}
		return interactions.ask(ctx, question, droids.AskOptions{Call: &call})
	}
}

// validAuthorizationURL accepts an absolute https page.
func validAuthorizationURL(raw string) bool {
	if !boundedInteractionText(raw, maxInteractionDetailBytes, true) {
		return false
	}
	parsed, err := url.Parse(raw)
	return err == nil && parsed.Scheme == "https" && parsed.Host != "" && parsed.User == nil
}

// validRedirectURI accepts an http address on this machine's loopback
// interface with an explicit port, which a client can listen on.
func validRedirectURI(raw string) bool {
	if !boundedInteractionText(raw, maxRedirectURIBytes, true) {
		return false
	}
	parsed, err := url.Parse(raw)
	if err != nil || parsed.Scheme != "http" || parsed.User != nil || parsed.RawQuery != "" || parsed.Fragment != "" {
		return false
	}
	port, err := strconv.Atoi(parsed.Port())
	if err != nil || port < 1 || port > 65535 {
		return false
	}
	host := parsed.Hostname()
	if host == "localhost" {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}
