package contract

import (
	"encoding/hex"
	"fmt"
	"math"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/akonwi/kit/internal/identifier"
)

// Validate checks a session-creation request crossing a transport boundary.
func (input CreateSessionInput) Validate() error {
	if input.ID != "" && !identifier.Valid(input.ID, "session_") {
		return fmt.Errorf("session id %q is not canonical", input.ID)
	}
	if input.Temporary && input.ID == "" {
		return fmt.Errorf("temporary session id is required")
	}
	name := strings.TrimSpace(input.Name)
	if name != "" && !ValidSessionName(name) {
		return fmt.Errorf("session name must be renderer-safe UTF-8 and at most 256 bytes")
	}
	if input.Model != "" {
		provider, model, ok := strings.Cut(input.Model, "/")
		if !ok || !validRendererText(provider, 128) || !validRendererText(model, 256) {
			return fmt.Errorf("session model must use an exact provider/model id")
		}
	}
	if input.ThinkingLevel != "" {
		if err := ThinkingLevel(input.ThinkingLevel).Validate(); err != nil {
			return err
		}
	}
	return nil
}

// Validate checks a session cwd change crossing a transport boundary.
func (level ThinkingLevel) Validate() error {
	switch level {
	case ThinkingOff, ThinkingMinimal, ThinkingLow, ThinkingMedium, ThinkingHigh, ThinkingXHigh, ThinkingMax:
		return nil
	default:
		return fmt.Errorf("thinking level %q is invalid", level)
	}
}

// ModelAPIPattern bounds the open model API vocabulary, such as
// "openai-responses" or "google-interactions". Clients treat the value as
// opaque, so a provider wire protocol never needs a protocol change.
const ModelAPIPattern = `^[a-z][a-z0-9-]{0,63}$`

var modelAPIGrammar = regexp.MustCompile(ModelAPIPattern)

// Validate checks a selectable model capability crossing a transport boundary.
func (model ModelCapability) Validate() error {
	provider, modelID, ok := strings.Cut(model.ID, "/")
	if !ok || provider != model.Provider || !validRendererText(provider, 128) || !validRendererText(modelID, 256) ||
		!validRendererText(model.Name, 256) || !validRendererText(model.Provider, 128) {
		return fmt.Errorf("model identity, name, or provider is invalid")
	}
	if !modelAPIGrammar.MatchString(model.API) {
		return fmt.Errorf("model API %q is invalid", model.API)
	}
	if model.ContextWindow <= 0 || model.MaxInputTokens < 0 || model.MaxOutputTokens < 0 ||
		model.MaxInputTokens > model.ContextWindow || model.MaxOutputTokens > model.ContextWindow {
		return fmt.Errorf("model token limits are invalid")
	}
	if len(model.ThinkingLevels) == 0 || len(model.ThinkingLevels) > 7 {
		return fmt.Errorf("model thinking capabilities are invalid")
	}
	seenThinking := map[ThinkingLevel]bool{}
	for _, level := range model.ThinkingLevels {
		if err := level.Validate(); err != nil || seenThinking[level] {
			return fmt.Errorf("model thinking levels are invalid")
		}
		seenThinking[level] = true
	}
	return validateModelInputs(model.Inputs)
}

// validateModelInputs checks a non-empty set of model input kinds, which must
// include text.
func validateModelInputs(inputs []ModelInputKind) error {
	if len(inputs) == 0 || len(inputs) > 2 {
		return fmt.Errorf("model input capabilities are invalid")
	}
	seenInputs := map[ModelInputKind]bool{}
	for _, input := range inputs {
		if input != ModelInputText && input != ModelInputImage || seenInputs[input] {
			return fmt.Errorf("model input capabilities are invalid")
		}
		seenInputs[input] = true
	}
	if !seenInputs[ModelInputText] {
		return fmt.Errorf("model must support text input")
	}
	return nil
}

// MaxModelCatalogModels bounds the models one catalog may list.
const MaxModelCatalogModels = 2048

// Validate checks a model catalog crossing a transport boundary.
func (catalog ModelCatalog) Validate() error {
	if len(catalog.Models) > MaxModelCatalogModels {
		return fmt.Errorf("model catalog size is invalid")
	}
	seen := map[string]bool{}
	for index, model := range catalog.Models {
		if err := model.Validate(); err != nil {
			return fmt.Errorf("model %d: %w", index, err)
		}
		if seen[model.ID] {
			return fmt.Errorf("model %d duplicates %q", index, model.ID)
		}
		seen[model.ID] = true
	}
	return nil
}

