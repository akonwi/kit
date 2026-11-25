//go:build darwin

package serverbundle

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/akonwi/kit/internal/apphome"
)

// makeBundle writes a Kit Server bundle at path.
func makeBundle(t *testing.T, path, identifier, version, build string) Bundle {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(path, "Contents", "MacOS"), 0o755); err != nil {
		t.Fatal(err)
	}
	info := `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>kit</string>
<key>CFBundleIdentifier</key><string>` + identifier + `</string>
<key>LSUIElement</key><true/>
<key>KitNested</key><dict><key>CFBundleShortVersionString</key><string>9.9.9</string></dict>
<key>CFBundleShortVersionString</key><string>` + version + `</string>
<key>CFBundleVersion</key><string>` + build + `</string>
</dict></plist>
`
	if err := os.WriteFile(filepath.Join(path, "Contents", "Info.plist"), []byte(info), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(path, "Contents", "MacOS", "kit"), []byte("#!/bin/sh\necho kit "+version+"\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	return Bundle{Path: path, Version: version, Build: build}
}

// includedBundle is a Kit Server inside a Kit.app.
func includedBundle(t *testing.T, version, build string) Bundle {
	t.Helper()
	return makeBundle(t, filepath.Join(t.TempDir(), "Kit.app", "Contents", "Helpers", "Server.kit"), Identifier, version, build)
}

func testHome(t *testing.T) apphome.Paths {
	t.Helper()
	return apphome.FromHome(filepath.Join(t.TempDir(), "home"))
}

func versionDirectories(t *testing.T, paths apphome.Paths) []string {
	t.Helper()
	entries, err := os.ReadDir(paths.ServerVersions)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, entry := range entries {
		names = append(names, entry.Name())
	}
	return names
}

func describe(bundle *Bundle) string {
	if bundle == nil {
		return "none"
	}
	return bundle.Version + "/" + bundle.Build
}

func TestReadAndEnclosingFindAKitServer(t *testing.T) {
	bundle := includedBundle(t, "0.68.0", "1400")
	link := filepath.Join(t.TempDir(), "kit")
	if err := os.Symlink(bundle.Executable(), link); err != nil {
		t.Fatal(err)
	}
	found, ok := Enclosing(link)
	if !ok || found.Version != "0.68.0" || found.Build != "1400" {
		t.Fatalf("Enclosing(%s) = %+v, %v", link, found, ok)
	}
	if want, _ := filepath.EvalSymlinks(bundle.Path); found.Path != want {
		t.Errorf("bundle path = %s, want %s", found.Path, want)
	}
	other := makeBundle(t, filepath.Join(t.TempDir(), "Other.app"), "com.example.other", "1.0.0", "1")
	if _, ok := Enclosing(other.Executable()); ok {
		t.Error("another app's executable is a Kit Server")
	}
	if _, ok := Enclosing("/usr/bin/true"); ok {
		t.Error("/usr/bin/true is a Kit Server")
	}
}

func TestInstallWaitsThenActivateMakesItCurrent(t *testing.T) {
	ctx := context.Background()
	paths := testHome(t)
	source := includedBundle(t, "0.68.0", "1400")
	installed, err := Installer{}.Install(ctx, paths, source)
	if err != nil || !installed {
		t.Fatalf("Install = %v, %v", installed, err)
	}
	state, err := Inspect(paths)
	if err != nil {
		t.Fatal(err)
	}
	if describe(state.Current) != "none" || describe(state.Waiting) != "0.68.0/1400" {
		t.Fatalf("after installing: current %s, waiting %s", describe(state.Current), describe(state.Waiting))
	}
	current, err := Activate(ctx, paths)
	if err != nil {
		t.Fatal(err)
	}
	if want := filepath.Join(paths.ServerVersions, "0.68.0", InstalledName); current.Path != want {
		t.Errorf("current = %s, want %s", current.Path, want)
	}
	if target, err := os.Readlink(paths.ServerCurrent); err != nil || target != filepath.Join("Versions", "0.68.0") {
		t.Errorf("Current links %q, %v", target, err)
	}
	if !InHome(current, paths) || InHome(source, paths) {
		t.Error("InHome tells the installed and included bundles apart wrongly")
	}
	if output, err := os.ReadFile(current.Executable()); err != nil || string(output) != "#!/bin/sh\necho kit 0.68.0\n" {
		t.Errorf("installed kit = %q, %v", output, err)
	}
}

func TestInstallKeepsOnlyTheRunningAndNewestVersions(t *testing.T) {
	ctx := context.Background()
	paths := testHome(t)
	install := func(version string) bool {
		t.Helper()
		installed, err := Installer{}.Install(ctx, paths, includedBundle(t, version, "1"))
		if err != nil {
			t.Fatal(err)
		}
		return installed
	}
	install("0.68.0")
	if _, err := Activate(ctx, paths); err != nil {
		t.Fatal(err)
	}
	if install("0.68.0") || install("0.67.0") {
		t.Fatal("installed a version that isn't newer than the current one")
	}
	if !install("0.69.0") || !install("0.70.0") || install("0.69.0") {
		t.Fatal("newer versions didn't replace the waiting one")
	}
	if got := versionDirectories(t, paths); !slices.Equal(got, []string{"0.68.0", "0.70.0"}) {
		t.Fatalf("versions = %q, want the running and the newest", got)
	}
	state, err := Inspect(paths)
	if err != nil {
		t.Fatal(err)
	}
	if describe(state.Current) != "0.68.0/1" || describe(state.Waiting) != "0.70.0/1" {
		t.Fatalf("current %s, waiting %s", describe(state.Current), describe(state.Waiting))
	}
	current, err := Activate(ctx, paths)
	if err != nil || current.Version != "0.70.0" {
		t.Fatalf("Activate = %+v, %v", current, err)
	}
	if got := versionDirectories(t, paths); !slices.Equal(got, []string{"0.70.0"}) {
		t.Fatalf("versions after activating = %q, want only the current one", got)
	}
}

func TestActivateWithoutAnInstalledVersion(t *testing.T) {
	if _, err := Activate(context.Background(), testHome(t)); !errors.Is(err, ErrNotInstalled) {
		t.Fatalf("Activate error = %v, want ErrNotInstalled", err)
	}
}

func TestADevelopmentBuildReplacesAnotherButNeverEntersTheDefaultHome(t *testing.T) {
	ctx := context.Background()
	channel := testHome(t)
	for _, build := range []string{"a", "b"} {
		installed, err := Installer{}.Install(ctx, channel, includedBundle(t, "dev", build))
		if err != nil || !installed {
			t.Fatalf("installing dev build %s = %v, %v", build, installed, err)
		}
	}
	if got := versionDirectories(t, channel); !slices.Equal(got, []string{"dev-b"}) {
		t.Fatalf("versions = %q, want the newest development build", got)
	}

	user := t.TempDir()
	t.Setenv("HOME", user)
	production := apphome.FromHome(filepath.Join(user, apphome.DefaultDirectory))
	installed, err := Installer{}.Install(ctx, production, includedBundle(t, "dev", "c"))
	if err == nil || installed {
		t.Fatalf("a development build entered the default home: %v, %v", installed, err)
	}
	if _, err := os.Stat(production.Server); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the refused install touched %s: %v", production.Server, err)
	}
}

