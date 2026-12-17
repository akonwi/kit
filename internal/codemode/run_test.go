package codemode

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/akonwi/kit/droids/mcp"
	"modernc.org/quickjs"
)

// fakeRemote serves namespaces from Go functions and records every lookup
// and call.
type fakeRemote struct {
	tools  map[string][]mcp.RemoteTool
	handle func(ctx context.Context, ns, tool string, args map[string]any) (mcp.RemoteResult, error)
	listed []string
	called []string
}

func (f *fakeRemote) Tools(_ context.Context, ns string) ([]mcp.RemoteTool, error) {
	f.listed = append(f.listed, ns)
	tools, ok := f.tools[ns]
	if !ok {
		return nil, fmt.Errorf("droids/mcp: unknown namespace %q", ns)
	}
	return tools, nil
}

func (f *fakeRemote) Call(ctx context.Context, ns, tool string, args map[string]any) (mcp.RemoteResult, error) {
	f.called = append(f.called, ns+"."+tool)
	return f.handle(ctx, ns, tool, args)
}

func structured(value any) mcp.RemoteResult {
	encoded, _ := json.Marshal(value)
	var decoded any
	_ = json.Unmarshal(encoded, &decoded)
	return mcp.RemoteResult{Structured: decoded, Text: string(encoded)}
}

var testNamespaces = []mcp.Namespace{{Name: "storage", Tool: "storage"}, {Name: "team-directory", Tool: "team-directory"}}

// bucketWorld is the ADR's example: two pages of buckets in storage, and
// teams in team-directory.
func bucketWorld() *fakeRemote {
	pages := map[string]any{
		"": map[string]any{"items": []any{
			map[string]any{"name": "logs", "size_bytes": 500, "owner_team_id": "team-001"},
			map[string]any{"name": "media", "size_bytes": 900, "owner_team_id": "team-002"},
			map[string]any{"name": "scratch", "size_bytes": 2000},
		}, "next_cursor": "c2"},
		"c2": map[string]any{"items": []any{
			map[string]any{"name": "archive", "size_bytes": 800, "owner_team_id": "team-001"},
		}},
	}
	teams := map[string]bool{"team-001": true, "team-002": false}
	readOnly := func(names ...string) []mcp.RemoteTool {
		tools := make([]mcp.RemoteTool, 0, len(names))
		for _, name := range names {
			tools = append(tools, mcp.RemoteTool{Name: name, ReadOnly: true})
		}
		return tools
	}
	return &fakeRemote{
		tools: map[string][]mcp.RemoteTool{
			"storage":        append(readOnly("list_buckets", "get_bucket"), mcp.RemoteTool{Name: "delete_bucket"}),
			"team-directory": readOnly("get_team"),
		},
		handle: func(_ context.Context, ns, tool string, args map[string]any) (mcp.RemoteResult, error) {
			switch ns + "." + tool {
			case "storage.list_buckets":
				cursor, _ := args["cursor"].(string)
				return structured(pages[cursor]), nil
			case "storage.get_bucket":
				return mcp.RemoteResult{Text: "no such bucket", IsError: true}, nil
			case "team-directory.get_team":
				id, _ := args["id"].(string)
				return structured(map[string]any{"id": id, "archived": teams[id]}), nil
			}
			return mcp.RemoteResult{}, fmt.Errorf("unexpected call %s.%s", ns, tool)
		},
	}
}

func runFor(t *testing.T, remote *fakeRemote, limits Limits, program string) Result {
	t.Helper()
	result, err := runProgram(t.Context(), program, testNamespaces, remote, limits, newClock(limits.Time), nil)
	if err != nil {
		t.Fatal(err)
	}
	return result
}

const adrExample = `const archived = new Map()
let best = null
let cursor
do {
  const page = await storage.list_buckets({ cursor })
  for (const bucket of page.items) {
    const team = bucket.owner_team_id
    if (!team) continue
    if (!archived.has(team)) {
      archived.set(team, (await mcp["team-directory"].get_team({ id: team })).archived)
    }
    if (archived.get(team) && (!best || bucket.size_bytes > best.size_bytes)) best = bucket
  }
  cursor = page.next_cursor
} while (cursor)
if (!best) throw new Error("no bucket owned by an archived team")
return best.name`

