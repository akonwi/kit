package session

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"reflect"
	"slices"
	"strings"
	"time"

	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/pullrequest"
)

// PullRequestStatusUpdate ties canonical remote status to the workspace identity
// that produced it. Status is nil when that identity no longer has an observation.
type PullRequestStatusUpdate struct {
	CWD          string
	Root         string
	RepositoryID string
	Branch       string
	Status       *pullrequest.Status
}

// PullRequestStatusSubscription is a bounded stream of distinct observations.
type PullRequestStatusSubscription interface {
	Next(context.Context) (PullRequestStatusUpdate, error)
	Close()
}

// PullRequestStatusHost is the optional rich GitHub observation port of a loaded
// session host. The canonical model is renderer-neutral and may gain additional
// consumers independently of Droid delivery.
type PullRequestStatusHost interface {
	CurrentPullRequestStatus() PullRequestStatusUpdate
	SubscribePullRequestStatus() (PullRequestStatusSubscription, error)
}

const maxPullRequestBoundaryDetailsBytes = 60 << 10

type pullRequestBoundaryDetails struct {
	Version int                 `json:"version"`
	Branch  string              `json:"branch"`
	Status  *pullrequest.Status `json:"status"`
}

// pullRequestReactor reacts to an actionable boundary as Kit does to a peer
// message: start begins a turn that reads it when the session is idle and
// admit still holds once Kit has its admission, and reports whether it did.
// Otherwise the boundary is informed, and wake makes sure a turn starts for
// it once the session's turn or transition ends, if admit still holds then.
type pullRequestReactor struct {
	start func(ctx context.Context, boundary droids.BoundaryMessage, admit func() bool) bool
	wake  func()
}

// pendingPullRequestReaction is the latest actionable boundary the session
// may still react to.
type pendingPullRequestReaction struct {
	id    string
	admit func() bool
}

// startPullRequestInformer tells loaded's droid of each distinct status
// transition, and hands actionable ones to react when it isn't nil.
func startPullRequestInformer(sessionID string, loaded *runtime, host PullRequestStatusHost, react *pullRequestReactor) error {
	subscription, err := host.SubscribePullRequestStatus()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithCancel(context.Background())
	loaded.pullRequestInformerCancel = cancel
	loaded.pullRequestInformerSource = subscription
	loaded.pullRequestInformerDone = make(chan struct{})
	go runPullRequestInformer(ctx, sessionID, loaded, host, subscription, react)
	return nil
}

func runPullRequestInformer(ctx context.Context, sessionID string, loaded *runtime, host PullRequestStatusHost, subscription PullRequestStatusSubscription, react *pullRequestReactor) {
	defer close(loaded.pullRequestInformerDone)
	// Transitions are measured from baseline, the last observation; the
	// first observation of a pull request only informs.
	var previous, baseline PullRequestStatusUpdate
	for {
		update, err := subscription.Next(ctx)
		if err != nil {
			return
		}
		if update.Status == nil {
			previous = update
			continue
		}
		if samePullRequestStatus(previous, update) {
			continue
		}
		before := baseline
		reactions := pullRequestReactions(before, update)
		previous = clonePullRequestStatusUpdate(update)
		baseline = previous
		if !samePullRequestIdentity(update, host.CurrentPullRequestStatus()) {
			continue
		}
		id, err := identifier.New("github_")
		if err != nil {
			continue
		}
		details, err := encodePullRequestBoundaryDetails(update)
		if err != nil {
			return
		}
		boundary := droids.BoundaryMessage{
			ID: id, Kind: "pull_request_status", Source: "github",
			Content: []droids.InputContent{droids.TextInput{Text: pullRequestBoundaryText(update.Status, reactions)}},
			Details: details,
		}
		var reaction *pendingPullRequestReaction
		if len(reactions) > 0 && react != nil {
			// The transition must still hold for the latest status of the same
			// pull request and head revision when the turn is admitted.
			reaction = &pendingPullRequestReaction{id: id, admit: func() bool {
				current := host.CurrentPullRequestStatus()
				return samePullRequestIdentity(update, current) && len(pullRequestReactions(before, current)) > 0
			}}
			if react.start(ctx, boundary, reaction.admit) {
				continue
			}
		}
		if !informPullRequestBoundary(ctx, sessionID, loaded, boundary, update, host, reaction) {
			return
		}
		if reaction != nil {
			react.wake()
		}
	}
}

