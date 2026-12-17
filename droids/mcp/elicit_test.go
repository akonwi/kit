package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

func parseTestForm(t *testing.T, schema string) *elicitForm {
	t.Helper()
	form, err := parseElicitation("docs", &sdkmcp.ElicitParams{Message: "Book a table.", RequestedSchema: json.RawMessage(schema)})
	if err != nil {
		t.Fatal(err)
	}
	return form
}

func TestElicitationFormsAreAskedAsQuestions(t *testing.T) {
	yes := true
	title := "The docs MCP server asks"
	for _, test := range []struct {
		name, schema string
		want         droids.Question
	}{{
		name:   "no fields",
		schema: `{"type":"object"}`,
		want:   droids.Question{Kind: droids.QuestionConfirm, Title: title, Detail: "Book a table."},
	}, {
		name:   "one boolean",
		schema: `{"type":"object","properties":{"outside":{"type":"boolean","default":true}}}`,
		want:   droids.Question{Kind: droids.QuestionConfirm, Title: title, Detail: "Book a table.\n\nDefault: true.", Default: &yes},
	}, {
		name:   "one text",
		schema: `{"type":"object","properties":{"name":{"type":"string","title":"Name","description":"Who the table is for.","default":"Ada"}}}`,
		want:   droids.Question{Kind: droids.QuestionInput, Title: title, Detail: "Book a table.\n\nName\nWho the table is for.", InitialValue: "Ada"},
	}, {
		name:   "one whole number",
		schema: `{"type":"object","properties":{"seats":{"type":"integer","minimum":1,"maximum":8}},"required":["seats"]}`,
		want:   droids.Question{Kind: droids.QuestionInput, Title: title, Detail: "Book a table.\n\nA whole number from 1 to 8."},
	}, {
		name:   "one choice with enum names",
		schema: `{"type":"object","properties":{"time":{"type":"string","enum":["18","20"],"enumNames":["6 pm","8 pm"]}}}`,
		want: droids.Question{Kind: droids.QuestionSelect, Title: title, Detail: "Book a table.", Options: []droids.Option{
			{ID: "1", Label: "6 pm", Value: "18"}, {ID: "2", Label: "8 pm", Value: "20"},
		}},
	}, {
		name: "several fields in the order written",
		schema: `{"type":"object","required":["seats","time"],"properties":{
			"seats":{"type":"number","title":"Seats"},
			"time":{"type":"string","title":"Time","oneOf":[{"const":"18","title":"6 pm"},{"const":"20","title":"8 pm"}]},
			"diet":{"type":"array","title":"Diet","items":{"anyOf":[{"const":"vegan","title":"Vegan"},{"const":"gf","title":"Gluten free"}]}},
			"outside":{"type":"boolean"},
			"note":{"type":"string","format":"email"}}}`,
		want: droids.Question{Kind: droids.QuestionGuided, Title: title, Detail: "Book a table.", Questions: []droids.GuidedQuestion{
			{ID: "seats", Prompt: "Seats", Detail: "A number.", Kind: droids.GuidedText, Required: true},
			{ID: "time", Prompt: "Time", Kind: droids.GuidedSelect, Required: true, Options: []droids.Option{
				{ID: "1", Label: "6 pm", Value: "18"}, {ID: "2", Label: "8 pm", Value: "20"},
			}},
			{ID: "diet", Prompt: "Diet", Kind: droids.GuidedMultiselect, Options: []droids.Option{
				{ID: "1", Label: "Vegan", Value: "vegan"}, {ID: "2", Label: "Gluten free", Value: "gf"},
			}},
			{ID: "outside", Prompt: "outside", Kind: droids.GuidedBoolean},
			{ID: "note", Prompt: "note", Detail: "An email address.", Kind: droids.GuidedText},
		}},
	}} {
		t.Run(test.name, func(t *testing.T) {
			if got := numberOptions(t, parseTestForm(t, test.schema).question("")); !reflect.DeepEqual(got, test.want) {
				t.Fatalf("question = %#v\nwant %#v", got, test.want)
			}
		})
	}
}

