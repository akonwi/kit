package daemonctl

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/version"
)

// writeServerBundle writes a Kit Server bundle at path and returns its kit.
func writeServerBundle(t *testing.T, path, kitVersion string) string {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(path, "Contents", "MacOS"), 0o755); err != nil {
		t.Fatal(err)
	}
	info := `<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>` +
		`<key>CFBundleIdentifier</key><string>com.akonwi.kit.server</string>` +
		`<key>CFBundleShortVersionString</key><string>` + kitVersion + `</string>` +
		`<key>CFBundleVersion</key><string>1</string></dict></plist>`
	if err := os.WriteFile(filepath.Join(path, "Contents", "Info.plist"), []byte(info), 0o644); err != nil {
		t.Fatal(err)
	}
	executable := filepath.Join(path, "Contents", "MacOS", "kit")
	if err := os.WriteFile(executable, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return executable
}

func TestAStartRunsTheInstalledServerUnlessThisKitIsNewer(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	installedKit := writeServerBundle(t, filepath.Join(paths.ServerVersions, "0.69.0", "Kit Server.app"), "0.69.0")
	includedKit := writeServerBundle(t, filepath.Join(t.TempDir(), "Kit.app", "Contents", "Helpers", "Server.kit"), "dev")
	formula := filepath.Join(t.TempDir(), "Cellar", "kit", "bin", "kit")

	original := version.Version
	t.Cleanup(func() { version.Version = original })
	tests := []struct {
		name       string
		version    string
		executable string
		installed  bool
		err        error
	}{
		{"an older release outside", "0.68.0", formula, true, nil},
		{"the same release outside", "0.69.0", formula, true, nil},
		{"a newer release outside", "0.70.0", formula, false, ErrInstalledServerOlder},
		{"a development build outside", "dev", formula, false, nil},
		{"the kit Kit.app includes", "dev", includedKit, true, nil},
		{"an installed version", "0.69.0", installedKit, true, nil},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			version.Version = test.version
			installed, err := NewManager(paths).startsInstalled(test.executable)
			if installed != test.installed || !errors.Is(err, test.err) {
				t.Fatalf("startsInstalled = %v, %v; want %v, %v", installed, err, test.installed, test.err)
			}
		})
	}
	version.Version = "0.70.0"
	_, err := NewManager(paths).startsInstalled(formula)
	if want := "this Kit home's server is older than this kit: Kit for Mac installed Kit Server 0.69.0 in " + paths.Home +
		", and this is kit 0.70.0; update Kit for Mac, or start this kit's server in another Kit home"; err == nil || err.Error() != want {
		t.Fatalf("error = %v\nwant %s", err, want)
	}
}

func TestAStartWithoutInstalledVersionsRunsThisKit(t *testing.T) {
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	installed, err := NewManager(paths).startsInstalled(filepath.Join(t.TempDir(), "kit"))
	if installed || err != nil {
		t.Fatalf("startsInstalled = %v, %v", installed, err)
	}
}
