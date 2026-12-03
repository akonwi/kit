// Package serverbundle installs and activates Kit Server bundles: the one
// Kit for Mac carries (ADR 0076) and the ones a server update downloads (ADR
// 0079). A Kit home holds at most two versions: the one that runs, which
// Current links, and one newer version waiting for the server to restart.
//
//	<home>/server/Versions/<version>/Kit Server.app
//	<home>/server/Current -> Versions/<version>
package serverbundle

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/selfupdate"
	"github.com/gofrs/flock"
)

const (
	// Identifier is Kit Server's bundle identifier.
	Identifier = "com.akonwi.kit.server"
	// AppIdentifier is Kit for Mac's bundle identifier.
	AppIdentifier = "com.akonwi.kit"
	// InstalledName is the name of an installed Kit Server bundle.
	InstalledName = "Kit Server.app"
	// executableName is the executable inside a Kit Server bundle.
	executableName = "kit"
	// stagingPrefix names a version being copied into Versions.
	stagingPrefix = ".install-"
	// staleStaging is how old an abandoned copy must be before it is removed.
	staleStaging = time.Hour
)

// ErrNotInstalled reports a home with no installed server version.
var ErrNotInstalled = errors.New("no Kit Server is installed in this Kit home")

// Bundle is a Kit Server bundle.
type Bundle struct {
	// Path is the bundle directory.
	Path string
	// Version is its kit version, CFBundleShortVersionString.
	Version string
	// Build is CFBundleVersion, which tells development builds apart.
	Build string
	// Commit is the source commit of its kit, KitSourceCommit, or empty.
	Commit string
	// Channel is the Kit home channel its kit is bound to, KitChannel, or
	// empty for a release.
	Channel string
	// Protocol is the session protocol its kit speaks, KitSessionProtocol,
	// or empty for a bundle that doesn't say.
	Protocol string
}

// SessionProtocol returns the session protocol the bundle's signed
// Info.plist names, or false when it names none.
func (b Bundle) SessionProtocol() (int, bool) {
	protocol, err := strconv.Atoi(b.Protocol)
	if err != nil || protocol < 1 || strconv.Itoa(protocol) != b.Protocol {
		return 0, false
	}
	return protocol, true
}

// Executable is the bundle's kit executable.
func (b Bundle) Executable() string {
	return filepath.Join(b.Path, "Contents", "MacOS", executableName)
}

// App returns the app that carries the bundle in Contents/Helpers, as
// Kit.app carries its Kit Server, or empty for a version installed in a home.
func (b Bundle) App() string {
	helpers := filepath.Dir(b.Path)
	contents := filepath.Dir(helpers)
	app := filepath.Dir(contents)
	if filepath.Base(helpers) != "Helpers" || filepath.Base(contents) != "Contents" || filepath.Ext(app) != ".app" {
		return ""
	}
	return app
}

// OpenApp opens the Kit for Mac that updates the bundle's kit: the app that
// carries it, else the one Launch Services knows by AppIdentifier.
func OpenApp(ctx context.Context, bundle Bundle) error {
	arguments := []string{"-b", AppIdentifier}
	if app := bundle.App(); app != "" {
		arguments = []string{app}
	}
	output, err := exec.CommandContext(ctx, "/usr/bin/open", arguments...).CombinedOutput()
	if err != nil {
		if message := strings.TrimSpace(string(output)); message != "" {
			return fmt.Errorf("open Kit for Mac: %s", message)
		}
		return fmt.Errorf("open Kit for Mac: %w", err)
	}
	return nil
}

// Release returns the bundle's release version, a release or a release
// candidate, or false for a development build.
func (b Bundle) Release() (selfupdate.Version, bool) {
	return selfupdate.ParseVersion(b.Version)
}

// directory names the bundle's version in Versions: the release version, or
// the version and build of a development build.
func (b Bundle) directory() string {
	if release, ok := b.Release(); ok {
		return release.String()
	}
	return sanitize(b.Version) + "-" + sanitize(b.Build)
}

// newer reports whether b should replace other: a newer release, or any
// other build where either is a development build.
func (b Bundle) newer(other Bundle) bool {
	mine, release := b.Release()
	theirs, otherRelease := other.Release()
	if release && otherRelease {
		return mine.Compare(theirs) > 0
	}
	return b.directory() != other.directory()
}

