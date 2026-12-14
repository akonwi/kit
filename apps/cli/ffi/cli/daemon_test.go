package cli

import (
	"bytes"
	"context"
	"fmt"
	"testing"

	"github.com/akonwi/kit/apps/cli/ffi/servertest"
	"github.com/akonwi/kit/internal/providerlogin"
)

// startDaemon runs this home's server in process and stops it when the test
// ends.
func startDaemon(t *testing.T, home string) { startDaemonWith(t, home, nil) }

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

// runCLI runs the Go implementation of `kit server` with the arguments
// after server. Kit's command tree parses command lines in Ard, and is
// tested against testdata/command_cases.json.
func runCLI(args ...string) (int, string, string) {
	if len(args) == 0 || args[0] != "server" {
		panic(fmt.Sprintf("runCLI: only kit server runs in Go, not %q", args))
	}
	var stdout, stderr bytes.Buffer
	code := RunServer(context.Background(), args[1:], &stdout, &stderr)
	return code, stdout.String(), stderr.String()
}
