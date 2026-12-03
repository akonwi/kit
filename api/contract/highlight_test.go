package contract

import (
	"encoding/json"
	"strings"
	"testing"
)

func validHighlight() Highlight {
	return Highlight{Language: "go", Lines: [][]int{{0, 4, 0, 5, 4, 1}, {}}, Roles: []string{"keyword", "function"}}
}

func TestHighlightValidatesAgainstItsText(t *testing.T) {
	t.Parallel()
	text := "func main() {\n}\n"
	if err := validHighlight().ValidateText(text); err != nil {
		t.Fatalf("ValidateText() = %v", err)
	}
	if err := (Highlight{Language: "go", Lines: [][]int{}, Roles: []string{}}).ValidateText(""); err != nil {
		t.Fatalf("empty text: %v", err)
	}
	// "😀" is two UTF-16 code units, and "\r" stays in its line.
	astral := Highlight{Language: "go", Lines: [][]int{{0, 3, 0}}, Roles: []string{"string"}}
	if err := astral.ValidateText("😀a\r\n"); err != nil {
		t.Fatalf("astral text: %v", err)
	}
	for name, mutate := range map[string]func(*Highlight){
		"missing language":   func(h *Highlight) { h.Language = "" },
		"control language":   func(h *Highlight) { h.Language = "g\x1bo" },
		"null lines":         func(h *Highlight) { h.Lines = nil },
		"null roles":         func(h *Highlight) { h.Roles = nil },
		"null line":          func(h *Highlight) { h.Lines[1] = nil },
		"too few lines":      func(h *Highlight) { h.Lines = h.Lines[:1] },
		"too many lines":     func(h *Highlight) { h.Lines = append(h.Lines, []int{}) },
		"partial triple":     func(h *Highlight) { h.Lines[0] = h.Lines[0][:4] },
		"overlapping ranges": func(h *Highlight) { h.Lines[0][3] = 3 },
		"unordered ranges":   func(h *Highlight) { h.Lines[0] = []int{5, 4, 1, 0, 4, 0} },
		"empty range":        func(h *Highlight) { h.Lines[0][1] = 0 },
		"negative start":     func(h *Highlight) { h.Lines[0][0] = -1 },
		"past line end":      func(h *Highlight) { h.Lines[0][4] = 9 },
		"unknown role index": func(h *Highlight) { h.Lines[0][2] = 2 },
		"negative role":      func(h *Highlight) { h.Lines[0][2] = -1 },
		"duplicate role":     func(h *Highlight) { h.Roles[1] = "keyword" },
		"empty role":         func(h *Highlight) { h.Roles[1] = "" },
		"long role":          func(h *Highlight) { h.Roles[1] = strings.Repeat("r", MaxHighlightRoleBytes+1) },
	} {
		highlight := validHighlight()
		mutate(&highlight)
		if err := highlight.ValidateText(text); err == nil {
			t.Errorf("ValidateText() accepted %s", name)
		}
	}
	if err := astral.ValidateText("😀\n"); err == nil {
		t.Error("ValidateText() accepted a range past an astral character's two code units")
	}
}

func TestHighlightAcceptsRolesItDoesNotKnow(t *testing.T) {
	t.Parallel()
	highlight := Highlight{Language: "go", Lines: [][]int{{0, 1, 0}}, Roles: []string{"someFutureRole"}}
	if err := highlight.ValidateText("a"); err != nil {
		t.Fatalf("ValidateText() = %v", err)
	}
}

func TestUnhighlightedDiffsKeepTheirWireShape(t *testing.T) {
	t.Parallel()
	old, newLine := 1, 1
	page, _ := json.Marshal(FileDiffPage{Observation: validObservation(), File: DiffFileSummary{Path: "a", Change: "modified", Old: DiffSide{Kind: "regular", Mode: 0100644}, New: DiffSide{Kind: "regular", Mode: 0100644}, ContentState: "text"}, Computation: DiffComputation{State: "complete"}, Hunks: []DiffHunk{{OldStart: 1, OldCount: 1, NewStart: 1, NewCount: 1, Lines: []DiffLine{{Kind: "context", OldLine: &old, NewLine: &newLine, Content: "x"}}}}})
	if strings.Contains(string(page), "highlight") {
		t.Fatalf("file diff page = %s carries a highlight it was not asked for", page)
	}
	for name, input := range map[string]any{
		"readFileDiff": ReadFileDiffInput{TargetID: "t", TargetRevision: "r", Path: "a"},
	} {
		encoded, _ := json.Marshal(input)
		if strings.Contains(string(encoded), "highlight") {
			t.Errorf("%s request = %s sends a highlight flag it was not given", name, encoded)
		}
	}
}

func TestFileDiffHighlightCoversEachSidesPageLines(t *testing.T) {
	t.Parallel()
	one, two, three := 1, 2, 3
	page := FileDiffPage{Observation: validObservation(), File: DiffFileSummary{Path: "a.go", Change: "modified", Old: DiffSide{Kind: "regular", Mode: 0100644}, New: DiffSide{Kind: "regular", Mode: 0100644}, ContentState: "text"}, Computation: DiffComputation{State: "complete"}, Hunks: []DiffHunk{{OldStart: 1, OldCount: 2, NewStart: 1, NewCount: 2, Lines: []DiffLine{
		{Kind: "context", OldLine: &one, NewLine: &one, Content: "package a"},
		{Kind: "deletion", OldLine: &two, Content: "var x = 1"},
		{Kind: "addition", NewLine: &two, Content: "var xy = 1"},
		{Kind: "addition", NewLine: &three, Content: "go"},
	}}}}
	old, newSide := page.DiffSideLines()
	if strings.Join(old, "|") != "package a|var x = 1" || strings.Join(newSide, "|") != "package a|var xy = 1|go" {
		t.Fatalf("DiffSideLines() = %q, %q", old, newSide)
	}
	page.Highlight = &FileDiffHighlight{
		Old: &Highlight{Language: "go", Lines: [][]int{{0, 7, 0}, {0, 3, 0}}, Roles: []string{"keyword"}},
		New: &Highlight{Language: "go", Lines: [][]int{{0, 7, 0}, {4, 2, 1}, {}}, Roles: []string{"keyword", "variable"}},
	}
	if err := page.Validate(); err != nil {
		t.Fatalf("Validate() = %v", err)
	}
	page.Highlight.New.Lines = page.Highlight.New.Lines[:2]
	if err := page.Validate(); err == nil {
		t.Fatal("Validate() accepted a new side missing a line")
	}
	page.Highlight = &FileDiffHighlight{}
	if err := page.Validate(); err == nil {
		t.Fatal("Validate() accepted a highlight with neither side")
	}
}
