// Package kittest provides in-process Kit protocol fixtures for client tests.
package kittest

import (
	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/droids/droidstest"
)

// Approval is a turn blocked on two independent confirmations. Declining
// the first leaves the other pending; confirming that one releases the reply.
func Approval() droidstest.Script {
	confirmed := true
	return droidstest.Script{
		droidstest.ExpectPrompt{Text: "Draft a release note"},
		droidstest.Request{Key: "details", Question: droids.Question{Kind: droids.QuestionConfirm, Title: "Include implementation details?"}},
		droidstest.Request{Key: "summary", Question: droids.Question{Kind: droids.QuestionConfirm, Title: "Include the summary?"}},
		droidstest.ExpectResponse{Key: "details", Answer: droids.Answer{Declined: true}},
		droidstest.ExpectResponse{Key: "summary", Answer: droids.Answer{Confirmed: &confirmed}},
		droidstest.TextDelta("Draft "),
		droidstest.TextDelta("is ready."),
		droidstest.Complete{},
	}
}

// PartialFailure streams visible text before the turn fails. The next prompt
// starts a separate turn, proving the failure did not poison the session.
func PartialFailure() droidstest.Script {
	return droidstest.Script{
		droidstest.ExpectPrompt{Text: "Summarize the report"},
		droidstest.TextDelta("The report "),
		droidstest.TextDelta("shows"),
		droidstest.Fail("Upstream closed mid-reply"),
		droidstest.ExpectPrompt{Text: "Try again"},
		droidstest.TextDelta("Here is the summary."),
		droidstest.Complete{},
	}
}

// ToolWithBoundaries starts with context already pending and brings in new
// context before the assistant resumes after a canned tool result.
func ToolWithBoundaries() droidstest.Script {
	return droidstest.Script{
		droidstest.Boundary{Message: droids.BoundaryMessage{ID: "initial", Kind: "fixture_note", Source: "fixture",
			Content: []droids.InputContent{droids.TextInput{Text: "Use the current inventory."}}}},
		droidstest.ExpectPrompt{Text: "Check the inventory"},
		droidstest.ToolCall{Call: droids.ToolCall{ID: "lookup-1", Name: "lookup_inventory", Arguments: []byte(`{"item":"pencil"}`)}},
		droidstest.Boundary{Message: droids.BoundaryMessage{ID: "update", Kind: "fixture_note", Source: "fixture",
			Content: []droids.InputContent{droids.TextInput{Text: "Count verified."}}}},
		droidstest.ToolResult{ID: "lookup-1", Result: droids.ToolText("12 pencils")},
		droidstest.TextDelta("There are 12 pencils."),
		droidstest.Complete{},
	}
}