func TestAProgramJoinsNamespacesAndReturnsItsAnswer(t *testing.T) {
	result := runFor(t, bucketWorld(), DefaultLimits(), adrExample)
	want := Result{Text: "archive", Details: Details{
		Outcome: OutcomeAnswered,
		Calls: []Call{
			{Namespace: "storage", Tool: "list_buckets", Args: map[string]any{}, OK: true, Bytes: 188},
			{Namespace: "team-directory", Tool: "get_team", Args: map[string]any{"id": "team-001"}, OK: true, Bytes: 33},
			{Namespace: "team-directory", Tool: "get_team", Args: map[string]any{"id": "team-002"}, OK: true, Bytes: 34},
			{Namespace: "storage", Tool: "list_buckets", Args: map[string]any{"cursor": "c2"}, OK: true, Bytes: 74},
		},
		RemoteBytes: 329,
	}}
	if !reflect.DeepEqual(result, want) {
		t.Fatalf("result = %#v\nwant %#v", result, want)
	}
}

func TestResultsAndAnswers(t *testing.T) {
	remote := bucketWorld()
	remote.tools["notes"] = []mcp.RemoteTool{{Name: "read", ReadOnly: true}}
	remote.handle = func(context.Context, string, string, map[string]any) (mcp.RemoteResult, error) {
		return mcp.RemoteResult{Text: "plain text"}, nil
	}
	for _, test := range []struct{ name, program, want string }{
		{"text result", `return typeof (await mcp.notes.read()) + ": " + (await mcp.notes.read())`, "string: plain text"},
		{"object answer", `return { n: 1, list: [true, null] }`, `{"n":1,"list":[true,null]}`},
		{"number answer", `return 42`, "42"},
		{"methods return promises", `return mcp.notes.read() instanceof Promise`, "true"},
		{"no host functions", `return [typeof __kit_call, typeof __kit_lookup, typeof console, typeof fetch, typeof require, typeof setTimeout].join()`, "undefined,undefined,undefined,undefined,undefined,undefined"},
		{"namespaces are frozen", `"use strict"; try { mcp.storage = 1 } catch (e) { return e.constructor.name }; return "assigned"`, "TypeError"},
		{"namespace objects are not thenables", `return String(await storage === storage)`, "true"},
	} {
		t.Run(test.name, func(t *testing.T) {
			ns := append(testNamespaces, mcp.Namespace{Name: "notes", Tool: "notes"})
			result, err := runProgram(t.Context(), test.program, ns, remote, DefaultLimits(), newClock(time.Minute), nil)
			if err != nil {
				t.Fatal(err)
			}
			if result.Text != test.want || result.Details.Outcome != OutcomeAnswered {
				t.Fatalf("result = %q (%s), want %q", result.Text, result.Details.Outcome, test.want)
			}
		})
	}
}

