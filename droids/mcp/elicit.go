package mcp

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	"github.com/google/jsonschema-go/jsonschema"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

// elicit.go answers a server's form elicitations by asking the person who
// owns the tool call that caused them, through the manager's Asker.

const (
	// maxElicitationAttempts bounds how often one elicitation is asked again
	// after an answer that doesn't fit its schema.
	maxElicitationAttempts = 3

	maxTitleBytes  = 512
	maxDetailBytes = 8 << 10
	maxIDBytes     = 128
	maxOptions     = 64
	maxFields      = 32
	maxValueBytes  = 16 << 10
)

// trackCall registers a remote tool call as in flight until the returned
// function is called. That function returns the notes the call's result
// ends with; once it has, no note is added to the call. Calling it again
// returns them again.
func (ns *namespace) trackCall(ctx context.Context) func() []string {
	c, _ := callerIn(ctx)
	ns.mu.Lock()
	id := ns.nextCall
	ns.nextCall++
	if ns.calls == nil {
		ns.calls = make(map[uint64]caller)
	}
	ns.calls[id] = c
	ns.mu.Unlock()
	return func() []string {
		ns.mu.Lock()
		defer ns.mu.Unlock()
		delete(ns.calls, id)
		return c.notes.list()
	}
}

// noteUnasked ends the result of each call in calls still in flight with
// note. Holding ns.mu while adding keeps a call from finishing in between,
// so a note reaches the result of every call that is still a candidate.
func (ns *namespace) noteUnasked(calls []caller, note string) {
	ns.mu.Lock()
	defer ns.mu.Unlock()
	for _, c := range calls {
		for _, inFlight := range ns.calls {
			if inFlight.notes == c.notes && c.notes != nil {
				c.notes.add(note)
				break
			}
		}
	}
}

// elicitingCalls returns the tool calls an elicitation may belong to. At
// protocol 2026-07-28 an elicitation is part of its call's own request, so
// ctx carries the call. Older servers send it as a request of their own,
// which may belong to any of the namespace's calls in flight.
func (ns *namespace) elicitingCalls(ctx context.Context) []caller {
	if c, ok := callerIn(ctx); ok {
		return []caller{c}
	}
	ns.mu.Lock()
	defer ns.mu.Unlock()
	calls := make([]caller, 0, len(ns.calls))
	for _, c := range ns.calls {
		calls = append(calls, c)
	}
	return calls
}

// elicit answers one elicitation by asking the user of the call it belongs
// to. It cancels what it cannot ask, and says so in the result of each call
// the request may belong to: a request no single call in flight can be
// matched to, one whose call can't ask its user, a mode other than form, or
// a form the person's questions cannot hold. A request that comes while no
// call is in flight belongs to no result, so nothing shows it.
func (ns *namespace) elicit(ctx context.Context, request *sdkmcp.ElicitRequest) (*sdkmcp.ElicitResult, error) {
	cancelled := &sdkmcp.ElicitResult{Action: "cancel"}
	calls := ns.elicitingCalls(ctx)
	note := func(format string) { ns.noteUnasked(calls, fmt.Sprintf(format, ns.config.Name)) }
	switch {
	case len(calls) == 0:
		return cancelled, nil
	case len(calls) > 1:
		note("The %s MCP server asked a question while several of its tools were running. It couldn't be matched to this call, so it was cancelled.")
		return cancelled, nil
	}
	c := calls[0]
	if !c.canAsk() {
		note("The %s MCP server asked a question that can't be answered here, so it was cancelled.")
		return cancelled, nil
	}
	if request == nil || request.Params == nil {
		return cancelled, nil
	}
	if mode := request.Params.Mode; mode != "" && mode != "form" {
		note("The %s MCP server asked a question in a form that can't be shown, so it was cancelled.")
		return cancelled, nil
	}
	form, err := parseElicitation(ns.config.Name, request.Params)
	if err != nil {
		note("The %s MCP server asked a question in a form that can't be shown, so it was cancelled.")
		return cancelled, nil
	}

	// The call's question ends when the call does, even when the request
	// that asked it came on its own.
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		select {
		case <-c.done:
			cancel()
		case <-ctx.Done():
		}
	}()

	question := form.question("")
	for range maxElicitationAttempts {
		settlement, err := c.ask(ctx, question)
		if err != nil {
			if ctxErr := ctx.Err(); ctxErr != nil {
				return nil, ctxErr
			}
			// The asker refuses a question it can't show; a call that
			// returned meanwhile has no result left to note it in.
			if !errors.Is(err, ErrNoAsker) {
				note("The %s MCP server asked a question in a form that can't be shown, so it was cancelled.")
			}
			return cancelled, nil
		}
		switch settlement.Status {
		case droids.InteractionAnswered:
			content, accepted, err := form.content(settlement.Answer)
			if err != nil {
				question = form.question(err.Error())
				continue
			}
			if !accepted {
				return &sdkmcp.ElicitResult{Action: "decline"}, nil
			}
			return &sdkmcp.ElicitResult{Action: "accept", Content: content}, nil
		case droids.InteractionDeclined:
			return &sdkmcp.ElicitResult{Action: "decline"}, nil
		default:
			return cancelled, nil
		}
	}
	return cancelled, nil
}

