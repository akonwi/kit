# Droids

Droids is an application-neutral Go SDK for building autonomous model agents.
A droid owns its conversation state, model/tool loop, retries, compaction,
persistence coordination, and execution lifecycle.

## Install

```sh
go get github.com/akonwi/kit/droids
```

Droids requires Go 1.26 or newer.

## Quick start

```go
package main

import (
	"context"
	"fmt"
	"log"
	"os"

	"github.com/akonwi/kit/droids"
)

func main() {
	ctx := context.Background()

	providers, err := droids.NewProviders(droids.OpenAI{
		APIKey: os.Getenv("OPENAI_API_KEY"),
	})
	if err != nil {
		log.Fatal(err)
	}
	model, err := providers.Resolve("openai/gpt-4.1-mini")
	if err != nil {
		log.Fatal(err)
	}

	agent, err := droids.Spawn(ctx, "example-conversation", droids.Config{
		Model:        model,
		SystemPrompt: "Be concise and helpful.",
	})
	if err != nil {
		log.Fatal(err)
	}
	defer agent.Close()

	execution, err := agent.Prompt(ctx, droids.Input{
		Content: []droids.InputContent{
			droids.TextInput{Text: "Explain context cancellation in Go."},
		},
	}, droids.PromptOptions{})
	if err != nil {
		log.Fatal(err)
	}

	outcome, err := execution.Wait(ctx)
	if err != nil {
		log.Fatal(err)
	}
	fmt.Printf("status: %s\nmessage: %#v\n", outcome.Status, outcome.FinalMessage)
}
```

When no Store is supplied, each droid uses an in-memory store.

## Add a typed tool

Tool argument schemas are derived from Go types and `jsonschema` tags. Explicit
JSON Schema can also be supplied through `Tool.Parameters`.

```go
type weatherArgs struct {
	City string `json:"city" jsonschema:"required,description=city name"`
}

weather := droids.MustTool(droids.Tool[weatherArgs]{
	Name:        "weather",
	Description: "Get the current weather for a city.",
	Execute: func(
		ctx context.Context,
		toolCtx droids.ToolContext,
		args weatherArgs,
		update droids.ToolUpdate,
	) (droids.ToolResult, error) {
		return droids.ToolText("Sunny in " + args.City), nil
	},
})

agent, err := droids.Spawn(ctx, "tool-example", droids.Config{
	Model: model,
	Tools: []droids.AnyTool{weather},
})
```

A tool call is durably admitted before execution. Hooks can enforce policy or
transform results with `Config.BeforeToolCall` and `Config.AfterToolCall`.

## Durable SQLite conversations

The SQLite adapter is CGO-free and stores one conversation per database file.
Each live droid must receive its own Store instance.

```go
import "github.com/akonwi/kit/droids/sqlitestore"

store, err := sqlitestore.Open(ctx, sqlitestore.Options{
	Path: "./conversations/example.sqlite",
})
if err != nil {
	log.Fatal(err)
}
defer store.Close()

agent, err := droids.Spawn(ctx, "durable-example", droids.Config{
	Store: store,
	Model: model,
})
```

Calling `Spawn` again with the same conversation ID and Store restores its
state. Interrupted work is restored as recoverable rather than resumed without
application supervision.

## Queue prompts

`Enqueue` admits a prompt to start the droid's next turn. When the droid is
idle and nothing is queued, the prompt starts a turn at once; otherwise it
waits and starts after the current turn settles, in admission order.

```go
admission, err := agent.Enqueue(ctx, droids.Input{
	Content: []droids.InputContent{droids.TextInput{Text: "Then summarize it."}},
}, droids.QueueOptions{Metadata: draftJSON})
```

`Queue` lists the waiting prompts with their metadata, `Withdraw` removes
them, and `Promote` steers queued user prompts into the running turn. The queue
is durable. `EnqueueBoundary` puts external context in the same FIFO without
treating it as user input or allowing it to be promoted to steering.
A queue that `Spawn` restores, or that a provider policy stop leaves behind,
is held until the application calls `StartQueue` or queues another prompt.

## Ask the person

A tool can require approval before it runs. The turn waits, even across
restarts, until the person answers:

```go
deleteTool := droids.MustTool(droids.Tool[DeleteArgs]{
	Name:                "delete_file",
	RequireConfirmation: true, // asks "Allow delete_file?" with the arguments
	Execute:             deleteFile,
})
```

`Confirm` decides per call and can write the question. `Interactions` lists
pending questions and `Respond` answers them. Code that is already running
asks with `Ask`, and `ConfirmTool`, `InputTool`, `SelectTool`, and `GuidedTool`
let the model ask.

## Set alarms

Opt in with `droids/alarm` to let a Droid schedule a future turn. Give the
scheduler its own SQLite file and a host callback that finds or reopens a
conversation by ID:

```go
scheduler, err := alarm.Open(ctx, alarm.Options{
    Path:      "./alarms.sqlite",
    WithDroid: conversations.WithDroid,
})
if err != nil {
    return err
}
config.Tools = append(config.Tools, scheduler.Tools()...)
```

`WithDroid` calls the provided delivery function on the live Droid and returns
its result. The host keeps any admitted turn alive after the callback returns.
Close the scheduler before shutting down the host's Droids.

`set_alarm` takes a delay in seconds and a note, with an optional fixed repeat
interval. `list_alarms` and `cancel_alarm` only operate on the calling
conversation's alarms. A firing enters the same durable FIFO as user
follow-ups, but starts a context-only turn, not a user turn. An idle Droid
with an empty queue starts the alarm turn immediately. The host manages queue
recovery with `StartQueue`, as it does for user follow-ups. Reopening the alarm
database delivers overdue alarms; a recurring alarm fires once for missed
occurrences and then resumes its original cadence. The host must be running to deliver alarms. Use a durable
Droid store too if firing retries must not start duplicate turns across process
restarts.

