// Package serverupdate updates a Kit home's Kit Server from the server feed
// without a Kit for Mac release (ADR 0079). It installs only Kit Servers on
// the home's session protocol, as the version waiting for the server to
// restart; it never changes Current or stops a server.
//
// Each step must pass, and a failure leaves the home as it was: choose from
// the feed, resolve the release asset on GitHub, download it and check its
// digest, extract only Kit Server's own files, verify the bundle, and
// install it with serverbundle.Installer.
package serverupdate

import (
	"archive/zip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/selfupdate"
	"github.com/akonwi/kit/internal/serverbundle"
	"github.com/akonwi/kit/internal/serverfeed"
	"github.com/gofrs/flock"
)

// Size limits of a Kit Server archive, which
// apps/macos/script/check_server_archive.sh checks when it is published.
const (
	maxArchiveBytes = 128 << 20
	maxEntryBytes   = 256 << 20
	maxTotalBytes   = 320 << 20
)

// DefaultDownloadURL is the origin release assets are downloaded from.
const DefaultDownloadURL = "https://github.com"

// downloadPrefix names a download in progress in a home's server directory.
const downloadPrefix = ".update-"

// AssetName is the release asset that carries the Kit Server of tag.
func AssetName(tag string) string {
	return "kit-server_" + tag + "_darwin_arm64.zip"
}

// Outcome is how an update check or install ended.
type Outcome string

const (
	// Installed reports a Kit Server installed as the waiting version.
	Installed Outcome = "installed"
	// Available reports a Kit Server a check found and didn't install.
	Available Outcome = "available"
	// UpToDate reports that the feed offers nothing newer on the home's
	// protocol.
	UpToDate Outcome = "up-to-date"
	// InProgress reports that another update of the home is running.
	InProgress Outcome = "in-progress"
	// FeedUnavailable reports a feed that couldn't be read or is malformed.
	FeedUnavailable Outcome = "feed-unavailable"
	// NeedsNewerApp reports that the newest Kit Server speaks a newer
	// protocol, which only a newer Kit for Mac brings.
	NeedsNewerApp Outcome = "needs-newer-app"
	// OtherProtocol reports a home whose next version speaks another
	// protocol than the one asked for.
	OtherProtocol Outcome = "other-protocol"
	// Failed reports an update that failed, leaving the home as it was.
	Failed Outcome = "failed"
)

// Phase is a step of an update in progress.
type Phase string

const (
	// Checking reads the feed and resolves the release.
	Checking Phase = "checking"
	// Downloading downloads the Kit Server archive.
	Downloading Phase = "downloading"
	// Verifying checks the downloaded Kit Server.
	Verifying Phase = "verifying"
	// Installing copies it into the home.
	Installing Phase = "installing"
)

// Progress reports an update's progress.
type Progress struct {
	Phase Phase
	// Version is the update's version, empty while checking.
	Version string
	// Received and Total count the archive's bytes while downloading.
	Received, Total int64
}

// Options select what an update considers.
type Options struct {
	// CheckOnly reports an update without installing it.
	CheckOnly bool
	// Beta also takes release candidates.
	Beta bool
	// Protocol, when not zero, offers nothing unless the home's next
	// version speaks it, as Kit for Mac asks with its own protocol.
	Protocol int
	// Version, when not empty, is the version a person agreed to install:
	// an update that would install another fails instead.
	Version string
}

// Result is an update's outcome.
type Result struct {
	Outcome Outcome
	// Next is the home's next version when the update began: the waiting
	// version, else the current one. Empty when it wasn't read.
	Next string
	// Protocol is the next version's session protocol, or 0 when unknown.
	Protocol int
	// Version and Tag name the Kit Server installed or available.
	Version, Tag string
	// NeedsApp is a newer Kit Server on a newer protocol, which only a
	// newer Kit for Mac brings, or empty.
	NeedsApp string
	// Err says why an update failed or the feed was unavailable.
	Err error
	// Reason is the step an update of Version failed at, for a client to
	// put in its own words, or empty.
	Reason Reason
}

