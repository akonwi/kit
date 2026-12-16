package session

import (
	"context"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/systemprompt"
)

const runtimeTransitionTimeout = 10 * time.Second

// ReloadResult describes the newly applied runtime bundle.
type ReloadResult struct {
	Sources       []systemprompt.Source
	Diagnostics   []systemprompt.Diagnostic
	Warnings      []string
	EventStreamID string
}

// ReloadSession rebuilds and atomically applies a session's prompt and tools.
// The authoritative droid Store and conversation history are preserved.
func (m *Manager) ReloadSession(ctx context.Context, sessionID string) (ReloadResult, error) {
	if err := m.beginTransition(sessionID); err != nil {
		return ReloadResult{}, err
	}
	defer m.endTransition(sessionID)
	if ctx == nil {
		ctx = context.Background()
	}
	loaded, err := m.runtime(ctx, sessionID)
	if err != nil {
		return ReloadResult{}, err
	}
	if !loaded.transitionMu.TryLock() {
		return ReloadResult{}, ErrReloadBusy
	}
	defer loaded.transitionMu.Unlock()
	return m.reloadTransitioning(ctx, sessionID, loaded)
}

// reloadTransitioning rebuilds and applies loaded's runtime bundle. The caller
// holds loaded.transitionMu and none of the locks ordered after it.
func (m *Manager) reloadTransitioning(ctx context.Context, sessionID string, loaded *runtime) (ReloadResult, error) {
	if m.sessionDeleting(sessionID) {
		return ReloadResult{}, ErrDeleteBusy
	}
	workspaceCWD, workspaceGeneration := loaded.workspace.snapshot()
	record, err := m.sessionRecord(ctx, sessionID)
	if err != nil {
		return ReloadResult{}, err
	}
	if record.CWD != workspaceCWD {
		return ReloadResult{}, fmt.Errorf("%w: session cwd changed while reload was starting", ErrReloadBusy)
	}
	replacement, errnth := m.bundleBuilder.Build(ctx, record, loaded.workspace.CWD)
	if errnth != nil {
		return ReloadResult{}, fmt.Errorf("build replacement runtime bundle for session %q: %w", sessionID, errnth)
	}
	attachInteractions(&replacement, sessionID, loaded.interactions)
	m.attachResourceUpdates(&replacement, sessionID)
	replacement.Tools = m.bindBackgroundTasks(record, loaded.workspace, append(replacement.Tools, m.boundSessionTools(record, loaded.workspace)...))
	if m.isClosed() {
		return ReloadResult{}, ErrClosed
	}
	currentCWD, currentGeneration := loaded.workspace.snapshot()
	if currentGeneration != workspaceGeneration || currentCWD != workspaceCWD {
		return ReloadResult{}, fmt.Errorf("%w: session cwd changed during reload", ErrReloadBusy)
	}

	if err := lockRuntimeContext(ctx, loaded); err != nil {
		return ReloadResult{}, err
	}
	defer loaded.mu.Unlock()
	loaded.workspace.mutationMu.Lock()
	defer loaded.workspace.mutationMu.Unlock()
	if m.isClosed() {
		return ReloadResult{}, ErrClosed
	}
	if m.sessionDeleting(sessionID) {
		return ReloadResult{}, ErrDeleteBusy
	}
	currentCWD, currentGeneration = loaded.workspace.snapshot()
	if currentGeneration != workspaceGeneration || currentCWD != workspaceCWD {
		return ReloadResult{}, fmt.Errorf("%w: session cwd changed during reload", ErrReloadBusy)
	}
	selector := record.ModelProvider + "/" + record.ModelID
	contextWindow := 0
	if m.modelContextWindow != nil {
		contextWindow = m.modelContextWindow(selector)
	}
	model := loaded.model.WithContextWindow(contextWindow)
	if err := loaded.droid.ReconfigureContext(ctx, droids.RequestConfiguration{
		SystemPrompt: replacement.Prompt.Prompt, Reasoning: record.ThinkingLevel, ContextWindow: model.ContextWindow, Tools: replacement.Tools,
	}); err != nil {
		return ReloadResult{}, fmt.Errorf("apply replacement runtime bundle for session %q: %w", sessionID, err)
	}
	loaded.model = model
	loaded.bundle = cloneRuntimeBundle(replacement)
	loaded.pluginContributions.setBase(replacement.Subagents, replacement.Skills)
	if loaded.plugins != nil {
		if host, ok := loaded.plugins.(PluginSubagentBaseHost); ok {
			host.SetSubagentBase(pluginSubagentNames(replacement.Subagents))
		}
		loaded.plugins.Reload()
		loaded.refreshPluginContributions()
	}
	return ReloadResult{
		Sources:       append([]systemprompt.Source(nil), loaded.bundle.Prompt.Sources...),
		Diagnostics:   append([]systemprompt.Diagnostic(nil), loaded.bundle.Prompt.Diagnostics...),
		EventStreamID: loaded.events.identity(),
	}, nil
}

// lockRuntimeContext acquires loaded.mu unless ctx ends first. A reload can
// run inside one of the session's own turns, from reload_session or
// change_cwd. Shutdown holds loaded.mu while it waits for that turn to stop,
// and stops it by cancelling the turn's context, so the reload must give up
// its wait when that context ends rather than block on the mutex. It doesn't
// return holding the lock once ctx has ended.
func lockRuntimeContext(ctx context.Context, loaded *runtime) error {
	delay := time.Millisecond
	for !loaded.mu.TryLock() {
		timer := time.NewTimer(delay)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
		delay = min(delay*2, 25*time.Millisecond)
	}
	if err := ctx.Err(); err != nil {
		loaded.mu.Unlock()
		return err
	}
	return nil
}

func boundedReloadWarning(message string) string {
	const maximum = 4096
	message = strings.ReplaceAll(strings.ToValidUTF8(message, "�"), "\x00", "�")
	if len(message) <= maximum {
		return message
	}
	message = message[:maximum]
	for !utf8.ValidString(message) {
		message = message[:len(message)-1]
	}
	return message
}

func promptMetadata(loaded *runtime) PromptMetadata {
	return PromptMetadata{
		Sources:     append([]systemprompt.Source(nil), loaded.bundle.Prompt.Sources...),
		Diagnostics: append([]systemprompt.Diagnostic(nil), loaded.bundle.Prompt.Diagnostics...),
	}
}