// Read reads the Kit Server bundle at path.
func Read(path string) (Bundle, error) {
	info, err := readInfo(filepath.Join(path, "Contents", "Info.plist"))
	if err != nil {
		return Bundle{}, err
	}
	if info["CFBundleIdentifier"] != Identifier {
		return Bundle{}, fmt.Errorf("%s isn't a Kit Server bundle", path)
	}
	bundle := Bundle{
		Path: path, Version: info["CFBundleShortVersionString"], Build: info["CFBundleVersion"],
		Commit: info["KitSourceCommit"], Channel: info["KitChannel"], Protocol: info["KitSessionProtocol"],
	}
	if bundle.Version == "" {
		return Bundle{}, fmt.Errorf("%s has no version", path)
	}
	return bundle, nil
}

// Enclosing returns the Kit Server bundle whose kit is executable, or false
// when executable isn't inside one.
func Enclosing(executable string) (Bundle, bool) {
	resolved, err := filepath.EvalSymlinks(executable)
	if err != nil {
		return Bundle{}, false
	}
	macOS := filepath.Dir(resolved)
	contents := filepath.Dir(macOS)
	if filepath.Base(resolved) != executableName || filepath.Base(macOS) != "MacOS" || filepath.Base(contents) != "Contents" {
		return Bundle{}, false
	}
	bundle, err := Read(filepath.Dir(contents))
	if err != nil {
		return Bundle{}, false
	}
	return bundle, true
}

// InHome reports whether bundle is a version installed in paths.
func InHome(bundle Bundle, paths apphome.Paths) bool {
	versions, err := filepath.EvalSymlinks(paths.ServerVersions)
	if err != nil {
		return false
	}
	path, err := filepath.EvalSymlinks(bundle.Path)
	if err != nil {
		return false
	}
	relative, err := filepath.Rel(versions, path)
	return err == nil && relative != "." && !strings.HasPrefix(relative, "..")
}

// Installed is a home's installed versions.
type Installed struct {
	// Current is the version that runs, or nil.
	Current *Bundle
	// Waiting is a newer version waiting for the server to restart, or nil.
	Waiting *Bundle
}

// Next is the version a start runs: the waiting one, else the current one,
// or nil when nothing is installed.
func (i Installed) Next() *Bundle {
	if i.Waiting != nil {
		return i.Waiting
	}
	return i.Current
}

// Inspect reads the versions installed in paths.
func Inspect(paths apphome.Paths) (Installed, error) {
	var installed Installed
	currentDirectory := ""
	if target, err := os.Readlink(paths.ServerCurrent); err == nil {
		directory, ok := versionLink(target)
		if !ok {
			return Installed{}, fmt.Errorf("%s links %q, not a version in Versions", paths.ServerCurrent, target)
		}
		currentDirectory = directory
		bundle, err := Read(filepath.Join(paths.ServerVersions, currentDirectory, InstalledName))
		if err != nil {
			return Installed{}, fmt.Errorf("read the current Kit Server: %w", err)
		}
		installed.Current = &bundle
	} else if !errors.Is(err, os.ErrNotExist) {
		return Installed{}, fmt.Errorf("read the current Kit Server: %w", err)
	}
	entries, err := os.ReadDir(paths.ServerVersions)
	if errors.Is(err, os.ErrNotExist) {
		return installed, nil
	}
	if err != nil {
		return Installed{}, fmt.Errorf("read installed Kit Servers: %w", err)
	}
	for _, entry := range entries {
		name := entry.Name()
		if !entry.IsDir() || name == currentDirectory || !safeComponent(name) {
			continue
		}
		bundle, err := Read(filepath.Join(paths.ServerVersions, name, InstalledName))
		if err != nil {
			continue
		}
		// Only one version waits; should several be left, the newest does.
		if installed.Waiting == nil || bundle.newer(*installed.Waiting) {
			installed.Waiting = &bundle
		}
	}
	if installed.Current != nil && installed.Waiting != nil && !installed.Waiting.newer(*installed.Current) {
		installed.Waiting = nil
	}
	return installed, nil
}