// Reason is the step an update of a chosen Kit Server failed at.
type Reason string

const (
	// ReasonDownload: GitHub or the download couldn't be reached or ended
	// early.
	ReasonDownload Reason = "download"
	// ReasonDigest: the asset isn't the one the feed or GitHub names.
	ReasonDigest Reason = "digest"
	// ReasonRelease: GitHub doesn't publish the release as the feed says.
	ReasonRelease Reason = "release"
	// ReasonSignature: the download isn't Kit's notarized Kit Server of the
	// feed's version and protocol.
	ReasonSignature Reason = "signature"
	// ReasonChanged: the update on offer changed since it was approved.
	ReasonChanged Reason = "changed"
	// ReasonInstall: it couldn't be installed in the home.
	ReasonInstall Reason = "install"
)

// reasoned is an error with the step it happened at.
type reasoned struct {
	reason Reason
	err    error
}

func (r reasoned) Error() string { return r.err.Error() }
func (r reasoned) Unwrap() error { return r.err }

func because(reason Reason, err error) error {
	return reasoned{reason: reason, err: err}
}

// reasonOf returns the step err happened at, or ReasonInstall.
func reasonOf(err error) Reason {
	var r reasoned
	if errors.As(err, &r) {
		return r.reason
	}
	return ReasonInstall
}

// Updater updates one Kit home's Kit Server.
type Updater struct {
	// Paths is the Kit home.
	Paths apphome.Paths
	// Executable is the running kit, and OwnProtocol its session protocol:
	// the protocol of the home's next version when that is this kit.
	Executable  string
	OwnProtocol int
	// Feed reads the server feed.
	Feed serverfeed.Fetcher
	// HTTP performs GitHub requests; nil uses a client with a 10 minute
	// timeout.
	HTTP *http.Client
	// APIURL is the GitHub API origin; empty uses selfupdate.DefaultAPIURL.
	APIURL string
	// DownloadURL is the origin of release assets; empty uses
	// DefaultDownloadURL.
	DownloadURL string
	// Check verifies an extracted Kit Server against its feed item before
	// it is installed; nil uses CheckDownload.
	Check func(ctx context.Context, bundle string, item serverfeed.Item) error
	// Installer installs the checked Kit Server. Its Expect is replaced by
	// the update's own recheck.
	Installer serverbundle.Installer
}