func TestProgramErrors(t *testing.T) {
	for _, test := range []struct {
		name, program string
		outcome       Outcome
		text          string
		calls         []string
	}{{
		name:    "syntax error",
		program: "const x = 1\nreturn x +",
		outcome: OutcomeSyntaxError,
		text:    "SyntaxError: unexpected token in expression: '}' at program.js: end of program\nNothing ran.",
	}, {
		name:    "syntax error on the first line",
		program: "return )",
		outcome: OutcomeSyntaxError,
		text:    "SyntaxError: unexpected token in expression: ')' at program.js:1:8\nNothing ran.",
	}, {
		name:    "uncaught error with its frames",
		program: "function check(n) {\n  if (n > 2) throw new Error(\"too big: \" + n)\n  return check(n + 1)\n}\nreturn check(0)",
		outcome: OutcomeError,
		text:    "Error: too big: 3\n    at program.js:2:29\n    at program.js:3:3 (repeated 2 more times)\n    at program.js:5:13",
	}, {
		name:    "a thrown value that isn't an Error",
		program: `throw "nope"`,
		outcome: OutcomeError,
		text:    "uncaught nope",
	}, {
		name:    "a failed call rejects with its message",
		program: "await storage.get_bucket({ name: \"x\" })",
		outcome: OutcomeError,
		text:    "Error: no such bucket\n    at program.js:1:25\n(The program made 1 remote calls before it stopped.)",
		calls:   []string{"storage.get_bucket"},
	}, {
		name:    "a failed call deep in a long program",
		program: strings.Repeat("\n", 40) + "async function get() {\n  return await storage.get_bucket({})\n}\nawait get()",
		outcome: OutcomeError,
		text:    "Error: no such bucket\n    at program.js:42:34\n    at program.js:44:10\n(The program made 1 remote calls before it stopped.)",
		calls:   []string{"storage.get_bucket"},
	}, {
		name:    "a failed call can be caught",
		program: "try { await storage.get_bucket({}) } catch (e) { return \"caught \" + e.message }",
		outcome: OutcomeAnswered,
		text:    "caught no such bucket",
		calls:   []string{"storage.get_bucket"},
	}, {
		name:    "a tool not marked read-only",
		program: "await storage.delete_bucket({ name: \"logs\" })",
		outcome: OutcomeError,
		text:    "Error: storage.delete_bucket is not marked read-only, so a program cannot call it. Call it with the storage tool's call action instead.\n    at program.js:1:28",
	}, {
		name:    "a misspelled tool names the closest",
		program: "await storage.list_bucket({})",
		outcome: OutcomeError,
		text:    "TypeError: storage has no tool \"list_bucket\"; did you mean \"list_buckets\"?\n    at program.js:1:14",
	}, {
		name:    "an unrelated name lists the tools",
		program: "await storage.wibble()",
		outcome: OutcomeError,
		text:    "TypeError: storage has no tool \"wibble\"; its tools are delete_bucket, get_bucket, list_buckets\n    at program.js:1:14",
	}, {
		name:    "arguments must be an object",
		program: "await storage.list_buckets([1])",
		outcome: OutcomeError,
		text:    "Error: storage.list_buckets: arguments must be one object\n    at program.js:1:27",
	}, {
		name:    "no answer",
		program: "await storage.list_buckets()",
		outcome: OutcomeError,
		text:    "The program returned nothing. Return the answer.\n(The program made 1 remote calls before it stopped.)",
		calls:   []string{"storage.list_buckets"},
	}, {
		name:    "never settles",
		program: "await new Promise(() => {})",
		outcome: OutcomeError,
		text:    "The program never finished: it awaited something that cannot settle.",
	}, {
		name:    "an answer that isn't JSON",
		program: "return 10n",
		outcome: OutcomeError,
		text:    "the answer could not be encoded as JSON: TypeError: Do not know how to serialize a BigInt",
	}, {
		name:    "a function answer",
		program: "return () => 1",
		outcome: OutcomeError,
		text:    "the answer could not be encoded as JSON: it is a function",
	}, {
		name:    "a symbol answer",
		program: "return Symbol(\"x\")",
		outcome: OutcomeError,
		text:    "the answer could not be encoded as JSON: it is a symbol",
	}} {
		t.Run(test.name, func(t *testing.T) {
			remote := bucketWorld()
			result := runFor(t, remote, DefaultLimits(), test.program)
			if result.Text != test.text || result.Details.Outcome != test.outcome {
				t.Fatalf("result = %q (%s)\nwant %q (%s)", result.Text, result.Details.Outcome, test.text, test.outcome)
			}
			if !reflect.DeepEqual(remote.called, test.calls) {
				t.Fatalf("calls = %v, want %v", remote.called, test.calls)
			}
		})
	}
}

func TestCompilingCallsNothing(t *testing.T) {
	remote := bucketWorld()
	runFor(t, remote, DefaultLimits(), "await storage.list_buckets({})\nreturn (")
	if remote.listed != nil || remote.called != nil {
		t.Fatalf("a program that failed to compile listed %v and called %v", remote.listed, remote.called)
	}
}