// Validate checks a session configuration request crossing a transport boundary.
func (input ConfigureSessionInput) Validate() error {
	provider, model, ok := strings.Cut(input.Model, "/")
	if input.ExpectedRevision == 0 || input.ExpectedRevision > math.MaxInt64 || !ok || !validRendererText(provider, 128) || !validRendererText(model, 256) {
		return fmt.Errorf("expected revision and exact provider/model are required")
	}
	if input.ThinkingLevel != nil {
		return input.ThinkingLevel.Validate()
	}
	return nil
}

// Validate checks an applied session configuration result.
func (result ConfigureSessionResult) Validate() error {
	if err := result.Session.Validate(); err != nil {
		return err
	}
	if result.Session.ThinkingLevel == "" {
		return fmt.Errorf("configuration result thinking level is missing")
	}
	if !identifier.Valid(result.EventStreamID, "stream_") || len(result.Warnings) > 8 {
		return fmt.Errorf("configuration result stream or warning count is invalid")
	}
	if result.Compacted && result.CheckpointID == "" {
		return fmt.Errorf("compacted configuration result requires a checkpoint")
	}
	if result.CheckpointID != "" && !identifier.Valid(result.CheckpointID, "checkpoint_") {
		return fmt.Errorf("configuration checkpoint id is invalid")
	}
	for _, warning := range result.Warnings {
		if !validRendererText(warning, 4096) || strings.TrimSpace(warning) == "" {
			return fmt.Errorf("configuration warning is invalid")
		}
	}
	return nil
}

// ValidateApplied checks a configuration response against its initiating request.
func (result ConfigureSessionResult) ValidateApplied(input ConfigureSessionInput) error {
	if err := input.Validate(); err != nil {
		return err
	}
	if err := result.Validate(); err != nil {
		return err
	}
	if result.Session.Model != input.Model || result.Session.ConfigurationRevision < input.ExpectedRevision ||
		result.Session.ConfigurationRevision > input.ExpectedRevision+1 {
		return fmt.Errorf("configuration result does not match the requested model or revision")
	}
	if input.ThinkingLevel != nil && result.Session.ThinkingLevel != string(*input.ThinkingLevel) {
		return fmt.Errorf("configuration result does not match the requested thinking level")
	}
	return nil
}

// Validate checks an explicit compaction request.
func (input CompactSessionInput) Validate() error {
	if !validRendererText(input.OperationID, 256) {
		return fmt.Errorf("compaction operation id is invalid")
	}
	return nil
}

// Validate checks an explicit compaction result.
func (result CompactSessionResult) Validate() error {
	if err := (CompactSessionInput{OperationID: result.OperationID}).Validate(); err != nil {
		return err
	}
	if !identifier.Valid(result.EventStreamID, "stream_") {
		return fmt.Errorf("compaction event stream id is invalid")
	}
	if result.Compacted && result.CheckpointID == "" {
		return fmt.Errorf("compacted result requires a checkpoint")
	}
	if result.CheckpointID != "" && !identifier.Valid(result.CheckpointID, "checkpoint_") {
		return fmt.Errorf("compaction checkpoint id is invalid")
	}
	return nil
}

// ValidateApplied checks a compaction response against its initiating request.
func (result CompactSessionResult) ValidateApplied(input CompactSessionInput) error {
	if err := input.Validate(); err != nil {
		return err
	}
	if err := result.Validate(); err != nil {
		return err
	}
	if result.OperationID != input.OperationID {
		return fmt.Errorf("compaction result operation id does not match the request")
	}
	return nil
}

// Validate checks a session cwd change crossing a transport boundary.
func (input ChangeCWDInput) Validate() error {
	if !identifier.Valid(input.MutationID, "cwd_") {
		return fmt.Errorf("cwd mutation id is not canonical")
	}
	path := strings.TrimSpace(input.Path)
	if !validPathText(path) {
		return fmt.Errorf("working directory path must be non-empty renderer-safe UTF-8 and at most 4096 bytes")
	}
	return nil
}

