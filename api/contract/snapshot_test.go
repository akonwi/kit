package contract

import (
	"encoding/json"
	"math"
	"strings"
	"testing"
	"time"
)

func validTranscriptSnapshot() SessionSnapshot {
	return SessionSnapshot{
		Session: SessionInfo{
			ID: "session_1", CWD: "/workspace", Model: "test/model", ThinkingLevel: "off", ConfigurationRevision: 1,
			CreatedAt: time.Unix(1, 0).UTC().Format(time.RFC3339Nano),
			UpdatedAt: time.Unix(2, 0).UTC().Format(time.RFC3339Nano),
		},
		Messages: []TranscriptMessage{
			{
				ID: "message_1", TurnID: "turn_1", Sequence: 0, Role: "assistant",
				Content: []TranscriptContent{
					TextBlock("Inspecting."),
					NewTranscriptContent(ToolCallContent{ToolCallID: "call_1", ToolName: "read", Arguments: `{"path":"README.md"}`}),
				},
				StopReason: "toolUse", CreatedAt: time.Unix(3, 0).UTC().Format(time.RFC3339Nano),
			},
			{
				ID: "message_2", TurnID: "turn_1", Sequence: 1, Role: "tool",
				Content:    []TranscriptContent{TextBlock("contents")},
				ToolCallID: "call_1", ToolName: "read", Details: json.RawMessage(`{"lines":1}`),
				CreatedAt: time.Unix(4, 0).UTC().Format(time.RFC3339Nano),
			},
		},
	}
}

func TestSessionSnapshotRejectsBashTranscriptRole(t *testing.T) {
	t.Parallel()
	snapshot := validTranscriptSnapshot()
	snapshot.Messages[1].Sequence = 2
	started := time.Unix(3, 500).UTC().Format(time.RFC3339Nano)
	snapshot.Messages = append(snapshot.Messages[:1], append([]TranscriptMessage{{
		ID: "bash_1", TurnID: snapshot.Messages[0].TurnID, Sequence: 1, Role: "bash", CreatedAt: started,
	}}, snapshot.Messages[1:]...)...)
	if err := snapshot.Validate(); err == nil {
		t.Fatal("snapshot accepted a bash transcript role")
	}
}

func TestSessionSnapshotValidatesTypedParentDeliveries(t *testing.T) {
	t.Parallel()
	snapshot := validTranscriptSnapshot()
	created := time.Unix(5, 0).UTC().Format(time.RFC3339Nano)
	snapshot.SubagentMailbox = []SubagentMailboxItem{
		{ID: "mail_0123456789abcdef0123456789abcdef", Kind: "task", ConversationID: "subagent_0123456789abcdef0123456789abcdef", AgentName: "scout", State: "completed", CreatedAt: created},
		{ID: "mail_fedcba9876543210fedcba9876543210", Kind: "request", ConversationID: "subagent_fedcba9876543210fedcba9876543210", AgentName: "reviewer", State: "failed", CreatedAt: created},
	}
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("mixed parent deliveries: %v", err)
	}
	snapshot.SubagentMailbox[1].Kind = "unknown"
	if err := snapshot.Validate(); err == nil {
		t.Fatal("snapshot accepted an unknown parent delivery kind")
	}
}

func TestSessionSnapshotValidatesActiveCompaction(t *testing.T) {
	t.Parallel()

	snapshot := validTranscriptSnapshot()
	snapshot.ActiveTurnID = "turn_2"
	snapshot.ActiveCompaction = &ActiveCompaction{ID: "compact_00000000000000000000000000000001", TurnID: "turn_2"}
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("active compaction Validate() error = %v", err)
	}
	snapshot.ActiveCompaction.TurnID = "turn_other"
	if err := snapshot.Validate(); err == nil {
		t.Fatal("snapshot accepted compaction for another run")
	}
	snapshot.ActiveCompaction.TurnID = "turn_2"
	snapshot.ActiveCompaction.ID = "compact_short"
	if err := snapshot.Validate(); err == nil {
		t.Fatal("snapshot accepted malformed compaction identity")
	}
}

