package droidstest

import (
	"context"
	"slices"

	"github.com/akonwi/kit/droids"
)

func (d *ScriptedDroid) planTool(call droids.ToolCall) {
	d.startMessage()
	turn := d.current
	if turn.calls == nil {
		turn.calls = make(map[droids.ToolCallID]droids.ToolCall)
	}
	turn.calls[call.ID] = call
	index := len(turn.reply.Content)
	if turn.text.Len() != 0 {
		index++
	}
	turn.reply.Content = append(turn.reply.Content, call)
	d.emit(false, droids.MessageDelta{MessageID: turn.reply.ID, Stream: droids.StreamToolCallEnd{ContentIndex: index, ToolCall: call}})
}

func (d *ScriptedDroid) finishMessage(stop droids.StopReason, failure string) droids.MessageEnvelope {
	turn := d.current
	reply := turn.reply
	if turn.text.Len() != 0 {
		reply.Content = append([]droids.AssistantContent{droids.TextContent{Text: turn.text.String()}}, reply.Content...)
	}
	reply.StopReason, reply.ErrorMessage = stop, failure
	final := d.persist(droids.MessageID(reply.ID), reply)
	d.emit(false, droids.MessageEnd{Message: reply})
	d.lifecycle("message.persisted", map[string]any{"message_id": reply.ID, "role": "assistant", "stop_reason": reply.StopReason})
	turn.reply = droids.AssistantMessage{}
	turn.text.Reset()
	return final
}

func (d *ScriptedDroid) settleTool(id droids.ToolCallID, result droids.ToolResult) {
	turn := d.current
	if turn.reply.ID != "" {
		d.finishMessage(droids.StopReasonToolUse, "")
	}
	call := turn.calls[id]
	delete(turn.calls, id)
	d.emit(false, droids.ToolExecutionStart{ToolCallID: id, ToolName: call.Name, Arguments: call.Arguments})
	message := d.persist(d.newMessageID(), droids.ToolResultMessage{ToolCallID: id, ToolName: call.Name, ProviderCallID: call.ProviderCallID,
		Content: result.Content, Details: result.Details, IsError: result.IsError, Timestamp: epoch.UnixMilli()})
	d.lifecycle("tool.completed", map[string]any{"tool_call_id": id, "provider_call_id": call.ProviderCallID, "message_id": message.ID, "is_error": result.IsError})
	d.emit(false, droids.ToolExecutionEnd{ToolCallID: id, ToolName: call.Name, Result: result, IsError: result.IsError})
}

func copyToolResult(result droids.ToolResult) droids.ToolResult {
	result.Content = slices.Clone(result.Content)
	result.Details = slices.Clone(result.Details)
	if len(result.Details) == 0 {
		result.Details = nil
	}
	return result
}

func copyBoundary(msg droids.BoundaryMessage) droids.BoundaryMessage {
	msg.Content, msg.ReceiptIDs = slices.Clone(msg.Content), slices.Clone(msg.ReceiptIDs)
	msg.Details = slices.Clone(msg.Details)
	if len(msg.Details) == 0 {
		msg.Details = nil
	}
	return msg
}

func (d *ScriptedDroid) acceptBoundary(msg droids.BoundaryMessage) {
	d.boundaries = append(d.boundaries, droids.PendingBoundarySnapshot{Message: msg, AcceptedAt: epoch})
	d.receipts[msg.ID] = droids.BoundaryStatus{Received: true, Pending: true}
	d.lifecycle("boundary.accepted", map[string]any{"id": msg.ID, "kind": msg.Kind, "source": msg.Source})
}

func (d *ScriptedDroid) consumeBoundaries() {
	d.publishBoundaryConsumption(d.materializeBoundaries())
}

func (d *ScriptedDroid) materializeBoundaries() []droids.MessageEnvelope {
	var messages []droids.MessageEnvelope
	for _, boundary := range d.boundaries {
		msg := boundary.Message
		content := append([]droids.InputContent{droids.TextInput{Text: droids.BoundaryFraming(msg.Kind, msg.Source)}}, msg.Content...)
		materialized := d.persist(d.newMessageID(), droids.ContextMessage{BoundaryID: msg.ID, Kind: msg.Kind,
			Source: msg.Source, Content: content, Details: msg.Details})
		messages = append(messages, materialized)
		d.receipts[msg.ID] = droids.BoundaryStatus{Received: true, TurnID: d.current.TurnID()}
	}
	d.boundaries = nil
	return messages
}

func (d *ScriptedDroid) publishBoundaryConsumption(messages []droids.MessageEnvelope) {
	for _, message := range messages {
		d.lifecycle("boundary.consumed", map[string]any{"message_id": message.ID, "kind": message.Message.(droids.ContextMessage).Kind})
	}
}

// BoundaryStatus reports whether the boundary is still pending or has joined a turn.
func (d *ScriptedDroid) BoundaryStatus(ctx context.Context, id string) (droids.BoundaryStatus, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if err := d.check(ctx); err != nil {
		return droids.BoundaryStatus{}, err
	}
	return d.receipts[id], nil
}

// BoundaryReceived reports whether the fake has accepted the named boundary.
func (d *ScriptedDroid) BoundaryReceived(ctx context.Context, id string) (bool, error) {
	status, err := d.BoundaryStatus(ctx, id)
	return status.Received, err
}