// Validate checks a session-fork request crossing a transport boundary.
func (input ForkSessionInput) Validate() error {
	name := strings.TrimSpace(input.Name)
	if name != "" && !ValidSessionName(name) {
		return fmt.Errorf("session name must be renderer-safe UTF-8 and at most 256 bytes")
	}
	if input.Prompt != nil {
		if err := input.Prompt.Validate(); err != nil {
			return fmt.Errorf("fork prompt: %w", err)
		}
		if input.Prompt.DeclineInteractionID != "" {
			return fmt.Errorf("fork prompt cannot decline an interaction")
		}
		if len(input.Prompt.AnnotationIDs) > 0 {
			return fmt.Errorf("fork prompt cannot include annotations")
		}
	}
	return nil
}

// Validate checks a session rename crossing a transport boundary.
func (input RenameSessionInput) Validate() error {
	name := strings.TrimSpace(input.Name)
	if name == "" || !ValidSessionName(name) {
		return fmt.Errorf("session name must be non-empty renderer-safe UTF-8 and at most 256 bytes")
	}
	return nil
}

// Validate checks reload metadata crossing a transport boundary.
func (result ReloadSessionResult) Validate() error {
	if !identifier.Valid(result.SessionID, "session_") || !identifier.Valid(result.EventStreamID, "stream_") {
		return fmt.Errorf("reload result has invalid session or event stream identity")
	}
	if len(result.Sources) == 0 || len(result.Sources) > 512 || len(result.Diagnostics) > 256 || len(result.Warnings) > 8 {
		return fmt.Errorf("reload result source, diagnostic, or warning count is invalid")
	}
	seen := make(map[string]struct{}, len(result.Sources))
	for index, source := range result.Sources {
		if err := source.validate(); err != nil {
			return fmt.Errorf("reload source %d: %w", index, err)
		}
		key := source.SectionID + "\x00" + source.ID
		if _, duplicate := seen[key]; duplicate {
			return fmt.Errorf("reload source %d duplicates an identity", index)
		}
		seen[key] = struct{}{}
	}
	for index, warning := range result.Warnings {
		if !validProtocolText(warning, 4096) || strings.TrimSpace(warning) == "" {
			return fmt.Errorf("reload warning %d is invalid", index)
		}
	}
	for index, diagnostic := range result.Diagnostics {
		if err := diagnostic.Validate(); err != nil {
			return fmt.Errorf("reload diagnostic %d: %w", index, err)
		}
	}
	return nil
}

// Validate checks one prompt diagnostic crossing a transport boundary.
func (diagnostic PromptDiagnostic) Validate() error {
	if diagnostic.Severity != "info" && diagnostic.Severity != "warning" {
		return fmt.Errorf("invalid severity %q", diagnostic.Severity)
	}
	if !validProtocolText(diagnostic.Code, 128) || strings.TrimSpace(diagnostic.Code) != diagnostic.Code ||
		!validProtocolText(diagnostic.Message, 4096) || strings.TrimSpace(diagnostic.Message) == "" {
		return fmt.Errorf("invalid code or message")
	}
	if err := diagnostic.Source.validate(); err != nil {
		return fmt.Errorf("source: %w", err)
	}
	return nil
}

func (source PromptSource) validate() error {
	if !validProtocolText(source.SectionID, 128) || strings.TrimSpace(source.SectionID) != source.SectionID ||
		!validProtocolText(source.ID, 256) || strings.TrimSpace(source.ID) != source.ID {
		return fmt.Errorf("source section and identity are required")
	}
	switch source.Kind {
	case PromptSectionCore, PromptSectionFeature, PromptSectionSkillCatalog, PromptSectionPlugin, PromptSectionContext:
	default:
		return fmt.Errorf("source kind %q is invalid", source.Kind)
	}
	if source.Path != "" && (!filepath.IsAbs(source.Path) || !validProtocolText(source.Path, 4096)) {
		return fmt.Errorf("source path is not a valid bounded absolute path")
	}
	return nil
}

func validPathText(value string) bool {
	if value == "" || len(value) > 4096 || !utf8.ValidString(value) || strings.IndexByte(value, 0) >= 0 {
		return false
	}
	for _, character := range value {
		if unicode.IsControl(character) || unicode.Is(unicode.Cf, character) {
			return false
		}
	}
	return true
}

