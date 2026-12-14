package clienttransport

import (
	"errors"
	"fmt"
	"testing"

	"github.com/akonwi/kit/internal/httpapi"
)

func TestAsServerBusyFindsTheBusyErrorAnywhereInTheTree(t *testing.T) {
	busy := &ServerBusyError{Activity: httpapi.ServerActivity{Working: 2, Waiting: 1}}
	for _, err := range []error{
		busy,
		fmt.Errorf("stop: %w", busy),
		errors.Join(errors.New("first"), fmt.Errorf("stop: %w", busy)),
	} {
		if found, ok := AsServerBusy(err); !ok || found != busy {
			t.Errorf("AsServerBusy(%v) = %v, %v", err, found, ok)
		}
	}
	if found, ok := AsServerBusy(errors.New("refused")); ok || found != nil {
		t.Errorf("AsServerBusy found %v in an unrelated error", found)
	}
}