// Run checks for an update of the home's Kit Server and, unless
// options.CheckOnly, installs it. It holds the home's update lock
// throughout, so a second update reports InProgress. progress may be nil.
func (u Updater) Run(ctx context.Context, options Options, progress func(Progress)) Result {
	if progress == nil {
		progress = func(Progress) {}
	}
	if err := os.MkdirAll(u.Paths.Server, 0o700); err != nil {
		return failed(Result{}, fmt.Errorf("create %s: %w", u.Paths.Server, err))
	}
	updateLock := flock.New(u.Paths.ServerUpdateLock)
	locked, err := updateLock.TryLock()
	if err != nil {
		return failed(Result{}, fmt.Errorf("take the Kit Server update lock: %w", err))
	}
	if !locked {
		return Result{Outcome: InProgress}
	}
	defer func() { _ = updateLock.Unlock() }()
	// Under the update lock, any download left behind was abandoned.
	removeDownloads(u.Paths.Server)

	progress(Progress{Phase: Checking})
	installed, err := serverbundle.Inspect(u.Paths)
	if err != nil {
		return failed(Result{}, err)
	}
	next := installed.Next()
	if next == nil {
		return failed(Result{}, serverbundle.ErrNotInstalled)
	}
	result := Result{Next: next.Version}
	nextVersion, release := next.Release()
	if !release || next.Channel != "" {
		return failed(result, fmt.Errorf("Kit Server %s in %s is a development build, which never updates", next.Version, u.Paths.Home))
	}
	protocol, known := u.protocolOf(next)
	if !known {
		return failed(result, fmt.Errorf("Kit Server %s in %s doesn't name its session protocol", next.Version, u.Paths.Home))
	}
	result.Protocol = protocol
	if options.Protocol != 0 && options.Protocol != protocol {
		result.Outcome = OtherProtocol
		return result
	}
	feed, err := u.Feed.Fetch(ctx)
	if err != nil {
		result.Outcome, result.Err = FeedUnavailable, err
		return result
	}
	choice := feed.Choose(nextVersion, protocol, options.Beta)
	if choice.NeedsApp != nil {
		result.NeedsApp = choice.NeedsApp.Version.String()
	}
	if choice.Offer == nil {
		if choice.NeedsApp != nil {
			result.Outcome = NeedsNewerApp
		} else {
			result.Outcome = UpToDate
		}
		return result
	}
	item := *choice.Offer
	result.Version, result.Tag = item.Version.String(), item.Tag
	if options.CheckOnly {
		result.Outcome = Available
		return result
	}
	if options.Version != "" && options.Version != result.Version {
		result = failed(result, fmt.Errorf("the Kit Server update is now %s, not %s; check again", result.Version, options.Version))
		result.Reason = ReasonChanged
		return result
	}
	installedNow, err := u.install(ctx, item, progress)
	switch {
	case err != nil:
		result = failed(result, err)
		result.Reason = reasonOf(err)
		return result
	case installedNow:
		result.Outcome = Installed
	default:
		// Another install, such as Kit for Mac's, put this version or a
		// newer one in first.
		result.Outcome = UpToDate
	}
	return result
}

func failed(result Result, err error) Result {
	result.Outcome, result.Err = Failed, err
	return result
}

// install downloads, checks and installs item, changing nothing in the home
// unless every step passes. It reports whether it installed item: not when
// another install put it, or a newer version, in first.
func (u Updater) install(ctx context.Context, item serverfeed.Item, progress func(Progress)) (bool, error) {
	version := item.Version.String()
	asset, err := u.resolve(ctx, item)
	if err != nil {
		return false, err
	}
	work, err := os.MkdirTemp(u.Paths.Server, downloadPrefix)
	if err != nil {
		return false, fmt.Errorf("download Kit Server %s: %w", version, err)
	}
	defer os.RemoveAll(work)
	archive := filepath.Join(work, asset.Name)
	progress(Progress{Phase: Downloading, Version: version, Total: asset.Size})
	if err := u.download(ctx, asset, archive, func(received int64) {
		progress(Progress{Phase: Downloading, Version: version, Received: received, Total: asset.Size})
	}); err != nil {
		return false, err
	}
	progress(Progress{Phase: Verifying, Version: version})
	extracted := filepath.Join(work, "extracted")
	if err := Extract(archive, extracted); err != nil {
		return false, because(ReasonSignature, fmt.Errorf("unpack Kit Server %s: %w", version, err))
	}
	bundle := filepath.Join(extracted, serverbundle.InstalledName)
	check := u.Check
	if check == nil {
		check = CheckDownload
	}
	if err := check(ctx, bundle, item); err != nil {
		return false, because(ReasonSignature, fmt.Errorf("check Kit Server %s: %w", version, err))
	}
	// Gatekeeper assessed it as a download; installed, it runs as Kit's own.
	if err := serverbundle.ClearQuarantine(bundle); err != nil {
		return false, err
	}
	source, err := serverbundle.Read(bundle)
	if err != nil {
		return false, err
	}
	progress(Progress{Phase: Installing, Version: version})
	installer := u.Installer
	installer.Expect = func(next *serverbundle.Bundle) error {
		// The home may have changed since the choice, as when Kit for Mac
		// installed its own Kit Server.
		if next == nil {
			return serverbundle.ErrNotInstalled
		}
		if protocol, known := u.protocolOf(next); !known || protocol != item.Protocol {
			return fmt.Errorf("Kit Server %s no longer goes in %s, whose next version %s speaks another protocol", version, u.Paths.Home, next.Version)
		}
		return nil
	}
	return installer.Install(ctx, u.Paths, source)
}

