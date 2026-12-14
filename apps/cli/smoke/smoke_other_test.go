//go:build smoke && !darwin

package smoke

import (
	"testing"

	"github.com/akonwi/kit/internal/apphome"
)

// removeAgent does nothing where no launcher runs the daemon as a job.
func removeAgent(*testing.T, apphome.Paths) {}
