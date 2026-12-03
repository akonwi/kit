package mcp

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

// resources.go lets the model list a server's resources and read one.

const (
	// maxListPages bounds the pages read for one list.
	maxListPages = 100
	// maxReadContents bounds the contents shown from one read.
	maxReadContents = 32
	// maxImageBytes bounds an image shown from a read or a tool result.
	maxImageBytes = 5 << 20
)

// clock reads the namespace's clock. The caller holds ns.mu.
func (ns *namespace) clock() time.Time {
	if ns.now != nil {
		return ns.now()
	}
	return time.Now()
}

// declaresFreshness reports whether a session's list results say how long
// they stay fresh, which they do from protocol 2026-07-28.
func declaresFreshness(session *sdkmcp.ClientSession) bool {
	result := session.InitializeResult()
	return result != nil && result.ProtocolVersion >= "2026-07-28"
}

// resources lists the server's resources and resource templates, narrowed
// to those whose name, title, URI or description contains query.
func (ns *namespace) resources(ctx context.Context, query string) (droids.ToolResult, error) {
	session, err := ns.connect(ctx)
	if err != nil {
		return droids.ToolResult{}, err
	}
	ns.renewSubscriptions(session)
	if result := session.InitializeResult(); result == nil || result.Capabilities == nil || result.Capabilities.Resources == nil {
		return discoveryResult(ns.config.Name, "resources", "", fmt.Sprintf("The %s MCP server offers no resources.", ns.config.Name), 0), nil
	}
	query = strings.ToLower(strings.TrimSpace(query))
	matches := func(fields ...string) bool {
		return query == "" || strings.Contains(strings.ToLower(strings.Join(fields, " ")), query)
	}
	var lines []string
	total := 0
	counted := func() error {
		if total >= ns.config.MaxResources {
			return fmt.Errorf("MCP namespace %q exceeds the %d resource listing limit", ns.config.Name, ns.config.MaxResources)
		}
		total++
		return nil
	}
	err = eachPage("resources", func(cursor string) (string, error) {
		result, err := session.ListResources(ctx, &sdkmcp.ListResourcesParams{Cursor: cursor})
		if err != nil {
			return "", err
		}
		for _, resource := range result.Resources {
			if err := counted(); err != nil {
				return "", err
			}
			if resource != nil && matches(resource.Name, resource.Title, resource.URI, resource.Description) {
				lines = append(lines, formatResource(resource.Title, resource.Name, resource.URI, resource.MIMEType, resource.Description))
			}
		}
		return result.NextCursor, nil
	})
	if err != nil {
		return droids.ToolResult{}, ns.listFailure("resources", session, err)
	}
	err = eachPage("resource templates", func(cursor string) (string, error) {
		result, err := session.ListResourceTemplates(ctx, &sdkmcp.ListResourceTemplatesParams{Cursor: cursor})
		if err != nil {
			return "", err
		}
		for _, template := range result.ResourceTemplates {
			if err := counted(); err != nil {
				return "", err
			}
			if template != nil && matches(template.Name, template.Title, template.URITemplate, template.Description) {
				lines = append(lines, formatResource(template.Title, template.Name, template.URITemplate, template.MIMEType, template.Description)+" (template)")
			}
		}
		return result.NextCursor, nil
	})
	if err != nil {
		return droids.ToolResult{}, ns.listFailure("resource templates", session, err)
	}
	if len(lines) == 0 {
		text := fmt.Sprintf("The %s MCP server lists no resources.", ns.config.Name)
		if query != "" {
			text = fmt.Sprintf("No resources in %s matched %q.", ns.config.Name, query)
		}
		return discoveryResult(ns.config.Name, "resources", "", text, 0), nil
	}
	shown := lines
	if len(shown) > ns.config.MaxResults {
		shown = shown[:ns.config.MaxResults]
	}
	out := append([]string{fmt.Sprintf("%s MCP namespace: %d resource(s)", ns.config.Name, len(lines)), ""}, shown...)
	if len(shown) < len(lines) {
		out = append(out, "", fmt.Sprintf("Showing %d of %d resources. Use query to narrow the list.", len(shown), len(lines)))
	}
	out = append(out, "", "Read one with action read and its URI. Fill in a template's {placeholders} first.")
	return discoveryResult(ns.config.Name, "resources", "", strings.Join(out, "\n"), len(shown)), nil
}

// eachPage calls fetch with each page's cursor, starting with none, until a
// page has no next cursor. It fails after maxListPages pages.
func eachPage(what string, fetch func(cursor string) (next string, err error)) error {
	cursor := ""
	for page := 1; ; page++ {
		next, err := fetch(cursor)
		if err != nil {
			return err
		}
		if next == "" {
			return nil
		}
		if page == maxListPages {
			return fmt.Errorf("the server lists %s across more than %d pages", what, maxListPages)
		}
		cursor = next
	}
}

func (ns *namespace) listFailure(what string, session *sdkmcp.ClientSession, err error) error {
	if isConnectionError(err) && ns.invalidateSession(session) && errors.Is(err, ErrAuthenticationChanged) {
		_ = closeSessionBounded(context.Background(), session)
	}
	return fmt.Errorf("list %s for MCP namespace %q: %w", what, ns.config.Name, err)
}