func TestAChannelBuildNeverEntersTheDefaultHomeWhateverItsVersion(t *testing.T) {
	ctx := context.Background()
	user := t.TempDir()
	t.Setenv("HOME", user)
	production := apphome.FromHome(filepath.Join(user, apphome.DefaultDirectory))
	// A channel bundle stamped with a release-looking version.
	path := filepath.Join(t.TempDir(), "Kit Dev.app", "Contents", "Helpers", "Server.kit")
	makeBundle(t, path, Identifier, "0.99.0", "1")
	info := filepath.Join(path, "Contents", "Info.plist")
	data, err := os.ReadFile(info)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(info, []byte(strings.Replace(string(data), "<dict>\n", "<dict>\n<key>KitChannel</key><string>ci</string>\n", 1)), 0o644); err != nil {
		t.Fatal(err)
	}
	bundle, err := Read(path)
	if err != nil || bundle.Channel != "ci" {
		t.Fatalf("Read() = %+v, %v; want channel ci", bundle, err)
	}
	if installed, err := (Installer{}).Install(ctx, production, bundle); err == nil || installed {
		t.Fatalf("a channel build entered the default home: %v, %v", installed, err)
	}
	if _, err := os.Stat(production.Server); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the refused install touched %s: %v", production.Server, err)
	}
	if installed, err := (Installer{}).Install(ctx, testHome(t), bundle); err != nil || !installed {
		t.Fatalf("a channel build in its own home = %v, %v", installed, err)
	}
}

func TestInstallKeepsNothingAReleaseCheckRejects(t *testing.T) {
	ctx := context.Background()
	paths := testHome(t)
	var checked []string
	reject := Installer{Verify: func(_ context.Context, bundle string) error {
		checked = append(checked, filepath.Base(bundle))
		return errors.New("not signed")
	}}
	if installed, err := reject.Install(ctx, paths, includedBundle(t, "0.68.0", "1")); err == nil || installed {
		t.Fatalf("Install = %v, %v, want the check's failure", installed, err)
	}
	if !slices.Equal(checked, []string{InstalledName}) {
		t.Errorf("checked %q", checked)
	}
	if got := versionDirectories(t, paths); len(got) != 0 {
		t.Fatalf("a rejected copy was left: %q", got)
	}
}