// Installer installs Kit Server bundles into a home.
type Installer struct {
	// Verify checks the installed copy of a release, or of a release
	// candidate, before it is kept. Every release is checked: nil checks it
	// with VerifyInstalled.
	Verify func(ctx context.Context, bundle string) error
	// Assess checks a release copy that carries a quarantine flag, as Kit.app
	// downloaded in a browser does, before the flag is cleared. Nil asks
	// Gatekeeper with AssessGatekeeper.
	Assess func(ctx context.Context, bundle string) error
	// Expect checks the home's next version, or nil when none is installed,
	// under the install lock before anything is copied, such as that it
	// still speaks the protocol an update was chosen for. Nil accepts any.
	Expect func(next *Bundle) error
}

// Install copies source into paths as a waiting version when it is newer
// than the version installed there, and reports whether it did. It never
// changes Current or the running server. A development build is never
// installed into the default Kit home, which is production state.
//
// The copy loses any quarantine flag source carries, such as one Kit.app's
// download left on it, since a kit that launchd runs from the home must not
// carry one (ADR 0079). A quarantined release is first assessed as a
// download, so clearing the flag never skips Gatekeeper.
func (in Installer) Install(ctx context.Context, paths apphome.Paths, source Bundle) (bool, error) {
	if runtime.GOOS != "darwin" {
		return false, errors.New("Kit Server bundles are installed only on macOS")
	}
	if _, release := source.Release(); (!release || source.Channel != "") && isDefaultHome(paths.Home) {
		return false, fmt.Errorf("a development Kit Server (%s) is never installed into %s", source.Version, paths.Home)
	}
	unlock, err := lock(ctx, paths)
	if err != nil {
		return false, err
	}
	defer unlock()
	installed, err := Inspect(paths)
	if err != nil {
		return false, err
	}
	if in.Expect != nil {
		if err := in.Expect(installed.Next()); err != nil {
			return false, err
		}
	}
	if reference := installed.Next(); reference != nil && !source.newer(*reference) {
		return false, nil
	}
	if err := os.MkdirAll(paths.ServerVersions, 0o700); err != nil {
		return false, fmt.Errorf("create %s: %w", paths.ServerVersions, err)
	}
	removeStaleStaging(paths.ServerVersions, time.Now())
	staging, err := os.MkdirTemp(paths.ServerVersions, stagingPrefix)
	if err != nil {
		return false, fmt.Errorf("stage Kit Server %s: %w", source.Version, err)
	}
	defer os.RemoveAll(staging)
	copied := filepath.Join(staging, InstalledName)
	if err := copyBundle(ctx, source.Path, copied); err != nil {
		return false, fmt.Errorf("copy Kit Server %s: %w", source.Version, err)
	}
	_, release := source.Release()
	quarantined, err := Quarantined(copied)
	if err != nil {
		return false, fmt.Errorf("copy Kit Server %s: %w", source.Version, err)
	}
	if quarantined != "" && release {
		assess := in.Assess
		if assess == nil {
			assess = AssessGatekeeper
		}
		if err := assess(ctx, copied); err != nil {
			return false, fmt.Errorf("check Kit Server %s: %w", source.Version, err)
		}
	}
	if err := ClearQuarantine(copied); err != nil {
		return false, fmt.Errorf("copy Kit Server %s: %w", source.Version, err)
	}
	if release {
		verify := in.Verify
		if verify == nil {
			verify = VerifyInstalled
		}
		if err := verify(ctx, copied); err != nil {
			return false, fmt.Errorf("check Kit Server %s: %w", source.Version, err)
		}
	}
	destination := filepath.Join(paths.ServerVersions, source.directory())
	if err := os.RemoveAll(destination); err != nil {
		return false, fmt.Errorf("replace Kit Server %s: %w", source.Version, err)
	}
	if err := os.Rename(staging, destination); err != nil {
		return false, fmt.Errorf("install Kit Server %s: %w", source.Version, err)
	}
	// Only the running version and this one are kept, whatever an
	// interrupted install or activation left behind.
	keep := []string{source.directory()}
	if installed.Current != nil {
		keep = append(keep, installed.Current.directory())
	}
	prune(paths, keep...)
	return true, nil
}

