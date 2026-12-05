package sessionbridge

import (
	"encoding/json"
	"strings"
)

const (
	subagentMessageBoundaryKind       = "subagent_message"
	subagentInboxBoundaryKind         = "subagent_inbox"
	subagentResultBoundaryKind        = "subagent_result"
	subagentRequestResultBoundaryKind = "subagent_request_result"
)

// SubagentBoundary is a visible message or outcome exchanged with a subagent.
type SubagentBoundary struct {
	ID        string
	Kind      string
	Sender    string
	Text      string
	InReplyTo string
	Outcomes  []SubagentOutcome
}

// SubagentOutcome is one compact completed-task fact.
type SubagentOutcome struct {
	Kind    string
	Agent   string
	State   string
	Summary string
	Error   string
}

// subagentBoundary projects the current exchange records and their legacy
// predecessors. fallback is the boundary's model-facing body without its
// source line.
func subagentBoundary(id, kind, source, fallback string, raw json.RawMessage) (SubagentBoundary, bool) {
	fallback = strings.TrimSpace(fallback)
	switch kind {
	case subagentMessageBoundaryKind:
		var details struct {
			Version   int    `json:"version"`
			MessageID string `json:"messageId"`
			Sender    string `json:"sender"`
			Text      string `json:"text"`
			InReplyTo string `json:"inReplyTo"`
		}
		if id == "" {
			return SubagentBoundary{}, false
		}
		if len(raw) > 0 {
			if json.Unmarshal(raw, &details) != nil || details.Version != 1 || details.MessageID != "" && details.MessageID != id {
				return SubagentBoundary{}, false
			}
		}
		text := strings.TrimSpace(details.Text)
		if text == "" {
			text = fallback
		}
		if text == "" {
			return SubagentBoundary{}, false
		}
		sender := strings.TrimSpace(details.Sender)
		if sender == "" {
			sender = strings.TrimSpace(source)
		}
		if sender == "" {
			return SubagentBoundary{}, false
		}
		return SubagentBoundary{ID: id, Kind: "message", Sender: sender, Text: text, InReplyTo: strings.TrimSpace(details.InReplyTo)}, true

	case subagentInboxBoundaryKind:
		var details struct {
			Version int    `json:"version"`
			Kind    string `json:"kind"`
			From    string `json:"from"`
			Message string `json:"message"`
			Failure string `json:"failure"`
		}
		if id == "" || len(raw) == 0 || json.Unmarshal(raw, &details) != nil || details.Version != 1 || details.Kind != "request" && details.Kind != "reply" {
			return SubagentBoundary{}, false
		}
		failure := strings.TrimSpace(details.Failure)
		text := strings.TrimSpace(details.Message)
		if text == "" {
			text = fallback
		}
		if text == "" && failure == "" {
			return SubagentBoundary{}, false
		}
		sender := strings.TrimSpace(details.From)
		if sender == "" {
			sender = strings.TrimSpace(source)
		}
		if details.Kind == "reply" && failure != "" {
			state := "failed"
			if failure == "request expired" {
				state = "expired"
			}
			return SubagentBoundary{ID: id, Kind: "request_result", Outcomes: []SubagentOutcome{{Kind: "request", Agent: sender, State: state, Error: failure}}}, true
		}
		return SubagentBoundary{ID: id, Kind: details.Kind, Sender: sender, Text: text}, true

	case subagentResultBoundaryKind, subagentRequestResultBoundaryKind:
		var details struct {
			Version int `json:"version"`
			Items   []struct {
				Agent   string `json:"agent"`
				State   string `json:"state"`
				Summary string `json:"summary"`
				Error   string `json:"error"`
			} `json:"items"`
		}
		if id == "" || len(raw) == 0 || json.Unmarshal(raw, &details) != nil || details.Version != 2 || len(details.Items) == 0 {
			return SubagentBoundary{}, false
		}
		outcomeKind := "task"
		projectedKind := "result"
		if kind == subagentRequestResultBoundaryKind {
			outcomeKind = "request"
			projectedKind = "request_result"
		}
		outcomes := make([]SubagentOutcome, 0, len(details.Items))
		for _, item := range details.Items {
			if strings.TrimSpace(item.Agent) == "" || strings.TrimSpace(item.State) == "" {
				return SubagentBoundary{}, false
			}
			outcomes = append(outcomes, SubagentOutcome{
				Kind: outcomeKind, Agent: strings.TrimSpace(item.Agent), State: strings.TrimSpace(item.State),
				Summary: strings.TrimSpace(item.Summary), Error: strings.TrimSpace(item.Error),
			})
		}
		legacy := legacyOutcomeText(fallback, outcomeKind, outcomes)
		for index := range outcomes {
			if outcomes[index].Summary == "" && outcomes[index].Error == "" && index < len(legacy) {
				outcomes[index].Summary, outcomes[index].Error = legacy[index].Summary, legacy[index].Error
			}
		}
		return SubagentBoundary{ID: id, Kind: projectedKind, Outcomes: outcomes}, true
	}
	return SubagentBoundary{}, false
}

type legacyOutcome struct {
	Summary string
	Error   string
}

func legacyOutcomeText(text, kind string, outcomes []SubagentOutcome) []legacyOutcome {
	lines := strings.Split(text, "\n")
	starts := make([]int, 0, len(outcomes))
	next := 0
	for _, outcome := range outcomes {
		found := false
		for next < len(lines) {
			candidate := lines[next]
			next++
			matches := candidate == "Subagent "+outcome.Agent+" finished with state "+outcome.State+"."
			if kind == "request" {
				matches = strings.HasPrefix(candidate, "Subagent "+outcome.Agent+" replied to request ") && strings.HasSuffix(candidate, " with state "+outcome.State+".")
			}
			if matches {
				starts = append(starts, next-1)
				found = true
				break
			}
		}
		if !found {
			return nil
		}
	}
	result := make([]legacyOutcome, 0, len(starts))
	for index, start := range starts {
		end := len(lines)
		if index+1 < len(starts) {
			end = starts[index+1]
		}
		body := strings.TrimSpace(strings.Join(lines[start+1:end], "\n"))
		var item legacyOutcome
		if marker := strings.LastIndex(body, "\nError: "); marker >= 0 {
			item.Error = strings.TrimSpace(body[marker+len("\nError: "):])
			body = strings.TrimSpace(body[:marker])
		} else if strings.HasPrefix(body, "Error: ") {
			item.Error = strings.TrimSpace(strings.TrimPrefix(body, "Error: "))
			body = ""
		}
		if strings.HasPrefix(body, "Result: ") {
			item.Summary = strings.TrimSpace(strings.TrimPrefix(body, "Result: "))
		}
		result = append(result, item)
	}
	return result
}
