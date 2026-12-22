package contract

import (
	"strings"
	"testing"
	"time"
)

func TestCreateSessionInputValidateOptionalCanonicalID(t *testing.T) {
	t.Parallel()

	if err := (CreateSessionInput{Model: "test/model"}).Validate(); err != nil {
		t.Fatalf("Validate() generated-id request error = %v", err)
	}
	if err := (CreateSessionInput{ID: "session_0123456789abcdef0123456789abcdef", Model: "test/model"}).Validate(); err != nil {
		t.Fatalf("Validate() canonical id error = %v", err)
	}
	if err := (CreateSessionInput{ID: "session_not-canonical", Model: "test/model"}).Validate(); err == nil {
		t.Fatal("Validate() accepted a non-canonical session id")
	}
	if err := (CreateSessionInput{Temporary: true, Model: "test/model"}).Validate(); err == nil {
		t.Fatal("Validate() accepted a temporary session without a client-selected id")
	}
	if err := (CreateSessionInput{ID: "session_0123456789abcdef0123456789abcdef", Temporary: true, Model: "test/model"}).Validate(); err != nil {
		t.Fatalf("Validate() temporary session error = %v", err)
	}
	if err := (CreateSessionInput{Name: "bad\nname", Model: "test/model"}).Validate(); err == nil {
		t.Fatal("Validate() accepted a renderer-unsafe session name")
	}
}

func TestModelAndConfigurationValidation(t *testing.T) {
	catalog := ModelCatalog{Models: []ModelCapability{{
		ID: "test/model", Name: "Model", Provider: "test", API: "openai-responses",
		ContextWindow: 128_000, MaxOutputTokens: 8_192,
		ThinkingLevels: []ThinkingLevel{ThinkingOff, ThinkingMedium, ThinkingHigh},
		Inputs:         []ModelInputKind{ModelInputText, ModelInputImage}, Available: true,
	}}}
	if err := catalog.Validate(); err != nil {
		t.Fatalf("model catalog Validate() error = %v", err)
	}
	chatCatalog := catalog
	chatCatalog.Models = append([]ModelCapability(nil), catalog.Models...)
	chatCatalog.Models[0].API = "openai-chat-completions"
	if err := chatCatalog.Validate(); err != nil {
		t.Fatalf("Chat Completions model catalog Validate() error = %v", err)
	}
	for api, valid := range map[string]bool{
		"google-interactions": true, "a": true, strings.Repeat("a", 64): true,
		"": false, "Google": false, "1api": false, "google_interactions": false, strings.Repeat("a", 65): false,
	} {
		apiCatalog := catalog
		apiCatalog.Models = append([]ModelCapability(nil), catalog.Models...)
		apiCatalog.Models[0].API = api
		if err := apiCatalog.Validate(); (err == nil) != valid {
			t.Fatalf("model API %q Validate() error = %v, want valid %v", api, err, valid)
		}
	}
	if err := (ModelCatalog{}).Validate(); err != nil {
		t.Fatalf("empty model catalog Validate() error = %v", err)
	}
	invalidCatalog := catalog
	invalidCatalog.Models = append([]ModelCapability(nil), catalog.Models...)
	invalidCatalog.Models[0].Inputs = []ModelInputKind{"audio"}
	if err := invalidCatalog.Validate(); err == nil {
		t.Fatal("model catalog accepted an invalid input capability")
	}
	invalidCatalog.Models[0] = catalog.Models[0]
	invalidCatalog.Models[0].ID = "test/bad\nmodel"
	if err := invalidCatalog.Validate(); err == nil {
		t.Fatal("model catalog accepted renderer-unsafe model identity")
	}
	level := ThinkingHigh
	input := ConfigureSessionInput{ExpectedRevision: 2, Model: "test/model", ThinkingLevel: &level}
	if err := input.Validate(); err != nil {
		t.Fatalf("configuration input Validate() error = %v", err)
	}
	badLevel := ThinkingLevel("extreme")
	input.ThinkingLevel = &badLevel
	if err := input.Validate(); err == nil {
		t.Fatal("configuration input accepted an invalid thinking level")
	}
	if err := (ConfigureSessionInput{ExpectedRevision: 2, Model: "model"}).Validate(); err == nil {
		t.Fatal("configuration input accepted a model alias")
	}
	if err := (CompactSessionInput{OperationID: "compact_test"}).Validate(); err != nil {
		t.Fatalf("compaction input Validate() error = %v", err)
	}
	if err := (CompactSessionInput{OperationID: "bad\noperation"}).Validate(); err == nil {
		t.Fatal("compaction input accepted control text")
	}
	if err := (CompactSessionResult{OperationID: "compact_test", Compacted: true, EventStreamID: "stream_0123456789abcdef0123456789abcdef"}).Validate(); err == nil {
		t.Fatal("compacted result accepted a missing checkpoint")
	}
	compactionResult := CompactSessionResult{OperationID: "compact_other", EventStreamID: "stream_0123456789abcdef0123456789abcdef"}
	if err := compactionResult.ValidateApplied(CompactSessionInput{OperationID: "compact_test"}); err == nil {
		t.Fatal("compaction result accepted mismatched operation identity")
	}
	configured := ConfigureSessionResult{
		Session: SessionInfo{
			ID: "session_0123456789abcdef0123456789abcdef", CWD: "/tmp", Model: "test/other", ThinkingLevel: "high", ConfigurationRevision: 3,
			CreatedAt: "2026-01-02T03:04:05Z", UpdatedAt: "2026-01-02T03:04:05Z",
		},
		EventStreamID: "stream_0123456789abcdef0123456789abcdef",
	}
	level = ThinkingMedium
	if err := configured.ValidateApplied(ConfigureSessionInput{ExpectedRevision: 2, Model: "test/model", ThinkingLevel: &level}); err == nil {
		t.Fatal("configuration result accepted mismatched applied values")
	}
}

