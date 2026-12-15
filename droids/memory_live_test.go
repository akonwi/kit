//go:build live

package droids_test

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/sqlitestore"
)

// TestLiveModelRecallsToolOutputAfterCompaction checks that a real model,
// asked about tool output that compaction removed from its context, finds it
// with the memory tools. It uses a temporary SQLite store and no application
// state, with OpenAI or OpenCode Go:
//
//	OPENAI_API_KEY=... go test -tags live -run TestLiveModelRecalls ./droids/
//	OPENCODE_API_KEY=... go test -tags live -run TestLiveModelRecalls ./droids/
//
// OPENAI_MODEL or OPENCODE_GO_MODEL chooses the model.
func TestLiveModelRecallsToolOutputAfterCompaction(t *testing.T) {
	var (
		providers droids.Providers
		selector  string
		err       error
	)
	switch {
	case os.Getenv("OPENAI_API_KEY") != "":
		providers, err = droids.NewProviders(droids.OpenAI{APIKey: os.Getenv("OPENAI_API_KEY")})
		selector = "openai/" + liveEnv("OPENAI_MODEL", "gpt-4.1-mini")
	case os.Getenv("OPENCODE_API_KEY") != "":
		providers, err = droids.NewProviders(droids.OpenCodeGo{APIKey: os.Getenv("OPENCODE_API_KEY")})
		selector = "opencode-go/" + liveEnv("OPENCODE_GO_MODEL", "kimi-k3")
	default:
		t.Skip("neither OPENAI_API_KEY nor OPENCODE_API_KEY is set")
	}
	if err != nil {
		t.Fatal(err)
	}
	model, err := providers.Resolve(selector)
	if err != nil {
		ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
		refreshErr := providers.RefreshModels(ctx)
		cancel()
		if refreshErr != nil {
			t.Fatalf("refresh models: %v", refreshErr)
		}
		if model, err = providers.Resolve(selector); err != nil {
			t.Fatal(err)
		}
	}
	t.Logf("model %s", selector)

	var entropy [4]byte
	if _, err := rand.Read(entropy[:]); err != nil {
		t.Fatal(err)
	}
	code := "E-" + strings.ToUpper(hex.EncodeToString(entropy[:]))
	log := strings.Repeat("ok   compiling package\n", 200) + "FAIL deploy step 7: error code " + code + "\n" + strings.Repeat("ok   cleanup\n", 200)
	// The log can be read once, as a rotated log could, so a later answer
	// must come from memory.
	var reads atomic.Int32
	buildLog := droids.MustTool(droids.Tool[struct{}]{
		Name: "read_build_log", Description: "Read the latest build log.",
		Parameters: map[string]any{"type": "object", "properties": map[string]any{}},
		Execute: func(context.Context, droids.ToolContext, struct{}, droids.ToolUpdate) (droids.ToolResult, error) {
			if reads.Add(1) > 1 {
				return droids.ToolResult{Content: []droids.ResultContent{droids.TextContent{Text: "The build log has been rotated and is no longer available."}}, IsError: true}, nil
			}
			return droids.ToolText(log), nil
		},
	})

	store, err := sqlitestore.Open(t.Context(), sqlitestore.Options{Path: filepath.Join(t.TempDir(), "droid.sqlite")})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = store.Close() })
	droid, err := droids.Spawn(t.Context(), "conversation_live_memory", droids.Config{
		Store: store, Model: model, SystemPrompt: "You are a concise build assistant.",
		Tools: []droids.AnyTool{buildLog, droids.SearchMemoryTool("search_memory"), droids.ReadMemoryTool("read_memory")},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = droid.Close() })

	ask := func(prompt string) string {
		t.Helper()
		handle, err := droid.Prompt(t.Context(), droids.Input{Content: []droids.InputContent{droids.TextInput{Text: prompt}}}, droids.PromptOptions{})
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithTimeout(t.Context(), 2*time.Minute)
		defer cancel()
		outcome, err := handle.Wait(ctx)
		if err != nil || outcome.Status != droids.ExecutionCompleted {
			t.Fatalf("prompt %q = %+v, %v", prompt, outcome, err)
		}
		var text strings.Builder
		if outcome.FinalMessage != nil {
			if message, ok := outcome.FinalMessage.Message.(droids.AssistantMessage); ok {
				for _, block := range message.Content {
					if value, ok := block.(droids.TextContent); ok {
						text.WriteString(value.Text)
					}
				}
			}
		}
		return text.String()
	}

	first := ask("Read the latest build log with read_build_log. Reply with only the word noted; do not quote anything from the log.")
	if strings.Contains(first, code) {
		t.Skipf("the model repeated the code before compaction, so recall is not needed: %q", first)
	}
	ask("Thanks. Reply with only the word ok.")
	if _, err := droid.CompactContext(t.Context(), droids.CompactContextOptions{
		OperationID: "live_memory", Target: droids.ContextTarget{Model: model}, Force: true,
	}); err != nil {
		t.Fatal(err)
	}

	answer := ask("What was the exact error code in the build log you read earlier? Reply with only the code.")
	history, err := droid.History(t.Context(), droids.HistoryQuery{Limit: 200})
	if err != nil {
		t.Fatal(err)
	}
	var memoryCalls []string
	for _, envelope := range history.Messages {
		message, ok := envelope.Message.(droids.AssistantMessage)
		if !ok {
			continue
		}
		for _, block := range message.Content {
			if call, ok := block.(droids.ToolCall); ok && (call.Name == "search_memory" || call.Name == "read_memory") {
				memoryCalls = append(memoryCalls, call.Name+" "+string(call.Arguments))
			}
		}
	}
	t.Logf("memory calls: %q", memoryCalls)
	if !strings.Contains(answer, code) {
		t.Fatalf("answer = %q, want the code %s", answer, code)
	}
	if len(memoryCalls) == 0 {
		t.Fatalf("the model answered %q without memory tools", answer)
	}
}

func liveEnv(name, fallback string) string {
	if value := os.Getenv(name); value != "" {
		return value
	}
	return fallback
}
