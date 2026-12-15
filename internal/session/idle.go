package session

import (
	"context"
)

// ActivityCount counts the sessions that are working and those waiting on
// their user.
type ActivityCount struct {
	Working int
	Waiting int
}

// Idle reports whether no session is working or waiting.
func (c ActivityCount) Idle() bool {
	return c.Working == 0 && c.Waiting == 0
}

// CountActivity counts activity by status.
func CountActivity(activity []SessionActivity) ActivityCount {
	var count ActivityCount
	for _, session := range activity {
		if session.Status == ActivityAwaitingResponse {
			count.Waiting++
		} else {
			count.Working++
		}
	}
	return count
}

// ActivityCount counts the sessions StopIfIdle finds busy, which a restart
// would stop.
func (m *Manager) ActivityCount(ctx context.Context) (ActivityCount, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	return m.busy(ctx)
}

// StopIfIdle stops the server taking work when no session is working or
// waiting on its user, and otherwise reports what is busy. A session is busy
// when Activity reports it, when it is temporary and runs a turn or command,
// when it is being configured, compacted, or reloaded, or when it has queued
// prompts that will start once its turn ends.
//
// Deciding and stopping are one step. Work that starts or is admitted while
// it counts makes it count again, and a server where work keeps starting is
// busy. When it returns an idle count, all later work is refused with
// ErrClosed, as after Shutdown, which the caller then calls. It never makes
// other work wait.
func (m *Manager) StopIfIdle(ctx context.Context) (ActivityCount, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	for attempt := 0; ; attempt++ {
		m.mu.Lock()
		if m.closed || m.stopping {
			m.mu.Unlock()
			return ActivityCount{}, ErrClosed
		}
		epoch := m.workEpoch
		m.mu.Unlock()

		count, err := m.busy(ctx)
		if err != nil {
			return ActivityCount{}, err
		}

		m.mu.Lock()
		if m.closed || m.stopping {
			m.mu.Unlock()
			return ActivityCount{}, ErrClosed
		}
		if m.workEpoch != epoch || m.admitting > 0 {
			m.mu.Unlock()
			if attempt < stopIfIdleAttempts {
				continue
			}
			if count.Idle() {
				count.Working = 1
			}
			return count, nil
		}
		// Every start of work checks stopping under m.mu.
		m.stopping = count.Idle()
		m.mu.Unlock()
		return count, nil
	}
}

// stopIfIdleAttempts bounds how often StopIfIdle counts again when work
// starts while it counts.
const stopIfIdleAttempts = 4

// busy counts the sessions Activity reports, and the others that would lose
// work if the server stopped: temporary sessions with a turn or bash command
// running, sessions being configured, compacted, or reloaded, and loaded
// sessions whose queued prompts, unread peer messages or undelivered task
// outcomes will start a turn, and sessions running background tasks.
func (m *Manager) busy(ctx context.Context) (ActivityCount, error) {
	activity, err := m.Activity(ctx)
	if err != nil {
		return ActivityCount{}, err
	}
	count := CountActivity(activity)
	counted := make(map[string]struct{}, len(activity))
	for _, session := range activity {
		counted[session.SessionID] = struct{}{}
	}
	working := func(id string) {
		if _, ok := counted[id]; !ok {
			counted[id] = struct{}{}
			count.Working++
		}
	}

	// Runtime locks are never acquired under Manager.mu.
	m.mu.Lock()
	loaded := make(map[string]*runtime, len(m.runtimes))
	for id, candidate := range m.runtimes {
		loaded[id] = candidate
	}
	transitioning := make([]string, 0, len(m.transitioning))
	for id := range m.transitioning {
		transitioning = append(transitioning, id)
	}
	m.mu.Unlock()
	for _, id := range transitioning {
		working(id)
	}
	for id, candidate := range loaded {
		candidate.mu.Lock()
		// A queue whose first prompt couldn't start waits on its user to
		// restore it, and it is kept across a restart.
		// Unread peer messages behind such a queue wait with it.
		queueBlocked := candidate.followUps.Count > 0 && candidate.followUps.AdmissionFailure != ""
		active := candidate.activeRun != "" ||
			candidate.followUps.Count > 0 && !queueBlocked ||
			(candidate.peerMessagesPending.Load() || candidate.taskOutcomesPending.Load()) && !queueBlocked
		candidate.mu.Unlock()
		if active {
			working(id)
		}
	}
	m.bashMu.Lock()
	for id := range m.bashActive {
		working(id)
	}
	m.bashMu.Unlock()
	// A restart would interrupt every running background task.
	for _, id := range m.sessionsRunningTasks() {
		working(id)
	}
	return count, nil
}