func TestSessionVCSStatusValidate(t *testing.T) {
	t.Parallel()
	const sessionID = "session_0123456789abcdef0123456789abcdef"
	const oid = "0123456789abcdef0123456789abcdef01234567"
	valid := SessionVCSStatus{
		SessionID: sessionID, CWD: "/repo",
		Status: &VCSStatus{Root: "/repo", Head: VCSHead{Kind: VCSHeadBranch, Name: "main"}, Dirty: true},
	}
	if err := valid.Validate(); err != nil {
		t.Fatalf("Validate() error = %v", err)
	}
	withoutRepository := SessionVCSStatus{SessionID: sessionID, CWD: "/tmp"}
	if err := withoutRepository.Validate(); err != nil {
		t.Fatalf("Validate(nil status) error = %v", err)
	}
	invalid := []SessionVCSStatus{
		{},
		{SessionID: sessionID, CWD: "relative"},
		{SessionID: sessionID, CWD: "/repo", Status: &VCSStatus{Root: "relative", Head: VCSHead{Kind: VCSHeadBranch, Name: "main"}}},
		{SessionID: sessionID, CWD: "/repo", Status: &VCSStatus{Root: "/repo", Head: VCSHead{Kind: VCSHeadBranch, Name: "bad\nbranch"}}},
		{SessionID: sessionID, CWD: "/repo", Status: &VCSStatus{Root: "/repo", Head: VCSHead{Kind: VCSHeadDetached, OID: "short"}}},
		{SessionID: sessionID, CWD: "/repo", Status: &VCSStatus{Root: "/repo", Head: VCSHead{Kind: VCSHeadDetached, Name: "main", OID: oid}}},
	}
	for index, result := range invalid {
		if err := result.Validate(); err == nil {
			t.Fatalf("invalid VCS status %d passed validation: %+v", index, result)
		}
	}
}