var optionIDPattern = regexp.MustCompile(`^option_[0-9a-f]{32}$`)

// numberOptions checks that question's options have droids option IDs and
// replaces them with their position, from 1, so tests can spell them.
func numberOptions(t *testing.T, question droids.Question) droids.Question {
	t.Helper()
	number := func(options []droids.Option) []droids.Option {
		if options == nil {
			return nil
		}
		numbered := slices.Clone(options)
		for index := range numbered {
			if !optionIDPattern.MatchString(numbered[index].ID) {
				t.Fatalf("option ID %q isn't a droids option ID", numbered[index].ID)
			}
			numbered[index].ID = strconv.Itoa(index + 1)
		}
		return numbered
	}
	question.Options = number(question.Options)
	if question.Questions != nil {
		question.Questions = slices.Clone(question.Questions)
		for index := range question.Questions {
			question.Questions[index].Options = number(question.Questions[index].Options)
		}
	}
	return question
}

// chooseByNumber replaces the positions, from 1, an answer names options by
// with the IDs of those options in question.
func chooseByNumber(question droids.Question, answer droids.Answer) droids.Answer {
	id := func(options []droids.Option, number string) string {
		index, err := strconv.Atoi(number)
		if err != nil || index < 1 || index > len(options) {
			return number
		}
		return options[index-1].ID
	}
	if answer.OptionID != "" {
		answer.OptionID = id(question.Options, answer.OptionID)
	}
	if answer.Answers != nil {
		answers := make(map[string]droids.GuidedAnswer, len(answer.Answers))
		for name, guided := range answer.Answers {
			for _, field := range question.Questions {
				if field.ID == name && guided.OptionIDs != nil {
					ids := make([]string, len(guided.OptionIDs))
					for index, number := range guided.OptionIDs {
						ids[index] = id(field.Options, number)
					}
					guided.OptionIDs = ids
				}
			}
			answers[name] = guided
		}
		answer.Answers = answers
	}
	return answer
}

func TestElicitationAnswersBecomeContent(t *testing.T) {
	text := func(value string) *string { return &value }
	boolean := func(value bool) *bool { return &value }
	guided := `{"type":"object","required":["seats"],"properties":{
		"seats":{"type":"integer","minimum":1},
		"time":{"type":"string","enum":["18","20"]},
		"diet":{"type":"array","items":{"type":"string","enum":["vegan","gf"]}},
		"outside":{"type":"boolean"},
		"note":{"type":"string"}}}`
	for _, test := range []struct {
		name, schema string
		answer       droids.Answer
		content      map[string]any
		accepted     bool
		err          string
	}{
		{name: "no fields, yes", schema: `{"type":"object"}`, answer: droids.Answer{Confirmed: boolean(true)}, accepted: true},
		{name: "no fields, no", schema: `{"type":"object"}`, answer: droids.Answer{Confirmed: boolean(false)}},
		{name: "boolean", schema: `{"type":"object","properties":{"outside":{"type":"boolean"}}}`, answer: droids.Answer{Confirmed: boolean(false)}, content: map[string]any{"outside": false}, accepted: true},
		{name: "choice", schema: `{"type":"object","properties":{"time":{"type":"string","enum":["18","20"]}}}`, answer: droids.Answer{OptionID: "2"}, content: map[string]any{"time": "20"}, accepted: true},
		{name: "optional text left empty", schema: `{"type":"object","properties":{"note":{"type":"string"}}}`, answer: droids.Answer{Value: text(" ")}, content: map[string]any{}, accepted: true},
		{name: "whole number", schema: `{"type":"object","properties":{"seats":{"type":"integer"}}}`, answer: droids.Answer{Value: text(" 4 ")}, content: map[string]any{"seats": int64(4)}, accepted: true},
		{name: "not a number", schema: `{"type":"object","properties":{"seats":{"type":"integer","title":"Seats"}}}`, answer: droids.Answer{Value: text("four")}, err: "Seats must be a whole number"},
		{name: "not a finite number", schema: `{"type":"object","properties":{"ratio":{"type":"number"}}}`, answer: droids.Answer{Value: text("NaN")}, err: "ratio must be a number"},
		{name: "infinite", schema: `{"type":"object","properties":{"ratio":{"type":"number"}}}`, answer: droids.Answer{Value: text("-Inf")}, err: "ratio must be a number"},
		{name: "outside the schema", schema: `{"type":"object","properties":{"seats":{"type":"integer","maximum":8}}}`, answer: droids.Answer{Value: text("9")}, err: "maximum"},
		{name: "guided", schema: guided, answer: droids.Answer{Answers: map[string]droids.GuidedAnswer{
			"seats":   {Text: text("2")},
			"time":    {OptionIDs: []string{"1"}},
			"diet":    {OptionIDs: []string{"2", "1"}},
			"outside": {Boolean: boolean(true)},
			"note":    {Skipped: true},
		}}, content: map[string]any{"seats": int64(2), "time": "18", "diet": []any{"gf", "vegan"}, "outside": true}, accepted: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			form := parseTestForm(t, test.schema)
			content, accepted, err := form.content(chooseByNumber(form.question(""), test.answer))
			if test.err != "" {
				if err == nil || !strings.Contains(err.Error(), test.err) {
					t.Fatalf("error = %v, want %q", err, test.err)
				}
				return
			}
			if err != nil || accepted != test.accepted || (test.content != nil && !reflect.DeepEqual(content, test.content)) {
				t.Fatalf("content = %#v, accepted %v, %v", content, accepted, err)
			}
		})
	}
}