func encodePullRequestBoundaryDetails(update PullRequestStatusUpdate) (json.RawMessage, error) {
	var output bytes.Buffer
	encoder := json.NewEncoder(&output)
	encoder.SetEscapeHTML(false)
	if err := encoder.Encode(pullRequestBoundaryDetails{Version: 1, Branch: update.Branch, Status: update.Status}); err != nil {
		return nil, err
	}
	details := bytes.TrimSuffix(output.Bytes(), []byte("\n"))
	if len(details) > maxPullRequestBoundaryDetailsBytes {
		return nil, fmt.Errorf("pull request boundary details exceed %d bytes", maxPullRequestBoundaryDetailsBytes)
	}
	return append(json.RawMessage(nil), details...), nil
}

// informPullRequestBoundary records boundary unless update went stale first,
// and records reaction, when not nil, as the session's pending one. It
// reports false once ctx ends or the droid closes.
func informPullRequestBoundary(ctx context.Context, sessionID string, loaded *runtime, boundary droids.BoundaryMessage, update PullRequestStatusUpdate, host PullRequestStatusHost, reaction *pendingPullRequestReaction) bool {
	for {
		if !samePullRequestIdentity(update, host.CurrentPullRequestStatus()) {
			return true
		}
		loaded.transitionMu.RLock()
		loaded.mu.Lock()
		if !samePullRequestIdentity(update, host.CurrentPullRequestStatus()) {
			loaded.mu.Unlock()
			loaded.transitionMu.RUnlock()
			return true
		}
		droid := loaded.droid
		err := informBoundary(ctx, droid, loaded.events, sessionID, boundary)
		if err != nil {
			received, reconcileErr := droid.BoundaryReceived(context.Background(), boundary.ID)
			if reconcileErr == nil && received {
				err = nil
			}
		}
		if err == nil && reaction != nil {
			loaded.pullRequestReaction = reaction
			loaded.reactionsPending.Store(true)
		}
		loaded.mu.Unlock()
		loaded.transitionMu.RUnlock()
		if err == nil {
			return true
		}
		if errors.Is(err, context.Canceled) || errors.Is(err, droids.ErrClosed) || ctx.Err() != nil {
			return false
		}
		timer := time.NewTimer(time.Second)
		select {
		case <-ctx.Done():
			timer.Stop()
			return false
		case <-timer.C:
		}
	}
}

func clonePullRequestStatusUpdate(value PullRequestStatusUpdate) PullRequestStatusUpdate {
	value.Status = pullrequest.Clone(value.Status)
	return value
}

func samePullRequestStatus(left, right PullRequestStatusUpdate) bool {
	return left.CWD == right.CWD && left.Root == right.Root && left.RepositoryID == right.RepositoryID && left.Branch == right.Branch && reflect.DeepEqual(left.Status, right.Status)
}

func samePullRequestIdentity(left, right PullRequestStatusUpdate) bool {
	if left.Status == nil || right.Status == nil {
		return left.Status == nil && right.Status == nil && left.CWD == right.CWD && left.Root == right.Root && left.RepositoryID == right.RepositoryID && left.Branch == right.Branch
	}
	return left.CWD == right.CWD && left.Root == right.Root && left.RepositoryID == right.RepositoryID && left.Branch == right.Branch && left.Status.Number == right.Status.Number && left.Status.URL == right.Status.URL && left.Status.HeadOID == right.Status.HeadOID
}

// pullRequestReaction names an actionable transition.
type pullRequestReaction string

const (
	reactionRequiredCheckFailed pullRequestReaction = "a required check failed"
	reactionChangesRequested    pullRequestReaction = "a reviewer requested changes"
	reactionMergeReady          pullRequestReaction = "it is ready to merge"
)