func TestChangeCWDInputValidate(t *testing.T) {
	mutationID := "cwd_0123456789abcdef0123456789abcdef"
	for _, input := range []ChangeCWDInput{{MutationID: mutationID, Path: "../other"}, {MutationID: mutationID, Path: "~"}, {MutationID: mutationID, Path: "/tmp/project"}} {
		if err := input.Validate(); err != nil {
			t.Fatalf("Validate(%q) error = %v", input.Path, err)
		}
	}
	for _, input := range []ChangeCWDInput{{}, {MutationID: "cwd_bad", Path: "/tmp"}, {MutationID: mutationID, Path: "  "}, {MutationID: mutationID, Path: "bad\x00path"}, {MutationID: mutationID, Path: "bad\npath"}, {MutationID: mutationID, Path: "bad\u202epath"}} {
		if err := input.Validate(); err == nil {
			t.Fatalf("Validate(%q) succeeded", input.Path)
		}
	}
}

func TestReloadSessionResultValidate(t *testing.T) {
	t.Parallel()
	valid := validReloadResult()
	if err := valid.Validate(); err != nil {
		t.Fatalf("Validate() error = %v", err)
	}
	tests := []ReloadSessionResult{
		{},
		func() ReloadSessionResult {
			value := validReloadResult()
			value.SessionID = "session_bad"
			return value
		}(),
		func() ReloadSessionResult {
			value := validReloadResult()
			value.EventStreamID = "stream_bad"
			return value
		}(),
		func() ReloadSessionResult { value := validReloadResult(); value.Sources = nil; return value }(),
		func() ReloadSessionResult {
			value := validReloadResult()
			value.Sources[0].Kind = "invalid"
			return value
		}(),
		func() ReloadSessionResult {
			value := validReloadResult()
			value.Sources[1].Path = "relative"
			return value
		}(),
		func() ReloadSessionResult {
			value := validReloadResult()
			value.Sources = append(value.Sources, value.Sources[0])
			return value
		}(),
		func() ReloadSessionResult {
			value := validReloadResult()
			value.Diagnostics[0].Severity = "error"
			return value
		}(),
	}
	for index, result := range tests {
		if err := result.Validate(); err == nil {
			t.Fatalf("invalid reload result %d passed validation: %#v", index, result)
		}
	}
}

func validReloadResult() ReloadSessionResult {
	return ReloadSessionResult{
		SessionID:     "session_0123456789abcdef0123456789abcdef",
		EventStreamID: "stream_0123456789abcdef0123456789abcdef",
		Sources: []PromptSource{
			{SectionID: "kit.core", ID: "kit.core", Kind: PromptSectionCore},
			{SectionID: "kit.context", ID: "context-file:id", Kind: PromptSectionContext, Path: "/repo/AGENTS.md"},
		},
		Diagnostics: []PromptDiagnostic{{
			Severity: "warning", Code: "context.unreadable", Message: "Could not read context",
			Source: PromptSource{SectionID: "kit.context", ID: "context-file:missing", Kind: PromptSectionContext, Path: "/repo/nested/AGENTS.md"},
		}},
	}
}