// Activate points Current at the version a start runs, removes the version
// it replaces, and returns it. Call it only while no server runs in paths,
// under the home's startup lock.
func Activate(ctx context.Context, paths apphome.Paths) (Bundle, error) {
	unlock, err := lock(ctx, paths)
	if err != nil {
		return Bundle{}, err
	}
	defer unlock()
	installed, err := Inspect(paths)
	if err != nil {
		return Bundle{}, err
	}
	next := installed.Next()
	if next == nil {
		return Bundle{}, ErrNotInstalled
	}
	if installed.Current == nil || installed.Current.directory() != next.directory() {
		link := filepath.Join(paths.Server, ".Current-"+next.directory())
		_ = os.Remove(link)
		if err := os.Symlink(filepath.Join("Versions", next.directory()), link); err != nil {
			return Bundle{}, fmt.Errorf("link Kit Server %s: %w", next.Version, err)
		}
		if err := os.Rename(link, paths.ServerCurrent); err != nil {
			_ = os.Remove(link)
			return Bundle{}, fmt.Errorf("make Kit Server %s current: %w", next.Version, err)
		}
	}
	// Every other version goes: the replaced one doesn't run, since no server
	// runs while a start activates, and a client still running its kit keeps
	// its open file. A home therefore never holds more than the running
	// version and one waiting version.
	prune(paths, next.directory())
	current := filepath.Join(paths.ServerVersions, next.directory(), InstalledName)
	activated := *next
	activated.Path = current
	return activated, nil
}

// DeveloperIDRequirement is the code requirement of Kit Server release
// builds: Apple's Developer ID intermediate and leaf markers, Kit Server's
// identifier, and Kit's team.
const DeveloperIDRequirement = `anchor apple generic and identifier "` + Identifier + `"` +
	` and certificate 1[field.1.2.840.113635.100.6.2.6] exists` +
	` and certificate leaf[field.1.2.840.113635.100.6.1.13] exists` +
	` and certificate leaf[subject.OU] = "M7B73F53MK"`

// VerifyDeveloperID checks that the bundle at path is intact and signed by
// Kit's Developer ID.
func VerifyDeveloperID(ctx context.Context, path string) error {
	output, err := exec.CommandContext(ctx, "/usr/bin/codesign", "--verify", "--strict", "--deep",
		"-R="+DeveloperIDRequirement, path).CombinedOutput()
	if err != nil {
		return fmt.Errorf("%s isn't signed by Kit's Developer ID: %s", path, strings.TrimSpace(string(output)))
	}
	return nil
}

// VerifyInstalled checks an installed copy of a Kit Server release: it is
// signed by Kit's Developer ID and carries no quarantine flag.
func VerifyInstalled(ctx context.Context, path string) error {
	if err := VerifyDeveloperID(ctx, path); err != nil {
		return err
	}
	quarantined, err := Quarantined(path)
	if err != nil {
		return err
	}
	if quarantined != "" {
		return fmt.Errorf("%s carries a quarantine flag", quarantined)
	}
	return nil
}

// AssessGatekeeper checks that Gatekeeper lets the bundle at path run, as
// it would a downloaded copy: Kit's notarized Developer ID build.
func AssessGatekeeper(ctx context.Context, path string) error {
	output, err := exec.CommandContext(ctx, "/usr/sbin/spctl", "--assess", "--type", "execute", "--verbose=2", path).CombinedOutput()
	if err != nil {
		return fmt.Errorf("Gatekeeper rejects %s: %s", path, strings.TrimSpace(string(output)))
	}
	return nil
}

// prune removes every version directory in Versions but keep, and copies
// abandoned more than staleStaging ago.
func prune(paths apphome.Paths, keep ...string) {
	entries, err := os.ReadDir(paths.ServerVersions)
	if err != nil {
		return
	}
	removeStaleStaging(paths.ServerVersions, time.Now())
	for _, entry := range entries {
		name := entry.Name()
		if !safeComponent(name) || slices.Contains(keep, name) {
			continue
		}
		_ = os.RemoveAll(filepath.Join(paths.ServerVersions, name))
	}
}

// versionLink returns the version a Current link names, which must be
// exactly Versions/<version>.
func versionLink(target string) (string, bool) {
	parent, name := filepath.Split(target)
	if filepath.Clean(parent) != "Versions" || !safeComponent(name) {
		return "", false
	}
	return name, true
}