// pullRequestReactions lists the actionable transitions from before to after
// in the same pull request: a required check newly failed at after's head,
// changes were newly requested, or the pull request became ready to merge.
func pullRequestReactions(before, after PullRequestStatusUpdate) []pullRequestReaction {
	if before.Status == nil || after.Status == nil || before.CWD != after.CWD || before.Root != after.Root || before.RepositoryID != after.RepositoryID ||
		before.Branch != after.Branch || before.Status.Number != after.Status.Number || before.Status.URL != after.Status.URL {
		return nil
	}
	var reactions []pullRequestReaction
	for _, check := range after.Status.Checks {
		failed := func(c pullrequest.Check) bool {
			return c.Required && c.State == pullrequest.CheckFailed && c.Name == check.Name && c.Workflow == check.Workflow
		}
		// Checks belong to a head, so a failure at a new head is new.
		if failed(check) && (before.Status.HeadOID != after.Status.HeadOID || !slices.ContainsFunc(before.Status.Checks, failed)) {
			reactions = append(reactions, reactionRequiredCheckFailed)
			break
		}
	}
	// Reviews outlive a push, so they are compared across heads.
	requested := func(status *pullrequest.Status, author string) bool {
		return slices.Contains(status.Reviews, pullrequest.Review{Author: author, State: "CHANGES_REQUESTED"})
	}
	newlyRequested := after.Status.ReviewDecision == "CHANGES_REQUESTED" && before.Status.ReviewDecision != "CHANGES_REQUESTED"
	for _, review := range after.Status.Reviews {
		newlyRequested = newlyRequested || requested(after.Status, review.Author) && !requested(before.Status, review.Author)
	}
	if newlyRequested {
		reactions = append(reactions, reactionChangesRequested)
	}
	if after.Status.Readiness == pullrequest.ReadinessReady && before.Status.Readiness != pullrequest.ReadinessReady {
		reactions = append(reactions, reactionMergeReady)
	}
	return reactions
}

// pullRequestBoundaryText is the model-facing summary. It interpolates only
// numbers and canonical values; remote names stay in the details.
func pullRequestBoundaryText(status *pullrequest.Status, reactions []pullRequestReaction) string {
	text := pullRequestStatusSummary(status)
	if len(reactions) == 0 {
		return text
	}
	reasons := make([]string, len(reactions))
	for i, reaction := range reactions {
		reasons[i] = string(reaction)
	}
	return text + " Actionable: " + strings.Join(reasons, ", ") + ". This grants no permission the user hasn't given, such as to push or merge."
}

func pullRequestStatusSummary(status *pullrequest.Status) string {
	counts := map[pullrequest.CheckState]int{}
	for _, check := range status.Checks {
		counts[check.State]++
	}
	return fmt.Sprintf(
		"Pull request #%d status changed: checks %d passed, %d pending, %d failed, %d skipped, %d canceled, %d unknown; review decision %s; required checks %s; required approvals %s; merge readiness %s.",
		status.Number, counts[pullrequest.CheckPassed], counts[pullrequest.CheckPending], counts[pullrequest.CheckFailed], counts[pullrequest.CheckSkipped], counts[pullrequest.CheckCanceled], counts[pullrequest.CheckUnknown],
		status.ReviewDecision, status.RequiredChecks, status.RequiredApprovals, status.Readiness,
	)
}

// reactToPullRequestStatus starts a turn for an actionable pull-request
// status boundary the way SendPeerMessage does for a message. It reports
// false, having recorded nothing, when it can't, and the informer then
// informs the boundary like any other.
func (m *Manager) reactToPullRequestStatus(ctx context.Context, loaded *runtime, sessionID string, boundary droids.BoundaryMessage, admit func() bool) bool {
	if err := m.beginAdmission(); err != nil {
		return false
	}
	defer m.endAdmission()
	started, err := m.startReactionTurn(ctx, loaded, sessionID, boundary, admit)
	return err == nil && started
}