func formatResource(title, name, uri, mimeType, description string) string {
	label := strings.TrimSpace(title)
	if label == "" {
		label = name
	}
	line := "- " + cleanMetadata(uri, 2000)
	if label = cleanMetadata(label, 200); label != "" {
		line += " — " + label
	}
	if mimeType != "" {
		line += " (" + cleanMetadata(mimeType, 100) + ")"
	}
	if strings.TrimSpace(description) != "" {
		line += ": " + cleanMetadata(description, 200)
	}
	return line
}

// read reads one resource.
func (ns *namespace) read(ctx context.Context, uri string) (droids.ToolResult, error) {
	session, err := ns.connect(ctx)
	if err != nil {
		return droids.ToolResult{}, err
	}
	ns.renewSubscriptions(session)
	result, err := session.ReadResource(ctx, &sdkmcp.ReadResourceParams{URI: uri})
	if err != nil {
		if isConnectionError(err) && ns.invalidateSession(session) && errors.Is(err, ErrAuthenticationChanged) {
			_ = closeSessionBounded(context.Background(), session)
		}
		return droids.ToolResult{}, fmt.Errorf("read MCP resource %q from %q: %w", uri, ns.config.Name, err)
	}
	if result == nil || len(result.Contents) == 0 {
		return discoveryResult(ns.config.Name, "read", "", fmt.Sprintf("%s is empty.", uri), 0), nil
	}
	content := readContents(result.Contents, ns.config.MaxReadBytes)
	details, _ := droids.EncodeDetails(DiscoveryDetails{Namespace: ns.config.Name, Action: "read", URI: uri, Count: len(result.Contents)})
	return droids.ToolResult{Content: content, Details: details}, nil
}

// readContents shows a read's contents: at most maxReadContents of them, and
// at most limit bytes of text, notes included.
func readContents(contents []*sdkmcp.ResourceContents, limit int) []droids.ResultContent {
	budget := newReadBudget(limit)
	var shown []droids.ResultContent
	for index, item := range contents {
		if index == maxReadContents {
			return append(shown, budget.closing(fmt.Sprintf("[%d more contents not shown.]", len(contents)-index))...)
		}
		content, complete := resourceContent(item, budget)
		shown = append(shown, content...)
		if !complete {
			return append(shown, budget.note()...)
		}
	}
	return shown
}

// readNoteBytes is kept back from a read's text budget for the note that
// says the read was cut short.
const readNoteBytes = 64

// readBudget bounds what a read, or a tool result's embedded resources,
// shows: the text, headers and notes included, within limit bytes, and the
// images within maxImageBytes.
type readBudget struct {
	limit  int
	text   int
	images int
}

func newReadBudget(limit int) *readBudget {
	return &readBudget{limit: limit, text: max(limit-readNoteBytes, 0), images: maxImageBytes}
}

// take spends len(text) bytes if they remain.
func (b *readBudget) take(text string) bool {
	if len(text) > b.text {
		return false
	}
	b.text -= len(text)
	return true
}

// note says that what was shown was cut short.
func (b *readBudget) note() []droids.ResultContent {
	return b.closing(fmt.Sprintf("[Truncated: a read shows at most %d bytes.]", b.limit))
}

// closing is the one note that ends what a read shows, in the room kept back
// for it, and cut to the limit when that is smaller.
func (b *readBudget) closing(note string) []droids.ResultContent {
	text, _ := truncateText(note, min(b.limit, readNoteBytes))
	if text == "" {
		return nil
	}
	return []droids.ResultContent{droids.TextContent{Text: text}}
}

// resourceContent shows one resource's contents within the budget: text
// under a header naming it, an image, or a line describing other binary
// content. complete is false when the budget cut it short or left it out.
func resourceContent(contents *sdkmcp.ResourceContents, budget *readBudget) (shown []droids.ResultContent, complete bool) {
	if contents == nil {
		return nil, true
	}
	header := cleanMetadata(contents.URI, 2000)
	if contents.MIMEType != "" {
		header += " (" + cleanMetadata(contents.MIMEType, 100) + ")"
	}
	if contents.Blob != nil {
		if isImage(contents.MIMEType) && len(contents.Blob) <= budget.images {
			if !budget.take(header) {
				return nil, false
			}
			budget.images -= len(contents.Blob)
			return []droids.ResultContent{droids.TextContent{Text: header}, droids.NewImageData(contents.MIMEType, contents.Blob)}, true
		}
		line := fmt.Sprintf("%s: binary content, %d bytes, not shown.", header, len(contents.Blob))
		if !budget.take(line) {
			return nil, false
		}
		return []droids.ResultContent{droids.TextContent{Text: line}}, true
	}
	header += "\n"
	if !budget.take(header) {
		return nil, false
	}
	text, kept := truncateText(contents.Text, budget.text)
	budget.text -= len(text)
	return []droids.ResultContent{droids.TextContent{Text: header + text}}, kept == len(contents.Text)
}

func isImage(mimeType string) bool {
	switch strings.ToLower(strings.TrimSpace(mimeType)) {
	case "image/png", "image/jpeg", "image/gif", "image/webp":
		return true
	}
	return false
}

// truncateText cuts text to at most limit bytes at a character boundary and
// returns it with the number of bytes kept.
func truncateText(text string, limit int) (string, int) {
	if len(text) <= limit {
		return text, len(text)
	}
	cut := limit
	for cut > 0 && !utf8.RuneStart(text[cut]) {
		cut--
	}
	return text[:cut], cut
}