func TestACurrentLinkOutsideVersionsIsRefused(t *testing.T) {
	ctx := context.Background()
	for _, target := range []string{"..", "Versions/..", "Versions/../..", "/tmp", "Versions/.install-x", "Other/0.68.0"} {
		t.Run(target, func(t *testing.T) {
			paths := testHome(t)
			if _, err := (Installer{}).Install(ctx, paths, includedBundle(t, "0.68.0", "1")); err != nil {
				t.Fatal(err)
			}
			// A valid bundle where the link points, so only the link is wrong.
			makeBundle(t, filepath.Join(paths.Server, InstalledName), Identifier, "0.67.0", "1")
			if err := os.Symlink(target, paths.ServerCurrent); err != nil {
				t.Fatal(err)
			}
			if _, err := Inspect(paths); err == nil {
				t.Fatalf("Inspect accepted Current -> %s", target)
			}
			if _, err := Activate(ctx, paths); err == nil {
				t.Fatalf("Activate accepted Current -> %s", target)
			}
			if got := versionDirectories(t, paths); !slices.Equal(got, []string{"0.68.0"}) {
				t.Fatalf("versions = %q", got)
			}
			if _, err := os.Stat(filepath.Join(paths.Server, InstalledName)); err != nil {
				t.Fatalf("activation removed what Current pointed at: %v", err)
			}
		})
	}
}

func TestTheDefaultHomeInAnotherCaseIsStillTheDefaultHome(t *testing.T) {
	user := t.TempDir()
	t.Setenv("HOME", user)
	if err := os.Mkdir(filepath.Join(user, apphome.DefaultDirectory), 0o700); err != nil {
		t.Fatal(err)
	}
	paths := apphome.FromHome(filepath.Join(user, ".KIT"))
	if installed, err := (Installer{}).Install(context.Background(), paths, includedBundle(t, "dev", "a")); err == nil || installed {
		t.Fatalf("a development build entered %s: %v, %v", paths.Home, installed, err)
	}
}

func TestAHomeNeverKeepsMoreThanTwoVersions(t *testing.T) {
	ctx := context.Background()
	paths := testHome(t)
	if _, err := (Installer{}).Install(ctx, paths, includedBundle(t, "0.68.0", "1")); err != nil {
		t.Fatal(err)
	}
	if _, err := Activate(ctx, paths); err != nil {
		t.Fatal(err)
	}
	// What interrupted installs and activations could leave behind.
	for _, leftover := range []string{"0.60.0", "0.66.0", "dev-x"} {
		makeBundle(t, filepath.Join(paths.ServerVersions, leftover, InstalledName), Identifier, "0.60.0", "1")
	}
	if _, err := (Installer{}).Install(ctx, paths, includedBundle(t, "0.69.0", "1")); err != nil {
		t.Fatal(err)
	}
	if got := versionDirectories(t, paths); !slices.Equal(got, []string{"0.68.0", "0.69.0"}) {
		t.Fatalf("after installing: %q, want the running and the waiting versions", got)
	}
	makeBundle(t, filepath.Join(paths.ServerVersions, "0.61.0", InstalledName), Identifier, "0.61.0", "1")
	if _, err := Activate(ctx, paths); err != nil {
		t.Fatal(err)
	}
	if got := versionDirectories(t, paths); !slices.Equal(got, []string{"0.69.0"}) {
		t.Fatalf("after activating: %q, want only the current version", got)
	}
	// Twenty updates later, still at most two.
	for minor := 70; minor < 90; minor++ {
		version := "0." + strconv.Itoa(minor) + ".0"
		if _, err := (Installer{}).Install(ctx, paths, includedBundle(t, version, "1")); err != nil {
			t.Fatal(err)
		}
		if got := versionDirectories(t, paths); len(got) > 2 {
			t.Fatalf("after installing %s: %q", version, got)
		}
		if minor%3 == 0 {
			if _, err := Activate(ctx, paths); err != nil {
				t.Fatal(err)
			}
		}
	}
}

func TestAppIsTheAppThatCarriesABundle(t *testing.T) {
	for path, want := range map[string]string{
		"/Applications/Kit.app/Contents/Helpers/Server.kit":    "/Applications/Kit.app",
		"/Users/me/.kit/server/Versions/0.68.0/Kit Server.app": "",
		"/Applications/Kit.app/Contents/Resources/Server.kit":  "",
		"/Users/me/Kit/Contents/Helpers/Server.kit":            "",
	} {
		if got := (Bundle{Path: path}).App(); got != want {
			t.Errorf("App() of %s = %q, want %q", path, got, want)
		}
	}
}
