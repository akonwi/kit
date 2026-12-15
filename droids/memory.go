package droids

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// memory.go — a droid's recall of its own conversation. Memory is a bounded,
// model-facing view of the droid's immutable message history: what the model
// was shown or produced, without thinking, provider metadata, application
// details, or file bytes. Compaction replaces only active context, so memory
// still holds what compaction summarized away. History stays the complete
// record for applications; memory is what the model may read back.

const (
	maxMemoryQueryBytes      = 200
	maxMemoryQueryTerms      = 8
	minMemoryTermRunes       = 2
	defaultMemorySearchLimit = 8
	maxMemorySearchLimit     = 20
	maxMemoryScanMessages    = 2000
	maxMemoryScanBytes       = 4 << 20
	maxMemorySnippetBytes    = 300
	memorySnippetLead        = 100
	maxMemoryMatches         = 999
	maxMemoryReadSpan        = 10
	maxMemoryReadBytes       = 24 << 10
	maxMemoryEntryBytes      = 4 << 10
	maxMemoryChunkBytes      = 16 << 10
	maxMemoryToolNameBytes   = 256
	maxMemoryMessageIDBytes  = 256
	// memoryHistoryPage is how many messages memory loads at once; a search
	// may load, without decoding, up to one page beyond where it stops.
	memoryHistoryPage = 16
	// maxMemoryResultPayloadBytes is larger than any stored memory tool result.
	maxMemoryResultPayloadBytes = 256 << 10
	// memoryResultLookahead is how many messages beyond its calls memory reads
	// to find an assistant message's tool results.
	memoryResultLookahead = 8

	// memoryDetailsKey marks the details of a standard memory tool's result,
	// so memory leaves the result out even after the tool is renamed.
	memoryDetailsKey = "droids_memory"
)

var (
	// ErrInvalidMemoryRequest reports a memory search or read outside its bounds.
	ErrInvalidMemoryRequest = errors.New("invalid memory request")
	// ErrMemoryNotFound reports a reference that names no message in this
	// droid's memory.
	ErrMemoryNotFound = errors.New("memory reference not found")
)

// MemoryRef identifies one remembered message. Sequence is its position in
// this droid's history; MessageID is its canonical identity. Both are stable
// across restarts and compaction, and a fork keeps them for the history it
// copies.
type MemoryRef struct {
	Sequence  uint64
	MessageID MessageID
}

// MemoryQuery searches a droid's memory, newest first.
type MemoryQuery struct {
	// Text is 1–200 bytes of 1–8 terms, each at least two characters. Every
	// term must appear, ignoring case. A "quoted phrase" is one term.
	Text string
	// Roles restricts matches to messages with these roles: RoleUser,
	// RoleAssistant, RoleToolResult, or RoleContext. Empty matches all.
	Roles []Role
	// Tool restricts matches to the results of the named tool.
	Tool string
	// Before is an exclusive sequence to search older than; zero starts with
	// the newest message.
	Before uint64
	// Limit is the number of matches to return, 1–20; zero means 8.
	Limit int
}

// MemoryStop is why a memory search returned.
type MemoryStop string

const (
	// MemoryStopLimit means the search found Limit matches.
	MemoryStopLimit MemoryStop = "limit"
	// MemoryStopScanBudget means the search examined as much history as one
	// call may; continue with Next.
	MemoryStopScanBudget MemoryStop = "scan_budget"
	// MemoryStopExhausted means no older history remains.
	MemoryStopExhausted MemoryStop = "exhausted"
)

// MemorySearch is one page of memory matches, newest first.
type MemorySearch struct {
	Hits []MemoryHit
	// ScannedThrough is the oldest sequence the search covered: Next when it
	// stopped early, 1 when it covered all history, and zero for none.
	ScannedThrough uint64
	// Next is the Before of the search that continues this one; zero when
	// no older history remains.
	Next    uint64
	Stopped MemoryStop
}

// MemoryHit is one remembered message that matched a search.
type MemoryHit struct {
	Ref       MemoryRef
	TurnID    TurnID
	Role      Role
	ToolName  string
	IsError   bool
	CreatedAt time.Time
	// Snippet is at most 300 bytes of the message around its first match,
	// with ellipses where it is cut.
	Snippet string
	// Matches counts the occurrences of every term, at most 999.
	Matches int
}

