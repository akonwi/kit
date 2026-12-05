package session_test

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/session"
	"github.com/akonwi/kit/internal/skills"
	"github.com/akonwi/kit/internal/subagent"
)

func TestChildPostToBusyMainIsReadWithoutWaiting(t *testing.T) {
	h := newPeerHarness(t)
	main := h.create("Main")
	entered, release := make(chan struct{}), make(chan struct{})
	h.providers.setResponder(func(ctx context.Context, id string, call int, _ droids.Request) droids.AssistantMessage {
		if id == main.ID && call == 1 {
			close(entered)
			select {
			case <-release:
			case <-ctx.Done():
			}
		}
		return text("done")
	})
	if _, err := h.manager.StartPrompt(t.Context(), main.ID, "initial work"); err != nil {
		t.Fatal(err)
	}
	waitClosed(t, entered, "initial model call")
	defer func() {
		select {
		case <-release:
		default:
			close(release)
		}
	}()
	post := subagent.Post{Version: 1, ID: "submsg_1234567890abcdef1234567890abcdef", Sender: "scout", InReplyTo: "submsg_abcdef0123456789abcdef0123456789"}
	child := subagent.Conversation{OwnerSessionID: main.ID}
	for range 2 {
		result, err := h.manager.PostToSubagentParent(t.Context(), child, post, "One note.")
		if err != nil || result.Delivery != "pending" || result.MessageID != post.ID {
			t.Fatalf("post = %#v, %v", result, err)
		}
	}
	snapshot, err := h.manager.Snapshot(t.Context(), main.ID)
	if err != nil {
		t.Fatal(err)
	}
	page, err := h.manager.Events(t.Context(), main.ID, snapshot.EventStreamID, 0)
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	for _, event := range page.Events {
		if event.BoundaryID == post.ID && event.BoundaryKind == subagent.PostKind && event.BoundarySource == "scout" {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("live post rows = %d, want 1", n)
	}
	close(release)
	h.waitSettled(main.ID, 2)
	snapshot, err = h.manager.Snapshot(t.Context(), main.ID)
	if err != nil {
		t.Fatal(err)
	}
	n = 0
	for _, msg := range snapshot.Messages {
		if msg.BoundaryID == post.ID && msg.BoundaryKind == subagent.PostKind && msg.BoundarySource == "scout" {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("stored post rows = %d, want 1", n)
	}
}

func TestChildPostToIdleMainStartsAReaction(t *testing.T) {
	h := newPeerHarness(t)
	main := h.create("Main")
	post := subagent.Post{Version: 1, ID: "submsg_1234567890abcdef1234567890abcdef", Sender: "scout"}
	result, err := h.manager.PostToSubagentParent(t.Context(), subagent.Conversation{OwnerSessionID: main.ID}, post, "One note.")
	if err != nil || result.Delivery != "started" {
		t.Fatalf("post = %#v, %v", result, err)
	}
	h.waitSettled(main.ID, 1)
	req := h.providers.sessionRequests(main.ID)[0]
	for _, message := range req.Messages {
		if boundary, ok := message.(droids.ContextMessage); ok && boundary.Kind == subagent.PostKind && boundary.BoundaryID == post.ID {
			return
		}
	}
	t.Fatal("model did not see plain post as context")
}

func TestChildPlainPostUsesContextAndDoesNotReportCompletion(t *testing.T) {
	h := newPeerHarness(t)
	main := h.create("Main")
	registry, err := skills.NewRegistry()
	if err != nil {
		t.Fatal(err)
	}
	bundles, err := session.NewRuntimeBundleBuilder(session.RuntimeBundleOptions{Core: "core", Registry: registry})
	if err != nil {
		t.Fatal(err)
	}
	factory, err := session.NewChildRuntimeFactory(h.providers, bundles, filepath.Join(h.root, "children"), nil)
	if err != nil {
		t.Fatal(err)
	}
	supervisor, err := subagent.NewSupervisor(h.store, factory, subagent.DefaultLimits(), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = supervisor.Shutdown(context.Background()) })
	factory.SiblingTools = &subagent.SiblingToolService{
		Repository: h.store,
		Supervisor: supervisor,
		PostToParent: func(ctx context.Context, sender subagent.Conversation, post subagent.Post, text string) (subagent.PostResult, error) {
			// Dismiss must not tombstone the sender between validation and
			// delivery to Main. Probe that interleaving without timing a race.
			if _, err := supervisor.Dismiss(ctx, sender.ID, sender.Generation, "dismiss during delivery"); !errors.Is(err, subagent.ErrConflict) {
				return subagent.PostResult{}, fmt.Errorf("dismiss during post: got %v, want conflict", err)
			}
			return h.manager.PostToSubagentParent(ctx, sender, post, text)
		},
	}
	post := subagent.Post{Version: 1, ID: "submsg_1234567890abcdef1234567890abcdef"}
	h.providers.setResponder(func(_ context.Context, id string, call int, _ droids.Request) droids.AssistantMessage {
		if id == "" && call == 1 {
			args, _ := json.Marshal(map[string]string{"message": "An optional reply.", "inReplyTo": post.ID})
			return droids.AssistantMessage{Provider: "test", Model: "echo", StopReason: droids.StopReasonToolUse, Content: []droids.AssistantContent{droids.ToolCall{ID: "call_post", Name: "subagent_post", Arguments: args}}}
		}
		return text("done")
	})
	child, _, err := h.store.Admit(t.Context(), subagent.Admission{
		OwnerSessionID: main.ID, Definition: subagent.Definition{Name: "scout", Description: "Read", Instructions: "Read the note", Source: subagent.Source{Kind: subagent.SourceUser, Path: "/scout.md"}}, CWD: h.root, Model: "test/echo", Message: "One note.", Post: &post,
	}, subagent.DefaultLimits())
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Start(t.Context()); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if _, err := supervisor.WaitConversation(ctx, child.ID); err != nil {
		t.Fatal(err)
	}
	live, err := supervisor.LiveEvents(ctx, child.ID, "", 0)
	if err != nil {
		t.Fatal(err)
	}
	var boundarySequence, turnSequence int64
	for _, event := range live.Events {
		if event.Kind == "boundary.created" && event.BoundaryID == post.ID {
			boundarySequence = event.Sequence
		}
		if event.Kind == "turn.started" && turnSequence == 0 {
			turnSequence = event.Sequence
		}
	}
	if boundarySequence == 0 || turnSequence == 0 || boundarySequence >= turnSequence {
		t.Fatalf("live post sequence = %d, turn start = %d; want post before turn", boundarySequence, turnSequence)
	}
	page, err := supervisor.Transcript(ctx, child.ID, 0)
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	for _, msg := range page.Messages {
		if msg.Role == "user" {
			t.Fatal("post was replayed as user input")
		}
		if msg.Role == "context" && msg.BoundaryKind == subagent.PostKind && msg.BoundaryID == post.ID {
			n++
		}
	}
	if n != 1 {
		t.Fatalf("stored posts = %d, want 1", n)
	}
	h.waitSettled(main.ID, 1)
	snapshot, err := h.manager.Snapshot(ctx, main.ID)
	if err != nil {
		t.Fatal(err)
	}
	n = 0
	for _, msg := range snapshot.Messages {
		if msg.BoundaryKind != subagent.PostKind {
			continue
		}
		var details subagent.Post
		if err := json.Unmarshal(msg.Details, &details); err != nil || details.InReplyTo != post.ID || details.Sender != "scout" || details.Text != "An optional reply." {
			t.Fatalf("reply boundary details = %s, %v", msg.Details, err)
		}
		n++
	}
	if n != 1 {
		t.Fatalf("parent post replies = %d, want 1", n)
	}
	if items, err := h.store.PendingMailbox(ctx, main.ID, 8); err != nil || len(items) != 0 {
		t.Fatalf("parent deliveries = %#v, %v", items, err)
	}
	current, err := supervisor.Conversation(ctx, child.ID)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := supervisor.Dismiss(ctx, child.ID, current.Generation, "dismiss after delivery"); err != nil {
		t.Fatalf("dismiss after delivery: %v", err)
	}
}
