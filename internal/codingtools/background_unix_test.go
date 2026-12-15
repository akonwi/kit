//go:build darwin || linux

package codingtools

import (
	"bytes"
	"context"
	"testing"
	"time"
)

func TestALoggedCommandThatExitedIsNotReportedStopped(t *testing.T) {
	for range 20 {
		var log bytes.Buffer
		process, err := StartLoggedCommand("/bin/sh", "exit 4", t.TempDir(), "", 0, NewCappedWriter(&log, 1<<10))
		if err != nil {
			t.Fatal(err)
		}
		// The command has exited and been reaped before the stop is due.
		deadline := time.Now().Add(5 * time.Second)
		for len(process.done) == 0 && time.Now().Before(deadline) {
			time.Sleep(time.Millisecond)
		}
		ctx, cancel := context.WithCancel(t.Context())
		cancel()
		outcome, err := process.Wait(ctx)
		if err != nil || outcome.Stopped || outcome.ExitCode == nil || *outcome.ExitCode != 4 {
			t.Fatalf("outcome = %+v, %v; want exit status 4", outcome, err)
		}
	}
}