// protocolOf returns the session protocol a version speaks: its signed
// KitSessionProtocol, or this kit's own when it is this kit.
func (u Updater) protocolOf(bundle *serverbundle.Bundle) (int, bool) {
	if protocol, ok := bundle.SessionProtocol(); ok {
		return protocol, true
	}
	if u.Executable == "" || u.OwnProtocol < 1 {
		return 0, false
	}
	own, err := os.Stat(u.Executable)
	if err != nil {
		return 0, false
	}
	theirs, err := os.Stat(bundle.Executable())
	if err != nil || !os.SameFile(own, theirs) {
		return 0, false
	}
	return u.OwnProtocol, true
}

type githubRelease struct {
	TagName    string `json:"tag_name"`
	Draft      bool   `json:"draft"`
	Prerelease bool   `json:"prerelease"`
	Assets     []struct {
		Name   string `json:"name"`
		Size   int64  `json:"size"`
		Digest string `json:"digest"`
		State  string `json:"state"`
	} `json:"assets"`
}

// resolve finds item's asset on its GitHub release: a published release
// that is a prerelease exactly when item is a release candidate, with the
// asset and the item's digest. The asset's location is built from the tag.
func (u Updater) resolve(ctx context.Context, item serverfeed.Item) (selfupdate.Asset, error) {
	origin := u.APIURL
	if origin == "" {
		origin = selfupdate.DefaultAPIURL
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet,
		strings.TrimRight(origin, "/")+"/repos/"+selfupdate.Repository+"/releases/tags/"+item.Tag, nil)
	if err != nil {
		return selfupdate.Asset{}, err
	}
	request.Header.Set("Accept", "application/vnd.github+json")
	request.Header.Set("X-GitHub-Api-Version", "2022-11-28")
	response, err := u.client().Do(request)
	if err != nil {
		return selfupdate.Asset{}, because(ReasonDownload, fmt.Errorf("find release %s: %w", item.Tag, err))
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return selfupdate.Asset{}, because(ReasonDownload, fmt.Errorf("find release %s: GitHub responded %s", item.Tag, response.Status))
	}
	var release githubRelease
	if err := json.NewDecoder(io.LimitReader(response.Body, 4<<20)).Decode(&release); err != nil {
		return selfupdate.Asset{}, because(ReasonRelease, fmt.Errorf("find release %s: %w", item.Tag, err))
	}
	switch {
	case release.TagName != item.Tag:
		return selfupdate.Asset{}, because(ReasonRelease, fmt.Errorf("GitHub returned release %q for %s", release.TagName, item.Tag))
	case release.Draft:
		return selfupdate.Asset{}, because(ReasonRelease, fmt.Errorf("release %s isn't published", item.Tag))
	case release.Prerelease != item.Version.IsCandidate():
		return selfupdate.Asset{}, because(ReasonRelease, fmt.Errorf("release %s is %s on GitHub", item.Tag, map[bool]string{true: "a prerelease", false: "not a prerelease"}[release.Prerelease]))
	}
	name := AssetName(item.Tag)
	for _, asset := range release.Assets {
		if asset.Name != name {
			continue
		}
		if asset.State != "" && asset.State != "uploaded" {
			return selfupdate.Asset{}, because(ReasonRelease, fmt.Errorf("%s isn't fully uploaded to release %s", name, item.Tag))
		}
		if asset.Digest != "sha256:"+item.SHA256 {
			return selfupdate.Asset{}, because(ReasonDigest, fmt.Errorf("%s on GitHub doesn't match the server feed's digest", name))
		}
		if asset.Size <= 0 || asset.Size > maxArchiveBytes {
			return selfupdate.Asset{}, because(ReasonRelease, fmt.Errorf("%s on GitHub is %d bytes", name, asset.Size))
		}
		downloads := u.DownloadURL
		if downloads == "" {
			downloads = DefaultDownloadURL
		}
		return selfupdate.Asset{
			Name: name, Size: asset.Size, SHA256: item.SHA256,
			URL: strings.TrimRight(downloads, "/") + "/" + selfupdate.Repository + "/releases/download/" + item.Tag + "/" + name,
		}, nil
	}
	return selfupdate.Asset{}, because(ReasonRelease, fmt.Errorf("release %s has no %s", item.Tag, name))
}