func validProtocolText(value string, maximum int) bool {
	return value != "" && len(value) <= maximum && utf8.ValidString(value) && strings.IndexByte(value, 0) < 0
}

func validRendererText(value string, maximum int) bool {
	if !validProtocolText(value, maximum) {
		return false
	}
	for _, character := range value {
		if unicode.IsControl(character) || unicode.Is(unicode.Cf, character) {
			return false
		}
	}
	return true
}

// ValidSessionName reports whether an optional session display name is safe to
// project into renderer-owned text surfaces.
func ValidSessionName(name string) bool {
	return name == "" || validRendererText(name, 256)
}

// Validate checks volatile VCS status received across a transport boundary.
func (result SessionVCSStatus) Validate() error {
	if !identifier.Valid(result.SessionID, "session_") {
		return fmt.Errorf("VCS status session id is invalid")
	}
	if !filepath.IsAbs(result.CWD) || !validPathText(result.CWD) {
		return fmt.Errorf("VCS status cwd is not a safe bounded absolute path")
	}
	if result.Status == nil {
		return nil
	}
	status := result.Status
	if pr := status.PullRequest; pr != nil {
		if status.Head.Kind != VCSHeadBranch || pr.Number <= 0 || int64(pr.Number) > 9007199254740991 || !validRendererText(pr.URL, 4096) || strings.ContainsAny(pr.URL, "\\ \t\r\n") {
			return fmt.Errorf("VCS pull request is invalid")
		}
		for _, r := range pr.URL {
			if unicode.IsSpace(r) {
				return fmt.Errorf("VCS pull request URL contains whitespace")
			}
		}
		target, err := url.Parse(pr.URL)
		if err != nil || (target.Scheme != "https" && target.Scheme != "http") || target.Hostname() == "" || target.User != nil || target.Opaque != "" {
			return fmt.Errorf("VCS pull request URL is invalid")
		}
	}
	if !filepath.IsAbs(status.Root) || !validPathText(status.Root) {
		return fmt.Errorf("VCS repository root is not a safe bounded absolute path")
	}
	switch status.Head.Kind {
	case VCSHeadBranch, VCSHeadUnborn:
		if !validRendererText(status.Head.Name, 4096) || status.Head.OID != "" {
			return fmt.Errorf("VCS branch head is invalid")
		}
	case VCSHeadDetached:
		if status.Head.Name != "" || !validVCSOID(status.Head.OID) {
			return fmt.Errorf("VCS detached head is invalid")
		}
	default:
		return fmt.Errorf("VCS head kind %q is invalid", status.Head.Kind)
	}
	return nil
}

func validVCSOID(value string) bool {
	if len(value) != 40 && len(value) != 64 {
		return false
	}
	_, err := hex.DecodeString(value)
	return err == nil
}

// Validate checks a session list received across a transport boundary.
func (list SessionList) Validate() error {
	if list.Sessions == nil {
		return fmt.Errorf("session list is null")
	}
	if list.Order != "" && !list.Order.Valid() {
		return fmt.Errorf("session list has unsupported order %q", list.Order)
	}
	ids := make(map[string]struct{}, len(list.Sessions))
	for index, session := range list.Sessions {
		if err := session.Validate(); err != nil {
			return fmt.Errorf("session %d: %w", index, err)
		}
		if session.Temporary {
			return fmt.Errorf("session %d is temporary", index)
		}
		if _, exists := ids[session.ID]; exists {
			return fmt.Errorf("session %d is duplicated", index)
		}
		ids[session.ID] = struct{}{}
		if session.Activity != nil && list.Order != SessionListOrderAttention {
			return fmt.Errorf("session %d has activity outside the attention order", index)
		}
		if list.Order == SessionListOrderAttention && index > 0 && CompareAttention(list.Sessions[index-1], session) >= 0 {
			return fmt.Errorf("session %d is out of attention order", index)
		}
	}
	return nil
}

