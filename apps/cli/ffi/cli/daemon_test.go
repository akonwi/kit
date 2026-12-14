package cli

import (
	"testing"

	"github.com/akonwi/kit/apps/cli/ffi/servertest"
	"github.com/akonwi/kit/internal/providerlogin"
)

// startDaemonWith runs this home's server in process with provider login
// flows, the real ones when nil, and stops it when the test ends.
func startDaemonWith(t *testing.T, home string, flows *providerlogin.Flows) {
	t.Helper()
	server, err := servertest.Start(home, flows)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := server.Stop(); err != nil {
			t.Error(err)
		}
	})
}