type fieldKind int

const (
	fieldText fieldKind = iota
	fieldNumber
	fieldInteger
	fieldBoolean
	fieldSelect
	fieldMultiselect
)

// elicitField is one property of a requested form.
type elicitField struct {
	name     string
	label    string
	detail   string
	kind     fieldKind
	required bool
	options  []droids.Option
	// initial is a text field's default.
	initial string
	// defaultBool is a boolean field's default.
	defaultBool *bool
}

// elicitForm is a requested form and how to ask for it.
type elicitForm struct {
	server  string
	message string
	fields  []elicitField
	schema  *jsonschema.Resolved
}

// parseElicitation reads a form elicitation's schema. It fails for a schema
// whose fields the person's questions cannot hold.
func parseElicitation(server string, params *sdkmcp.ElicitParams) (*elicitForm, error) {
	form := &elicitForm{server: server, message: params.Message}
	if params.RequestedSchema == nil {
		return form, nil
	}
	raw, err := json.Marshal(params.RequestedSchema)
	if err != nil {
		return nil, err
	}
	var schema jsonschema.Schema
	if err := json.Unmarshal(raw, &schema); err != nil {
		return nil, err
	}
	if form.schema, err = schema.Resolve(nil); err != nil {
		return nil, err
	}
	names, err := propertyOrder(raw)
	if err != nil {
		return nil, err
	}
	if len(names) > maxFields {
		return nil, fmt.Errorf("the form has more than %d fields", maxFields)
	}
	required := make(map[string]bool, len(schema.Required))
	for _, name := range schema.Required {
		required[name] = true
	}
	for _, name := range names {
		property := schema.Properties[name]
		if property == nil {
			continue
		}
		field, err := parseField(name, property)
		if err != nil {
			return nil, err
		}
		field.required = required[name]
		form.fields = append(form.fields, field)
	}
	return form, nil
}

// propertyOrder returns the names of a schema's properties in the order
// they are encoded. go-sdk decodes a server's schema into a map, which
// encodes its properties sorted by name, so fields are asked in name order;
// a schema given as raw JSON keeps the order it was written in.
func propertyOrder(raw []byte) ([]string, error) {
	var object struct {
		Properties json.RawMessage `json:"properties"`
	}
	if err := json.Unmarshal(raw, &object); err != nil {
		return nil, err
	}
	if len(object.Properties) == 0 || string(object.Properties) == "null" {
		return nil, nil
	}
	decoder := json.NewDecoder(bytes.NewReader(object.Properties))
	if token, err := decoder.Token(); err != nil || token != json.Delim('{') {
		return nil, errors.New("properties is not an object")
	}
	var names []string
	for decoder.More() {
		token, err := decoder.Token()
		if err != nil {
			return nil, err
		}
		name, _ := token.(string)
		var skipped json.RawMessage
		if err := decoder.Decode(&skipped); err != nil {
			return nil, err
		}
		names = append(names, name)
	}
	return names, nil
}