func TestBounds(t *testing.T) {
	small := DefaultLimits()
	small.Calls = 3
	small.ResultBytes = 300
	small.MemoryBytes = 8 << 20
	small.AnswerBytes = 16
	small.SourceBytes = 1 << 10
	for _, test := range []struct {
		name, program, limit, text string
	}{{
		name:    "remote calls",
		program: "for (;;) await mcp[\"team-directory\"].get_team({ id: \"team-001\" })",
		limit:   LimitCalls,
		text:    "The program reached the limit of 3 remote calls.\n(The program made 3 remote calls before it stopped.)",
	}, {
		name:    "remote calls, even when the program catches the error",
		program: "for (;;) { try { await mcp[\"team-directory\"].get_team({ id: \"team-001\" }) } catch {} }",
		limit:   LimitCalls,
		text:    "The program reached the limit of 3 remote calls.\n(The program made 3 remote calls before it stopped.)",
	}, {
		name:    "result bytes",
		program: "for (;;) await storage.list_buckets({})",
		limit:   LimitResults,
		text:    "The program reached the limit of 300 bytes of remote results.\n(The program made 2 remote calls before it stopped.)",
	}, {
		name:    "time",
		program: "for (;;) {}",
		limit:   LimitTime,
		text:    "The program reached the limit of 200ms of running time.\n(The program made 0 remote calls before it stopped.)",
	}, {
		name:    "memory",
		program: "const a = []; for (;;) a.push(\"x\".repeat(1000) + a.length)",
		limit:   LimitMemory,
		text:    "The program reached the engine's memory limit of 8 MiB.\n(The program made 0 remote calls before it stopped.)",
	}, {
		name:    "call depth",
		program: "function f(n) { return f(n + 1) + 1 }\nreturn f(0)",
		limit:   LimitDepth,
		text:    "The program reached the call depth limit of 5000 frames.\n(The program made 0 remote calls before it stopped.)",
	}, {
		name:    "answer",
		program: "return \"x\".repeat(17)",
		limit:   LimitAnswer,
		text:    "The answer is 17 bytes, over the limit of 16 bytes. Return less.",
	}, {
		name:    "source",
		program: "return 1 // " + strings.Repeat("x", 1<<10),
		limit:   LimitSource,
		text:    "The program is 1036 bytes, over the limit of 1 KiB. Nothing ran.",
	}} {
		t.Run(test.name, func(t *testing.T) {
			limits := small
			if test.limit == LimitTime {
				limits.Time = 200 * time.Millisecond
			}
			result := runFor(t, bucketWorld(), limits, test.program)
			if result.Text != test.text || result.Details.Outcome != OutcomeLimit || result.Details.Limit != test.limit {
				t.Fatalf("result = %q (%s %s)\nwant %q (limit %s)", result.Text, result.Details.Outcome, result.Details.Limit, test.text, test.limit)
			}
		})
	}
}

// Time spent waiting for the person doesn't count against the run's time.
func TestWaitingForThePersonDoesNotCount(t *testing.T) {
	limits := DefaultLimits()
	limits.Time = 150 * time.Millisecond
	clock := newClock(limits.Time)
	remote := bucketWorld()
	remote.handle = func(context.Context, string, string, map[string]any) (mcp.RemoteResult, error) {
		clock.setWaiting(true)
		time.Sleep(300 * time.Millisecond)
		clock.setWaiting(false)
		return structured(map[string]any{"archived": true}), nil
	}
	result, err := runProgram(t.Context(), `return String((await mcp["team-directory"].get_team({ id: "x" })).archived)`, testNamespaces, remote, limits, clock, nil)
	if err != nil {
		t.Fatal(err)
	}
	if result.Text != "true" || result.Details.Outcome != OutcomeAnswered {
		t.Fatalf("result = %q (%s %s)", result.Text, result.Details.Outcome, result.Details.Limit)
	}
}

// A remote call still running when the time runs out is cancelled.
func TestRunningOutOfTimeCancelsTheCallInFlight(t *testing.T) {
	limits := DefaultLimits()
	limits.Time = 100 * time.Millisecond
	remote := bucketWorld()
	remote.handle = func(ctx context.Context, _, _ string, _ map[string]any) (mcp.RemoteResult, error) {
		<-ctx.Done()
		return mcp.RemoteResult{}, ctx.Err()
	}
	result := runFor(t, remote, limits, `try { await storage.list_buckets() } catch {} ; return "kept going"`)
	if result.Details.Outcome != OutcomeLimit || result.Details.Limit != LimitTime || len(result.Details.Calls) != 1 || result.Details.Calls[0].OK {
		t.Fatalf("result = %#v", result)
	}
}

func TestCancellingTheRunEndsIt(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	remote := bucketWorld()
	remote.handle = func(callCtx context.Context, _, _ string, _ map[string]any) (mcp.RemoteResult, error) {
		cancel()
		<-callCtx.Done()
		return mcp.RemoteResult{}, callCtx.Err()
	}
	_, err := runProgram(ctx, `for (;;) { try { await storage.list_buckets() } catch {} }`, testNamespaces, remote, DefaultLimits(), newClock(time.Minute), nil)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("error = %v, want context.Canceled", err)
	}
}

