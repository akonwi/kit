package alarm

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"time"

	"github.com/akonwi/kit/droids"
)

type occurrence struct {
	id                 string
	conversation       droids.ConversationID
	due, repeatSeconds int64
	note               string
}

func (s *Scheduler) run(ctx context.Context) {
	// Use one timer. Recheck wall time periodically in case the system clock moves.
	timer := time.NewTimer(time.Minute)
	defer timer.Stop()
	for ctx.Err() == nil {
		var o occurrence
		err := s.db.QueryRowContext(ctx, `UPDATE alarms SET delivering = 1
   WHERE id = (SELECT id FROM alarms WHERE delivering = 0 AND try_at <= ? ORDER BY try_at, id LIMIT 1)
   RETURNING id, conversation, due, repeat_seconds, note`, time.Now().UnixMilli()).
			Scan(&o.id, &o.conversation, &o.due, &o.repeatSeconds, &o.note)
		switch {
		case err == nil:
			s.dispatch(ctx, o)
		case errors.Is(err, sql.ErrNoRows):
			delay := time.Minute
			var next sql.NullInt64
			if err := s.db.QueryRowContext(ctx, `SELECT min(try_at) FROM alarms WHERE delivering = 0`).Scan(&next); err != nil {
				s.warn(ctx, "read next alarm", "error", err)
				delay = retryBusy
			} else if next.Valid {
				delay = min(delay, time.Until(time.UnixMilli(next.Int64)))
			}
			timer.Reset(delay)
			select {
			case <-ctx.Done():
			case <-s.wake:
			case <-timer.C:
			}
		default:
			s.warn(ctx, "claim alarm", "error", err)
			timer.Reset(retryBusy)
			select {
			case <-ctx.Done():
			case <-timer.C:
			}
		}
	}
}

func (s *Scheduler) dispatch(ctx context.Context, o occurrence) {
	if ctx.Err() != nil {
		return
	}
	valid := o.repeatSeconds >= 0 && o.repeatSeconds <= int64(maxInterval/time.Second) &&
		validConversation(o.conversation) && validNote(o.note) && time.UnixMilli(o.due).Year() >= 1 && time.UnixMilli(o.due).Year() <= 9999
	var err error
	if valid {
		delivery, cancel := context.WithTimeout(ctx, deliveryTimeout)
		err = s.deliver(delivery, o)
		cancel()
	} else {
		s.warn(ctx, "discard invalid alarm", "alarm_id", o.id)
		// Delete unusable data without invoking the loader or recurrence arithmetic.
		o.repeatSeconds = 0
	}
	now := time.Now()
	// Finalize without repeating the callback on a transient database error. A
	// crash here retries the same boundary ID; the Droid records its receipt at queue admission.
	for ctx.Err() == nil {
		if finishErr := s.finish(ctx, o, now, err); finishErr == nil {
			return
		} else {
			s.warn(ctx, "finalize alarm", "alarm_id", o.id, "error", finishErr)
		}
		timer := time.NewTimer(retryBusy)
		select {
		case <-ctx.Done():
		case <-timer.C:
		}
		timer.Stop()
	}
}

func (s *Scheduler) deliver(ctx context.Context, o occurrence) error {
	details, err := json.Marshal(Alarm{ID: o.id, At: time.UnixMilli(o.due).UTC(), RepeatSeconds: o.repeatSeconds, Note: o.note})
	if err != nil {
		return err
	}
	boundary := droids.BoundaryMessage{
		ID: fmt.Sprintf("%s:%d", o.id, o.due), Kind: "alarm", Source: "scheduler",
		Content: []droids.InputContent{droids.TextInput{Text: o.note}}, Details: details,
	}
	var called bool
	var deliveryErr error
	err = s.withDroid(ctx, o.conversation, func(d *droids.Droid) error {
		if called {
			return errors.New("droids alarm: loader called deliver more than once")
		}
		called = true
		snapshot, err := d.Snapshot(ctx, droids.SnapshotOptions{RecentMessageLimit: 1})
		if err != nil {
			deliveryErr = err
			return err
		}
		if snapshot.Conversation.ID != o.conversation {
			deliveryErr = errors.New("droids alarm: loader returned a different conversation")
			return deliveryErr
		}
		_, deliveryErr = d.EnqueueBoundary(ctx, boundary)
		if errors.Is(deliveryErr, droids.ErrDuplicateBoundary) {
			deliveryErr = nil
		}
		return deliveryErr
	})
	if err != nil {
		return err
	}
	if !called {
		return errors.New("droids alarm: loader did not deliver the alarm")
	}
	return deliveryErr
}

func (s *Scheduler) finish(ctx context.Context, o occurrence, now time.Time, deliveryErr error) error {
	if errors.Is(deliveryErr, ErrConversationGone) {
		_, err := s.db.ExecContext(ctx, `DELETE FROM alarms WHERE conversation = ?`, o.conversation)
		return err
	}
	if deliveryErr != nil {
		delay := retryBusy
		if !errors.Is(deliveryErr, droids.ErrBusy) {
			delay = retryFailed
			s.warn(ctx, "deliver alarm", "alarm_id", o.id, "error", deliveryErr)
		}
		_, err := s.db.ExecContext(ctx, `UPDATE alarms SET delivering = 0, try_at = ? WHERE id = ?`, now.Add(delay).UnixMilli(), o.id)
		return err
	}
	if o.repeatSeconds == 0 {
		_, err := s.db.ExecContext(ctx, `DELETE FROM alarms WHERE id = ?`, o.id)
		return err
	}
	due := nextDue(o.due, o.repeatSeconds*1000, now.UnixMilli())
	_, err := s.db.ExecContext(ctx, `UPDATE alarms SET delivering = 0, due = ?, try_at = ? WHERE id = ?`, due, due, o.id)
	return err
}

func nextDue(due, interval, now int64) int64 {
	return due + (max(0, now-due)/interval+1)*interval
}

func (s *Scheduler) warn(ctx context.Context, message string, args ...any) {
	if ctx.Err() == nil {
		s.logger.WarnContext(ctx, "droids alarm: "+message, args...)
	}
}