// MemoryRead reads remembered messages around a reference.
type MemoryRead struct {
	// Ref names the anchor message by Sequence. A non-empty MessageID must
	// match the message at that sequence.
	Ref MemoryRef
	// Before and After are how many messages to include on each side, 0–10.
	Before, After int
	// Offset continues one long message from a byte offset a previous read
	// returned. It requires Before and After to be zero.
	Offset int
}

// MemoryWindow is a chronological window of remembered messages. The message
// read gets up to 16 KiB and its neighbors share the rest of 24 KiB, at most
// 4 KiB each.
type MemoryWindow struct {
	Entries []MemoryEntry
}

// MemoryEntry is the remembered text of one message. Text is cut to fit the
// window; NextOffset, when positive, is the Offset that continues it.
type MemoryEntry struct {
	Ref        MemoryRef
	TurnID     TurnID
	Role       Role
	ToolName   string
	IsError    bool
	CreatedAt  time.Time
	Text       string
	NextOffset int
	// Omitted means the message is left out of memory: an earlier memory
	// call or result, or a compaction summary derived from other messages.
	Omitted bool
}

// SearchMemory finds this droid's own earlier messages that contain every
// term of the query, newest first. One call examines at most 2,000 messages
// and 4 MiB of stored messages, or one message larger than that, and checks
// each message's size before decoding it; Next continues a search that stops
// early.
// When the droid's Store is a MemoryIndex, the search first extends the index
// over at most 5,000 newly remembered messages, then reads only the messages
// the index names as candidates.
func (d *Droid) SearchMemory(ctx context.Context, query MemoryQuery) (MemorySearch, error) {
	if d == nil || d.sdk == nil {
		return MemorySearch{}, fmt.Errorf("droids: SearchMemory requires a droid opened with droids.Spawn")
	}
	return d.sdk.searchMemory(ctx, query)
}

// ReadMemory returns the exact remembered text of the messages around a
// reference, in order, within 24 KiB.
func (d *Droid) ReadMemory(ctx context.Context, request MemoryRead) (MemoryWindow, error) {
	if d == nil || d.sdk == nil {
		return MemoryWindow{}, fmt.Errorf("droids: ReadMemory requires a droid opened with droids.Spawn")
	}
	return d.sdk.readMemory(ctx, request)
}

// memoryView decides what memory shows of each message.
type memoryView struct {
	// tools are the names of this droid's memory tools.
	tools map[string]struct{}
	// calls are the tool calls whose results are memory results.
	calls map[ToolCallID]struct{}
	// seen are the tool calls whose results the view has noted.
	seen map[ToolCallID]struct{}
}

// remembered is one message as memory shows it.
type remembered struct {
	role     Role
	toolName string
	isError  bool
	text     string
	omitted  bool
}

// searchable is the text a search matches: a tool result's text follows a
// line naming its tool, so a search for the tool finds its results. Reads
// return text alone.
func (r remembered) searchable() string {
	if r.role == RoleToolResult && r.toolName != "" {
		return "[Tool result: " + r.toolName + "]\n" + r.text
	}
	return r.text
}

func (rt *sdkRuntime) memoryView() (memoryView, error) {
	rt.mu.Lock()
	closed := rt.closed
	rt.mu.Unlock()
	if closed {
		return memoryView{}, ErrClosed
	}
	view := newMemoryView()
	if configuration := rt.currentRequestConfiguration(); configuration != nil {
		for name, tool := range configuration.toolsByName {
			if tool.memoryTool() != "" {
				view.tools[name] = struct{}{}
			}
		}
	}
	return view, nil
}

func newMemoryView() memoryView {
	return memoryView{tools: map[string]struct{}{}, calls: map[ToolCallID]struct{}{}, seen: map[ToolCallID]struct{}{}}
}

// noteResult records a memory result's call so the call is left out too.
func (v memoryView) noteResult(message Message) {
	result, ok := message.(ToolResultMessage)
	if !ok {
		return
	}
	v.seen[result.ToolCallID] = struct{}{}
	if v.memoryResult(result) {
		v.calls[result.ToolCallID] = struct{}{}
	}
}

