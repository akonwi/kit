package droids

import (
	"bytes"
	"encoding/json"
	"fmt"
)

// repeatedToolFailure returns an error when the turn's context shows the
// model making the same failing tool call, with the same arguments, as many
// times in a row as the execution policy allows. A success of that call
// starts its count again. The count is read from the durable context, so it
// survives recovery.
func (rt *sdkRuntime) repeatedToolFailure(turnID TurnID) error {
	rt.mu.Lock()
	defer rt.mu.Unlock()
	limit := rt.config.Execution.MaxRepeatedToolFailures
	if limit <= 0 || rt.state.TurnID != turnID {
		return nil
	}
	name, count := longestFailureStreak(rt.state.Context, turnID)
	if count < limit {
		return nil
	}
	return fmt.Errorf("The model made the same failing %s call %d times in a row, so the turn stopped. Ask it to try another way.", name, count)
}

// longestFailureStreak returns the tool whose identical call failed the
// most times in a row in the turn, and how many.
func longestFailureStreak(context []wireMessageEnvelope, turnID TurnID) (string, int) {
	type call struct{ name, key string }
	calls := map[ToolCallID]call{}
	streaks := map[string]int{}
	bestName, best := "", 0
	for _, envelope := range context {
		if envelope.TurnID != turnID {
			continue
		}
		switch envelope.Message.Role {
		case RoleAssistant:
			for _, content := range envelope.Message.Content {
				if content.Type == "tool_call" {
					calls[content.ID] = call{name: content.Name, key: content.Name + "\x00" + canonicalArguments(content.Arguments)}
				}
			}
		case RoleToolResult:
			made, ok := calls[envelope.Message.ToolCallID]
			if !ok {
				continue
			}
			if !envelope.Message.IsError {
				streaks[made.key] = 0
				continue
			}
			streaks[made.key]++
			if streaks[made.key] > best {
				bestName, best = made.name, streaks[made.key]
			}
		}
	}
	return bestName, best
}

// canonicalArguments makes arguments that differ only in spacing or member
// order compare equal.
func canonicalArguments(raw []byte) string {
	var value any
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	if decoder.Decode(&value) != nil {
		return string(raw)
	}
	encoded, err := json.Marshal(value)
	if err != nil {
		return string(raw)
	}
	return string(encoded)
}
