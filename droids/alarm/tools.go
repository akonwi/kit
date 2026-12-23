package alarm

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/akonwi/kit/droids"
)

type setArgs struct {
	InSeconds     int64  `json:"in_seconds" jsonschema:"required,minimum=1,maximum=31536000,description=Seconds from now until the first firing"`
	RepeatSeconds int64  `json:"repeat_seconds,omitempty" jsonschema:"minimum=0,maximum=31536000,description=Seconds between firings; omit or use zero for a one-shot alarm"`
	Note          string `json:"note" jsonschema:"required,minLength=1,maxLength=2048,description=Context to give this conversation when the alarm fires"`
}

type cancelArgs struct {
	ID string `json:"id" jsonschema:"required,description=The alarm ID returned by set_alarm or list_alarms"`
}

// Tools returns opt-in set_alarm, list_alarms, and cancel_alarm tools. Calls
// only manage alarms for their own conversation and use normal tool policy.
func (s *Scheduler) Tools() []droids.AnyTool {
	return []droids.AnyTool{
		droids.MustTool(droids.Tool[setArgs]{
			Name: "set_alarm", Mode: droids.ModeSequential,
			Description: "Schedule a one-shot or recurring alarm that wakes this conversation for a new turn when it is idle.",
			Execute: func(ctx context.Context, call droids.ToolContext, args setArgs, _ droids.ToolUpdate) (droids.ToolResult, error) {
				if maxSeconds := int64(maxInterval / time.Second); args.InSeconds < 1 || args.InSeconds > maxSeconds || args.RepeatSeconds < 0 || args.RepeatSeconds > maxSeconds {
					return droids.ToolResult{}, errors.New("droids alarm: invalid delay or repeat interval")
				}
				a, err := s.Schedule(ctx, call.ConversationID, time.Now().Add(time.Duration(args.InSeconds)*time.Second), time.Duration(args.RepeatSeconds)*time.Second, args.Note)
				if err != nil {
					return droids.ToolResult{}, err
				}
				return toolResult(a)
			},
		}),
		droids.MustTool(droids.Tool[struct{}]{
			Name: "list_alarms", Mode: droids.ModeSequential,
			Description: "List pending alarms for this conversation, including IDs and next firing times.",
			Execute: func(ctx context.Context, call droids.ToolContext, _ struct{}, _ droids.ToolUpdate) (droids.ToolResult, error) {
				alarms, err := s.List(ctx, call.ConversationID)
				if err != nil {
					return droids.ToolResult{}, err
				}
				return toolResult(alarms)
			},
		}),
		droids.MustTool(droids.Tool[cancelArgs]{
			Name: "cancel_alarm", Mode: droids.ModeSequential,
			Description: "Cancel a pending alarm for this conversation by ID. It cannot undo a firing already handed to the conversation.",
			Execute: func(ctx context.Context, call droids.ToolContext, args cancelArgs, _ droids.ToolUpdate) (droids.ToolResult, error) {
				cancelled, err := s.Cancel(ctx, call.ConversationID, args.ID)
				if err != nil {
					return droids.ToolResult{}, err
				}
				return toolResult(struct {
					Cancelled bool `json:"cancelled"`
				}{cancelled})
			},
		}),
	}
}

func toolResult(value any) (droids.ToolResult, error) {
	data, err := json.Marshal(value)
	if err != nil {
		return droids.ToolResult{}, err
	}
	return droids.ToolText(string(data)), nil
}
