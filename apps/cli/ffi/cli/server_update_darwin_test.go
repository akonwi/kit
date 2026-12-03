//go:build darwin

package cli

import (
	"bytes"
	"context"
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