func parseField(name string, property *jsonschema.Schema) (elicitField, error) {
	if !validID(name) {
		return elicitField{}, fmt.Errorf("field name %q can't be shown", name)
	}
	field := elicitField{name: name, label: property.Title}
	if strings.TrimSpace(field.label) == "" {
		field.label = name
	}
	var hints []string
	if property.Description != "" {
		hints = append(hints, property.Description)
	}
	switch property.Type {
	case "boolean":
		field.kind = fieldBoolean
		if value, ok := defaultOf(property).(bool); ok {
			field.defaultBool = &value
		}
	case "number", "integer":
		field.kind = fieldNumber
		hint := "A number"
		if property.Type == "integer" {
			field.kind, hint = fieldInteger, "A whole number"
		}
		switch {
		case property.Minimum != nil && property.Maximum != nil:
			hint += fmt.Sprintf(" from %s to %s", formatNumber(*property.Minimum), formatNumber(*property.Maximum))
		case property.Minimum != nil:
			hint += " of at least " + formatNumber(*property.Minimum)
		case property.Maximum != nil:
			hint += " of at most " + formatNumber(*property.Maximum)
		}
		hints = append(hints, hint+".")
		if value, ok := defaultOf(property).(float64); ok {
			field.initial = formatNumber(value)
		}
	case "array":
		if property.Items == nil {
			return elicitField{}, fmt.Errorf("field %q lists no items", name)
		}
		options, err := enumOptions(property.Items.Enum, nil, property.Items.AnyOf)
		if err != nil {
			return elicitField{}, fmt.Errorf("field %q: %w", name, err)
		}
		field.kind, field.options = fieldMultiselect, options
	case "string", "":
		var titles []any
		if names, ok := property.Extra["enumNames"].([]any); ok {
			titles = names
		}
		if len(property.Enum) > 0 || len(property.OneOf) > 0 {
			options, err := enumOptions(property.Enum, titles, property.OneOf)
			if err != nil {
				return elicitField{}, fmt.Errorf("field %q: %w", name, err)
			}
			field.kind, field.options = fieldSelect, options
			break
		}
		if property.Type == "" {
			return elicitField{}, fmt.Errorf("field %q has no type", name)
		}
		field.kind = fieldText
		switch property.Format {
		case "email":
			hints = append(hints, "An email address.")
		case "uri":
			hints = append(hints, "A URI.")
		case "date":
			hints = append(hints, "A date, as YYYY-MM-DD.")
		case "date-time":
			hints = append(hints, "A date and time, as YYYY-MM-DDTHH:MM:SSZ.")
		}
		if value, ok := defaultOf(property).(string); ok {
			field.initial = value
		}
	default:
		return elicitField{}, fmt.Errorf("field %q has unsupported type %q", name, property.Type)
	}
	if value := defaultOf(property); value != nil && field.kind != fieldText && field.kind != fieldNumber && field.kind != fieldInteger {
		if encoded, err := json.Marshal(value); err == nil {
			hints = append(hints, "Default: "+string(encoded)+".")
		}
	}
	field.detail = strings.Join(hints, "\n")
	return field, nil
}

func defaultOf(property *jsonschema.Schema) any {
	if len(property.Default) == 0 {
		return nil
	}
	var value any
	if json.Unmarshal(property.Default, &value) != nil {
		return nil
	}
	return value
}

func formatNumber(value float64) string {
	return strconv.FormatFloat(value, 'f', -1, 64)
}