## Recall memory

Compaction replaces a droid's active context but never its history, so a
droid can look back at anything it was shown or said, including tool output a
summary left out. `SearchMemory` finds earlier messages that contain every
term of a query, newest first, with snippets and a `MemoryRef` for each.
`ReadMemory` returns the exact text around a reference. Each call is bounded:
a search examines at most 2,000 messages and 4 MiB of stored messages, or one
message larger than that, and says where to continue, and a read returns at
most 24 KiB.

Memory is the model's view of its own conversation. It leaves out thinking,
provider metadata, tool result details, file data, compaction summaries, and
its own searches and reads. `History` remains the complete record.

A Store that implements `MemoryIndex`, as MemoryStore and sqlitestore do,
keeps a derived full-text index that searches extend as they need it, so a
search reads only candidate messages.

Give the model these as tools with the names you choose:

```go
agent, err := droids.Spawn(ctx, "example-conversation", droids.Config{
	Model: model,
	Tools: []droids.AnyTool{
		droids.SearchMemoryTool("search_memory"),
		droids.ReadMemoryTool("read_memory"),
	},
})
```

## Test a Droids SDK consumer

Use `droidstest` to replace the Droids SDK boundary in tests, rather than
setting up a provider or store. Give your application an interface containing
only the `*droids.Droid` methods it uses; both `*droids.Droid` and
`*droidstest.ScriptedDroid` can satisfy that interface.

```go
fake, err := droidstest.NewReply("Hello from the test")
if err != nil {
    t.Fatal(err)
}
t.Cleanup(func() { _ = fake.Close() })
turn, err := fake.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{
    droids.TextInput{Text: "Hello"},
}}, droids.PromptOptions{})
if err != nil {
    t.Fatal(err)
}
outcome, err := turn.Wait(t.Context())
if err != nil {
    t.Fatal(err)
}
// outcome.FinalMessage holds the canned assistant message.
_ = outcome
```

Build a scripted conversation by listing expected calls and actions in order:

```go
script := droidstest.Script{
    droidstest.ExpectPrompt{Text: "Summarize the report"},
    droidstest.TextDelta("The report "),
    droidstest.TextDelta("shows"),
    droidstest.Fail("Upstream closed mid-reply"),
    droidstest.ExpectPrompt{Text: "Try again"},
    droidstest.TextDelta("Here is the summary."),
    droidstest.Complete{},
}
fake, err := droidstest.NewScriptedDroid(script)
```

A matched call releases consecutive actions up to the next expected call; the
fake does not sleep or run a background execution loop. `Request` with a
script-local key can appear before or between text chunks. `ExpectResponse`
uses that key and a `droids.Answer` to gate the next actions. The caller sees
the generated request ID in `Snapshot` or `Subscribe`, not the key.

Subscribe with `IncludeTransient: true` **before** the call that releases text
to see its chunks. `Submissions()` records accepted calls in order. Unexpected
calls leave the script unchanged. This fixture supports text prompts, confirm
and text-input requests, and successful or failed turns. It does not simulate
provider retries, queueing, or steering.

Tool and context steps use existing Droids types:

```go
script := droidstest.Script{
    droidstest.Boundary{Message: droids.BoundaryMessage{
        ID: "note-1", Kind: "inventory_note",
        Content: []droids.InputContent{droids.TextInput{Text: "Use the latest count."}},
    }},
    droidstest.ExpectPrompt{Text: "Check the inventory"},
    droidstest.ToolCall{Call: droids.ToolCall{
        ID: "lookup-1", Name: "lookup_inventory", Arguments: []byte(`{"item":"pencil"}`),
    }},
    droidstest.ToolResult{ID: "lookup-1", Result: droids.ToolText("12 pencils")},
    droidstest.TextDelta("There are 12 pencils."),
    droidstest.Complete{},
}
```

Tool steps emit call, start, and completion events and persist the canned
result. They never look up or execute a tool. A boundary starts pending and
joins history on the next prompt or when a new assistant message starts.
`BoundaryStatus` reports that transition; boundaries are injected by the
script, not by calls to `Inform`.

## Package layout

```text
droids                 runtime, domain types, providers, tools, MemoryStore
droids/alarm           opt-in durable conversation alarms
droids/sqlitestore     CGO-free SQLite Store and migrations
droids/droidstest      scripted SDK fake and Store conformance support
droids/mcp             MCP namespace tools and transport contracts
droids/anthropicoauth  Anthropic OAuth protocol helpers
droids/openaicodex     OpenAI Codex OAuth protocol helpers
```

Packages below `droids/internal` are implementation details.

## Runtime model

```text
Storage      durable conversation and event boundary
Droid        autonomous model/tool loop and lifecycle
Providers    model discovery, routing, and wire translation
```

After `Prompt` admits input, the droid runs until it completes, fails, pauses,
is aborted, or becomes recoverable. Applications observe execution through the
returned handle, snapshots, and event subscriptions; they do not drive
individual model or tool cycles.

The SDK includes providers for OpenAI Responses, OpenAI Codex, Anthropic,
Google Gemini (the Interactions API), Cloudflare AI Gateway, OpenCode Zen,
OpenCode Go, and SubQ Savant (stateless Chat Completions). `LocalChat` uses a
text-only Chat Completions service on a literal loopback IP. Pass the endpoint,
exact served model IDs, and effective token limits to `NewProviders`; the host
application owns configuration and runtime setup. Custom providers can also
implement `Provider` directly or use `AdaptProvider`.

The module is pre-1.0. Consumers should pin a version when depending on its
public API.