func TestEachCallIsPublishedAsItBegins(t *testing.T) {
	var lines []string
	_, err := runProgram(t.Context(), adrExample, testNamespaces, bucketWorld(), DefaultLimits(), newClock(time.Minute), func(line string) { lines = append(lines, line) })
	if err != nil {
		t.Fatal(err)
	}
	want := []string{
		"storage.list_buckets()\n",
		"team-directory.get_team({\"id\":\"team-001\"})\n",
		"team-directory.get_team({\"id\":\"team-002\"})\n",
		"storage.list_buckets({\"cursor\":\"c2\"})\n",
	}
	if !reflect.DeepEqual(lines, want) {
		t.Fatalf("published %q, want %q", lines, want)
	}
}

func TestNamespaceGlobals(t *testing.T) {
	names := []string{"storage", "team-directory", "2fa", "escape", "a-b", "a_b", "mcp-tools", "class"}
	got := map[string]string{}
	for _, name := range names {
		got[name] = globalName(name, names)
	}
	want := map[string]string{
		"storage": "storage", "team-directory": "team_directory", "2fa": "", "escape": "",
		"a-b": "", "a_b": "", "mcp-tools": "mcp_tools", "class": "",
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("globals = %v, want %v", got, want)
	}

	remote := bucketWorld()
	result := runFor(t, remote, DefaultLimits(), `return String(team_directory === mcp["team-directory"] && storage === mcp.storage)`)
	if result.Text != "true" {
		t.Fatalf("result = %q", result.Text)
	}
}

func TestDescription(t *testing.T) {
	namespaces := []mcp.Namespace{
		{Name: "storage", Tool: "storage", Description: "Storage buckets"},
		{Name: "team-directory", Tool: "team-directory", Description: "Who is on which team."},
		{Name: "2fa", Tool: "2fa"},
	}
	want := `Run a JavaScript program (ES2023) that calls read-only tools of the MCP namespaces below, and get back only its answer. Use it to page through, filter or join results, within one namespace or across several, instead of making many calls.

The program runs as the body of an async function: await each call, and return the answer as a string. Any other value is returned as JSON. An error the program throws ends the run.

Each namespace is an object in the global mcp, keyed by its tool name, and is also a global of its own where shown below. A remote tool is a method of its namespace, named as the server names it, that takes the tool's arguments as one object:

  const page = await storage.list_buckets({ cursor })
  const team = await mcp["team-directory"].get_team({ id })

A result is the tool's structured content, as an object, when it has some, and otherwise its text, as a string. A failed call rejects with an Error whose message is the failure. Calls run one at a time.

A program can call only tools whose describe says "Read-only: yes"; call any other with its namespace's call action. Learn a namespace's tools and their arguments with its list, search and describe actions before writing a program, and a result's shape from its output schema or from one call. There is no console, timer, fetch, require or import.

Each run may make 200 remote calls, run for 1m0s, use 64 MiB of memory and receive 8 MiB of results. Its answer may be up to 32 KiB and its program up to 64 KiB.

Namespaces:
- mcp["storage"], or storage: Storage buckets.
- mcp["team-directory"], or team_directory: Who is on which team.
- mcp["2fa"]`
	if got := Description(namespaces, DefaultLimits()); got != want {
		t.Fatalf("description:\n%s\n\nwant:\n%s", got, want)
	}
}

// The engine clears a pending interrupt whenever it starts evaluating, so a
// stopped run keeps interrupting it until it closes.
func TestAStoppedRunStaysInterrupted(t *testing.T) {
	vm, err := quickjs.NewVM()
	if err != nil {
		t.Fatal(err)
	}
	r := &run{vm: vm}
	r.interrupt()
	done := make(chan error, 1)
	go func() {
		_, err := vm.Eval("for (;;) {}", quickjs.EvalGlobal)
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil || !strings.Contains(err.Error(), "interrupted") {
			t.Fatalf("Eval = %v, want interrupted", err)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("an evaluation started after the interrupt was never interrupted")
	}
	r.close()
}

// A call's record keeps small arguments, and only the size of large ones.
func TestLargeArgumentsAreRecordedBySize(t *testing.T) {
	result := runFor(t, bucketWorld(), DefaultLimits(), `await storage.list_buckets({ cursor: "c2", note: "x".repeat(5000) }); return "done"`)
	calls := result.Details.Calls
	if len(calls) != 1 || calls[0].Args != nil || calls[0].ArgsBytes != 5025 {
		t.Fatalf("calls = %#v", calls)
	}
	encoded, _ := json.Marshal(calls[0])
	if want := `{"namespace":"storage","tool":"list_buckets","args":null,"args_bytes":5025,"ok":true,"bytes":74}`; string(encoded) != want {
		t.Fatalf("record = %s, want %s", encoded, want)
	}
}