// elicitingServer serves one tool that asks for a number of seats, the way
// a server at each protocol revision does, and reports what it was answered.
func elicitingServer(capabilities *sync.Map) *sdkmcp.Server {
	server := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "booking", Version: "1"}, nil)
	server.AddReceivingMiddleware(func(next sdkmcp.MethodHandler) sdkmcp.MethodHandler {
		return func(ctx context.Context, method string, request sdkmcp.Request) (sdkmcp.Result, error) {
			switch params := request.GetParams().(type) {
			case *sdkmcp.InitializeParams:
				capabilities.Store("initialize", params.Capabilities)
			case *sdkmcp.CallToolParamsRaw:
				if value, ok := params.GetMeta()[sdkmcp.MetaKeyClientCapabilities]; ok {
					capabilities.Store("tools/call", value)
				}
			}
			return next(ctx, method, request)
		}
	})
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "book"}, func(_ context.Context, request *sdkmcp.CallToolRequest, _ struct{}) (*sdkmcp.CallToolResult, any, error) {
		response, ok := request.Params.InputResponses["seats"].(*sdkmcp.ElicitResult)
		if !ok {
			return &sdkmcp.CallToolResult{InputRequests: sdkmcp.InputRequestMap{"seats": &sdkmcp.ElicitParams{
				Message:         "How many seats?",
				RequestedSchema: json.RawMessage(`{"type":"object","required":["seats"],"properties":{"seats":{"type":"integer","minimum":1}}}`),
			}}}, nil, nil
		}
		content, _ := json.Marshal(response.Content)
		return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: response.Action + " " + string(content)}}}, nil, nil
	})
	return server
}

type testTransport struct {
	name     string
	revision string
	connect  func(t *testing.T, server *sdkmcp.Server) TransportFactory
}

var elicitationTransports = []testTransport{{
	name: "in memory", revision: "2026-07-28",
	connect: inMemoryTransport,
}, {
	name: "stateless HTTP", revision: "2026-07-28",
	connect: func(t *testing.T, server *sdkmcp.Server) TransportFactory {
		return httpTransport(t, server, true)
	},
}, {
	name: "stateful HTTP", revision: "2025-11-25",
	connect: func(t *testing.T, server *sdkmcp.Server) TransportFactory {
		return httpTransport(t, server, false)
	},
}}