// Validate checks a session activity report received across a transport boundary.
func (list SessionActivityList) Validate() error {
	if list.Detail != "" && list.Detail != SessionActivityDetailAttention {
		return fmt.Errorf("unsupported session activity detail %q", list.Detail)
	}
	if list.Sessions == nil {
		return fmt.Errorf("session activity list is null")
	}
	for index, entry := range list.Sessions {
		if !identifier.Valid(entry.SessionID, "session_") {
			return fmt.Errorf("session activity %d has a non-canonical session id", index)
		}
		if !entry.Status.Valid() {
			return fmt.Errorf("session activity %d has unsupported status %q", index, entry.Status)
		}
		if list.Detail == SessionActivityDetailAttention && entry.Status == SessionActivityAwaitingResponse {
			if _, err := time.Parse(time.RFC3339Nano, entry.Since); err != nil {
				return fmt.Errorf("session activity %d has invalid waiting timestamp", index)
			}
		} else if entry.Since != "" {
			return fmt.Errorf("session activity %d must not include a waiting timestamp", index)
		}
		if index > 0 && list.Sessions[index-1].SessionID >= entry.SessionID {
			return fmt.Errorf("session activity %d is duplicated or out of order", index)
		}
	}
	return nil
}

// Validate checks a session projection received across a transport boundary.
func (session SessionInfo) Validate() error {
	if session.ID == "" {
		return fmt.Errorf("session id is empty")
	}
	if !ValidSessionName(session.Name) {
		return fmt.Errorf("session name is not renderer-safe UTF-8")
	}
	if session.ParentSessionID != "" && !identifier.Valid(session.ParentSessionID, "session_") {
		return fmt.Errorf("parent session id is not canonical")
	}
	if (session.ParentSessionID == "" && session.ParentSessionName != "") || !ValidSessionName(session.ParentSessionName) {
		return fmt.Errorf("parent session name is invalid")
	}
	if !filepath.IsAbs(session.CWD) || !validPathText(session.CWD) {
		return fmt.Errorf("session cwd %q is not a safe bounded absolute path", session.CWD)
	}
	provider, model, ok := strings.Cut(session.Model, "/")
	if !ok || !validRendererText(provider, 128) || !validRendererText(model, 256) {
		return fmt.Errorf("session model %q is not namespaced", session.Model)
	}
	if session.ConfigurationRevision == 0 || session.ConfigurationRevision > math.MaxInt64 {
		return fmt.Errorf("session configuration revision is invalid")
	}
	if session.Inputs != nil {
		if err := validateModelInputs(session.Inputs); err != nil {
			return fmt.Errorf("session %w", err)
		}
	}
	if session.ThinkingLevel != "" {
		if err := ThinkingLevel(session.ThinkingLevel).Validate(); err != nil {
			return err
		}
	}
	if _, err := time.Parse(time.RFC3339Nano, session.CreatedAt); err != nil {
		return fmt.Errorf("session createdAt is invalid: %w", err)
	}
	if _, err := time.Parse(time.RFC3339Nano, session.UpdatedAt); err != nil {
		return fmt.Errorf("session updatedAt is invalid: %w", err)
	}
	if activity := session.Activity; activity != nil {
		switch activity.Status {
		case SessionActivityAwaitingResponse:
			if _, err := time.Parse(time.RFC3339Nano, activity.Since); err != nil {
				return fmt.Errorf("session activity since is invalid: %w", err)
			}
		case SessionActivityRunning:
			if activity.Since != "" {
				return fmt.Errorf("running session activity has a since")
			}
		default:
			return fmt.Errorf("session activity has unsupported status %q", activity.Status)
		}
	}
	return nil
}

// Validate checks a prompt request crossing a transport boundary.
func (input PromptInput) Validate() error {
	if input.DeclineInteractionID != "" && !identifier.Valid(input.DeclineInteractionID, "interaction_") {
		return fmt.Errorf("prompt interaction id is invalid")
	}
	if len(input.Text) > 128<<10 || !utf8.ValidString(input.Text) || strings.IndexByte(input.Text, 0) >= 0 {
		return fmt.Errorf("prompt text must be valid UTF-8 without NUL and at most 128 KiB")
	}
	if strings.TrimSpace(input.Text) == "" && len(input.AttachmentIDs) == 0 && len(input.AnnotationIDs) == 0 {
		return fmt.Errorf("prompt must include text, an attachment, or an annotation")
	}
	if len(input.AttachmentIDs) > 8 {
		return fmt.Errorf("prompt has too many attachments")
	}
	seen := make(map[string]struct{}, len(input.AttachmentIDs))
	for _, id := range input.AttachmentIDs {
		if !identifier.Valid(id, "attachment_") {
			return fmt.Errorf("prompt attachment id is invalid")
		}
		if _, duplicate := seen[id]; duplicate {
			return fmt.Errorf("prompt attachment ids must be unique")
		}
		seen[id] = struct{}{}
	}
	if len(input.AnnotationIDs) > MaxAnnotationsPerPrompt {
		return fmt.Errorf("prompt has too many annotations")
	}
	seenAnnotations := make(map[uint64]struct{}, len(input.AnnotationIDs))
	for _, id := range input.AnnotationIDs {
		if id == 0 {
			return fmt.Errorf("prompt annotation id is invalid")
		}
		if _, duplicate := seenAnnotations[id]; duplicate {
			return fmt.Errorf("prompt annotation ids must be unique")
		}
		seenAnnotations[id] = struct{}{}
	}
	return nil
}