func TestSessionSnapshotValidatesProviderRetry(t *testing.T) {
	t.Parallel()

	snapshot := validTranscriptSnapshot()
	snapshot.ActiveTurnID = "turn_2"
	snapshot.ProviderRetry = &ProviderRetry{
		Count: 1, RetryAt: time.Now().Add(-time.Second).UTC().Format(time.RFC3339Nano),
	}
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("past provider retry Validate() error = %v", err)
	}
	snapshot.ActiveTurnID = ""
	if err := snapshot.Validate(); err == nil {
		t.Fatal("snapshot provider retry accepted without an active run")
	}
	snapshot.ActiveTurnID = "turn_2"
	snapshot.ProviderRetry.RetryAt = "invalid"
	if err := snapshot.Validate(); err == nil {
		t.Fatal("snapshot provider retry accepted an invalid deadline")
	}
}

func TestSessionSnapshotValidatesStructuredTranscript(t *testing.T) {
	t.Parallel()

	snapshot := validTranscriptSnapshot()
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("Validate() error = %v", err)
	}
	call := snapshot.Messages[0].Content[1].Payload.(ToolCallContent)
	call.Arguments = ""
	call.ArgumentsTruncated = true
	snapshot.Messages[0].Content[1].Payload = call
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("Validate() rejected explicit argument truncation: %v", err)
	}
}

func TestSessionSnapshotAcceptsNamedImageContent(t *testing.T) {
	t.Parallel()
	snapshot := validTranscriptSnapshot()
	snapshot.Messages = append(snapshot.Messages, TranscriptMessage{
		ID: "message_3", TurnID: "turn_2", Sequence: 2, Role: "user",
		Content:   []TranscriptContent{NewTranscriptContent(ImageContent{Filename: "photo.png", MediaType: "image/png", AttachmentID: "attachment_0123456789abcdef0123456789abcdef"})},
		CreatedAt: time.Unix(5, 0).UTC().Format(time.RFC3339Nano),
	})
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("Validate() rejected named image content: %v", err)
	}
}

func TestSessionSnapshotValidatesPromptCommands(t *testing.T) {
	t.Parallel()
	snapshot := validTranscriptSnapshot()
	snapshot.PromptCommands = []PromptCommand{{
		Name: "review", Description: "Review changes", Source: "project", Location: "/repo/.agents/prompts/review.md",
	}}
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("valid prompt commands: %v", err)
	}
	snapshot.PromptCommands = append(snapshot.PromptCommands, snapshot.PromptCommands[0])
	if err := snapshot.Validate(); err == nil {
		t.Fatal("snapshot accepted duplicate prompt commands")
	}
}

func TestSessionSnapshotRejectsUnsafeSessionName(t *testing.T) {
	t.Parallel()

	snapshot := validTranscriptSnapshot()
	snapshot.Session.Name = "bad\nname"
	if err := snapshot.Validate(); err == nil {
		t.Fatal("Validate() accepted a control character in the session name")
	}
}

func TestSessionSnapshotRejectsInvalidUsage(t *testing.T) {
	t.Parallel()

	for _, mutate := range []func(*SessionUsage){
		func(usage *SessionUsage) { usage.Input = -1 },
		func(usage *SessionUsage) { usage.Cost.Total = math.Inf(1) },
		func(usage *SessionUsage) { usage.Cost.Input = math.NaN() },
	} {
		snapshot := validTranscriptSnapshot()
		mutate(&snapshot.Usage)
		if err := snapshot.Validate(); err == nil {
			t.Fatal("Validate() accepted invalid cumulative usage")
		}
	}
}