// enumOptions builds options from an enum with optional titles, or from
// titled const entries.
func enumOptions(values []any, titles []any, entries []*jsonschema.Schema) ([]droids.Option, error) {
	type choice struct{ value, title string }
	var choices []choice
	for index, value := range values {
		text, ok := value.(string)
		if !ok {
			return nil, errors.New("enum values must be strings")
		}
		title := text
		if index < len(titles) {
			if named, ok := titles[index].(string); ok && strings.TrimSpace(named) != "" {
				title = named
			}
		}
		choices = append(choices, choice{text, title})
	}
	for _, entry := range entries {
		if entry == nil || entry.Const == nil {
			return nil, errors.New("choices must be constants")
		}
		text, ok := (*entry.Const).(string)
		if !ok {
			return nil, errors.New("choices must be strings")
		}
		title := entry.Title
		if strings.TrimSpace(title) == "" {
			title = text
		}
		choices = append(choices, choice{text, title})
	}
	if len(choices) == 0 || len(choices) > maxOptions {
		return nil, fmt.Errorf("a choice needs between 1 and %d options", maxOptions)
	}
	options := make([]droids.Option, 0, len(choices))
	for _, choice := range choices {
		if strings.TrimSpace(choice.value) == "" || len(choice.value) > maxValueBytes || !utf8.ValidString(choice.value) {
			return nil, errors.New("a choice's value can't be shown")
		}
		options = append(options, droids.Option{
			ID: newOptionID(), Label: clean(choice.title, maxTitleBytes), Value: choice.value,
		})
	}
	return options, nil
}

// newOptionID names a choice the way droids' own questions name theirs,
// which applications may require.
func newOptionID() string {
	var random [16]byte
	_, _ = rand.Read(random[:])
	return "option_" + hex.EncodeToString(random[:])
}

// question is how the form is asked: one confirm, input or select question
// for a form of one boolean, text, number or choice, and guided questions
// otherwise. problem, when set, says why the previous answer didn't fit.
func (f *elicitForm) question(problem string) droids.Question {
	detail := f.message
	if problem != "" {
		detail = "Your answer didn't fit: " + problem + "\n\n" + detail
	}
	question := droids.Question{
		Title:  clean("The "+f.server+" MCP server asks", maxTitleBytes),
		Detail: clean(detail, maxDetailBytes),
	}
	if len(f.fields) == 0 {
		question.Kind = droids.QuestionConfirm
		return question
	}
	if len(f.fields) == 1 && f.fields[0].kind != fieldMultiselect {
		field := f.fields[0]
		about := field.detail
		if field.label != field.name {
			about = strings.TrimSpace(field.label + "\n" + about)
		}
		if about != "" {
			question.Detail = clean(strings.TrimSpace(detail+"\n\n"+about), maxDetailBytes)
		}
		switch field.kind {
		case fieldBoolean:
			question.Kind, question.Default = droids.QuestionConfirm, field.defaultBool
		case fieldSelect:
			question.Kind, question.Options = droids.QuestionSelect, field.options
		default:
			question.Kind, question.InitialValue = droids.QuestionInput, clean(field.initial, maxValueBytes)
		}
		return question
	}
	question.Kind = droids.QuestionGuided
	for _, field := range f.fields {
		guided := droids.GuidedQuestion{
			ID: field.name, Prompt: clean(field.label, maxTitleBytes), Detail: clean(field.detail, maxDetailBytes),
			Required: field.required, Options: field.options,
		}
		switch field.kind {
		case fieldBoolean:
			guided.Kind = droids.GuidedBoolean
		case fieldSelect:
			guided.Kind = droids.GuidedSelect
		case fieldMultiselect:
			guided.Kind = droids.GuidedMultiselect
		default:
			guided.Kind = droids.GuidedText
		}
		question.Questions = append(question.Questions, guided)
	}
	return question
}