// Validate checks renderer-safe follow-up queue state.
func (queue FollowUpQueue) Validate() error {
	if queue.Count < 0 || queue.Count > 64 || len(queue.Previews) > queue.Count {
		return fmt.Errorf("follow-up queue count is invalid")
	}
	if len(queue.AnnotationIDs) > queue.Count*MaxAnnotationsPerPrompt {
		return fmt.Errorf("follow-up queue has too many annotation ids")
	}
	seen := make(map[uint64]bool, len(queue.AnnotationIDs))
	for _, id := range queue.AnnotationIDs {
		if id == 0 || seen[id] {
			return fmt.Errorf("follow-up queue annotation ids must be nonzero and unique")
		}
		seen[id] = true
	}
	for index, preview := range queue.Previews {
		if strings.TrimSpace(preview) == "" || !validRendererText(preview, 1024) {
			return fmt.Errorf("follow-up preview %d is invalid", index)
		}
	}
	if failure := queue.AdmissionFailure; failure != nil {
		if queue.Count == 0 || strings.TrimSpace(failure.Message) == "" || !validRendererText(failure.Message, 1024) {
			return fmt.Errorf("follow-up admission failure is invalid")
		}
	}
	return nil
}

// Validate checks an applied session model configuration.
func (configuration SessionConfiguration) Validate() error {
	provider, model, ok := strings.Cut(configuration.Model, "/")
	if !ok || !validRendererText(provider, 128) || !validRendererText(model, 256) {
		return fmt.Errorf("session model %q is not namespaced", configuration.Model)
	}
	if configuration.ConfigurationRevision == 0 || configuration.ConfigurationRevision > math.MaxInt64 {
		return fmt.Errorf("session configuration revision is invalid")
	}
	if configuration.Inputs != nil {
		if err := validateModelInputs(configuration.Inputs); err != nil {
			return fmt.Errorf("session %w", err)
		}
	}
	return ThinkingLevel(configuration.ThinkingLevel).Validate()
}

// Validate checks a queue-aware prompt submission result.
func (result PromptSubmission) Validate() error {
	if err := result.Queue.Validate(); err != nil {
		return err
	}
	if result.Queued == (result.Reservation != nil) {
		return fmt.Errorf("prompt submission must be either queued or reserved")
	}
	if result.Queued && result.Steered {
		return fmt.Errorf("queued prompt submission cannot also steer")
	}
	if result.Queued && result.Queue.Count == 0 {
		return fmt.Errorf("queued prompt submission has an empty queue")
	}
	if result.Reservation != nil {
		return result.Reservation.Validate()
	}
	return nil
}

// Validate checks a follow-up restoration result.
func (result RestoreFollowUpsResult) Validate() error {
	if err := result.Queue.Validate(); err != nil {
		return err
	}
	if result.Queue.Count != 0 {
		return fmt.Errorf("restored follow-up queue is not empty")
	}
	if len(result.Messages) > 64 {
		return fmt.Errorf("too many restored follow-ups")
	}
	for _, message := range result.Messages {
		if err := message.Validate(); err != nil {
			return err
		}
	}
	return nil
}

// Validate checks a follow-up promotion result.
func (result PromoteFollowUpsResult) Validate() error {
	if result.Promoted < 0 || result.Promoted > 64 {
		return fmt.Errorf("promoted follow-up count is invalid")
	}
	if result.Queue.Count != 0 {
		return fmt.Errorf("promoted follow-up queue is not empty")
	}
	return result.Queue.Validate()
}