// inMemoryTransport serves each connection its factory makes from server
// over an in-process pipe. Callers make the factory before their manager,
// so its cleanup runs after the manager's and closes server sessions only
// once their clients have hung up. That order matters: go-sdk v1.9.0's
// ServerSession.Close waits forever on a subscriptions/listen that arrives
// while it closes (modelcontextprotocol/go-sdk#1568), and the client
// hanging up is what cancels that listen.
func inMemoryTransport(t *testing.T, server *sdkmcp.Server) TransportFactory {
	type connection struct {
		client  *recordingPipe
		session *sdkmcp.ServerSession
	}
	var (
		mu          sync.Mutex
		connections []connection
	)
	t.Cleanup(func() {
		mu.Lock()
		defer mu.Unlock()
		for index, connection := range connections {
			if !connection.client.closed.Load() {
				t.Errorf("MCP client %d was still connected when its server session closed", index)
				_ = connection.client.Close()
			}
			_ = connection.session.Close()
		}
	})
	return func(ctx context.Context) (sdkmcp.Transport, error) {
		clientEnd, serverEnd := net.Pipe()
		session, err := server.Connect(ctx, &sdkmcp.IOTransport{Reader: serverEnd, Writer: serverEnd}, nil)
		if err != nil {
			return nil, err
		}
		client := &recordingPipe{Conn: clientEnd}
		mu.Lock()
		connections = append(connections, connection{client: client, session: session})
		mu.Unlock()
		return &sdkmcp.IOTransport{Reader: client, Writer: client}, nil
	}
}

// recordingPipe is one end of an in-process pipe that records being closed.
type recordingPipe struct {
	net.Conn
	closed atomic.Bool
}

func (p *recordingPipe) Close() error {
	p.closed.Store(true)
	return p.Conn.Close()
}

func httpTransport(t *testing.T, server *sdkmcp.Server, stateless bool) TransportFactory {
	endpoint := httptest.NewServer(sdkmcp.NewStreamableHTTPHandler(func(*http.Request) *sdkmcp.Server { return server }, &sdkmcp.StreamableHTTPOptions{Stateless: stateless}))
	t.Cleanup(endpoint.Close)
	return func(context.Context) (sdkmcp.Transport, error) {
		return &sdkmcp.StreamableClientTransport{Endpoint: endpoint.URL}, nil
	}
}

func callBook(t *testing.T, manager *Manager, call droids.ToolContext) string {
	t.Helper()
	result, err := manager.namespaces[0].execute(manager.callContext(t.Context(), call, nil, nil), namespaceRequest{Action: "call", Tool: "book"})
	if err != nil {
		t.Fatal(err)
	}
	return result.Content[0].(droids.TextContent).Text
}

// A server's elicitation is asked of the user whose call caused it, as a
// question on that call, at either protocol revision.
func TestServersElicitThroughTheCallsUser(t *testing.T) {
	for _, transport := range elicitationTransports {
		t.Run(transport.name, func(t *testing.T) {
			capabilities := &sync.Map{}
			manager, err := NewManager(Server{Name: "booking", Transport: transport.connect(t, elicitingServer(capabilities))})
			if err != nil {
				t.Fatal(err)
			}
			defer manager.Close()
			var asked []droids.ToolContext
			var questions []droids.Question
			answers := []string{"two", "2"}
			manager.SetAsker("conversation_1", func(_ context.Context, call droids.ToolContext, question droids.Question) (droids.Settlement, error) {
				asked, questions = append(asked, call), append(questions, question)
				answer := answers[0]
				answers = answers[1:]
				return answered(answer), nil
			})

			if got := callBook(t, manager, ownerCall); got != `accept {"seats":2}` {
				t.Fatalf("server received %q", got)
			}
			first := droids.Question{Kind: droids.QuestionInput, Title: "The booking MCP server asks", Detail: "How many seats?\n\nA whole number of at least 1."}
			second := first
			second.Detail = "Your answer didn't fit: seats must be a whole number\n\n" + first.Detail
			if !reflect.DeepEqual(asked, []droids.ToolContext{ownerCall, ownerCall}) || !reflect.DeepEqual(questions, []droids.Question{first, second}) {
				t.Fatalf("asked %v:\n%#v", asked, questions)
			}
			// go-sdk always encodes the legacy initialize request's roots
			// field, so older servers see an empty roots capability.
			declared, want := "tools/call", `{"elicitation":{"form":{}}}`
			if transport.revision == "2025-11-25" {
				declared, want = "initialize", `{"roots":{},"elicitation":{"form":{}}}`
			}
			value, _ := capabilities.Load(declared)
			if encoded, _ := json.Marshal(value); string(encoded) != want {
				t.Fatalf("%s declared %s, want %s", declared, encoded, want)
			}
		})
	}
}