// resolveCalls notes the results that follow an assistant message whose tool
// calls the view cannot yet place, so a memory call made under a name that is
// no longer a memory tool's is still left out.
func (v memoryView) resolveCalls(ctx context.Context, rt *sdkRuntime, envelope MessageEnvelope) error {
	assistant, ok := envelope.Message.(AssistantMessage)
	if !ok {
		return nil
	}
	unresolved := 0
	for _, block := range assistant.Content {
		call, ok := block.(ToolCall)
		if !ok {
			continue
		}
		if _, memory := v.tools[call.Name]; memory {
			continue
		}
		if _, seen := v.seen[call.ID]; !seen {
			unresolved++
		}
	}
	if unresolved == 0 {
		return nil
	}
	page, err := rt.memoryRecords(ctx, RecordQuery{After: envelope.Sequence, Limit: unresolved + memoryResultLookahead})
	if err != nil {
		return err
	}
	for _, record := range page.Records {
		// A memory result is never this large, so a larger message is not
		// decoded to find out.
		if len(record.Payload) > maxMemoryResultPayloadBytes {
			continue
		}
		following, err := rt.decodeMemoryRecord(record)
		if err != nil {
			return err
		}
		v.noteResult(following.Message)
	}
	return nil
}

func (v memoryView) memoryResult(result ToolResultMessage) bool {
	if _, ok := v.tools[result.ToolName]; ok {
		return true
	}
	return hasMemoryDetails(result.Details)
}

func (v memoryView) memoryCall(call ToolCall) bool {
	if _, ok := v.tools[call.Name]; ok {
		return true
	}
	_, ok := v.calls[call.ID]
	return ok
}

func hasMemoryDetails(details json.RawMessage) bool {
	if !bytes.Contains(details, []byte(`"`+memoryDetailsKey+`"`)) {
		return false
	}
	var object map[string]json.RawMessage
	if err := json.Unmarshal(details, &object); err != nil {
		return false
	}
	_, ok := object[memoryDetailsKey]
	return ok
}

func (v memoryView) remember(message Message) remembered {
	result := remembered{role: message.Role()}
	switch typed := message.(type) {
	case UserMessage:
		result.text = memoryInputText(typed.Content)
	case ContextMessage:
		if typed.Kind == "summary" && typed.Source == "compaction" && typed.BoundaryID == "" {
			result.omitted = true
			return result
		}
		result.text = memoryInputText(typed.Content)
	case AssistantMessage:
		result.isError = typed.StopReason == StopReasonError
		var parts []string
		leftOut := false
		for _, block := range typed.Content {
			switch value := block.(type) {
			case TextContent:
				if value.Text != "" {
					parts = append(parts, value.Text)
				}
			case ToolCall:
				if v.memoryCall(value) {
					leftOut = true
					continue
				}
				parts = append(parts, fmt.Sprintf("[Tool call: %s]\n%s", value.Name, string(value.Arguments)))
			}
		}
		result.text = strings.Join(parts, "\n\n")
		result.omitted = leftOut && len(parts) == 0
	case ToolResultMessage:
		result.toolName = typed.ToolName
		result.isError = typed.IsError
		if v.memoryResult(typed) {
			result.omitted = true
			return result
		}
		var parts []string
		for _, block := range typed.Content {
			switch value := block.(type) {
			case TextContent:
				parts = append(parts, value.Text)
			case FileContent:
				parts = append(parts, memoryAttachmentText(value.Filename, value.MediaType))
			}
		}
		result.text = strings.Join(parts, "\n")
	}
	result.text = strings.ToValidUTF8(result.text, string(utf8.RuneError))
	return result
}

// memoryInputText renders input as the model received it, without file data.
func memoryInputText(content []InputContent) string {
	var parts []string
	for _, block := range content {
		switch value := block.(type) {
		case TextInput:
			parts = append(parts, value.Text)
		case AnnotationInput:
			parts = append(parts, value.Text)
		case PromptCommandInput:
			parts = append(parts, value.Text)
		case FileInput:
			parts = append(parts, memoryAttachmentText(value.Filename, value.MediaType))
		}
	}
	return strings.Join(parts, "\n")
}

func memoryAttachmentText(filename, mediaType string) string {
	if filename == "" {
		return "[Attachment: " + mediaType + "]"
	}
	return fmt.Sprintf("[Attachment: %s (%s)]", filename, mediaType)
}

