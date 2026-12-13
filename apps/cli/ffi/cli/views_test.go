package cli

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/version"
)

var testViewID = "view_" + strings.Repeat("0a", 16)

func TestViewCommandAttachesWithoutStartingAServer(t *testing.T) {
	home := filepath.Join(t.TempDir(), "home")
	file := View{Kind: ViewFile, Path: "internal/x.go", Line: 40, Annotation: 3, ID: testViewID}
	own := viewCommand("/opt/kit/bin/kit", home, attachTarget{}, "session_1", file)
	if want := []string{
		"/usr/bin/env", "KIT_HOME=" + home, "/opt/kit/bin/kit", "--session", "session_1",
		"--view", "file", "--path", "internal/x.go", "--line", "40", "--annotation", "3", "--view-id", testViewID,
	}; !slices.Equal(own, want) {
		t.Errorf("viewCommand(this home's server) = %q, want %q", own, want)
	}
	for _, test := range []struct {
		name   string
		target attachTarget
		server string
	}{
		{name: "another home", target: attachTarget{Name: "dev", Home: "/srv/dev"}, server: "/srv/dev"},
		{name: "a URL server", target: attachTarget{Name: "box", URL: "https://box.example"}, server: "https://box.example"},
		{name: "a saved SSH server", target: attachTarget{Name: "devbox", SSH: "me@devbox"}, server: "devbox"},
		{name: "an SSH destination", target: attachTarget{Name: "me@devbox", SSH: "me@devbox"}, server: "me@devbox"},
	} {
		got := viewCommand("/opt/kit/bin/kit", home, test.target, "session_1", file)
		want := []string{
			"/usr/bin/env", "KIT_HOME=" + home, "/opt/kit/bin/kit", "attach", test.server, "--session", "session_1",
			"--view", "file", "--path", "internal/x.go", "--line", "40", "--annotation", "3", "--view-id", testViewID,
		}
		if !slices.Equal(got, want) {
			t.Errorf("%s: viewCommand() = %q, want %q", test.name, got, want)
		}
	}
	subagent := viewCommand("/kit", home, attachTarget{}, "session_1", View{Kind: ViewSubagent, Conversation: "conversation_1"})
	if want := []string{"/usr/bin/env", "KIT_HOME=" + home, "/kit", "--session", "session_1", "--view", "subagent", "--conversation", "conversation_1"}; !slices.Equal(subagent, want) {
		t.Errorf("viewCommand(subagent) = %q, want %q", subagent, want)
	}
}

func TestAChannelBuildsViewNamesItsHomeInKITDEVHOME(t *testing.T) {
	// A build bound to a channel ignores KIT_HOME (ADR 0047), so the view it
	// starts names the home in the variable it reads. Resolving a home reads
	// version.Channel, so this test owns it.
	version.Channel = "dev"
	defer func() { version.Channel = "" }()
	got := viewCommand("/kit", "/srv/dev", attachTarget{}, "session_1", View{Kind: ViewDiff})
	want := []string{"/usr/bin/env", "KIT_DEV_HOME=/srv/dev", "/kit", "--session", "session_1", "--view", "diff"}
	if !slices.Equal(got, want) {
		t.Errorf("viewCommand() = %q, want %q", got, want)
	}
}

func TestAViewOfThisHomesServerNeverStartsIt(t *testing.T) {
	home := isolatedHome(t)
	options := InteractiveOptions{SessionID: "session_1", View: View{Kind: ViewDiff}}
	for _, server := range []string{"", "local"} {
		// `kit --session session_1 --view diff`, then the same view through
		// `kit attach local`.
		var stderr bytes.Buffer
		invocation := Interactive(options)
		if server != "" {
			invocation = AttachServer(context.Background(), options, server, &stderr)
		}
		environment := OpenEnvironment(context.Background(), invocation, &stderr)
		environment.Close()
		want := "kit: server \"local\" is not running; start it with `KIT_HOME=" + home + " kit server start`\n"
		if environment.ExitCode != 1 || stderr.String() != want {
			t.Fatalf("server %q: exit = %d, stderr = %q, want %q", server, environment.ExitCode, stderr.String(), want)
		}
		if _, err := os.Stat(filepath.Join(home, "run")); !os.IsNotExist(err) {
			t.Fatalf("server %q: the home's run directory exists (%v); a view started its server", server, err)
		}
	}
}

func TestViewLauncherBuildsTheViewCommandLine(t *testing.T) {
	launcher := &ViewLauncher{executable: "/kit", home: "/home/.kit", target: attachTarget{Name: "dev", Home: "/srv/dev"}}
	got := launcher.Command("session_1", View{Kind: ViewScratchpad})
	want := []string{"/usr/bin/env", "KIT_HOME=/home/.kit", "/kit", "attach", "/srv/dev", "--session", "session_1", "--view", "scratchpad"}
	if !slices.Equal(got, want) {
		t.Errorf("Command() = %q, want %q", got, want)
	}
	var none *ViewLauncher
	if command := none.Command("session_1", View{Kind: ViewDiff}); command != nil {
		t.Errorf("nil ViewLauncher Command() = %q, want nil", command)
	}
}

func TestNewViewIDReturnsDistinctValidIdentifiers(t *testing.T) {
	first, second := NewViewID(), NewViewID()
	if !protocol.ValidViewID(first) || !protocol.ValidViewID(second) || first == second {
		t.Fatalf("NewViewID() = %q, %q; want two distinct valid identifiers", first, second)
	}
}