func TestSessionSnapshotRejectsInvalidStructuredTranscript(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name   string
		mutate func(*SessionSnapshot)
	}{
		{
			name: "tool call arguments are missing",
			mutate: func(snapshot *SessionSnapshot) {
				call := snapshot.Messages[0].Content[1].Payload.(ToolCallContent)
				call.Arguments = ""
				snapshot.Messages[0].Content[1].Payload = call
			},
		},
		{
			name: "tool result has no call identity",
			mutate: func(snapshot *SessionSnapshot) {
				snapshot.Messages[1].ToolCallID = ""
			},
		},
		{
			name: "assistant error state disagrees with stop reason",
			mutate: func(snapshot *SessionSnapshot) {
				snapshot.Messages[0].IsError = true
			},
		},
		{
			name: "message id is duplicated",
			mutate: func(snapshot *SessionSnapshot) {
				snapshot.Messages[1].ID = snapshot.Messages[0].ID
			},
		},
		{
			name: "turn id is reused noncontiguously",
			mutate: func(snapshot *SessionSnapshot) {
				result := snapshot.Messages[1]
				result.Sequence = 2
				snapshot.Messages = []TranscriptMessage{
					snapshot.Messages[0],
					{
						ID: "message_other", TurnID: "turn_2", Sequence: 1, Role: "user",
						Content:   []TranscriptContent{TextBlock("other")},
						CreatedAt: time.Unix(4, 0).UTC().Format(time.RFC3339Nano),
					},
					result,
				}
			},
		},
		{
			name: "tool result is orphaned",
			mutate: func(snapshot *SessionSnapshot) {
				snapshot.Messages = snapshot.Messages[1:]
			},
		},
		{
			name: "tool result name mismatches call",
			mutate: func(snapshot *SessionSnapshot) {
				snapshot.Messages[1].ToolName = "write"
			},
		},
		{
			name: "tool call id is duplicated",
			mutate: func(snapshot *SessionSnapshot) {
				snapshot.Messages[0].Content = append(snapshot.Messages[0].Content, snapshot.Messages[0].Content[1])
			},
		},
		{
			name: "tool details are invalid JSON",
			mutate: func(snapshot *SessionSnapshot) {
				snapshot.Messages[1].Details = json.RawMessage(`{`)
			},
		},
		{
			name: "text block carries tool metadata",
			mutate: func(snapshot *SessionSnapshot) {
				snapshot.Messages[0].Content[0].Payload = ToolCallContent{ToolCallID: "call_1", ToolName: "read"}
			},
		},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			snapshot := validTranscriptSnapshot()
			test.mutate(&snapshot)
			if err := snapshot.Validate(); err == nil {
				t.Fatal("Validate() accepted invalid transcript")
			}
		})
	}
}

func TestSessionSnapshotAcceptsContextMessagesAndRecordsWithoutATurn(t *testing.T) {
	snapshot := validTranscriptSnapshot()
	snapshot.Messages = append(snapshot.Messages, TranscriptMessage{
		ID: "message_context", TurnID: "turn_context", Sequence: 3,
		Role: "context", BoundaryID: "bash_test", BoundaryKind: "bash", BoundarySource: "composer",
		Content: []TranscriptContent{TextBlock("bash output")},
		Details: json.RawMessage(`{"version":1,"command":"echo ok","status":"completed","startedAt":"2026-01-01T00:00:00Z","completedAt":"2026-01-01T00:00:01Z"}`), CreatedAt: "2026-01-01T00:00:03Z",
	}, TranscriptMessage{
		ID: "bash_pending", Role: "context", BoundaryID: "bash_pending", BoundaryKind: "bash", BoundarySource: "composer",
		Content: []TranscriptContent{TextBlock("[bash from composer]\npending output")},
		Details: json.RawMessage(`{"version":1,"command":"echo ok","status":"completed","startedAt":"2026-01-01T00:00:00Z","completedAt":"2026-01-01T00:00:01Z"}`), CreatedAt: "2026-01-01T00:00:04Z",
	})
	if err := snapshot.Validate(); err != nil {
		t.Fatal(err)
	}
}