func (rt *sdkRuntime) searchMemory(ctx context.Context, query MemoryQuery) (MemorySearch, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	terms, err := memoryTerms(query.Text)
	if err != nil {
		return MemorySearch{}, err
	}
	limit := query.Limit
	if limit == 0 {
		limit = defaultMemorySearchLimit
	}
	if limit < 1 || limit > maxMemorySearchLimit {
		return MemorySearch{}, fmt.Errorf("%w: limit must be between 1 and %d", ErrInvalidMemoryRequest, maxMemorySearchLimit)
	}
	roles, err := memoryRoles(query.Roles)
	if err != nil {
		return MemorySearch{}, err
	}
	if len(query.Tool) > maxMemoryToolNameBytes {
		return MemorySearch{}, fmt.Errorf("%w: tool name is too long", ErrInvalidMemoryRequest)
	}
	view, err := rt.memoryView()
	if err != nil {
		return MemorySearch{}, err
	}
	newest, err := ReadHistory(ctx, rt.store, rt.conversation, HistoryQuery{Limit: 1, Descending: true})
	if err != nil {
		return MemorySearch{}, err
	}
	if len(newest.Messages) == 0 {
		return MemorySearch{Stopped: MemoryStopExhausted}, nil
	}
	// Messages appended during the search, such as this call's own, are not
	// searched.
	high := newest.Messages[0].Sequence
	var indexed uint64
	index, hasIndex := rt.store.(MemoryIndex)
	if hasIndex {
		if indexed, err = rt.catchUpMemoryIndex(ctx, index, high); err != nil {
			return MemorySearch{}, err
		}
	}
	search := memorySearch{
		rt: rt, view: view, terms: terms, roles: roles, tool: query.Tool, limit: limit,
		cursor: high + 1,
	}
	if query.Before > 0 && query.Before < search.cursor {
		search.cursor = query.Before
	}
	// Messages the index does not cover yet are read one by one, newest first;
	// the index finds candidates among the rest.
	covered := search.cursor > 1
	if done, err := search.scan(ctx, indexed); done || err != nil {
		return search.result, err
	}
	if hasIndex && indexed > 0 {
		if done, err := search.candidates(ctx, index); done || err != nil {
			return search.result, err
		}
	}
	if covered {
		search.result.ScannedThrough = 1
	}
	search.result.Stopped = MemoryStopExhausted
	return search.result, nil
}

// memorySearch is one SearchMemory call in progress.
type memorySearch struct {
	rt     *sdkRuntime
	view   memoryView
	terms  []string
	roles  map[Role]struct{}
	tool   string
	limit  int
	cursor uint64
	// examined and examinedBytes count the messages read and their text.
	examined, examinedBytes int
	result                  MemorySearch
}

// scan reads messages above floor and below the cursor, newest first. It
// reports done when the search stopped at its limit or budget.
func (s *memorySearch) scan(ctx context.Context, floor uint64) (bool, error) {
	for s.cursor > floor+1 {
		page, err := s.rt.memoryRecords(ctx, RecordQuery{After: floor, Before: s.cursor, Limit: memoryHistoryPage, Descending: true})
		if err != nil {
			return true, err
		}
		for _, record := range page.Records {
			if record.Sequence >= s.cursor {
				return true, fmt.Errorf("droids: memory history pagination did not advance")
			}
			if done, err := s.examine(ctx, record); done || err != nil {
				return true, err
			}
		}
		if !page.HasMore {
			break
		}
		if len(page.Records) == 0 {
			return true, fmt.Errorf("droids: memory history pagination did not advance")
		}
		if err := ctx.Err(); err != nil {
			return true, err
		}
	}
	if s.cursor > floor+1 {
		s.cursor = floor + 1
	}
	return false, nil
}

// candidates reads the messages below the cursor that the index says may
// match, newest first.
func (s *memorySearch) candidates(ctx context.Context, index MemoryIndex) (bool, error) {
	for s.cursor > 1 {
		sequences, err := index.SearchMemoryIndex(ctx, MemoryIndexQuery{Terms: s.terms, Before: s.cursor, Limit: memoryCandidatePage})
		if err != nil {
			return true, err
		}
		for _, sequence := range sequences {
			if sequence >= s.cursor {
				return true, fmt.Errorf("droids: memory index returned sequence %d at or after %d", sequence, s.cursor)
			}
			page, err := s.rt.memoryRecords(ctx, RecordQuery{After: sequence - 1, Limit: 1})
			if err != nil {
				return true, err
			}
			if len(page.Records) != 1 || page.Records[0].Sequence != sequence {
				return true, fmt.Errorf("droids: memory index names missing message %d", sequence)
			}
			if done, err := s.examine(ctx, page.Records[0]); done || err != nil {
				return true, err
			}
		}
		if len(sequences) < memoryCandidatePage {
			return false, nil
		}
		if err := ctx.Err(); err != nil {
			return true, err
		}
	}
	return false, nil
}