// Validate checks a prompt-command execution request crossing a transport boundary.
func (input PromptCommandInput) Validate() error {
	if !validPromptCommandName(input.Name) {
		return fmt.Errorf("prompt command name is invalid")
	}
	if len(input.Args) > 128<<10 || !utf8.ValidString(input.Args) || strings.IndexByte(input.Args, 0) >= 0 {
		return fmt.Errorf("prompt command arguments are invalid or oversized")
	}
	return nil
}

// Prompt command sources: Kit prompts in the Kit home or the session cwd, and
// Claude Code commands in the session cwd (ADR 0042).
const (
	PromptCommandSourceUser          = "user"
	PromptCommandSourceProject       = "project"
	PromptCommandSourceClaudeProject = "claude_project"
)

const maxPromptCommandArgumentsBytes = 128 << 10

// ValidPromptCommandSource reports whether source names a prompt command
// discovery location.
func ValidPromptCommandSource(source string) bool {
	switch source {
	case PromptCommandSourceUser, PromptCommandSourceProject, PromptCommandSourceClaudeProject:
		return true
	}
	return false
}

func validPromptCommandName(name string) bool {
	if !validProtocolText(name, 128) {
		return false
	}
	for _, character := range name {
		if unicode.IsSpace(character) || unicode.IsControl(character) || unicode.Is(unicode.Cf, character) || character == '/' || character == '\\' {
			return false
		}
	}
	return true
}

// Validate checks a direct bash request received across a transport boundary.
func (input BashExecutionInput) Validate() error {
	if input.ExecutionID == "" {
		return fmt.Errorf("bash execution id is empty")
	}
	if strings.TrimSpace(input.Command) == "" || len(input.Command) > 64<<10 || !utf8.ValidString(input.Command) || strings.IndexByte(input.Command, 0) >= 0 {
		return fmt.Errorf("bash command must be non-empty valid UTF-8 without NUL and at most 64 KiB")
	}
	return nil
}

// Validate checks a direct bash execution received across a transport boundary.
func (execution BashExecution) Validate() error {
	if execution.ID == "" || execution.SessionID == "" || execution.Sequence < 0 {
		return fmt.Errorf("bash execution id, session id, and non-negative sequence are required")
	}
	if strings.TrimSpace(execution.Command) == "" || len(execution.Command) > 64<<10 || !utf8.ValidString(execution.Command) || strings.IndexByte(execution.Command, 0) >= 0 {
		return fmt.Errorf("bash execution command is invalid")
	}
	if len(execution.Output) > 64<<10 || !utf8.ValidString(execution.Output) {
		return fmt.Errorf("bash execution output is invalid")
	}
	if _, err := time.Parse(time.RFC3339Nano, execution.StartedAt); err != nil {
		return fmt.Errorf("bash execution startedAt is invalid: %w", err)
	}
	if execution.CompletedAt != "" {
		if _, err := time.Parse(time.RFC3339Nano, execution.CompletedAt); err != nil {
			return fmt.Errorf("bash execution completedAt is invalid: %w", err)
		}
	}
	switch execution.Status {
	case BashExecutionRunning:
		if execution.CompletedAt != "" || execution.Output != "" || execution.ExitCode != nil || execution.Truncated || execution.TimedOut || execution.ErrorMessage != "" {
			return fmt.Errorf("running bash execution carries terminal data")
		}
	case BashExecutionCompleted:
		if execution.CompletedAt == "" || execution.ErrorMessage != "" {
			return fmt.Errorf("completed bash execution has invalid terminal metadata")
		}
	case BashExecutionFailed, BashExecutionAborted, BashExecutionInterrupted:
		if execution.CompletedAt == "" || strings.TrimSpace(execution.ErrorMessage) == "" {
			return fmt.Errorf("bash execution status %q requires completion and an error", execution.Status)
		}
	default:
		return fmt.Errorf("bash execution status %q is invalid", execution.Status)
	}
	return nil
}

// payloadBytes is the execution's size against the session event payload
// bound: its text members and a fixed allowance for the rest.
func (execution BashExecution) payloadBytes() int {
	return len(execution.ID) + len(execution.SessionID) + len(execution.Command) + len(execution.Status) + len(execution.Output) +
		len(execution.ErrorMessage) + len(execution.StartedAt) + len(execution.CompletedAt) + 32
}

