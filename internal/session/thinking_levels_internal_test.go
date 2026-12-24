package session

import (
	"reflect"
	"testing"

	"github.com/akonwi/kit/droids"
)

func TestGeminiThinkingLevelsCannotTurnThinkingOff(t *testing.T) {
	t.Parallel()
	for id, want := range map[string][]string{
		"gemini-4-hydrogen":     {"low", "medium", "high", "xhigh"},
		"gemini-3.5-flash-lite": {"minimal", "low", "medium", "high"},
		"gemma-4-31b-it":        {"off"},
		"gemini-2.5-flash-lite": {"low", "medium", "high"},
	} {
		model, ok := droids.GoogleModel(id)
		if !ok {
			t.Fatalf("catalog has no google/%s", id)
		}
		if got := supportedThinkingLevels(model); !reflect.DeepEqual(got, want) {
			t.Errorf("%s thinking levels = %v, want %v", id, got, want)
		}
	}
}

func TestSubQUsesSharedThinkingChoicesWithoutOff(t *testing.T) {
	t.Parallel()
	model, ok := droids.SubQModel("subq-savant-latest")
	if !ok {
		t.Fatal("missing SubQ model")
	}
	if got := supportedThinkingLevels(model); !reflect.DeepEqual(got, []string{"low", "high", "max"}) {
		t.Fatalf("levels=%v", got)
	}
	for _, level := range []string{"off", "none", "medium"} {
		if err := validateThinkingLevel(model, level); err == nil {
			t.Fatalf("accepted %q", level)
		}
	}
}
