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

// StopIfIdle stops admitting work when no session is working or waiting on
// its user, and otherwise reports what is busy. A session is busy when
// Activity reports it, or when it has queued prompts that will start once
// its turn ends.
//
// The check and the stop are one step: new prompts, bash commands, and
// plugin messages wait while it runs, and a turn started by anything else
// meanwhile makes the server busy. When it returns an idle count, every
// later admission fails with ErrClosed, as after Shutdown, which the caller
// then calls. When it returns a busy count, admission resumes.
func (m *Manager) StopIfIdle(ctx context.Context) (ActivityCount, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	gate, err := m.holdAdmissions(ctx)
	if err != nil {
		return ActivityCount{}, err
	}
	stopped := false
	defer func() {
		m.mu.Lock()
		m.admissionGate = nil
		if stopped {
			m.stopping = true
		}
		m.mu.Unlock()
		close(gate)
	}()

	// Admissions already in flight finish, and set their session's
	// activity, before it is read. They are bounded by their own requests.
	m.admissions.Wait()
	m.mu.Lock()
	launches := m.launches
	m.mu.Unlock()

	count, err := m.busy(ctx)
	if err != nil {
		return ActivityCount{}, err
	}
	m.mu.Lock()
	if m.closed {
		m.mu.Unlock()
		return ActivityCount{}, ErrClosed
	}
	if m.launches != launches {
		// A turn started after the count was taken, such as a subagent's
		// result or a peer's query arriving.
		count.Working++
	}
	stopped = count.Idle()
	m.mu.Unlock()
	return count, nil
}

// holdAdmissions makes new admissions wait until the returned gate closes.
// It waits for any other hold to end first.
func (m *Manager) holdAdmissions(ctx context.Context) (chan struct{}, error) {
	for {
		m.mu.Lock()
		if m.closed || m.stopping {
			m.mu.Unlock()
			return nil, ErrClosed
		}
		held := m.admissionGate
		if held == nil {
			gate := make(chan struct{})
			m.admissionGate = gate
			m.mu.Unlock()
			return gate, nil
		}
		m.mu.Unlock()
		select {
		case <-held:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
}

// busy counts the sessions Activity reports, and the others that would lose
// work if the server stopped: temporary sessions with a turn or bash command
// running, and loaded sessions whose queued prompts will start a turn.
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
	m.mu.Unlock()
	for id, candidate := range loaded {
		candidate.mu.Lock()
		// A queue whose first prompt couldn't start waits on its user to
		// restore it, and it is kept across a restart.
		active := candidate.activeRun != "" ||
			candidate.followUps.Count > 0 && candidate.followUps.AdmissionFailure == ""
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
	return count, nil
}
