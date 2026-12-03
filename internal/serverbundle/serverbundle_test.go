//go:build darwin

package serverbundle

import (
	"context"
	"errors"
	"os"
	"os/exec"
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

// unsigned installs test bundles, which no Developer ID signed.
var unsigned = Installer{Verify: func(context.Context, string) error { return nil }}

// setInfo adds key with a string value to the bundle's Info.plist.
func setInfo(t *testing.T, bundle Bundle, key, value string) Bundle {
	t.Helper()
	info := filepath.Join(bundle.Path, "Contents", "Info.plist")
	data, err := os.ReadFile(info)
	if err != nil {
		t.Fatal(err)
	}
	entry := "<dict>\n<key>" + key + "</key><string>" + value + "</string>\n"
	if err := os.WriteFile(info, []byte(strings.Replace(string(data), "<dict>\n", entry, 1)), 0o644); err != nil {
		t.Fatal(err)
	}
	read, err := Read(bundle.Path)
	if err != nil {
		t.Fatal(err)
	}
	return read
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
	installed, err := unsigned.Install(ctx, paths, source)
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
		installed, err := unsigned.Install(ctx, paths, includedBundle(t, version, "1"))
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
		installed, err := unsigned.Install(ctx, channel, includedBundle(t, "dev", build))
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
	installed, err := unsigned.Install(ctx, production, includedBundle(t, "dev", "c"))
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
	if installed, err := unsigned.Install(ctx, production, bundle); err == nil || installed {
		t.Fatalf("a channel build entered the default home: %v, %v", installed, err)
	}
	if _, err := os.Stat(production.Server); !errors.Is(err, os.ErrNotExist) {
		t.Errorf("the refused install touched %s: %v", production.Server, err)
	}
	if installed, err := unsigned.Install(ctx, testHome(t), bundle); err != nil || !installed {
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
			if _, err := unsigned.Install(ctx, paths, includedBundle(t, "0.68.0", "1")); err != nil {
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
	if installed, err := unsigned.Install(context.Background(), paths, includedBundle(t, "dev", "a")); err == nil || installed {
		t.Fatalf("a development build entered %s: %v, %v", paths.Home, installed, err)
	}
}

func TestAHomeNeverKeepsMoreThanTwoVersions(t *testing.T) {
	ctx := context.Background()
	paths := testHome(t)
	if _, err := unsigned.Install(ctx, paths, includedBundle(t, "0.68.0", "1")); err != nil {
		t.Fatal(err)
	}
	if _, err := Activate(ctx, paths); err != nil {
		t.Fatal(err)
	}
	// What interrupted installs and activations could leave behind.
	for _, leftover := range []string{"0.60.0", "0.66.0", "dev-x"} {
		makeBundle(t, filepath.Join(paths.ServerVersions, leftover, InstalledName), Identifier, "0.60.0", "1")
	}
	if _, err := unsigned.Install(ctx, paths, includedBundle(t, "0.69.0", "1")); err != nil {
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
		if _, err := unsigned.Install(ctx, paths, includedBundle(t, version, "1")); err != nil {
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

func TestInstallChecksEveryReleaseAgainstKitsDeveloperID(t *testing.T) {
	ctx := context.Background()
	for _, version := range []string{"0.71.0", "0.71.0-rc.1"} {
		paths := testHome(t)
		if installed, err := (Installer{}).Install(ctx, paths, includedBundle(t, version, "1")); err == nil || installed {
			t.Fatalf("an unsigned %s was installed: %v, %v", version, installed, err)
		} else if !strings.Contains(err.Error(), "isn't signed by Kit's Developer ID") {
			t.Fatalf("Install(%s) error = %v", version, err)
		}
		if got := versionDirectories(t, paths); len(got) != 0 {
			t.Fatalf("a rejected copy was left: %q", got)
		}
	}
	// A development build in its own home is never checked.
	if installed, err := (Installer{}).Install(ctx, testHome(t), includedBundle(t, "dev", "1")); err != nil || !installed {
		t.Fatalf("a development build = %v, %v", installed, err)
	}
}

func TestAnInstalledCopyNeverCarriesAQuarantineFlag(t *testing.T) {
	ctx := context.Background()
	paths := testHome(t)
	source := includedBundle(t, "0.71.0", "1")
	if err := Quarantine(source.Path, "Kit test"); err != nil {
		t.Fatal(err)
	}
	if err := Quarantine(source.Executable(), "Kit test"); err != nil {
		t.Fatal(err)
	}
	if found, err := Quarantined(source.Path); err != nil || found != source.Path {
		t.Fatalf("Quarantined(source) = %q, %v", found, err)
	}
	var assessed, atCheck []string
	installer := Installer{
		Assess: func(_ context.Context, bundle string) error {
			found, err := Quarantined(bundle)
			assessed = append(assessed, found)
			return err
		},
		Verify: func(_ context.Context, bundle string) error {
			found, err := Quarantined(bundle)
			atCheck = append(atCheck, found)
			return err
		},
	}
	if installed, err := installer.Install(ctx, paths, source); err != nil || !installed {
		t.Fatalf("Install = %v, %v", installed, err)
	}
	// Gatekeeper assessed the copy while it was quarantined; the flag was
	// cleared before the installed copy was checked.
	if len(assessed) != 1 || filepath.Base(assessed[0]) != InstalledName {
		t.Fatalf("assessed %q, want the quarantined copy once", assessed)
	}
	if !slices.Equal(atCheck, []string{""}) {
		t.Fatalf("the checked copy carried quarantine flags: %q", atCheck)
	}
	installedBundle := filepath.Join(paths.ServerVersions, "0.71.0", InstalledName)
	if found, err := Quarantined(installedBundle); err != nil || found != "" {
		t.Fatalf("the installed copy carries a quarantine flag on %q: %v", found, err)
	}
	if found, err := Quarantined(source.Path); err != nil || found != source.Path {
		t.Fatalf("installing changed the source's flags: %q, %v", found, err)
	}
}

func TestAQuarantinedReleaseGatekeeperRejectsIsNeverInstalled(t *testing.T) {
	ctx := context.Background()
	paths := testHome(t)
	source := includedBundle(t, "0.71.0", "1")
	if err := Quarantine(source.Path, "Kit test"); err != nil {
		t.Fatal(err)
	}
	verified := false
	installer := Installer{Verify: func(context.Context, string) error {
		verified = true
		return nil
	}}
	// The default assessment asks Gatekeeper, which rejects an unsigned
	// bundle, so the flag is never cleared from it.
	if installed, err := installer.Install(ctx, paths, source); err == nil || installed || !strings.Contains(err.Error(), "Gatekeeper rejects") {
		t.Fatalf("Install = %v, %v; want Gatekeeper's rejection", installed, err)
	}
	if verified {
		t.Error("a copy Gatekeeper rejected was checked as installed")
	}
	if got := versionDirectories(t, paths); len(got) != 0 {
		t.Fatalf("a rejected copy was left: %q", got)
	}
	// Without a flag, nothing is assessed.
	installer.Assess = func(context.Context, string) error { return errors.New("assessed") }
	if installed, err := installer.Install(ctx, paths, includedBundle(t, "0.71.0", "1")); err != nil || !installed {
		t.Fatalf("Install(unquarantined) = %v, %v", installed, err)
	}
}

func TestVerifyInstalledRefusesAQuarantinedCopy(t *testing.T) {
	ctx := context.Background()
	bundle := includedBundle(t, "0.71.0", "1")
	// An ad hoc signature, so only the quarantine flag is in question once
	// the Developer ID check is replaced.
	if output, err := exec.Command("/usr/bin/codesign", "--force", "--sign", "-", bundle.Path).CombinedOutput(); err != nil {
		t.Fatalf("codesign: %v: %s", err, output)
	}
	if err := VerifyInstalled(ctx, bundle.Path); err == nil || !strings.Contains(err.Error(), "Developer ID") {
		t.Fatalf("VerifyInstalled(ad hoc) = %v, want the Developer ID check's failure", err)
	}
	if err := Quarantine(bundle.Executable(), "Kit test"); err != nil {
		t.Fatal(err)
	}
	if found, err := Quarantined(bundle.Path); err != nil || found != bundle.Executable() {
		t.Fatalf("Quarantined = %q, %v", found, err)
	}
	if err := ClearQuarantine(bundle.Path); err != nil {
		t.Fatal(err)
	}
	if found, err := Quarantined(bundle.Path); err != nil || found != "" {
		t.Fatalf("after clearing, Quarantined = %q, %v", found, err)
	}
}

func TestExpectSeesTheNextVersionUnderTheLock(t *testing.T) {
	ctx := context.Background()
	paths := testHome(t)
	var seen []string
	expect := func(want string) Installer {
		installer := unsigned
		installer.Expect = func(next *Bundle) error {
			seen = append(seen, describe(next))
			if describe(next) != want {
				return errors.New("the home changed")
			}
			return nil
		}
		return installer
	}
	if installed, err := expect("none").Install(ctx, paths, includedBundle(t, "0.70.0", "1")); err != nil || !installed {
		t.Fatalf("Install(0.70.0) = %v, %v", installed, err)
	}
	if installed, err := expect("0.69.0/1").Install(ctx, paths, includedBundle(t, "0.71.0", "1")); err == nil || installed {
		t.Fatalf("Install(0.71.0) after the home changed = %v, %v", installed, err)
	}
	if got := versionDirectories(t, paths); !slices.Equal(got, []string{"0.70.0"}) {
		t.Fatalf("versions = %q", got)
	}
	if !slices.Equal(seen, []string{"none", "0.70.0/1"}) {
		t.Fatalf("Expect saw %q", seen)
	}
}

func TestReleaseCandidatesOrderBelowTheirRelease(t *testing.T) {
	ctx := context.Background()
	paths := testHome(t)
	for _, step := range []struct {
		version string
		want    bool
	}{
		{"0.69.2-rc.1", true}, {"0.69.1", false}, {"0.69.2-rc.2", true},
		{"0.69.2", true}, {"0.69.2-rc.3", false}, {"0.69.3-rc.1", true},
	} {
		installed, err := unsigned.Install(ctx, paths, includedBundle(t, step.version, "1"))
		if err != nil || installed != step.want {
			t.Fatalf("Install(%s) = %v, %v; want %v", step.version, installed, err, step.want)
		}
	}
	got, err := Inspect(paths)
	if err != nil || got.Next() == nil || got.Next().Version != "0.69.3-rc.1" {
		t.Fatalf("next = %+v, %v", got.Next(), err)
	}
	if got := versionDirectories(t, paths); !slices.Equal(got, []string{"0.69.3-rc.1"}) {
		t.Fatalf("versions = %q", got)
	}
}

func TestSessionProtocolIsTheSignedOne(t *testing.T) {
	for value, want := range map[string]int{"53": 53, "1": 1, "": 0, "0": 0, "-3": 0, "053": 0, " 53": 0, "x": 0} {
		bundle := includedBundle(t, "0.71.0", "1")
		if value != "" {
			bundle = setInfo(t, bundle, "KitSessionProtocol", value)
		}
		got, ok := bundle.SessionProtocol()
		if got != want || ok != (want != 0) {
			t.Errorf("SessionProtocol(%q) = %d, %v; want %d", value, got, ok, want)
		}
	}
}
