//go:build darwin

package serverupdate

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/selfupdate"
	"github.com/akonwi/kit/internal/serverbundle"
	"github.com/akonwi/kit/internal/serverfeed"
	"github.com/gofrs/flock"
)

func infoPlist(version, protocol string, extra string) string {
	protocolEntry := ""
	if protocol != "" {
		protocolEntry = `<key>KitSessionProtocol</key><string>` + protocol + `</string>`
	}
	return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>kit</string>
<key>CFBundleIdentifier</key><string>com.akonwi.kit.server</string>
<key>CFBundleShortVersionString</key><string>` + version + `</string>
<key>CFBundleVersion</key><string>1</string>
` + protocolEntry + extra + `
</dict></plist>
`
}

// installVersion installs an unsigned Kit Server into paths and makes it
// current.
func installVersion(t *testing.T, paths apphome.Paths, version, protocol string, current bool) {
	t.Helper()
	source := filepath.Join(t.TempDir(), "Kit.app", "Contents", "Helpers", "Server.kit")
	if err := os.MkdirAll(filepath.Join(source, "Contents", "MacOS"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(source, "Contents", "Info.plist"), []byte(infoPlist(version, protocol, "")), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(source, "Contents", "MacOS", "kit"), []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	bundle, err := serverbundle.Read(source)
	if err != nil {
		t.Fatal(err)
	}
	if installed, err := unchecked.Install(context.Background(), paths, bundle); err != nil || !installed {
		t.Fatalf("install %s: %v, %v", version, installed, err)
	}
	if current {
		if _, err := serverbundle.Activate(context.Background(), paths); err != nil {
			t.Fatal(err)
		}
	}
}

// unchecked installs test bundles, which no Developer ID signed, checking
// only that the installed copy carries no quarantine flag.
var unchecked = serverbundle.Installer{Verify: func(_ context.Context, bundle string) error {
	if found, err := serverbundle.Quarantined(bundle); err != nil || found != "" {
		return errors.Join(err, errors.New(found+" carries a quarantine flag"))
	}
	return nil
}}

type entry struct {
	name, body string
	mode       os.FileMode
}

func archiveOf(t *testing.T, entries ...entry) []byte {
	t.Helper()
	var buffer bytes.Buffer
	writer := zip.NewWriter(&buffer)
	for _, e := range entries {
		header := &zip.FileHeader{Name: e.name, Method: zip.Deflate}
		mode := e.mode
		if mode == 0 {
			mode = 0o644
			if strings.HasSuffix(e.name, "/") {
				mode = os.ModeDir | 0o755
			}
		}
		header.SetMode(mode)
		file, err := writer.CreateHeader(header)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := file.Write([]byte(e.body)); err != nil {
			t.Fatal(err)
		}
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

const root = "Kit Server.app/"

func serverEntries(version, protocol string) []entry {
	return []entry{
		{name: root}, {name: root + "Contents/"}, {name: root + "Contents/MacOS/"}, {name: root + "Contents/_CodeSignature/"},
		{name: root + "Contents/Info.plist", body: infoPlist(version, protocol, "")},
		{name: root + "Contents/MacOS/kit", body: "#!/bin/sh\necho kit " + version + "\n", mode: 0o755},
		{name: root + "Contents/_CodeSignature/CodeResources", body: "signature"},
		{name: root + "Contents/CodeResources", body: "ticket"},
	}
}

func digestOf(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

// release is a Kit release on the fake GitHub.
type release struct {
	tag        string
	prerelease bool
	draft      bool
	archive    []byte
	// digest is GitHub's digest of the asset; empty is the archive's.
	digest string
	// served replaces the bytes downloaded, when set.
	served  []byte
	noAsset bool
}

// world is a fake feed and GitHub.
type world struct {
	t         *testing.T
	feed      string
	releases  map[string]*release
	downloads []string
	server    *httptest.Server
}

func newWorld(t *testing.T) *world {
	w := &world{t: t, releases: map[string]*release{}}
	w.server = httptest.NewServer(http.HandlerFunc(w.serve))
	t.Cleanup(w.server.Close)
	return w
}

func (w *world) serve(response http.ResponseWriter, request *http.Request) {
	path := request.URL.Path
	switch {
	case path == "/kit/server.json":
		if w.feed == "" {
			http.NotFound(response, request)
			return
		}
		_, _ = response.Write([]byte(w.feed))
	case strings.HasPrefix(path, "/api/repos/akonwi/kit/releases/tags/"):
		r, ok := w.releases[strings.TrimPrefix(path, "/api/repos/akonwi/kit/releases/tags/")]
		if !ok {
			http.NotFound(response, request)
			return
		}
		digest := r.digest
		if digest == "" {
			digest = digestOf(r.archive)
		}
		assets := []map[string]any{{"name": "kit_" + r.tag + "_darwin_arm64.tar.gz", "size": 10, "digest": "sha256:" + strings.Repeat("0", 64), "state": "uploaded"}}
		if !r.noAsset {
			assets = append(assets, map[string]any{"name": AssetName(r.tag), "size": len(r.archive), "digest": "sha256:" + digest, "state": "uploaded",
				"browser_download_url": "https://elsewhere.invalid/" + AssetName(r.tag)})
		}
		_ = json.NewEncoder(response).Encode(map[string]any{"tag_name": r.tag, "draft": r.draft, "prerelease": r.prerelease, "assets": assets})
	case strings.HasPrefix(path, "/download/akonwi/kit/releases/download/"):
		parts := strings.Split(strings.TrimPrefix(path, "/download/akonwi/kit/releases/download/"), "/")
		r, ok := w.releases[parts[0]]
		if !ok || len(parts) != 2 || parts[1] != AssetName(r.tag) {
			http.NotFound(response, request)
			return
		}
		w.downloads = append(w.downloads, parts[0])
		body := r.archive
		if r.served != nil {
			body = r.served
		}
		_, _ = response.Write(body)
	default:
		http.NotFound(response, request)
	}
}

// publish adds a release of version on protocol and its feed item.
func (w *world) publish(version, protocol string) *release {
	tag := "v" + version
	r := &release{tag: tag, prerelease: strings.Contains(version, "-rc."), archive: archiveOf(w.t, serverEntries(version, protocol)...)}
	w.releases[tag] = r
	return r
}

func (w *world) setFeed(items ...string) {
	w.feed = `{"servers":[` + strings.Join(items, ",") + `]}`
}

func feedItem(version string, protocol int, digest string) string {
	channel := "stable"
	if strings.Contains(version, "-rc.") {
		channel = "beta"
	}
	encoded, _ := json.Marshal(map[string]any{"version": version, "tag": "v" + version, "protocol": protocol, "channel": channel, "sha256": digest})
	return string(encoded)
}

func (w *world) item(version string, protocol int) string {
	return feedItem(version, protocol, digestOf(w.releases["v"+version].archive))
}

// fakeCheck stands in for CheckDownload, which needs Kit's Developer ID: it
// quarantines the download as the real check does, and checks its
// Info.plist.
func fakeCheck(ctx context.Context, bundle string, item serverfeed.Item) error {
	if err := serverbundle.Quarantine(bundle, downloadAgent); err != nil {
		return err
	}
	return CheckInfo(bundle, item)
}

func (w *world) updater(paths apphome.Paths) Updater {
	return Updater{
		Paths:       paths,
		Feed:        serverfeed.Fetcher{URL: w.server.URL + "/kit/server.json"},
		APIURL:      w.server.URL + "/api",
		DownloadURL: w.server.URL + "/download",
		Check:       fakeCheck,
		Installer:   unchecked,
	}
}

func testHome(t *testing.T) apphome.Paths {
	t.Helper()
	return apphome.FromHome(filepath.Join(t.TempDir(), "home"))
}

func describeHome(t *testing.T, paths apphome.Paths) string {
	t.Helper()
	installed, err := serverbundle.Inspect(paths)
	if err != nil {
		t.Fatal(err)
	}
	name := func(bundle *serverbundle.Bundle) string {
		if bundle == nil {
			return "-"
		}
		return bundle.Version
	}
	return name(installed.Current) + " " + name(installed.Waiting)
}

func leftovers(t *testing.T, paths apphome.Paths) []string {
	t.Helper()
	entries, err := os.ReadDir(paths.Server)
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), downloadPrefix) {
			names = append(names, entry.Name())
		}
	}
	return names
}

func describeResult(result Result) string {
	parts := []string{string(result.Outcome)}
	if result.Version != "" {
		parts = append(parts, result.Version)
	}
	if result.NeedsApp != "" {
		parts = append(parts, "needs-app:"+result.NeedsApp)
	}
	return strings.Join(parts, " ")
}

func TestAnUpdateInstallsTheNewestServerOnTheHomesProtocolAsTheWaitingVersion(t *testing.T) {
	paths := testHome(t)
	installVersion(t, paths, "0.71.0", "53", true)
	w := newWorld(t)
	w.publish("0.71.1", "53")
	w.publish("0.71.2", "53")
	w.publish("0.71.3-rc.1", "53")
	w.publish("0.72.0", "54")
	w.setFeed(w.item("0.71.1", 53), w.item("0.71.2", 53), w.item("0.71.3-rc.1", 53), w.item("0.72.0", 54))

	var phases []string
	result := w.updater(paths).Run(context.Background(), Options{}, func(progress Progress) {
		phase := string(progress.Phase)
		if progress.Version != "" {
			phase += " " + progress.Version
		}
		if len(phases) == 0 || phases[len(phases)-1] != phase {
			phases = append(phases, phase)
		}
	})
	if result.Err != nil || describeResult(result) != "installed 0.71.2 needs-app:0.72.0" || result.Next != "0.71.0" || result.Protocol != 53 || result.Tag != "v0.71.2" {
		t.Fatalf("Run = %+v", result)
	}
	if want := []string{"checking", "downloading 0.71.2", "verifying 0.71.2", "installing 0.71.2"}; !slices.Equal(phases, want) {
		t.Fatalf("phases = %q, want %q", phases, want)
	}
	if got := describeHome(t, paths); got != "0.71.0 0.71.2" {
		t.Fatalf("home = %s, want 0.71.0 running and 0.71.2 waiting", got)
	}
	if !slices.Equal(w.downloads, []string{"v0.71.2"}) {
		t.Fatalf("downloads = %q", w.downloads)
	}
	if got := leftovers(t, paths); len(got) != 0 {
		t.Fatalf("downloads left in the home: %q", got)
	}
	// The download was quarantined while it was checked; the installed copy
	// carries no flag.
	waiting := filepath.Join(paths.ServerVersions, "0.71.2", serverbundle.InstalledName)
	if found, err := serverbundle.Quarantined(waiting); err != nil || found != "" {
		t.Fatalf("the installed copy carries a quarantine flag on %q: %v", found, err)
	}
	info, err := os.Stat(filepath.Join(waiting, "Contents", "MacOS", "kit"))
	if err != nil || info.Mode().Perm() != 0o755 {
		t.Fatalf("installed kit = %v, %v", info, err)
	}

	// Then the waiting version is the one compared; betas take the
	// candidate.
	if result := w.updater(paths).Run(context.Background(), Options{}, nil); describeResult(result) != "needs-newer-app needs-app:0.72.0" || result.Next != "0.71.2" {
		t.Fatalf("second Run = %+v", result)
	}
	if result := w.updater(paths).Run(context.Background(), Options{Beta: true, CheckOnly: true}, nil); describeResult(result) != "available 0.71.3-rc.1 needs-app:0.72.0" {
		t.Fatalf("beta check = %+v", result)
	}
	if got := describeHome(t, paths); got != "0.71.0 0.71.2" {
		t.Fatalf("a check changed the home: %s", got)
	}
	if result := w.updater(paths).Run(context.Background(), Options{Beta: true}, nil); describeResult(result) != "installed 0.71.3-rc.1 needs-app:0.72.0" {
		t.Fatalf("beta update = %+v", result)
	}
	if got := describeHome(t, paths); got != "0.71.0 0.71.3-rc.1" {
		t.Fatalf("home = %s", got)
	}
	// An update agreed to for one version never installs another.
	w.publish("0.71.4-rc.1", "53")
	w.setFeed(w.item("0.71.1", 53), w.item("0.71.2", 53), w.item("0.71.3-rc.1", 53), w.item("0.71.4-rc.1", 53), w.item("0.72.0", 54))
	if result := w.updater(paths).Run(context.Background(), Options{Beta: true, Version: "0.71.3-rc.1"}, nil); result.Outcome != Failed ||
		result.Reason != ReasonChanged || result.Err.Error() != "the Kit Server update is now 0.71.4-rc.1, not 0.71.3-rc.1; check again" {
		t.Fatalf("a changed offer = %+v", result)
	}
	if result := w.updater(paths).Run(context.Background(), Options{Beta: true, Version: "0.71.4-rc.1"}, nil); describeResult(result) != "installed 0.71.4-rc.1 needs-app:0.72.0" {
		t.Fatalf("the agreed offer = %+v", result)
	}
	if got := describeHome(t, paths); got != "0.71.0 0.71.4-rc.1" {
		t.Fatalf("home = %s", got)
	}
	// Turning betas off never moves the home back.
	if result := w.updater(paths).Run(context.Background(), Options{}, nil); describeResult(result) != "needs-newer-app needs-app:0.72.0" {
		t.Fatalf("stable after a beta = %+v", result)
	}
}

func TestAnUpdateOffersNothingItShouldnt(t *testing.T) {
	ctx := context.Background()
	w := newWorld(t)
	w.publish("0.71.1", "53")
	w.setFeed(w.item("0.71.1", 53))
	for _, c := range []struct {
		name    string
		setup   func(paths apphome.Paths)
		options Options
		want    string
	}{
		{"up to date", func(p apphome.Paths) { installVersion(t, p, "0.71.1", "53", true) }, Options{}, "up-to-date"},
		{"another protocol asked for", func(p apphome.Paths) { installVersion(t, p, "0.71.0", "53", true) }, Options{Protocol: 54}, "other-protocol"},
		{"the protocol asked for", func(p apphome.Paths) { installVersion(t, p, "0.71.0", "53", true) }, Options{Protocol: 53, CheckOnly: true}, "available 0.71.1"},
		{"an older protocol", func(p apphome.Paths) { installVersion(t, p, "0.70.0", "52", true) }, Options{}, "needs-newer-app needs-app:0.71.1"},
		{"nothing installed", func(apphome.Paths) {}, Options{}, "failed"},
		{"a development build", func(p apphome.Paths) { installVersion(t, p, "dev", "53", true) }, Options{}, "failed"},
		{"no protocol named", func(p apphome.Paths) { installVersion(t, p, "0.71.0", "", true) }, Options{}, "failed"},
	} {
		t.Run(c.name, func(t *testing.T) {
			paths := testHome(t)
			c.setup(paths)
			before := ""
			if _, err := os.Stat(paths.ServerVersions); err == nil {
				before = describeHome(t, paths)
			}
			result := w.updater(paths).Run(ctx, c.options, nil)
			if got := describeResult(result); got != c.want {
				t.Fatalf("Run = %s (%v), want %s", got, result.Err, c.want)
			}
			if before != "" && describeHome(t, paths) != before {
				t.Fatalf("home changed from %s to %s", before, describeHome(t, paths))
			}
		})
	}
}

func TestTheNextVersionSpeaksThisKitsProtocolWhenItIsThisKit(t *testing.T) {
	paths := testHome(t)
	// Kit for Mac 0.26's Kit Server names no protocol.
	installVersion(t, paths, "0.71.0", "", true)
	w := newWorld(t)
	w.publish("0.71.1", "53")
	w.setFeed(w.item("0.71.1", 53))
	updater := w.updater(paths)
	updater.Executable = filepath.Join(paths.ServerCurrent, serverbundle.InstalledName, "Contents", "MacOS", "kit")
	updater.OwnProtocol = 53
	if result := updater.Run(context.Background(), Options{}, nil); describeResult(result) != "installed 0.71.1" || result.Protocol != 53 {
		t.Fatalf("Run = %+v", result)
	}
	// Another kit doesn't speak for it.
	other := testHome(t)
	installVersion(t, other, "0.71.0", "", true)
	updater = w.updater(other)
	updater.Executable = filepath.Join(paths.ServerCurrent, serverbundle.InstalledName, "Contents", "MacOS", "kit")
	updater.OwnProtocol = 53
	if result := updater.Run(context.Background(), Options{}, nil); result.Outcome != Failed {
		t.Fatalf("Run with another kit = %+v", result)
	}
}

func TestAFeedThatCantBeReadOffersNothing(t *testing.T) {
	for _, name := range []string{"missing", "malformed", "unreachable"} {
		t.Run(name, func(t *testing.T) {
			paths := testHome(t)
			installVersion(t, paths, "0.71.0", "53", true)
			w := newWorld(t)
			w.publish("0.71.1", "53")
			updater := w.updater(paths)
			switch name {
			case "malformed":
				w.feed = `{"servers":`
			case "unreachable":
				w.server.Close()
			}
			for _, options := range []Options{{CheckOnly: true}, {}} {
				result := updater.Run(context.Background(), options, nil)
				if result.Outcome != FeedUnavailable || result.Err == nil || result.Next != "0.71.0" || result.Protocol != 53 {
					t.Fatalf("Run(%+v) = %+v", options, result)
				}
			}
			if got := describeHome(t, paths); got != "0.71.0 -" || len(w.downloads) != 0 {
				t.Fatalf("home = %s, downloads %q", got, w.downloads)
			}
		})
	}
}

func TestASecondUpdateReportsTheOneInProgress(t *testing.T) {
	paths := testHome(t)
	installVersion(t, paths, "0.71.0", "53", true)
	w := newWorld(t)
	w.publish("0.71.1", "53")
	w.setFeed(w.item("0.71.1", 53))
	held := flock.New(paths.ServerUpdateLock)
	if locked, err := held.TryLock(); err != nil || !locked {
		t.Fatalf("lock: %v, %v", locked, err)
	}
	if result := w.updater(paths).Run(context.Background(), Options{}, nil); result.Outcome != InProgress {
		t.Fatalf("Run while locked = %+v", result)
	}
	if err := held.Unlock(); err != nil {
		t.Fatal(err)
	}
	if result := w.updater(paths).Run(context.Background(), Options{}, nil); result.Outcome != Installed {
		t.Fatalf("Run after = %+v", result)
	}
}

func TestAnUpdateHoldsTheLockUntilItsOutcome(t *testing.T) {
	paths := testHome(t)
	installVersion(t, paths, "0.71.0", "53", true)
	w := newWorld(t)
	w.publish("0.71.1", "53")
	w.setFeed(w.item("0.71.1", 53))
	updater := w.updater(paths)
	var during []Outcome
	updater.Check = func(ctx context.Context, bundle string, item serverfeed.Item) error {
		during = append(during, w.updater(paths).Run(ctx, Options{}, nil).Outcome)
		return fakeCheck(ctx, bundle, item)
	}
	if result := updater.Run(context.Background(), Options{}, nil); result.Outcome != Installed {
		t.Fatalf("Run = %+v", result)
	}
	if !slices.Equal(during, []Outcome{InProgress}) {
		t.Fatalf("an update during another = %q", during)
	}
}

// failureReasons is the step each failure in
// TestAnUpdateThatFailsLeavesTheHomeAsItWas reports.
var failureReasons = map[string]Reason{
	"GitHub's digest differs from the feed's":    ReasonDigest,
	"the download differs from its digest":       ReasonDigest,
	"the download is short":                      ReasonDownload,
	"a stable release is a prerelease on GitHub": ReasonRelease,
	"a draft":                 ReasonRelease,
	"no Kit Server asset":     ReasonRelease,
	"no release":              ReasonDownload,
	"another version inside":  ReasonSignature,
	"another protocol inside": ReasonSignature,
	"a link inside":           ReasonSignature,
	"the check rejects it":    ReasonSignature,
	"the real check rejects an unsigned download": ReasonSignature,
}

func TestAnUpdateThatFailsLeavesTheHomeAsItWas(t *testing.T) {
	ctx := context.Background()
	for _, c := range []struct {
		name  string
		setup func(w *world)
		check func(context.Context, string, serverfeed.Item) error
		want  string
	}{
		{"GitHub's digest differs from the feed's", func(w *world) {
			w.releases["v0.71.1"].digest = strings.Repeat("b", 64)
		}, nil, "doesn't match the server feed's digest"},
		{"the download differs from its digest", func(w *world) {
			r := w.releases["v0.71.1"]
			r.served = append([]byte(nil), r.archive...)
			r.served[len(r.served)/2] ^= 0xff
		}, nil, "doesn't match its SHA-256 digest"},
		{"the download is short", func(w *world) {
			r := w.releases["v0.71.1"]
			r.served = r.archive[:len(r.archive)-1]
		}, nil, "received"},
		{"a stable release is a prerelease on GitHub", func(w *world) { w.releases["v0.71.1"].prerelease = true }, nil, "is a prerelease"},
		{"a draft", func(w *world) { w.releases["v0.71.1"].draft = true }, nil, "isn't published"},
		{"no Kit Server asset", func(w *world) { w.releases["v0.71.1"].noAsset = true }, nil, "has no kit-server_v0.71.1_darwin_arm64.zip"},
		{"no release", func(w *world) { delete(w.releases, "v0.71.1") }, nil, "404"},
		{"another version inside", func(w *world) {
			r := w.releases["v0.71.1"]
			r.archive = archiveOf(w.t, serverEntries("0.71.9", "53")...)
			w.setFeed(feedItem("0.71.1", 53, digestOf(r.archive)))
		}, nil, "is Kit Server 0.71.9, not 0.71.1"},
		{"another protocol inside", func(w *world) {
			r := w.releases["v0.71.1"]
			r.archive = archiveOf(w.t, serverEntries("0.71.1", "54")...)
			w.setFeed(feedItem("0.71.1", 53, digestOf(r.archive)))
		}, nil, `speaks session protocol "54", not 53`},
		{"a link inside", func(w *world) {
			r := w.releases["v0.71.1"]
			r.archive = archiveOf(w.t, append(serverEntries("0.71.1", "53"), entry{name: root + "Contents/Resources", body: "/etc", mode: os.ModeSymlink | 0o777})...)
			w.setFeed(feedItem("0.71.1", 53, digestOf(r.archive)))
		}, nil, "unexpected entry"},
		{"the check rejects it", nil, func(context.Context, string, serverfeed.Item) error {
			return errors.New("isn't signed by Kit's Developer ID")
		}, "isn't signed by Kit's Developer ID"},
		{"the real check rejects an unsigned download", nil, CheckDownload, "isn't signed by Kit's Developer ID"},
	} {
		t.Run(c.name, func(t *testing.T) {
			paths := testHome(t)
			installVersion(t, paths, "0.71.0", "53", true)
			w := newWorld(t)
			w.publish("0.71.1", "53")
			w.setFeed(w.item("0.71.1", 53))
			if c.setup != nil {
				c.setup(w)
			}
			updater := w.updater(paths)
			if c.check != nil {
				updater.Check = c.check
			}
			result := updater.Run(ctx, Options{}, nil)
			if result.Outcome != Failed || result.Err == nil || !strings.Contains(result.Err.Error(), c.want) {
				t.Fatalf("Run = %+v, want a failure saying %q", result, c.want)
			}
			if want := failureReasons[c.name]; result.Reason != want {
				t.Fatalf("reason = %q, want %q", result.Reason, want)
			}
			if got := describeHome(t, paths); got != "0.71.0 -" {
				t.Fatalf("home = %s", got)
			}
			if got := leftovers(t, paths); len(got) != 0 {
				t.Fatalf("downloads left in the home: %q", got)
			}
		})
	}
}

func TestTheInstallRechecksTheHomeUnderItsLock(t *testing.T) {
	paths := testHome(t)
	installVersion(t, paths, "0.71.0", "53", true)
	w := newWorld(t)
	w.publish("0.71.1", "53")
	w.setFeed(w.item("0.71.1", 53))
	updater := w.updater(paths)
	updater.Check = func(ctx context.Context, bundle string, item serverfeed.Item) error {
		// Kit for Mac installs its own Kit Server on a newer protocol while
		// the update downloads.
		installVersion(t, paths, "0.72.0", "54", false)
		return fakeCheck(ctx, bundle, item)
	}
	result := updater.Run(context.Background(), Options{}, nil)
	if result.Outcome != Failed || result.Reason != ReasonInstall || !strings.Contains(result.Err.Error(), "speaks another protocol") {
		t.Fatalf("Run = %+v", result)
	}
	if got := describeHome(t, paths); got != "0.71.0 0.72.0" {
		t.Fatalf("home = %s", got)
	}
}

func TestExtractTakesOnlyKitServersOwnFiles(t *testing.T) {
	good := serverEntries("0.71.1", "53")
	without := func(name string) []entry {
		var kept []entry
		for _, e := range good {
			if e.name != name {
				kept = append(kept, e)
			}
		}
		return kept
	}
	for _, c := range []struct {
		name    string
		entries []entry
		want    string
	}{
		{"a Kit Server", good, ""},
		{"without its directories", without(root + "Contents/MacOS/"), ""},
		{"without its ticket", without(root + "Contents/CodeResources"), "has no Kit Server.app/Contents/CodeResources"},
		{"without its kit", without(root + "Contents/MacOS/kit"), "has no Kit Server.app/Contents/MacOS/kit"},
		{"another file", append(good, entry{name: root + "Contents/Resources/x"}), "unexpected entry"},
		{"another top-level entry", append(good, entry{name: "other"}), "unexpected entry"},
		{"resource forks", append(good, entry{name: "__MACOSX/._Kit Server.app"}), "unexpected entry"},
		{"a parent path", append(good, entry{name: "../evil"}), "unexpected entry"},
		{"an absolute path", append(good, entry{name: "/tmp/evil"}), "unexpected entry"},
		{"another directory", append(good, entry{name: root + "Contents/Resources/"}), "unexpected directory"},
		{"a file listed twice", append(good, entry{name: root + "Contents/MacOS/kit", body: "again"}), "appears twice"},
		{"a link in a file's place", append(without(root+"Contents/MacOS/kit"), entry{name: root + "Contents/MacOS/kit", body: "/bin/sh", mode: os.ModeSymlink | 0o777}), "isn't a regular file"},
		{"a directory in a file's place", append(without(root+"Contents/Info.plist"), entry{name: root + "Contents/Info.plist/"}), "unexpected directory"},
	} {
		t.Run(c.name, func(t *testing.T) {
			archive := filepath.Join(t.TempDir(), "server.zip")
			if err := os.WriteFile(archive, archiveOf(t, c.entries...), 0o600); err != nil {
				t.Fatal(err)
			}
			destination := filepath.Join(t.TempDir(), "extracted")
			err := Extract(archive, destination)
			if c.want == "" {
				if err != nil {
					t.Fatal(err)
				}
				bundle, err := serverbundle.Read(filepath.Join(destination, serverbundle.InstalledName))
				if err != nil || bundle.Version != "0.71.1" || bundle.Protocol != "53" {
					t.Fatalf("Read = %+v, %v", bundle, err)
				}
				return
			}
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("Extract = %v, want %q", err, c.want)
			}
			if _, err := os.Stat(destination); !errors.Is(err, os.ErrNotExist) {
				t.Fatalf("a refused archive was unpacked: %v", err)
			}
		})
	}
}

func TestAssetNameAndVersionsMatchTheReleaseWorkflow(t *testing.T) {
	if got := AssetName("v0.71.0-rc.1"); got != "kit-server_v0.71.0-rc.1_darwin_arm64.zip" {
		t.Fatalf("AssetName = %s", got)
	}
	if v, ok := selfupdate.ParseVersion("v0.71.0-rc.1"); !ok || !v.IsCandidate() {
		t.Fatal("a release candidate's tag doesn't parse")
	}
}
