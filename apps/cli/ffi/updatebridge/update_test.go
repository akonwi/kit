package updatebridge

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"testing"
	"time"

	"github.com/akonwi/kit/internal/selfupdate"
	"github.com/akonwi/kit/internal/serverupdate"
)

func TestCheckAndInstallANewerRelease(t *testing.T) {
	directory := t.TempDir()
	executable := filepath.Join(directory, "kit")
	if err := os.WriteFile(executable, []byte("#!/bin/sh\necho 'kit 0.48.0 (old)'\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	archive := tarball(t, "#!/bin/sh\necho 'kit 0.49.0 (new)'\n")
	name := selfupdate.ArchiveName("v0.49.0", runtime.GOOS, runtime.GOARCH)
	sum := sha256.Sum256(archive)
	var server *httptest.Server
	server = httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/repos/akonwi/kit/releases":
			_ = json.NewEncoder(writer).Encode([]map[string]any{{
				"tag_name": "v0.49.0",
				"body":     "# Kit 0.49.0\n\nKit tells you when an update is out.\n",
				"html_url": "https://github.com/akonwi/kit/releases/tag/v0.49.0",
				"assets": []map[string]any{{
					"name": name, "browser_download_url": server.URL + "/archive",
					"size": len(archive), "digest": "sha256:" + hex.EncodeToString(sum[:]),
				}},
			}})
		case "/archive":
			_, _ = writer.Write(archive)
		default:
			http.NotFound(writer, request)
		}
	}))
	defer server.Close()
	checker := selfupdate.Checker{APIURL: server.URL}
	locate := func() (string, error) { return executable, nil }

	update, err := check(context.Background(), checker, "0.48.0", locate, noServer)
	if err != nil {
		t.Fatal(err)
	}
	resolved, _ := filepath.EvalSymlinks(executable)
	type shown struct {
		Available                               bool
		Current, Version, Summary, URL, Install string
	}
	want := shown{
		Available: true, Current: "0.48.0", Version: "0.49.0",
		Summary: "Kit tells you when an update is out.",
		URL:     "https://github.com/akonwi/kit/releases/tag/v0.49.0",
		Install: "replace " + resolved + " with " + name,
	}
	got := shown{Available: update.Available, Current: update.Current, Version: update.Version, Summary: update.Summary, URL: update.URL, Install: update.Install}
	if update.Launcher != resolved {
		t.Fatalf("Launcher = %q; want %q", update.Launcher, resolved)
	}
	if got != want {
		t.Fatalf("check() = %+v; want %+v", got, want)
	}

	var reports []int
	if err := install(context.Background(), selfupdate.Installer{}, update, func(percent int) { reports = append(reports, percent) }); err != nil {
		t.Fatal(err)
	}
	if len(reports) < 2 || reports[0] != -1 || reports[len(reports)-1] != 100 {
		t.Fatalf("progress = %v; want -1 first and 100 last", reports)
	}
	if installed, err := selfupdate.ExecutableVersion(context.Background(), executable); err != nil || installed.String() != "0.49.0" {
		t.Fatalf("installed = %v, %v", installed, err)
	}

	if update, err := check(context.Background(), checker, "0.49.0", locate, noServer); err != nil || update.Available {
		t.Fatalf("check(up to date) = %+v, %v", update, err)
	}
	if update, err := check(context.Background(), checker, "dev", locate, noServer); err != nil || update.Available {
		t.Fatalf("check(dev) = %+v, %v", update, err)
	}
	if err := install(context.Background(), selfupdate.Installer{}, Update{}, nil); err == nil {
		t.Fatal("installing no update succeeded")
	}
}

func TestRestartsOnlyAnOlderReleaseServer(t *testing.T) {
	cases := []struct {
		server string
		want   bool
	}{
		{"0.48.0", true},
		{"0.49.0", false},
		{"0.50.0", false},
		{"dev", false},
		{"", false},
	}
	for _, c := range cases {
		if got := Restarts(c.server, "0.49.0"); got != c.want {
			t.Errorf("Restarts(%q, 0.49.0) = %v; want %v", c.server, got, c.want)
		}
	}
}

func TestSettleWaitsForAnInstallToStop(t *testing.T) {
	beginInstall()
	released := make(chan struct{})
	go func() {
		<-released
		endInstall()
	}()
	var stderr bytes.Buffer
	settled := make(chan struct{})
	go func() {
		Settle(&stderr)
		close(settled)
	}()
	select {
	case <-settled:
		t.Fatal("Settle returned while an install ran")
	case <-time.After(50 * time.Millisecond):
	}
	close(released)
	<-settled
	if stderr.String() != "Stopping the update…\n" {
		t.Fatalf("stderr = %q", stderr.String())
	}

	stderr.Reset()
	Settle(&stderr)
	if stderr.Len() != 0 {
		t.Fatalf("Settle without an install wrote %q", stderr.String())
	}
}

func tarball(t *testing.T, executable string) []byte {
	t.Helper()
	var buffer bytes.Buffer
	compressed := gzip.NewWriter(&buffer)
	archive := tar.NewWriter(compressed)
	if err := archive.WriteHeader(&tar.Header{Name: "kit", Mode: 0o755, Size: int64(len(executable)), Typeflag: tar.TypeReg}); err != nil {
		t.Fatal(err)
	}
	if _, err := archive.Write([]byte(executable)); err != nil {
		t.Fatal(err)
	}
	if err := archive.Close(); err != nil {
		t.Fatal(err)
	}
	if err := compressed.Close(); err != nil {
		t.Fatal(err)
	}
	return buffer.Bytes()
}

