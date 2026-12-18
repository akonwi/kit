package codemode

import (
	"sync"
	"time"
)

// clock measures a run's time, leaving out time spent waiting for the
// person, and calls expire once the run has used its budget.
type clock struct {
	mu      sync.Mutex
	budget  time.Duration
	used    time.Duration
	since   time.Time // when counting last resumed; zero while not counting
	running bool      // between start and stop
	waiting int       // questions being waited for
	timer   *time.Timer
	// generation tells a timer that fires after being stopped from the one
	// running now.
	generation uint64
	expired    bool
	expire     func()
}

func newClock(budget time.Duration) *clock {
	return &clock{budget: budget}
}

// start begins counting. expire runs, at most once and on its own goroutine,
// when the budget is used.
func (c *clock) start(expire func()) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.expire = expire
	c.running = true
	c.resumeLocked()
}

// stop ends counting for good.
func (c *clock) stop() {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.pauseLocked()
	c.running = false
}

// setWaiting pauses the clock while the run waits for the person.
func (c *clock) setWaiting(waiting bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if waiting {
		c.waiting++
		if c.waiting == 1 {
			c.pauseLocked()
		}
		return
	}
	if c.waiting == 0 {
		return
	}
	c.waiting--
	if c.waiting == 0 {
		c.resumeLocked()
	}
}

// hasExpired reports whether the run used its budget.
func (c *clock) hasExpired() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.expired
}

func (c *clock) resumeLocked() {
	if !c.running || c.expired || c.waiting > 0 || !c.since.IsZero() {
		return
	}
	c.since = time.Now()
	c.generation++
	generation := c.generation
	c.timer = time.AfterFunc(c.budget-c.used, func() { c.fire(generation) })
}

func (c *clock) pauseLocked() {
	if c.since.IsZero() {
		return
	}
	c.used += time.Since(c.since)
	c.since = time.Time{}
	if c.timer != nil {
		c.timer.Stop()
		c.timer = nil
	}
}

func (c *clock) fire(generation uint64) {
	c.mu.Lock()
	if !c.running || c.expired || c.since.IsZero() || generation != c.generation {
		c.mu.Unlock()
		return
	}
	c.expired = true
	c.used = c.budget
	c.since = time.Time{}
	c.timer = nil
	expire := c.expire
	c.mu.Unlock()
	if expire != nil {
		expire()
	}
}