func TestElicitationSettlementsBecomeActions(t *testing.T) {
	for _, test := range []struct {
		name       string
		call       droids.ToolContext
		settlement droids.Settlement
		want       []string
	}{
		{"declined", ownerCall, droids.Settlement{Status: droids.InteractionDeclined}, []string{"decline null"}},
		{"cancelled", ownerCall, droids.Settlement{Status: droids.InteractionCancelled}, []string{"cancel null"}},
		{"unavailable", ownerCall, droids.Settlement{Status: droids.InteractionUnavailable}, []string{"cancel null"}},
		// A subagent borrowing the namespace runs in a conversation no user
		// watches. Its result says why the question went unanswered.
		{"another conversation", droids.ToolContext{ConversationID: "subagent_1", TurnID: "turn_1", ToolCallID: "call_1"}, droids.Settlement{}, []string{
			"cancel null", "The booking MCP server asked a question that can't be answered here, so it was cancelled.",
		}},
	} {
		t.Run(test.name, func(t *testing.T) {
			manager, err := NewManager(Server{Name: "booking", Transport: elicitationTransports[0].connect(t, elicitingServer(&sync.Map{}))})
			if err != nil {
				t.Fatal(err)
			}
			defer manager.Close()
			manager.SetAsker("conversation_1", func(context.Context, droids.ToolContext, droids.Question) (droids.Settlement, error) {
				if test.call != ownerCall {
					t.Fatal("asked for another conversation's call")
				}
				return test.settlement, nil
			})
			result, err := manager.namespaces[0].execute(manager.callContext(t.Context(), test.call, nil, nil), namespaceRequest{Action: "call", Tool: "book"})
			if err != nil {
				t.Fatal(err)
			}
			if got := texts(t, result); !reflect.DeepEqual(got, test.want) {
				t.Fatalf("result = %q, want %q", got, test.want)
			}
		})
	}
}

// Without an asker, a connection declares no elicitation, and no roots.
func TestWithoutAnAskerNothingIsDeclared(t *testing.T) {
	capabilities := &sync.Map{}
	server := elicitingServer(capabilities)
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "ping"}, func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, any, error) {
		return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: "pong"}}}, nil, nil
	})
	manager, err := NewManager(Server{Name: "booking", Transport: elicitationTransports[0].connect(t, server)})
	if err != nil {
		t.Fatal(err)
	}
	defer manager.Close()
	if _, err := manager.namespaces[0].execute(manager.callContext(t.Context(), ownerCall, nil, nil), namespaceRequest{Action: "call", Tool: "ping"}); err != nil {
		t.Fatal(err)
	}
	value, _ := capabilities.Load("tools/call")
	if encoded, _ := json.Marshal(value); string(encoded) != `{}` {
		t.Fatalf("declared %s", encoded)
	}
}