// examine checks one message against the query. It reports done when the
// search stops: at its limit, before a message its budget cannot cover, or on
// an error.
func (s *memorySearch) examine(ctx context.Context, record EncodedRecord) (bool, error) {
	stop := func() (bool, error) {
		s.result.Next, s.result.ScannedThrough, s.result.Stopped = s.cursor, s.cursor, MemoryStopScanBudget
		return true, nil
	}
	// The budget counts stored bytes and is checked before a message is
	// decoded, so a call decodes at most the budget, or one larger message.
	if s.examined == maxMemoryScanMessages || s.examined > 0 && s.examinedBytes+len(record.Payload) > maxMemoryScanBytes {
		return stop()
	}
	envelope, err := s.rt.decodeMemoryRecord(record)
	if err != nil {
		return true, err
	}
	s.examined++
	s.examinedBytes += len(record.Payload)
	s.cursor = envelope.Sequence
	s.result.ScannedThrough = envelope.Sequence
	s.view.noteResult(envelope.Message)
	if err := s.view.resolveCalls(ctx, s.rt, envelope); err != nil {
		return true, err
	}
	message := s.view.remember(envelope.Message)
	if message.omitted || !roleIncluded(s.roles, message.role) ||
		(s.tool != "" && (message.role != RoleToolResult || message.toolName != s.tool)) {
		return false, nil
	}
	snippet, matches, ok := matchMemory(message.searchable(), s.terms)
	if !ok {
		return false, nil
	}
	s.result.Hits = append(s.result.Hits, MemoryHit{
		Ref:    MemoryRef{Sequence: envelope.Sequence, MessageID: envelope.ID},
		TurnID: envelope.TurnID, Role: message.role, ToolName: message.toolName,
		IsError: message.isError, CreatedAt: envelope.CreatedAt,
		Snippet: snippet, Matches: matches,
	})
	if len(s.result.Hits) == s.limit {
		s.result.Next, s.result.Stopped = s.cursor, MemoryStopLimit
		return true, nil
	}
	return false, nil
}

// memoryRecords pages message records without decoding them, so memory can
// weigh each message's stored size before reading it.
func (rt *sdkRuntime) memoryRecords(ctx context.Context, query RecordQuery) (RecordPage, error) {
	query.Kind = messageRecordKind
	return rt.store.Records(ctx, query)
}

func (rt *sdkRuntime) decodeMemoryRecord(record EncodedRecord) (MessageEnvelope, error) {
	page, err := messagePageFromRecords(RecordPage{Records: []EncodedRecord{record}}, false, rt.conversation)
	if err != nil {
		return MessageEnvelope{}, err
	}
	return page.Messages[0], nil
}

func memoryRoles(roles []Role) (map[Role]struct{}, error) {
	included := make(map[Role]struct{}, len(roles))
	for _, role := range roles {
		switch role {
		case RoleUser, RoleAssistant, RoleToolResult, RoleContext:
		default:
			return nil, fmt.Errorf("%w: role %q is not a message role", ErrInvalidMemoryRequest, role)
		}
		included[role] = struct{}{}
	}
	return included, nil
}

func roleIncluded(roles map[Role]struct{}, role Role) bool {
	if len(roles) == 0 {
		return true
	}
	_, ok := roles[role]
	return ok
}