// safeComponent reports whether name is a version directory's name: one
// path component that isn't hidden, which also excludes "." and "..".
func safeComponent(name string) bool {
	return name != "" && !strings.HasPrefix(name, ".") && !strings.ContainsAny(name, `/\`) && name == sanitize(name)
}

// lock takes the home's install lock, creating the server directory.
func lock(ctx context.Context, paths apphome.Paths) (func(), error) {
	if err := os.MkdirAll(paths.Server, 0o700); err != nil {
		return nil, fmt.Errorf("create %s: %w", paths.Server, err)
	}
	fileLock := flock.New(paths.ServerInstallLock)
	locked, err := fileLock.TryLockContext(ctx, 50*time.Millisecond)
	if err != nil {
		return nil, fmt.Errorf("wait for the Kit Server install lock: %w", err)
	}
	if !locked {
		return nil, errors.New("the Kit Server install lock was not acquired")
	}
	return func() { _ = fileLock.Unlock() }, nil
}

// copyBundle copies a bundle with ditto, which keeps its signature,
// extended attributes, and links intact.
func copyBundle(ctx context.Context, source, destination string) error {
	output, err := exec.CommandContext(ctx, "/usr/bin/ditto", source, destination).CombinedOutput()
	if err != nil {
		return fmt.Errorf("ditto: %w: %s", err, strings.TrimSpace(string(output)))
	}
	return nil
}

func removeStaleStaging(versions string, now time.Time) {
	entries, err := os.ReadDir(versions)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if !strings.HasPrefix(entry.Name(), stagingPrefix) {
			continue
		}
		if info, err := entry.Info(); err == nil && now.Sub(info.ModTime()) > staleStaging {
			_ = os.RemoveAll(filepath.Join(versions, entry.Name()))
		}
	}
}

// isDefaultHome reports whether home is ~/.kit. On macOS's usual
// case-insensitive volumes, a home that differs only in case is the same
// directory, so it counts as ~/.kit too.
func isDefaultHome(home string) bool {
	user, err := os.UserHomeDir()
	if err != nil {
		return true
	}
	production := filepath.Join(user, apphome.DefaultDirectory)
	homeInfo, homeErr := os.Stat(home)
	productionInfo, productionErr := os.Stat(production)
	if homeErr == nil && productionErr == nil {
		return os.SameFile(homeInfo, productionInfo)
	}
	return strings.EqualFold(canonical(home), canonical(production))
}

// canonical resolves path's links where it exists, or cleans it.
func canonical(path string) string {
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		return resolved
	}
	if absolute, err := filepath.Abs(path); err == nil {
		return absolute
	}
	return filepath.Clean(path)
}

// sanitize keeps a version or build usable as one directory name.
func sanitize(value string) string {
	if value == "" {
		return "unknown"
	}
	return strings.Map(func(r rune) rune {
		switch {
		case r >= 'a' && r <= 'z', r >= 'A' && r <= 'Z', r >= '0' && r <= '9', r == '.', r == '-', r == '_':
			return r
		default:
			return '_'
		}
	}, value)
}

// readInfo reads the string values of an XML property list's top-level
// dictionary.
func readInfo(path string) (map[string]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	decoder := xml.NewDecoder(bytes.NewReader(data))
	values := map[string]string{}
	depth := 0
	key := ""
	for {
		token, err := decoder.Token()
		if errors.Is(err, io.EOF) {
			return values, nil
		}
		if err != nil {
			return nil, fmt.Errorf("read %s: %w", path, err)
		}
		switch element := token.(type) {
		case xml.StartElement:
			depth++
			if depth != 3 {
				continue
			}
			switch element.Name.Local {
			case "key":
				var text string
				if err := decoder.DecodeElement(&text, &element); err != nil {
					return nil, fmt.Errorf("read %s: %w", path, err)
				}
				depth--
				key = text
			case "string":
				var text string
				if err := decoder.DecodeElement(&text, &element); err != nil {
					return nil, fmt.Errorf("read %s: %w", path, err)
				}
				depth--
				if key != "" {
					values[key] = text
				}
				key = ""
			default:
				key = ""
			}
		case xml.EndElement:
			depth--
		}
	}
}