// download writes asset to path, checking its size and SHA-256 digest
// before anything opens it.
func (u Updater) download(ctx context.Context, asset selfupdate.Asset, path string, received func(int64)) error {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, asset.URL, nil)
	if err != nil {
		return err
	}
	response, err := u.client().Do(request)
	if err != nil {
		return because(ReasonDownload, fmt.Errorf("download %s: %w", asset.Name, err))
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return because(ReasonDownload, fmt.Errorf("download %s: the server responded %s", asset.Name, response.Status))
	}
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return fmt.Errorf("download %s: %w", asset.Name, err)
	}
	defer file.Close()
	hash := sha256.New()
	counter := &counter{report: received}
	written, err := io.Copy(io.MultiWriter(file, hash, counter), io.LimitReader(response.Body, asset.Size+1))
	if err != nil {
		return because(ReasonDownload, fmt.Errorf("download %s: %w", asset.Name, err))
	}
	if written != asset.Size {
		return because(ReasonDownload, fmt.Errorf("download %s: received %d bytes, not %d", asset.Name, written, asset.Size))
	}
	if hex.EncodeToString(hash.Sum(nil)) != asset.SHA256 {
		return because(ReasonDigest, fmt.Errorf("%s doesn't match its SHA-256 digest on GitHub", asset.Name))
	}
	if err := file.Close(); err != nil {
		return fmt.Errorf("download %s: %w", asset.Name, err)
	}
	return nil
}

func (u Updater) client() *http.Client {
	if u.HTTP != nil {
		return u.HTTP
	}
	return &http.Client{Timeout: 10 * time.Minute}
}

type counter struct {
	total  int64
	report func(int64)
}

func (c *counter) Write(data []byte) (int, error) {
	c.total += int64(len(data))
	c.report(c.total)
	return len(data), nil
}

// The files and directories of a Kit Server archive: its Info.plist, kit,
// code signature and stapled notarization ticket.
var (
	archiveRoot  = serverbundle.InstalledName + "/"
	archiveFiles = map[string]os.FileMode{
		archiveRoot + "Contents/Info.plist":                   0o644,
		archiveRoot + "Contents/MacOS/kit":                    0o755,
		archiveRoot + "Contents/_CodeSignature/CodeResources": 0o644,
		archiveRoot + "Contents/CodeResources":                0o644,
	}
	archiveDirectories = []string{
		archiveRoot, archiveRoot + "Contents/", archiveRoot + "Contents/MacOS/", archiveRoot + "Contents/_CodeSignature/",
	}
)