// memoryTerms splits a query into lowercase terms; a double-quoted phrase is
// one term.
func memoryTerms(text string) ([]string, error) {
	text = strings.TrimSpace(text)
	if text == "" || len(text) > maxMemoryQueryBytes || !utf8.ValidString(text) || strings.ContainsRune(text, 0) {
		return nil, fmt.Errorf("%w: query must be 1 to %d bytes of text", ErrInvalidMemoryRequest, maxMemoryQueryBytes)
	}
	var terms []string
	seen := map[string]struct{}{}
	add := func(term string) error {
		term = strings.ToLower(strings.Join(strings.Fields(term), " "))
		if term == "" {
			return nil
		}
		if utf8.RuneCountInString(term) < minMemoryTermRunes {
			return fmt.Errorf("%w: query term %q is shorter than %d characters", ErrInvalidMemoryRequest, term, minMemoryTermRunes)
		}
		if _, duplicate := seen[term]; duplicate {
			return nil
		}
		seen[term] = struct{}{}
		terms = append(terms, term)
		return nil
	}
	rest := text
	for rest != "" {
		rest = strings.TrimLeftFunc(rest, unicode.IsSpace)
		if rest == "" {
			break
		}
		var term string
		if rest[0] == '"' {
			end := strings.IndexByte(rest[1:], '"')
			if end < 0 {
				term, rest = rest[1:], ""
			} else {
				term, rest = rest[1:end+1], rest[end+2:]
			}
		} else {
			end := strings.IndexFunc(rest, unicode.IsSpace)
			if end < 0 {
				end = len(rest)
			}
			term, rest = rest[:end], rest[end:]
		}
		if err := add(term); err != nil {
			return nil, err
		}
	}
	if len(terms) == 0 || len(terms) > maxMemoryQueryTerms {
		return nil, fmt.Errorf("%w: query must have 1 to %d terms", ErrInvalidMemoryRequest, maxMemoryQueryTerms)
	}
	return terms, nil
}

// matchMemory reports whether text contains every term, ignoring case, with a
// snippet around the first term's first match and the count of all matches.
func matchMemory(text string, terms []string) (string, int, bool) {
	lowered := strings.ToLower(text)
	matches := 0
	for _, term := range terms {
		count := strings.Count(lowered, term)
		if count == 0 {
			return "", 0, false
		}
		matches += count
	}
	matches = min(matches, maxMemoryMatches)
	at := originalOffset(text, strings.Index(lowered, terms[0]))
	return memorySnippet(text, at), matches, true
}

// originalOffset maps a byte offset in strings.ToLower(text) back to text.
func originalOffset(text string, lowered int) int {
	if lowered <= 0 {
		return 0
	}
	position := 0
	for index, r := range text {
		if position >= lowered {
			return index
		}
		position += utf8.RuneLen(unicode.ToLower(r))
	}
	return len(text)
}

// memorySnippet returns at most maxMemorySnippetBytes of text around at,
// including the ellipses that mark text cut on either side.
func memorySnippet(text string, at int) string {
	if len(text) <= maxMemorySnippetBytes {
		return strings.Join(strings.Fields(text), " ")
	}
	const marker = len("…")
	start := max(0, at-memorySnippetLead)
	for start > 0 && !utf8.RuneStart(text[start]) {
		start--
	}
	end := min(len(text), start+maxMemorySnippetBytes-2*marker)
	for end < len(text) && end > start && !utf8.RuneStart(text[end]) {
		end--
	}
	snippet := strings.Join(strings.Fields(text[start:end]), " ")
	if start > 0 {
		snippet = "…" + snippet
	}
	if end < len(text) {
		snippet += "…"
	}
	return snippet
}

