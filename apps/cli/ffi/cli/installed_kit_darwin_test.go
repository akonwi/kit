//go:build darwin

package cli

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/serverbundle"
)

func writeIncludedServer(t *testing.T, kitVersion string) serverbundle.Bundle {
	t.Helper()
	path := filepath.Join(t.TempDir(), "Kit.app", "Contents", "Helpers", "Server.kit")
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
	if err := os.WriteFile(filepath.Join(path, "Contents", "MacOS", "kit"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	bundle, err := serverbundle.Read(path)
	if err != nil {
		t.Fatal(err)
	}
	return bundle
}

// An installed kit that starts the server activates a waiting version and
// removes its own; it then runs the new current kit.
func TestAnInstalledKitThatAStartReplacedRunsTheCurrentOne(t *testing.T) {
	ctx := context.Background()
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	if _, err := (serverbundle.Installer{}).Install(ctx, paths, writeIncludedServer(t, "0.68.0")); err != nil {
		t.Fatal(err)
	}
	if _, err := serverbundle.Activate(ctx, paths); err != nil {
		t.Fatal(err)
	}
	if _, ok := currentKit(paths, "0.68.0", "unknown"); ok {
		t.Fatal("the current kit runs another in its place")
	}
	if _, err := (serverbundle.Installer{}).Install(ctx, paths, writeIncludedServer(t, "0.69.0")); err != nil {
		t.Fatal(err)
	}
	if _, err := serverbundle.Activate(ctx, paths); err != nil {
		t.Fatal(err)
	}
	// Its own version is gone, but its build identifies it.
	executable, ok := currentKit(paths, "0.68.0", "unknown")
	if want := filepath.Join(paths.ServerVersions, "0.69.0", serverbundle.InstalledName, "Contents", "MacOS", "kit"); !ok || executable != want {
		t.Fatalf("currentKit = %q, %v; want %s", executable, ok, want)
	}
	if _, ok := currentKit(paths, "0.69.0", "unknown"); ok {
		t.Fatal("the new current kit runs another in its place")
	}
}
