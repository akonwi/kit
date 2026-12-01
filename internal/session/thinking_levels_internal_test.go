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