// Extract unpacks the Kit Server archive at path into destination, which
// must not exist. It takes only Kit Server's own files, each of them
// required: an entry with another name, a link or special file, an entry
// listed twice, or a size over the limits fails it.
func Extract(path, destination string) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if info.Size() > maxArchiveBytes {
		return fmt.Errorf("the archive is larger than %d bytes", maxArchiveBytes)
	}
	archive, err := zip.OpenReader(path)
	if err != nil {
		return err
	}
	defer archive.Close()
	seen := map[string]bool{}
	var total uint64
	for _, entry := range archive.File {
		name := entry.Name
		if seen[name] {
			return fmt.Errorf("%s appears twice", name)
		}
		seen[name] = true
		mode := entry.Mode()
		if strings.HasSuffix(name, "/") {
			if !isArchiveDirectory(name) || !mode.IsDir() {
				return fmt.Errorf("unexpected directory %q", name)
			}
			continue
		}
		if _, ok := archiveFiles[name]; !ok {
			return fmt.Errorf("unexpected entry %q", name)
		}
		if !mode.IsRegular() {
			return fmt.Errorf("%s isn't a regular file", name)
		}
		if entry.UncompressedSize64 > maxEntryBytes {
			return fmt.Errorf("%s is larger than %d bytes", name, maxEntryBytes)
		}
		total += entry.UncompressedSize64
		if total > maxTotalBytes {
			return fmt.Errorf("the archive unpacks to more than %d bytes", maxTotalBytes)
		}
	}
	for name := range archiveFiles {
		if !seen[name] {
			return fmt.Errorf("the archive has no %s", name)
		}
	}
	for _, directory := range archiveDirectories {
		if err := os.MkdirAll(filepath.Join(destination, filepath.FromSlash(directory)), 0o755); err != nil {
			return err
		}
	}
	for _, entry := range archive.File {
		if strings.HasSuffix(entry.Name, "/") {
			continue
		}
		if err := extractFile(entry, filepath.Join(destination, filepath.FromSlash(entry.Name)), archiveFiles[entry.Name]); err != nil {
			return fmt.Errorf("unpack %s: %w", entry.Name, err)
		}
	}
	return nil
}

func isArchiveDirectory(name string) bool {
	for _, directory := range archiveDirectories {
		if name == directory {
			return true
		}
	}
	return false
}

func extractFile(entry *zip.File, path string, mode os.FileMode) error {
	reader, err := entry.Open()
	if err != nil {
		return err
	}
	defer reader.Close()
	file, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	defer file.Close()
	written, err := io.Copy(file, io.LimitReader(reader, int64(entry.UncompressedSize64)+1))
	if err != nil {
		return err
	}
	if uint64(written) != entry.UncompressedSize64 {
		return fmt.Errorf("it holds %d bytes, not the %d it declares", written, entry.UncompressedSize64)
	}
	if err := file.Chmod(mode); err != nil {
		return err
	}
	return file.Close()
}

// downloadAgent names the updater in the quarantine flag it sets.
const downloadAgent = "Kit Server update"

// CheckDownload verifies an extracted Kit Server before anything runs it:
// it is signed by Kit's Developer ID, Gatekeeper accepts it while it
// carries a quarantine flag, as a download does, and its signed Info.plist
// names item's version and protocol and no channel.
func CheckDownload(ctx context.Context, bundle string, item serverfeed.Item) error {
	if err := serverbundle.VerifyDeveloperID(ctx, bundle); err != nil {
		return err
	}
	if err := serverbundle.Quarantine(bundle, downloadAgent); err != nil {
		return err
	}
	if err := serverbundle.AssessGatekeeper(ctx, bundle); err != nil {
		return err
	}
	return CheckInfo(bundle, item)
}

// CheckInfo checks that the bundle's Info.plist names item's version and
// protocol, and no channel.
func CheckInfo(bundle string, item serverfeed.Item) error {
	read, err := serverbundle.Read(bundle)
	if err != nil {
		return err
	}
	if read.Version != item.Version.String() {
		return fmt.Errorf("the bundle is Kit Server %s, not %s", read.Version, item.Version)
	}
	if protocol, ok := read.SessionProtocol(); !ok || protocol != item.Protocol {
		return fmt.Errorf("the bundle speaks session protocol %q, not %d", read.Protocol, item.Protocol)
	}
	if read.Channel != "" {
		return fmt.Errorf("the bundle is bound to channel %s", read.Channel)
	}
	return nil
}

func removeDownloads(server string) {
	entries, err := os.ReadDir(server)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if strings.HasPrefix(entry.Name(), downloadPrefix) {
			_ = os.RemoveAll(filepath.Join(server, entry.Name()))
		}
	}
}