func TestPromptInputValidate(t *testing.T) {
	t.Parallel()
	if err := (PromptInput{Text: "hello", AttachmentIDs: []string{"attachment_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}).Validate(); err != nil {
		t.Fatalf("Validate() prompt error = %v", err)
	}
	for _, ids := range [][]string{{"bad"}, {"attachment_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "attachment_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}, make([]string, MaxAttachmentsPerPrompt+1)} {
		if err := (PromptInput{Text: "hello", AttachmentIDs: ids}).Validate(); err == nil {
			t.Fatalf("Validate() accepted attachment IDs %#v", ids)
		}
	}
	if err := (PromptInput{AnnotationIDs: []uint64{1, 2}}).Validate(); err != nil {
		t.Fatalf("Validate() annotation-only prompt error = %v", err)
	}
	for _, ids := range [][]uint64{{0}, {1, 1}, make([]uint64, MaxAnnotationsPerPrompt+1)} {
		if err := (PromptInput{Text: "hello", AnnotationIDs: ids}).Validate(); err == nil {
			t.Fatalf("Validate() accepted annotation IDs %#v", ids)
		}
	}
	for _, text := range []string{"", "   ", "bad\x00prompt", strings.Repeat("<", (128<<10)+1)} {
		if err := (PromptInput{Text: text}).Validate(); err == nil {
			t.Fatalf("Validate() accepted prompt of %d bytes", len(text))
		}
	}
}

func TestForkSessionInputValidatePrompt(t *testing.T) {
	t.Parallel()
	for _, prompt := range []*PromptInput{
		nil,
		{Text: "explore the other approach"},
		{AttachmentIDs: []string{"attachment_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}},
	} {
		if err := (ForkSessionInput{Prompt: prompt}).Validate(); err != nil {
			t.Fatalf("Validate() fork prompt %+v error = %v", prompt, err)
		}
	}
	for _, prompt := range []*PromptInput{
		{},
		{Text: "bad\x00prompt"},
		{Text: "review this", AnnotationIDs: []uint64{1}},
	} {
		if err := (ForkSessionInput{Prompt: prompt}).Validate(); err == nil {
			t.Fatalf("Validate() accepted fork prompt %+v", prompt)
		}
	}
}

func TestForkSessionResultValidate(t *testing.T) {
	t.Parallel()
	child := SessionInfo{
		ID: "session_cccccccccccccccccccccccccccccccc", CWD: "/work", Model: "test/echo", ConfigurationRevision: 1,
		ParentSessionID: "session_0123456789abcdef0123456789abcdef", CreatedAt: "2026-03-23T12:34:56Z", UpdatedAt: "2026-03-23T12:34:56Z",
	}
	for _, result := range []ForkSessionResult{
		{Session: child},
		{Session: child, FirstTurnError: &FirstTurnError{Code: FirstTurnUnavailable, Message: "session is unavailable"}},
		{Session: child, FirstTurnError: &FirstTurnError{Code: FirstTurnUnavailable, Message: strings.Repeat("x", 64<<10)}},
	} {
		if err := result.Validate(); err != nil {
			t.Fatalf("Validate() result %+v error = %v", result, err)
		}
	}
	orphan := child
	orphan.ParentSessionID = ""
	for _, result := range []ForkSessionResult{
		{Session: orphan},
		{Session: child, FirstTurnError: &FirstTurnError{Code: "teapot", Message: "short and stout"}},
		{Session: child, FirstTurnError: &FirstTurnError{Code: FirstTurnInternal, Message: " "}},
		{Session: child, FirstTurnError: &FirstTurnError{Code: FirstTurnInternal, Message: "a\x1b[31mb"}},
	} {
		if err := result.Validate(); err == nil {
			t.Fatalf("Validate() accepted result %+v", result)
		}
	}
}

func TestRenameSessionInputValidate(t *testing.T) {
	t.Parallel()

	if err := (RenameSessionInput{Name: " Renamed session "}).Validate(); err != nil {
		t.Fatalf("Validate() error = %v", err)
	}
	for _, name := range []string{"", "   ", "bad\x00name", "bad\nname", "bad\u202ename", strings.Repeat("a", 257)} {
		if err := (RenameSessionInput{Name: name}).Validate(); err == nil {
			t.Fatalf("Validate() accepted name %q", name)
		}
	}
}

func TestBashExecutionValidate(t *testing.T) {
	t.Parallel()
	now := time.Now().UTC().Format(time.RFC3339Nano)
	running := BashExecution{
		ID: "bash_1", SessionID: "session_1", Command: "git status",
		Status: BashExecutionRunning, StartedAt: now,
	}
	if err := running.Validate(); err != nil {
		t.Fatalf("Validate() running error = %v", err)
	}
	completed := running
	completed.Status = BashExecutionCompleted
	completed.CompletedAt = now
	exitCode := 0
	completed.ExitCode = &exitCode
	if err := completed.Validate(); err != nil {
		t.Fatalf("Validate() completed error = %v", err)
	}
	invalid := running
	invalid.Output = "premature"
	if err := invalid.Validate(); err == nil {
		t.Fatal("Validate() accepted terminal output on a running execution")
	}
	invalid = completed
	invalid.Status = BashExecutionAborted
	if err := invalid.Validate(); err == nil {
		t.Fatal("Validate() accepted aborted execution without an error")
	}
}

func TestTurnInfoValidate(t *testing.T) {
	t.Parallel()

	valid := TurnInfo{SessionID: "session", TurnID: "turn", Status: TurnStatusRunning}
	if err := valid.Validate(); err != nil {
		t.Fatalf("Validate() error = %v", err)
	}
	terminal := valid
	terminal.Status = TurnStatusAborted
	if err := terminal.Validate(); err == nil {
		t.Fatal("Validate() accepted aborted turn without an error message")
	}
	terminal.ErrorMessage = "aborted"
	if err := terminal.Validate(); err != nil {
		t.Fatalf("Validate() rejected terminal run: %v", err)
	}
}

func TestPromptOutcomeValidate(t *testing.T) {
	t.Parallel()

	valid := PromptOutcome{
		SessionID: "session", TurnID: "turn",
		Status: TurnStatusCompleted,
	}
	if err := valid.Validate(); err != nil {
		t.Fatalf("Validate() error = %v", err)
	}
	invalid := valid
	invalid.Status = TurnStatus("running")
	if err := invalid.Validate(); err == nil {
		t.Fatal("Validate() accepted non-terminal status")
	}
	invalid = valid
	invalid.ErrorKind = ProviderErrorAuthentication
	if err := invalid.Validate(); err == nil {
		t.Fatal("Validate() accepted an error kind on a completed outcome")
	}
	invalid.Status = TurnStatusFailed
	invalid.ErrorMessage = "failed"
	invalid.ErrorKind = ProviderErrorKind("unknown")
	if err := invalid.Validate(); err == nil {
		t.Fatal("Validate() accepted an unknown provider error kind")
	}
	invalid.ErrorKind = ProviderErrorAuthentication
	if err := invalid.Validate(); err != nil {
		t.Fatalf("Validate() rejected a known provider error kind: %v", err)
	}
}

func TestFollowUpQueueAnnotationOwnershipValidation(t *testing.T) {
	valid := FollowUpQueue{Count: 2, Previews: []string{"Annotation", "Attachment"}, AnnotationIDs: []uint64{2, 1}}
	if err := valid.Validate(); err != nil {
		t.Fatal(err)
	}
	for _, queue := range []FollowUpQueue{
		{AnnotationIDs: []uint64{1}},
		{Count: 1, AnnotationIDs: []uint64{0}},
		{Count: 2, AnnotationIDs: []uint64{1, 1}},
		{Count: 1, AnnotationIDs: make([]uint64, MaxAnnotationsPerPrompt+1)},
	} {
		if err := queue.Validate(); err == nil {
			t.Fatalf("accepted invalid queue %+v", queue)
		}
	}
}

func TestValidErrorMessageChecksRendererSafetyNotLength(t *testing.T) {
	t.Parallel()

	for _, message := range []string{"not found", strings.Repeat("x", 64<<10)} {
		if !ValidErrorMessage(message) {
			t.Errorf("ValidErrorMessage(%d bytes) = false, want true", len(message))
		}
	}
	for _, message := range []string{"", "  ", "a\x1b[31mb", "a\u202eb", "a\x00b", "a\xffb"} {
		if ValidErrorMessage(message) {
			t.Errorf("ValidErrorMessage(%q) = true, want false", message)
		}
	}
	long := strings.Repeat("x", 64<<10)
	for name, err := range map[string]interface{ Validate() error }{
		"workspace":  &WorkspaceError{Code: WorkspaceErrorNotFound, Message: long},
		"diff":       &DiffError{Code: DiffErrorNotFound, Message: long},
		"annotation": &AnnotationEvidenceError{Code: AnnotationEvidenceErrorStaleFile, Message: long},
		"scratchpad": &ScratchpadError{Code: ScratchpadUnavailable, Message: long},
		"plugin":     PluginCommandError{Code: PluginCommandFailed, Message: long},
	} {
		if validationErr := err.Validate(); validationErr != nil {
			t.Errorf("%s error with long message: Validate() = %v", name, validationErr)
		}
	}
}

func TestSanitizeErrorMessage(t *testing.T) {
	t.Parallel()

	tests := map[string]struct{ message, want string }{
		"unchanged":          {"session not found", "session not found"},
		"control and format": {"  bad\x1b[31m path\u202e\n", "bad [31m path"},
		"invalid UTF-8":      {"a\xffb", "a b"},
		"blank":              {" \n\t", "Not Found"},
		"at limit":           {strings.Repeat("x", MaxErrorMessageBytes), strings.Repeat("x", MaxErrorMessageBytes)},
		"overlong":           {strings.Repeat("x", MaxErrorMessageBytes+1), strings.Repeat("x", MaxErrorMessageBytes-len("…")) + "…"},
		"rune boundary":      {strings.Repeat("é", MaxErrorMessageBytes), strings.Repeat("é", (MaxErrorMessageBytes-len("…"))/2) + "…"},
	}
	for name, test := range tests {
		got := SanitizeErrorMessage(test.message, "Not Found")
		if got != test.want {
			t.Errorf("%s: SanitizeErrorMessage() = %q (%d bytes), want %q", name, got, len(got), test.want)
		}
		if !ValidErrorMessage(got) || len(got) > MaxErrorMessageBytes {
			t.Errorf("%s: sanitized message is invalid or %d bytes", name, len(got))
		}
	}
}

func TestSessionActivityDetailValidatesWaitingTimestamp(t *testing.T) {
	waiting := SessionActivityEntry{SessionID: "session_0123456789abcdef0123456789abcdef", Status: SessionActivityAwaitingResponse, Since: "2026-03-23T12:10:00.123456789Z"}
	if err := (SessionActivityList{Detail: SessionActivityDetailAttention, Sessions: []SessionActivityEntry{waiting}}).Validate(); err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name   string
		detail SessionActivityDetail
		status SessionActivity
		since  string
	}{
		{"legacy has since", "", SessionActivityAwaitingResponse, waiting.Since},
		{"unknown detail", "unknown", SessionActivityAwaitingResponse, waiting.Since},
		{"waiting without since", SessionActivityDetailAttention, SessionActivityAwaitingResponse, ""},
		{"invalid timestamp", SessionActivityDetailAttention, SessionActivityAwaitingResponse, "later"},
		{"running with since", SessionActivityDetailAttention, SessionActivityRunning, waiting.Since},
	} {
		t.Run(tc.name, func(t *testing.T) {
			entry := SessionActivityEntry{SessionID: waiting.SessionID, Status: tc.status, Since: tc.since}
			if err := (SessionActivityList{Detail: tc.detail, Sessions: []SessionActivityEntry{entry}}).Validate(); err == nil {
				t.Fatal("accepted malformed activity report")
			}
		})
	}
}

func TestSessionActivityListValidateRequiresOrderedReportedSessions(t *testing.T) {
	t.Parallel()

	first := SessionActivityEntry{SessionID: "session_0123456789abcdef0123456789abcdef", Status: SessionActivityRunning}
	second := SessionActivityEntry{SessionID: "session_abcdef0123456789abcdef0123456789", Status: SessionActivityAwaitingResponse}
	if err := (SessionActivityList{Sessions: []SessionActivityEntry{}}).Validate(); err != nil {
		t.Fatalf("Validate() empty report error = %v", err)
	}
	if err := (SessionActivityList{Sessions: []SessionActivityEntry{first, second}}).Validate(); err != nil {
		t.Fatalf("Validate() ordered report error = %v", err)
	}
	for name, list := range map[string]SessionActivityList{
		"null sessions":      {},
		"idle is not stated": {Sessions: []SessionActivityEntry{{SessionID: first.SessionID, Status: "idle"}}},
		"non-canonical id":   {Sessions: []SessionActivityEntry{{SessionID: "abc", Status: SessionActivityRunning}}},
		"duplicated session": {Sessions: []SessionActivityEntry{first, first}},
		"out of order":       {Sessions: []SessionActivityEntry{second, first}},
	} {
		if err := list.Validate(); err == nil {
			t.Errorf("Validate() accepted %s", name)
		}
	}
}