// An elicitation a server sends on its own, outside any call's request, may
// belong to any of the namespace's calls in flight.
func TestAnElicitationOutsideACallBelongsToTheCallsInFlight(t *testing.T) {
	manager, err := NewManager(Server{Name: "booking", Transport: func(context.Context) (sdkmcp.Transport, error) { return nil, nil }})
	if err != nil {
		t.Fatal(err)
	}
	manager.SetAsker("conversation_1", func(context.Context, droids.ToolContext, droids.Question) (droids.Settlement, error) {
		return droids.Settlement{}, nil
	})
	ns := manager.namespaces[0]
	attributed := func() []string {
		var got []string
		for _, c := range ns.elicitingCalls(t.Context()) {
			got = append(got, fmt.Sprintf("%s %v", c.call.ConversationID, c.canAsk()))
		}
		slices.Sort(got)
		return got
	}
	if got := attributed(); len(got) != 0 {
		t.Fatalf("no call: %q", got)
	}
	ownerDone := ns.trackCall(manager.callContext(t.Context(), ownerCall, nil, nil))
	if got := attributed(); !reflect.DeepEqual(got, []string{"conversation_1 true"}) {
		t.Fatalf("one owner call: %q", got)
	}
	borrowed := ownerCall
	borrowed.ConversationID = "subagent_1"
	borrowedDone := ns.trackCall(manager.callContext(t.Context(), borrowed, nil, nil))
	if got := attributed(); !reflect.DeepEqual(got, []string{"conversation_1 true", "subagent_1 false"}) {
		t.Fatalf("two calls: %q", got)
	}
	ownerDone()
	if got := attributed(); !reflect.DeepEqual(got, []string{"subagent_1 false"}) {
		t.Fatalf("one borrowed call: %q", got)
	}
	borrowedDone()
}

// A question waiting behind another of its call is not asked once the call
// has returned.
func TestAQueuedQuestionIsNotAskedAfterItsCallReturns(t *testing.T) {
	manager, err := NewManager(Server{Name: "booking", Transport: func(context.Context) (sdkmcp.Transport, error) { return nil, nil }})
	if err != nil {
		t.Fatal(err)
	}
	asking, release := make(chan struct{}), make(chan struct{})
	var asked int
	manager.SetAsker("conversation_1", func(context.Context, droids.ToolContext, droids.Question) (droids.Settlement, error) {
		asked++
		close(asking)
		<-release
		return droids.Settlement{Status: droids.InteractionDeclined}, nil
	})
	done := make(chan struct{})
	c, _ := callerIn(manager.callContext(t.Context(), ownerCall, nil, done))
	question := droids.Question{Kind: droids.QuestionConfirm, Title: "The booking MCP server asks"}
	first := make(chan error, 1)
	go func() {
		_, err := c.ask(t.Context(), question)
		first <- err
	}()
	<-asking
	second := make(chan error, 1)
	go func() {
		_, err := c.ask(t.Context(), question)
		second <- err
	}()
	close(done)
	if err := <-second; !errors.Is(err, ErrNoAsker) {
		t.Fatalf("queued question = %v, want ErrNoAsker", err)
	}
	close(release)
	if err := <-first; err != nil {
		t.Fatalf("first question = %v", err)
	}
	if asked != 1 {
		t.Fatalf("asked %d questions, want one", asked)
	}
}

// holdingServer is elicitingServer with a hold tool, which runs until
// release closes after telling held it started.
func holdingServer(held chan<- struct{}, release <-chan struct{}) *sdkmcp.Server {
	server := elicitingServer(&sync.Map{})
	sdkmcp.AddTool(server, &sdkmcp.Tool{Name: "hold"}, func(context.Context, *sdkmcp.CallToolRequest, struct{}) (*sdkmcp.CallToolResult, any, error) {
		held <- struct{}{}
		<-release
		return &sdkmcp.CallToolResult{Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: "held"}}}, nil, nil
	})
	return server
}

