//go:build linux

package daemonctl

import (
	"context"

	"github.com/akonwi/kit/internal/apphome"
)

// startDaemon starts a detached daemon.
func startDaemon(ctx context.Context, spec daemonSpec) (stopLaunched, error) {
	return startDetached(ctx, spec)
}

// removeLauncherJob has nothing to remove: a detached daemon leaves no job.
func removeLauncherJob(context.Context, apphome.Paths) error { return nil }
