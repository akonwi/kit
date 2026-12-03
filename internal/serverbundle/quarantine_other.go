//go:build !darwin

package serverbundle

import "errors"

// Quarantine marks a bundle as downloaded; only macOS has the flag.
func Quarantine(string, string) error {
	return errors.New("Kit Server bundles are quarantined only on macOS")
}

// ClearQuarantine has nothing to remove outside macOS.
func ClearQuarantine(string) error { return nil }

// Quarantined finds nothing outside macOS.
func Quarantined(string) (string, error) { return "", nil }