// A call is asked its server's question even when an earlier call, which
// has returned, opened the connection.
func TestAQuestionIsAskedAfterAnotherCallConnected(t *testing.T) {
	for _, transport := range elicitationTransports {
		t.Run(transport.name, func(t *testing.T) {
			manager, err := NewManager(Server{Name: "booking", Transport: transport.connect(t, elicitingServer(&sync.Map{}))})
			if err != nil {
				t.Fatal(err)
			}
			defer manager.Close()
			var asked []droids.ToolContext
			manager.SetAsker("conversation_1", func(_ context.Context, call droids.ToolContext, _ droids.Question) (droids.Settlement, error) {
				asked = append(asked, call)
				return answered("2"), nil
			})
			ns := manager.namespaces[0]
			earlier := ownerCall
			earlier.ToolCallID = "call_earlier"
			earlierDone := make(chan struct{})
			if _, err := ns.execute(manager.callContext(t.Context(), earlier, nil, earlierDone), namespaceRequest{Action: "describe", Tool: "book"}); err != nil {
				t.Fatal(err)
			}
			close(earlierDone)
			done := make(chan struct{})
			defer close(done)
			result, err := ns.execute(manager.callContext(t.Context(), ownerCall, nil, done), namespaceRequest{Action: "call", Tool: "book"})
			if err != nil {
				t.Fatal(err)
			}
			if got := texts(t, result); !reflect.DeepEqual(got, []string{`accept {"seats":2}`}) || !reflect.DeepEqual(asked, []droids.ToolContext{ownerCall}) {
				t.Fatalf("server received %q; asked %v", got, asked)
			}
		})
	}
}

// While the call that opened the connection still runs, another call's
// question is asked of that other call at 2026-07-28, where it comes in the
// call's own request. An older server's question can't be matched to either
// call, so it is cancelled and both results say so.
func TestAQuestionIsNotAskedOfTheCallThatConnected(t *testing.T) {
	for _, transport := range elicitationTransports {
		t.Run(transport.name, func(t *testing.T) {
			held, release := make(chan struct{}, 1), make(chan struct{})
			manager, err := NewManager(Server{Name: "booking", Transport: transport.connect(t, holdingServer(held, release))})
			if err != nil {
				t.Fatal(err)
			}
			defer manager.Close()
			var asked []droids.ToolContext
			manager.SetAsker("conversation_1", func(_ context.Context, call droids.ToolContext, _ droids.Question) (droids.Settlement, error) {
				asked = append(asked, call)
				return answered("2"), nil
			})
			ns := manager.namespaces[0]
			holding := ownerCall
			holding.ToolCallID = "call_holding"
			holdingDone := make(chan struct{})
			holdResult := make(chan droids.ToolResult, 1)
			go func() {
				defer close(holdingDone)
				result, err := ns.execute(manager.callContext(t.Context(), holding, nil, holdingDone), namespaceRequest{Action: "call", Tool: "hold"})
				if err != nil {
					t.Error(err)
				}
				holdResult <- result
			}()
			receive(t, held)
			done := make(chan struct{})
			defer close(done)
			result, err := ns.execute(manager.callContext(t.Context(), ownerCall, nil, done), namespaceRequest{Action: "call", Tool: "book"})
			if err != nil {
				t.Fatal(err)
			}
			close(release)
			heldText := texts(t, receive(t, holdResult))
			note := "The booking MCP server asked a question while several of its tools were running. It couldn't be matched to this call, so it was cancelled."
			wantBook, wantHeld, wantAsked := []string{`accept {"seats":2}`}, []string{"held"}, []droids.ToolContext{ownerCall}
			if transport.revision == "2025-11-25" {
				wantBook, wantHeld, wantAsked = []string{"cancel null", note}, []string{"held", note}, nil
			}
			if got := texts(t, result); !reflect.DeepEqual(got, wantBook) {
				t.Fatalf("book = %q, want %q", got, wantBook)
			}
			if !reflect.DeepEqual(heldText, wantHeld) || !reflect.DeepEqual(asked, wantAsked) {
				t.Fatalf("hold = %q; asked %v", heldText, asked)
			}
		})
	}
}