// content turns an answer to the form's question into the form's content.
// accepted is false when the person answered no to a form with no fields.
// It fails when the answer doesn't fit the schema, saying why.
func (f *elicitForm) content(answer droids.Answer) (content map[string]any, accepted bool, err error) {
	content = map[string]any{}
	switch {
	case len(f.fields) == 0:
		if answer.Confirmed == nil || !*answer.Confirmed {
			return nil, false, nil
		}
		return nil, true, nil
	case len(f.fields) == 1 && f.fields[0].kind != fieldMultiselect:
		field := f.fields[0]
		switch field.kind {
		case fieldBoolean:
			if answer.Confirmed == nil {
				return nil, false, errors.New("answer yes or no")
			}
			content[field.name] = *answer.Confirmed
		case fieldSelect:
			value, ok := optionValue(field.options, answer.OptionID)
			if !ok {
				return nil, false, errors.New("choose one of the options")
			}
			content[field.name] = value
		default:
			if answer.Value == nil {
				return nil, false, errors.New("answer with text")
			}
			if err := setText(content, field, *answer.Value); err != nil {
				return nil, false, err
			}
		}
	default:
		for _, field := range f.fields {
			response, answered := answer.Answers[field.name]
			if !answered || response.Skipped {
				continue
			}
			switch field.kind {
			case fieldBoolean:
				if response.Boolean != nil {
					content[field.name] = *response.Boolean
				}
			case fieldSelect:
				if len(response.OptionIDs) == 1 {
					if value, ok := optionValue(field.options, response.OptionIDs[0]); ok {
						content[field.name] = value
					}
				}
			case fieldMultiselect:
				values := make([]any, 0, len(response.OptionIDs))
				for _, id := range response.OptionIDs {
					if value, ok := optionValue(field.options, id); ok {
						values = append(values, value)
					}
				}
				content[field.name] = values
			default:
				if response.Text != nil {
					if err := setText(content, field, *response.Text); err != nil {
						return nil, false, err
					}
				}
			}
		}
	}
	if f.schema != nil {
		if err := f.schema.Validate(content); err != nil {
			return nil, false, err
		}
	}
	return content, true, nil
}

// setText sets a text, number, or whole-number field from text. Empty text
// leaves an optional field out.
func setText(content map[string]any, field elicitField, text string) error {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" && !field.required {
		return nil
	}
	switch field.kind {
	case fieldNumber:
		value, err := strconv.ParseFloat(trimmed, 64)
		if err != nil || math.IsNaN(value) || math.IsInf(value, 0) {
			return fmt.Errorf("%s must be a number", field.label)
		}
		content[field.name] = value
	case fieldInteger:
		value, err := strconv.ParseInt(trimmed, 10, 64)
		if err != nil {
			return fmt.Errorf("%s must be a whole number", field.label)
		}
		content[field.name] = value
	default:
		content[field.name] = text
	}
	return nil
}

func optionValue(options []droids.Option, id string) (string, bool) {
	for _, option := range options {
		if option.ID == id {
			return option.Value, true
		}
	}
	return "", false
}

func validID(value string) bool {
	if strings.TrimSpace(value) == "" || len(value) > maxIDBytes || !utf8.ValidString(value) {
		return false
	}
	return strings.IndexFunc(value, unicode.IsControl) < 0
}

// clean makes server text presentable in a question: control characters
// other than newlines and tabs become spaces, and text longer than maximum
// bytes is cut at a character boundary.
func clean(text string, maximum int) string {
	text = strings.ToValidUTF8(text, "\uFFFD")
	text = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) && r != '\n' && r != '\t' {
			return ' '
		}
		return r
	}, text)
	if len(text) <= maximum {
		return text
	}
	const ellipsis = "…"
	cut := maximum - len(ellipsis)
	for cut > 0 && !utf8.RuneStart(text[cut]) {
		cut--
	}
	return text[:cut] + ellipsis
}
