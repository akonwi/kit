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
	count, _, err := m.busy(ctx)
	return count, err
}

// StopIfIdle stops admitting work when no session is working or waiting on
// its user, and otherwise reports what is busy. A session is busy when
// Activity reports it, when it is temporary and runs a turn or command, when
// it is being configured, compacted, or reloaded, or when it has queued
// prompts that will start once its turn ends.
//
// The check and the stop are one step: new prompts, bash commands, and
// plugin messages wait while it runs, and work that starts any other way
// meanwhile makes the server busy. When it returns an idle count, all later
// work is refused with ErrClosed, as after Shutdown, which the caller then
// calls. When it returns a busy count, admission resumes. An admission that
// doesn't finish before ctx ends counts as working.
func (m *Manager) StopIfIdle(ctx context.Context) (ActivityCount, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	gate, err := m.holdAdmissions(ctx)
	if err != nil {
		return ActivityCount{}, err
	}
	defer func() {
		m.mu.Lock()
		m.admissionGate = nil
		m.mu.Unlock()
		close(gate)
	}()

	// Admissions in progress finish, and set their session's activity,
	// before it is read.
	m.mu.Lock()
	var settled chan struct{}
	if m.admitting > 0 {
		settled = make(chan struct{})
		m.admissionsSettled = settled
	}
	m.mu.Unlock()
	if settled != nil {
		select {
		case <-settled:
		case <-ctx.Done():
			m.mu.Lock()
			m.admissionsSettled = nil
			m.mu.Unlock()
			// Admitted work is starting in some session, though which isn't
			// known.
			count, _, err := m.busy(context.WithoutCancel(ctx))
			if err != nil {
				return ActivityCount{}, err
			}
			if count.Idle() {
				count.Working = 1
			}
			return count, nil
		}
	}

	// A turn that starts while sessions are counted, such as a subagent's
	// result or a peer's query arriving, is counted again.
	for attempt := 0; ; attempt++ {
		m.mu.Lock()
		launches := m.launches
		m.mu.Unlock()
		count, counted, err := m.busy(ctx)
		if err != nil {
			return ActivityCount{}, err
		}
		m.mu.Lock()
		if m.closed {
			m.mu.Unlock()
			return ActivityCount{}, ErrClosed
		}
		if m.launches != launches {
			m.mu.Unlock()
			if attempt < 3 {
				continue
			}
			// Work keeps starting, so the server is busy.
			if count.Idle() {
				count.Working = 1
			}
			return count, nil
		}
		// A transition that started after the count was taken.
		for id := range m.transitioning {
			if _, ok := counted[id]; !ok {
				counted[id] = struct{}{}
				count.Working++
			}
		}
		// Deciding and stopping are one step under m.mu, which every start
		// of work checks.
		m.stopping = count.Idle()
		m.mu.Unlock()
		return count, nil
	}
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
// running, sessions being configured, compacted, or reloaded, and loaded
// sessions whose queued prompts will start a turn. It returns the sessions
// it counted.
func (m *Manager) busy(ctx context.Context) (ActivityCount, map[string]struct{}, error) {
	activity, err := m.Activity(ctx)
	if err != nil {
		return ActivityCount{}, nil, err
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
	return count, counted, nil
}
