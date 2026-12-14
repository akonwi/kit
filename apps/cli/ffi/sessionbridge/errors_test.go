package sessionbridge

import (
	"errors"
	"fmt"
	"testing"

	kit "github.com/akonwi/kit/api"
	protocol "github.com/akonwi/kit/api/contract"
)

func TestIncompatibleRecognizesWrappedCompatibilityFailures(t *testing.T) {
	t.Parallel()

	if !Incompatible(fmt.Errorf("watch session: %w", kit.ErrIncompatibleServer)) {
		t.Fatal("Incompatible() = false for a wrapped compatibility failure")
	}
	if Incompatible(errors.New("connection refused")) {
		t.Fatal("Incompatible() = true for a transport failure")
	}
}

func TestConflictRecognizesDeclaredConflicts(t *testing.T) {
	t.Parallel()

	if !Conflict(fmt.Errorf("submit prompt: %w", &kit.ServerError{Code: kit.ErrorConflict, Message: "operation conflicts with session state"})) {
		t.Fatal("Conflict() = false for a declared conflict")
	}
	if Conflict(&kit.ServerError{Code: kit.ErrorInvalidRequest, Message: "invalid request"}) || Conflict(errors.New("connection refused")) {
		t.Fatal("Conflict() = true for another failure")
	}
}

func TestWorkspaceFailureFindsAWrappedWorkspaceError(t *testing.T) {
	t.Parallel()

	gone := &protocol.WorkspaceError{Code: protocol.WorkspaceErrorNotFound, Message: "gone"}
	for _, err := range []error{gone, fmt.Errorf("check: %w", gone), errors.Join(errors.New("other"), gone)} {
		if got := WorkspaceFailure(err); got != gone {
			t.Fatalf("WorkspaceFailure(%v) = %v, want the workspace error", err, got)
		}
	}
	if got := WorkspaceFailure(errors.New("connection refused")); got != nil {
		t.Fatalf("WorkspaceFailure() = %v for another failure", got)
	}
}

func TestServerFailureFindsAWrappedServerError(t *testing.T) {
	t.Parallel()

	missing := &kit.ServerError{Code: kit.ErrorNotFound, Message: "provider not found"}
	for _, err := range []error{missing, fmt.Errorf("log out: %w", missing), errors.Join(errors.New("other"), missing)} {
		if got := ServerFailure(err); got != missing {
			t.Fatalf("ServerFailure(%v) = %v, want the server error", err, got)
		}
	}
	if got := ServerFailure(errors.New("connection refused")); got != nil {
		t.Fatalf("ServerFailure() = %v for another failure", got)
	}
}