func TestSessionSnapshotRejectsInvalidRecordsWithoutATurn(t *testing.T) {
	record := TranscriptMessage{
		ID: "cwd:1", Role: "context", BoundaryID: "cwd:1", BoundaryKind: "cwd", BoundarySource: "user",
		Content: []TranscriptContent{TextBlock("[cwd from user]\nchanged")}, CreatedAt: "2026-01-01T00:00:04Z",
	}
	turnMessage := validTranscriptSnapshot().Messages[0]
	turnMessage.ID, turnMessage.TurnID, turnMessage.Sequence = "message_after", "turn_after", 9
	tests := map[string][]TranscriptMessage{
		"user role":         {{ID: "message_user", Role: "user", Content: []TranscriptContent{TextBlock("hi")}, CreatedAt: "2026-01-01T00:00:04Z"}},
		"missing boundary":  {func() TranscriptMessage { value := record; value.BoundaryID = ""; return value }()},
		"history sequence":  {func() TranscriptMessage { value := record; value.Sequence = 3; return value }()},
		"empty content":     {func() TranscriptMessage { value := record; value.Content = nil; return value }()},
		"followed by turn":  {record, turnMessage},
		"duplicate records": {record, func() TranscriptMessage { value := record; value.ID = "cwd:other"; return value }()},
	}
	for name, records := range tests {
		t.Run(name, func(t *testing.T) {
			snapshot := validTranscriptSnapshot()
			snapshot.Messages = append(snapshot.Messages, records...)
			if err := snapshot.Validate(); err == nil {
				t.Fatal("Validate() accepted an invalid record without a turn")
			}
		})
	}
}

func TestSessionSnapshotValidatesPluginMessageDetails(t *testing.T) {
	message := TranscriptMessage{
		ID: "message_plugin", TurnID: "turn_plugin", Sequence: 3,
		Role: "context", BoundaryID: "pluginmsg_0123456789abcdef0123456789abcdef", BoundaryKind: PluginMessageBoundaryKind, BoundarySource: "autoresearch",
		Content: []TranscriptContent{TextBlock("Continue the experiment loop.")},
		Details: json.RawMessage(`{"version":1,"pluginId":"autoresearch"}`), CreatedAt: "2026-01-01T00:00:03Z",
	}
	snapshot := validTranscriptSnapshot()
	snapshot.Messages = append(snapshot.Messages, message)
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("Validate() rejected plugin message: %v", err)
	}
	for name, details := range map[string]string{
		"missing":         ``,
		"wrong version":   `{"version":2,"pluginId":"autoresearch"}`,
		"missing plugin":  `{"version":1}`,
		"mismatched":      `{"version":1,"pluginId":"other"}`,
		"not json object": `"autoresearch"`,
	} {
		t.Run(name, func(t *testing.T) {
			invalid := validTranscriptSnapshot()
			candidate := message
			candidate.Details = json.RawMessage(details)
			invalid.Messages = append(invalid.Messages, candidate)
			if err := invalid.Validate(); err == nil {
				t.Fatalf("Validate() accepted plugin message details %s", details)
			}
		})
	}
}

func TestSessionSnapshotValidatesMCPResourceUpdateDetails(t *testing.T) {
	message := TranscriptMessage{
		ID:   "mcpupdate_1",
		Role: "context", BoundaryID: "mcpupdate_1", BoundaryKind: MCPResourceUpdatedBoundaryKind, BoundarySource: "filesystem",
		Content: []TranscriptContent{TextBlock("The filesystem MCP server says these subscribed resources changed:")},
		Details: json.RawMessage(`{"version":1,"server":"filesystem","uris":["file:///a.md"],"more":2}`), CreatedAt: "2026-01-01T00:00:03Z",
	}
	snapshot := validTranscriptSnapshot()
	snapshot.Messages = append(snapshot.Messages, message)
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("Validate() rejected a resource update: %v", err)
	}
	for name, details := range map[string]string{
		"wrong version":    `{"version":2,"server":"filesystem","uris":["file:///a.md"]}`,
		"another server":   `{"version":1,"server":"github","uris":["file:///a.md"]}`,
		"no resources":     `{"version":1,"server":"filesystem","uris":[]}`,
		"control in a uri": `{"version":1,"server":"filesystem","uris":["file:///a\n.md"]}`,
		"negative more":    `{"version":1,"server":"filesystem","uris":["file:///a.md"],"more":-1}`,
	} {
		t.Run(name, func(t *testing.T) {
			invalid := validTranscriptSnapshot()
			candidate := message
			candidate.Details = json.RawMessage(details)
			invalid.Messages = append(invalid.Messages, candidate)
			if err := invalid.Validate(); err == nil {
				t.Fatalf("Validate() accepted resource update details %s", details)
			}
		})
	}
}