// Validate checks a turn reservation received across a transport boundary.
func (reservation TurnReservation) Validate() error {
	if reservation.SessionID == "" || reservation.TurnID == "" {
		return fmt.Errorf("turn reservation session and turn ids are required")
	}
	return nil
}

// Validate checks a durable turn projection received across a transport boundary.
func (turn TurnInfo) Validate() error {
	if turn.SessionID == "" || turn.TurnID == "" {
		return fmt.Errorf("turn info session and turn ids are required")
	}
	switch turn.Status {
	case TurnStatusQueued, TurnStatusRunning, TurnStatusCompleted,
		TurnStatusFailed, TurnStatusAborted, TurnStatusInterrupted:
	default:
		return fmt.Errorf("turn info status %q is invalid", turn.Status)
	}
	if turn.Status != TurnStatusQueued && turn.Status != TurnStatusRunning && turn.Status != TurnStatusCompleted && turn.ErrorMessage == "" {
		return fmt.Errorf("turn info status %q requires an error message", turn.Status)
	}
	return validateTurnCompactionFailure(turn.Status, turn.CompactionFailureReason)
}

// Validate checks a terminal prompt outcome received across a transport boundary.
func (outcome PromptOutcome) Validate() error {
	if outcome.SessionID == "" || outcome.TurnID == "" {
		return fmt.Errorf("prompt outcome session and turn ids are required")
	}
	switch outcome.Status {
	case TurnStatusCompleted, TurnStatusFailed, TurnStatusAborted, TurnStatusInterrupted:
	default:
		return fmt.Errorf("prompt outcome status %q is invalid", outcome.Status)
	}
	if outcome.Status != TurnStatusCompleted && outcome.ErrorMessage == "" {
		return fmt.Errorf("prompt outcome status %q requires an error message", outcome.Status)
	}
	switch outcome.ErrorKind {
	case "", ProviderErrorAuthentication, ProviderErrorEntitlement,
		ProviderErrorUsageLimit, ProviderErrorRateLimit, ProviderErrorTransport,
		ProviderErrorProtocol:
	default:
		return fmt.Errorf("prompt outcome error kind %q is invalid", outcome.ErrorKind)
	}
	if outcome.Status == TurnStatusCompleted && outcome.ErrorKind != "" {
		return fmt.Errorf("completed prompt outcome has error kind %q", outcome.ErrorKind)
	}
	return validateTurnCompactionFailure(outcome.Status, outcome.CompactionFailureReason)
}

// MaxErrorMessageBytes is the longest error message a server writes. Clients
// accept longer messages so an overlong explanation never hides the error code.
const MaxErrorMessageBytes = 1024

// ValidErrorMessage reports whether an error message received across a
// transport boundary is non-blank, renderer-safe text. Length is the writer's
// responsibility; see SanitizeErrorMessage.
func ValidErrorMessage(message string) bool {
	if strings.TrimSpace(message) == "" || !utf8.ValidString(message) {
		return false
	}
	for _, character := range message {
		if unicode.IsControl(character) || unicode.Is(unicode.Cf, character) {
			return false
		}
	}
	return true
}

// SanitizeErrorMessage returns message as renderer-safe text of at most
// MaxErrorMessageBytes. Invalid UTF-8 and control or format characters become
// spaces, and an overlong message is shortened with an ellipsis. A message
// that is blank after cleanup is replaced by fallback.
func SanitizeErrorMessage(message, fallback string) string {
	cleaned := strings.TrimSpace(strings.Map(func(character rune) rune {
		if character == utf8.RuneError || unicode.IsControl(character) || unicode.Is(unicode.Cf, character) {
			return ' '
		}
		return character
	}, strings.ToValidUTF8(message, " ")))
	if cleaned == "" {
		return fallback
	}
	if len(cleaned) <= MaxErrorMessageBytes {
		return cleaned
	}
	const ellipsis = "…"
	end := MaxErrorMessageBytes - len(ellipsis)
	for end > 0 && !utf8.RuneStart(cleaned[end]) {
		end--
	}
	return strings.TrimSpace(cleaned[:end]) + ellipsis
}