func (rt *sdkRuntime) readMemory(ctx context.Context, request MemoryRead) (MemoryWindow, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if request.Ref.Sequence == 0 {
		return MemoryWindow{}, fmt.Errorf("%w: a sequence is required", ErrInvalidMemoryRequest)
	}
	if len(request.Ref.MessageID) > maxMemoryMessageIDBytes {
		return MemoryWindow{}, fmt.Errorf("%w: message id is too long", ErrInvalidMemoryRequest)
	}
	if request.Before < 0 || request.Before > maxMemoryReadSpan || request.After < 0 || request.After > maxMemoryReadSpan {
		return MemoryWindow{}, fmt.Errorf("%w: before and after must be between 0 and %d", ErrInvalidMemoryRequest, maxMemoryReadSpan)
	}
	if request.Offset < 0 || request.Offset > 0 && (request.Before != 0 || request.After != 0) {
		return MemoryWindow{}, fmt.Errorf("%w: offset reads one message, with before and after zero", ErrInvalidMemoryRequest)
	}
	view, err := rt.memoryView()
	if err != nil {
		return MemoryWindow{}, err
	}
	anchor, err := ReadHistory(ctx, rt.store, rt.conversation, HistoryQuery{After: request.Ref.Sequence - 1, Limit: 1})
	if err != nil {
		return MemoryWindow{}, err
	}
	if len(anchor.Messages) != 1 || anchor.Messages[0].Sequence != request.Ref.Sequence ||
		request.Ref.MessageID != "" && anchor.Messages[0].ID != request.Ref.MessageID {
		return MemoryWindow{}, fmt.Errorf("%w: no message %d%s in this conversation", ErrMemoryNotFound, request.Ref.Sequence, memoryIDSuffix(request.Ref.MessageID))
	}
	var envelopes []MessageEnvelope
	if request.Before > 0 {
		before, err := ReadHistory(ctx, rt.store, rt.conversation, HistoryQuery{Before: request.Ref.Sequence, Limit: request.Before, Descending: true})
		if err != nil {
			return MemoryWindow{}, err
		}
		for index := len(before.Messages) - 1; index >= 0; index-- {
			envelopes = append(envelopes, before.Messages[index])
		}
	}
	envelopes = append(envelopes, anchor.Messages[0])
	if request.After > 0 {
		after, err := ReadHistory(ctx, rt.store, rt.conversation, HistoryQuery{After: request.Ref.Sequence, Limit: request.After})
		if err != nil {
			return MemoryWindow{}, err
		}
		envelopes = append(envelopes, after.Messages...)
	}
	for _, envelope := range envelopes {
		view.noteResult(envelope.Message)
	}
	for _, envelope := range envelopes {
		if err := view.resolveCalls(ctx, rt, envelope); err != nil {
			return MemoryWindow{}, err
		}
	}

	// The message read gets up to 16 KiB; its neighbors share what remains of
	// the window's 24 KiB, at most 4 KiB each.
	messages := make([]remembered, len(envelopes))
	target := -1
	for index, envelope := range envelopes {
		messages[index] = view.remember(envelope.Message)
		if envelope.Sequence == request.Ref.Sequence {
			target = index
		}
	}
	if target < 0 {
		return MemoryWindow{}, fmt.Errorf("%w: no message %d in this conversation", ErrMemoryNotFound, request.Ref.Sequence)
	}
	entries := make([]MemoryEntry, len(envelopes))
	if err := cutMemoryEntry(&entries[target], envelopes[target], messages[target], request.Offset, maxMemoryChunkBytes); err != nil {
		return MemoryWindow{}, err
	}
	if neighbors := len(envelopes) - 1; neighbors > 0 {
		share := min(maxMemoryEntryBytes, (maxMemoryReadBytes-len(entries[target].Text))/neighbors)
		for index := range envelopes {
			if index == target {
				continue
			}
			if err := cutMemoryEntry(&entries[index], envelopes[index], messages[index], 0, share); err != nil {
				return MemoryWindow{}, err
			}
		}
	}
	return MemoryWindow{Entries: entries}, nil
}

// cutMemoryEntry fills entry with at most budget bytes of message's text from
// start, which must fall on a character boundary.
func cutMemoryEntry(entry *MemoryEntry, envelope MessageEnvelope, message remembered, start, budget int) error {
	*entry = MemoryEntry{
		Ref:    MemoryRef{Sequence: envelope.Sequence, MessageID: envelope.ID},
		TurnID: envelope.TurnID, Role: message.role, ToolName: message.toolName,
		IsError: message.isError, CreatedAt: envelope.CreatedAt, Omitted: message.omitted,
	}
	if message.omitted {
		if start > 0 {
			return fmt.Errorf("%w: message %d is left out of memory", ErrInvalidMemoryRequest, envelope.Sequence)
		}
		return nil
	}
	text := message.text
	if start > len(text) {
		return fmt.Errorf("%w: offset %d is past the end of message %d", ErrInvalidMemoryRequest, start, envelope.Sequence)
	}
	if start < len(text) && !utf8.RuneStart(text[start]) {
		return fmt.Errorf("%w: offset %d is inside a character of message %d", ErrInvalidMemoryRequest, start, envelope.Sequence)
	}
	end := min(len(text), start+budget)
	for end < len(text) && end > start && !utf8.RuneStart(text[end]) {
		end--
	}
	entry.Text = text[start:end]
	if end < len(text) {
		entry.NextOffset = end
	}
	return nil
}

func memoryIDSuffix(id MessageID) string {
	if id == "" {
		return ""
	}
	return " (" + string(id) + ")"
}