// noServer fails a test that updates a Kit Server.
func noServer(context.Context, serverupdate.Options, func(serverupdate.Progress)) serverupdate.Result {
	return serverupdate.Result{Outcome: serverupdate.Failed, Err: errors.New("a Kit Server update was checked")}
}

func TestAKitServerOffersItsHomesServerUpdate(t *testing.T) {
	// GitHub's releases aren't read: a Kit Server updates from the server
	// feed.
	server := httptest.NewServer(http.NotFoundHandler())
	defer server.Close()
	bundle := filepath.Join(t.TempDir(), "Kit.app", "Contents", "Helpers", "Server.kit")
	if err := os.MkdirAll(filepath.Join(bundle, "Contents", "MacOS"), 0o755); err != nil {
		t.Fatal(err)
	}
	info := `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.akonwi.kit.server</string>
<key>CFBundleShortVersionString</key><string>0.48.0</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>
`
	if err := os.WriteFile(filepath.Join(bundle, "Contents", "Info.plist"), []byte(info), 0o644); err != nil {
		t.Fatal(err)
	}
	executable := filepath.Join(bundle, "Contents", "MacOS", "kit")
	const original = "#!/bin/sh\necho 'kit 0.48.0'\n"
	if err := os.WriteFile(executable, []byte(original), 0o755); err != nil {
		t.Fatal(err)
	}
	var asked []serverupdate.Options
	results := []serverupdate.Result{
		{Outcome: serverupdate.Available, Next: "0.48.0", Protocol: 52, Version: "0.48.1", Tag: "v0.48.1"},
		{Outcome: serverupdate.Installed, Next: "0.48.0", Protocol: 52, Version: "0.48.1", Tag: "v0.48.1"},
		{Outcome: serverupdate.UpToDate, Next: "0.48.1", Protocol: 52},
		{Outcome: serverupdate.FeedUnavailable, Err: errors.New("offline")},
		{Outcome: serverupdate.Failed, Err: errors.New("bad signature")},
	}
	fake := func(_ context.Context, options serverupdate.Options, progress func(serverupdate.Progress)) serverupdate.Result {
		asked = append(asked, options)
		result := results[0]
		results = results[1:]
		if progress != nil && result.Outcome == serverupdate.Installed {
			for _, received := range []int64{0, 5, 5, 10} {
				progress(serverupdate.Progress{Phase: serverupdate.Downloading, Version: result.Version, Received: received, Total: 10})
			}
			progress(serverupdate.Progress{Phase: serverupdate.Verifying, Version: result.Version})
		}
		return result
	}

	update, err := check(context.Background(), selfupdate.Checker{APIURL: server.URL}, "0.48.0", func() (string, error) { return executable, nil }, fake)
	if err != nil {
		t.Fatal(err)
	}
	want := Update{
		Available: true, Current: "0.48.0", Version: "0.48.1", URL: "https://github.com/akonwi/kit/releases/tag/v0.48.1",
		Install: "kit server update", Launcher: executable, Server: true,
	}
	if resolved, _ := filepath.EvalSymlinks(executable); update.Launcher == resolved {
		want.Launcher = resolved
	}
	if !reflect.DeepEqual(update, want) {
		t.Fatalf("check() = %+v; want %+v", update, want)
	}
	var reports []int
	if err := installServer(context.Background(), fake, "0.48.1", func(percent int) { reports = append(reports, percent) }); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(reports, []int{-1, 0, 50, 100}) {
		t.Fatalf("progress = %v", reports)
	}
	if update, err := check(context.Background(), selfupdate.Checker{}, "0.48.0", func() (string, error) { return executable, nil }, fake); err != nil || update.Available {
		t.Fatalf("check(up to date) = %+v, %v", update, err)
	}
	if _, err := check(context.Background(), selfupdate.Checker{}, "0.48.0", func() (string, error) { return executable, nil }, fake); err == nil {
		t.Fatal("a feed that can't be read wasn't reported")
	}
	if err := installServer(context.Background(), fake, "0.48.1", nil); err == nil || err.Error() != "bad signature" {
		t.Fatalf("installServer(failure) = %v", err)
	}
	if want := []serverupdate.Options{{CheckOnly: true}, {Version: "0.48.1"}, {CheckOnly: true}, {CheckOnly: true}, {Version: "0.48.1"}}; !slices.Equal(asked, want) {
		t.Fatalf("asked %+v, want %+v", asked, want)
	}
	// Installing it as the kit itself would write inside Kit.app.
	if err := install(context.Background(), selfupdate.Installer{}, update, nil); err == nil {
		t.Fatal("install() replaced the kit inside a Kit Server")
	}
	if data, _ := os.ReadFile(executable); string(data) != original {
		t.Fatalf("the kit inside Kit.app changed: %q", data)
	}
	// A development build checks nothing.
	if update, err := check(context.Background(), selfupdate.Checker{}, "dev", func() (string, error) { return executable, nil }, noServer); err != nil || update.Available {
		t.Fatalf("check(dev) = %+v, %v", update, err)
	}
}