func TestTranscriptValidationAcceptsLargeMessages(t *testing.T) {
	t.Parallel()
	large := strings.Repeat("x", 9<<20)
	snapshot := validTranscriptSnapshot()
	snapshot.Messages[0].Content[1] = NewTranscriptContent(ToolCallContent{ToolCallID: "call_1", ToolName: "read", Arguments: `{"path":"` + large + `"}`})
	snapshot.Messages[1].Content = []TranscriptContent{TextBlock(large)}
	snapshot.Messages[1].Details = json.RawMessage(`{"output":"` + large + `"}`)
	snapshot.Messages = append(snapshot.Messages, TranscriptMessage{
		ID: "message_context", TurnID: "turn_context", Sequence: 3,
		Role: "context", BoundaryID: "plugin_test", BoundaryKind: "plugin", BoundarySource: "test",
		Content: []TranscriptContent{TextBlock(large)}, Details: json.RawMessage(`{"payload":"` + large + `"}`),
		CreatedAt: "2026-01-01T00:00:03Z",
	})
	if err := snapshot.Validate(); err != nil {
		t.Fatalf("snapshot Validate() = %v", err)
	}
	page := TranscriptPage{SessionID: "session_0123456789abcdef0123456789abcdef", Messages: snapshot.Messages}
	if err := page.Validate(); err != nil {
		t.Fatalf("transcript page Validate() = %v", err)
	}
	child := SubagentTranscript{ConversationID: "subagent_0123456789abcdef0123456789abcdef", Messages: snapshot.Messages}
	if err := child.Validate(); err != nil {
		t.Fatalf("subagent transcript Validate() = %v", err)
	}
}

func TestSessionSnapshotAllowsActiveBashWithoutStoredMessage(t *testing.T) {
	snapshot := validTranscriptSnapshot()
	snapshot.ActiveBashExecutionID = "bash_0123456789abcdef0123456789abcdef"
	snapshot.BashExecutions = []BashExecution{{
		ID: snapshot.ActiveBashExecutionID, SessionID: snapshot.Session.ID, Sequence: 3,
		Command: "make test", Status: BashExecutionRunning, StartedAt: "2026-01-01T00:00:04Z",
	}}
	if err := snapshot.Validate(); err != nil {
		t.Fatal(err)
	}
}

func TestSessionSnapshotAcceptsCompactionContextWithoutBoundaryID(t *testing.T) {
	snapshot := validTranscriptSnapshot()
	snapshot.Messages = append(snapshot.Messages, TranscriptMessage{
		ID: "message_summary", TurnID: "turn_summary", Sequence: 3,
		Role: "context", BoundaryKind: "summary",
		Content:   []TranscriptContent{TextBlock("Earlier context summary")},
		CreatedAt: "2026-01-01T00:00:03Z",
	})
	if err := snapshot.Validate(); err != nil {
		t.Fatal(err)
	}
}

func TestPromptCommandArgumentHintValidation(t *testing.T) {
	for _, hint := range []string{"", "<scope> [focus]", "対象"} {
		snapshot := validTranscriptSnapshot()
		snapshot.PromptCommands = []PromptCommand{{Name: "review", Description: "Review", Source: "project", Location: "/repo/review.md", ArgumentHint: hint}}
		if err := snapshot.Validate(); err != nil {
			t.Fatalf("hint %q: %v", hint, err)
		}
	}
	for _, hint := range []string{"scope\nfocus", "\x1b[31m", "a\u200bb", strings.Repeat("a", 1025)} {
		snapshot := validTranscriptSnapshot()
		snapshot.PromptCommands = []PromptCommand{{Name: "review", Description: "Review", Source: "project", Location: "/repo/review.md", ArgumentHint: hint}}
		if err := snapshot.Validate(); err == nil {
			t.Fatalf("accepted unsafe hint %q", hint)
		}
	}
}
