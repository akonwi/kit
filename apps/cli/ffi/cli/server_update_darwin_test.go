//go:build darwin

package cli

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/serverbundle"
	"github.com/akonwi/kit/internal/serverfeed"
	"github.com/akonwi/kit/internal/serverupdate"
)

// homeWithServer is an isolated Kit home whose current Kit Server is 0.71.0
// on protocol 53, with 0.71.1 waiting.
func homeWithServer(t *testing.T) apphome.Paths {
	t.Helper()
	ctx := context.Background()
	paths := apphome.FromHome(filepath.Join(t.TempDir(), "home"))
	for index, version := range []string{"0.71.0", "0.71.1"} {
		bundle := writeIncludedServer(t, version)
		info := filepath.Join(bundle.Path, "Contents", "Info.plist")
		data, err := os.ReadFile(info)
		if err != nil {
			t.Fatal(err)
		}
		data = []byte(strings.Replace(string(data), "</dict>", "<key>KitSessionProtocol</key><string>53</string></dict>", 1))
		if err := os.WriteFile(info, data, 0o644); err != nil {
			t.Fatal(err)
		}
		if bundle, err = serverbundle.Read(bundle.Path); err != nil {
			t.Fatal(err)
		}
		if _, err := unsignedInstaller.Install(ctx, paths, bundle); err != nil {
			t.Fatal(err)
		}
		if index == 0 {
			if _, err := serverbundle.Activate(ctx, paths); err != nil {
				t.Fatal(err)
			}
		}
	}
	return paths
}

func versionsOf(t *testing.T, paths apphome.Paths) []string {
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

// Until website/server.json is published, and whenever akonwi.io can't be
// reached, `kit server update` reports a failed check with a defined exit
// code and leaves the home as it was.
func TestServerUpdateWithoutItsFeedExitsOneAndChangesNothing(t *testing.T) {
	missing := httptest.NewServer(http.NotFoundHandler())
	defer missing.Close()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	unreachable := "http://" + listener.Addr().String() + "/kit/server.json"
	listener.Close()
	for name, feed := range map[string]string{"missing": missing.URL + "/kit/server.json", "unreachable": unreachable} {
		t.Run(name, func(t *testing.T) {
			paths := homeWithServer(t)
			command := func(options serverUpdateOptions) (int, string, string) {
				updater := serverupdate.Updater{Paths: paths, Feed: serverfeed.Fetcher{URL: feed}}
				var stdout, stderr bytes.Buffer
				code := serverUpdateCommand{paths: paths, release: true, update: updater.Run}.run(context.Background(), options, &stdout, &stderr)
				return code, stdout.String(), stderr.String()
			}
			code, stdout, stderr := command(serverUpdateOptions{Check: true, JSON: true, Protocol: 53})
			if code != 1 || stderr != "" || !strings.HasPrefix(stdout, `{"type":"progress","phase":"checking"}`+"\n"+`{"type":"result","outcome":"feed-unavailable","next":"0.71.1","protocol":53,"error":"read the Kit Server feed: `) {
				t.Fatalf("--check --json: exit %d, stdout %q, stderr %q", code, stdout, stderr)
			}
			code, stdout, stderr = command(serverUpdateOptions{})
			if code != 1 || stdout != "" || !strings.HasPrefix(stderr, "kit: check for a Kit Server update: read the Kit Server feed: ") {
				t.Fatalf("update: exit %d, stdout %q, stderr %q", code, stdout, stderr)
			}
			if got := versionsOf(t, paths); !slices.Equal(got, []string{"0.71.0", "0.71.1"}) {
				t.Fatalf("versions = %q", got)
			}
			if installed, err := serverbundle.Inspect(paths); err != nil || installed.Current.Version != "0.71.0" || installed.Waiting.Version != "0.71.1" {
				t.Fatalf("home = %+v, %v", installed, err)
			}
		})
	}
}

// With an empty feed, as website/server.json is until a release offers a
// Kit Server, a Kit Server is up to date: `kit server update` and `kit
// update` say so and exit 0.
func TestAnEmptyFeedLeavesAKitServerUpToDate(t *testing.T) {
	published := []byte("{\n  \"servers\": []\n}\n")
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/kit/server.json" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write(published)
	}))
	defer server.Close()
	paths := homeWithServer(t)
	updater := serverupdate.Updater{Paths: paths, Feed: serverfeed.Fetcher{URL: server.URL + "/kit/server.json"}}

	for _, c := range []struct {
		options serverUpdateOptions
		stdout  string
	}{
		{serverUpdateOptions{Check: true, JSON: true, Protocol: 53},
			`{"type":"progress","phase":"checking"}` + "\n" + `{"type":"result","outcome":"up-to-date","next":"0.71.1","protocol":53}` + "\n"},
		{serverUpdateOptions{Check: true}, "Kit Server 0.71.1 is up to date.\n"},
		{serverUpdateOptions{}, "Kit Server 0.71.1 is up to date.\n"},
	} {
		var stdout, stderr bytes.Buffer
		code := serverUpdateCommand{paths: paths, release: true, update: updater.Run}.run(context.Background(), c.options, &stdout, &stderr)
		if code != 0 || stdout.String() != c.stdout || stderr.Len() != 0 {
			t.Fatalf("kit server update %+v: exit %d, stdout %q, stderr %q", c.options, code, stdout.String(), stderr.String())
		}
	}

	// `kit update` from the bundled kit, with the server already running
	// the waiting version.
	bundle, err := serverbundle.Read(filepath.Join(paths.ServerVersions, "0.71.1", serverbundle.InstalledName))
	if err != nil {
		t.Fatal(err)
	}
	restarted := false
	kitUpdate := bundledKitUpdate(bundle, updater.Run, func() { restarted = true })
	var stdout, stderr bytes.Buffer
	if code := kitUpdate.run(context.Background(), updateOptions{Yes: true}, &stdout, &stderr); code != 0 ||
		stdout.String() != "Kit Server 0.71.1 is up to date.\n" || stderr.Len() != 0 || restarted {
		t.Fatalf("kit update: exit %d, stdout %q, stderr %q, restarted %v", code, stdout.String(), stderr.String(), restarted)
	}
	if got := versionsOf(t, paths); !slices.Equal(got, []string{"0.71.0", "0.71.1"}) {
		t.Fatalf("versions = %q", got)
	}
	if installed, err := serverbundle.Inspect(paths); err != nil || installed.Current.Version != "0.71.0" || installed.Waiting.Version != "0.71.1" {
		t.Fatalf("home = %+v, %v", installed, err)
	}
}

// bundledKitUpdate is `kit update` run by bundle's kit, while its home's
// server runs 0.71.1.
func bundledKitUpdate(bundle serverbundle.Bundle, run func(context.Context, serverupdate.Options, func(serverupdate.Progress)) serverupdate.Result, restarted func()) updater {
	return updater{
		current: "0.71.1",
		stdin:   strings.NewReader(""),
		managed: func() (serverbundle.Bundle, bool) { return bundle, true },
		server: func(context.Context) (localServer, bool) {
			return localServer{Version: "0.71.1"}, true
		},
		restart: func(context.Context, string, io.Writer, io.Writer) error {
			restarted()
			return nil
		},
		serverUpdate: run,
		executable:   func() (string, error) { return bundle.Executable(), nil },
	}
}
