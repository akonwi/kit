package contract

import (
	"fmt"
	"testing"
)

func TestSessionDeletionLookupBounds(t *testing.T) {
	id := func(n int) string { return fmt.Sprintf("session_%032x", n) }
	full := make([]string, MaxSessionDeletionLookup)
	for index := range full {
		full[index] = id(index)
	}
	for _, test := range []struct {
		name  string
		input SessionDeletionLookupInput
		valid bool
	}{
		{"one", SessionDeletionLookupInput{SessionIDs: []string{id(1)}}, true},
		{"full", SessionDeletionLookupInput{SessionIDs: full}, true},
		{"empty", SessionDeletionLookupInput{SessionIDs: []string{}}, false},
		{"too many", SessionDeletionLookupInput{SessionIDs: append(append([]string(nil), full...), id(999))}, false},
		{"invalid", SessionDeletionLookupInput{SessionIDs: []string{"session_x"}}, false},
	} {
		if err := test.input.Validate(); (err == nil) != test.valid {
			t.Errorf("%s: Validate() = %v, want valid %v", test.name, err, test.valid)
		}
	}
}

func TestSessionDeletionLookupResultNamesOnlyAskedSessions(t *testing.T) {
	asked := SessionDeletionLookupInput{SessionIDs: []string{"session_" + fmt.Sprintf("%032x", 1), "session_" + fmt.Sprintf("%032x", 2)}}
	for _, test := range []struct {
		name   string
		result SessionDeletionLookupResult
		valid  bool
	}{
		{"none", SessionDeletionLookupResult{Deleted: []string{}}, true},
		{"asked", SessionDeletionLookupResult{Deleted: []string{asked.SessionIDs[1]}}, true},
		{"missing list", SessionDeletionLookupResult{}, false},
		{"not asked", SessionDeletionLookupResult{Deleted: []string{"session_" + fmt.Sprintf("%032x", 3)}}, false},
		{"repeated", SessionDeletionLookupResult{Deleted: []string{asked.SessionIDs[0], asked.SessionIDs[0]}}, false},
		{"invalid", SessionDeletionLookupResult{Deleted: []string{"nope"}}, false},
	} {
		if err := test.result.ValidateFor(asked); (err == nil) != test.valid {
			t.Errorf("%s: ValidateFor() = %v, want valid %v", test.name, err, test.valid)
		}
	}
}

func TestSessionDeletedNamesAValidSession(t *testing.T) {
	if err := (SessionDeleted{SessionID: fmt.Sprintf("session_%032x", 1)}).Validate(); err != nil {
		t.Fatal(err)
	}
	if err := (SessionDeleted{SessionID: "session_"}).Validate(); err == nil {
		t.Fatal("a deletion naming an invalid session validated")
	}
}
