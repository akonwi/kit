package apphome

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/akonwi/kit/internal/version"
)

func TestResolvePrecedence(t *testing.T) {
	// Resolve reads version.Channel, so this test owns it.
	t.Run("a build without a channel uses the shared home without creating files", func(t *testing.T) {
		home := t.TempDir()
		t.Setenv("HOME", home)
		t.Setenv(EnvHome, "")
		t.Setenv(EnvDevHome, filepath.Join(home, "ignored"))
		version.Channel = ""

		paths, err := Resolve("")
		if err != nil {
			t.Fatalf("Resolve() error = %v", err)
		}
		want := filepath.Join(home, DefaultDirectory)
		if paths.Home != want {
			t.Fatalf("Home = %q, want %q", paths.Home, want)
		}
		if _, err := os.Stat(want); !os.IsNotExist(err) {
			t.Fatalf("Resolve must not create the home: stat error = %v", err)
		}
	})

	t.Run("a channel-bound build defaults to its isolated home", func(t *testing.T) {
		home := t.TempDir()
		t.Setenv("HOME", home)
		t.Setenv(EnvHome, "")
		t.Setenv(EnvDevHome, "")
		version.Channel = "dev"
		defer func() { version.Channel = "" }()

		paths, err := Resolve("")
		if err != nil {
			t.Fatalf("Resolve() error = %v", err)
		}
		want := filepath.Join(home, DevStateDirectory, "dev", "home")
		if paths.Home != want {
			t.Fatalf("Home = %q, want %q", paths.Home, want)
		}
		if _, err := os.Stat(want); !os.IsNotExist(err) {
			t.Fatalf("Resolve must not create the home: stat error = %v", err)
		}
	})

	t.Run("a channel never overrides an explicit home", func(t *testing.T) {
		t.Setenv(EnvHome, "")
		t.Setenv(EnvDevHome, filepath.Join(t.TempDir(), "environment"))
		version.Channel = "dev"
		defer func() { version.Channel = "" }()
		explicitHome := filepath.Join(t.TempDir(), "explicit")

		paths, err := Resolve(explicitHome)
		if err != nil {
			t.Fatalf("Resolve() error = %v", err)
		}
		if paths.Home != explicitHome {
			t.Fatalf("Home = %q, want the explicit %q", paths.Home, explicitHome)
		}
	})

	t.Run("a channel-bound build ignores KIT_HOME", func(t *testing.T) {
		// Every agent shell under a server inherits that server's KIT_HOME.
		home := t.TempDir()
		t.Setenv("HOME", home)
		t.Setenv(EnvHome, filepath.Join(home, DefaultDirectory))
		t.Setenv(EnvDevHome, "")
		version.Channel = "dev"
		defer func() { version.Channel = "" }()

		paths, err := Resolve("")
		if err != nil {
			t.Fatalf("Resolve() error = %v", err)
		}
		if want := filepath.Join(home, DevStateDirectory, "dev", "home"); paths.Home != want {
			t.Fatalf("Home = %q, want %q", paths.Home, want)
		}
	})

	t.Run("KIT_DEV_HOME overrides a channel", func(t *testing.T) {
		environmentHome := filepath.Join(t.TempDir(), "environment")
		t.Setenv(EnvHome, filepath.Join(t.TempDir(), "inherited"))
		t.Setenv(EnvDevHome, environmentHome)
		version.Channel = "dev"
		defer func() { version.Channel = "" }()

		paths, err := Resolve("")
		if err != nil {
			t.Fatalf("Resolve() error = %v", err)
		}
		if paths.Home != environmentHome {
			t.Fatalf("Home = %q, want %q", paths.Home, environmentHome)
		}
	})

	t.Run("KIT_HOME overrides the shared home of a build without a channel", func(t *testing.T) {
		environmentHome := filepath.Join(t.TempDir(), "environment")
		t.Setenv(EnvHome, environmentHome)
		t.Setenv(EnvDevHome, filepath.Join(t.TempDir(), "ignored"))
		version.Channel = ""

		paths, err := Resolve("")
		if err != nil {
			t.Fatalf("Resolve() error = %v", err)
		}
		if paths.Home != environmentHome {
			t.Fatalf("Home = %q, want %q", paths.Home, environmentHome)
		}
	})
}

func TestResolveSharesCredentialsAmongChannelHomes(t *testing.T) {
	// Resolve reads version.Channel, so this test owns it.
	userHome := t.TempDir()
	t.Setenv("HOME", userHome)
	t.Setenv(EnvHome, "")
	shared := filepath.Join(userHome, DevStateDirectory, "credentials")
	channelHome := func(channel string) string {
		return filepath.Join(userHome, DevStateDirectory, channel, "home")
	}
	scratch := filepath.Join(t.TempDir(), "scratch")

	cases := []struct {
		name     string
		channel  string
		explicit string
		devHome  string
		home     string
		authDir  string
	}{
		{name: "a channel's default home uses the shared credentials", channel: "dev", home: channelHome("dev"), authDir: shared},
		{name: "another channel's home uses the same ones", channel: "worktree", home: channelHome("worktree"), authDir: shared},
		// A server is started with its home as an argument.
		{name: "a channel's home named explicitly uses them", channel: "dev", explicit: channelHome("dev") + "/", home: channelHome("dev"), authDir: shared},
		{name: "a scratch KIT_DEV_HOME keeps its own", channel: "dev", devHome: scratch, home: scratch, authDir: scratch},
		{name: "another channel's home keeps its own", channel: "dev", explicit: channelHome("other"), home: channelHome("other"), authDir: channelHome("other")},
		{name: "a build without a channel keeps its own", explicit: channelHome("dev"), home: channelHome("dev"), authDir: channelHome("dev")},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			t.Setenv(EnvDevHome, test.devHome)
			version.Channel = test.channel
			defer func() { version.Channel = "" }()

			paths, err := Resolve(test.explicit)
			if err != nil {
				t.Fatalf("Resolve() error = %v", err)
			}
			got := [3]string{paths.Home, paths.Auth, paths.MCPAuth}
			want := [3]string{test.home, filepath.Join(test.authDir, "auth.json"), filepath.Join(test.authDir, "mcp-auth.json")}
			if got != want {
				t.Fatalf("home, auth, MCP auth = %q, want %q", got, want)
			}
			if _, err := os.Stat(shared); !os.IsNotExist(err) {
				t.Fatalf("Resolve must not create the credential directory: stat error = %v", err)
			}
		})
	}
}

func TestFromHomeBuildsLayout(t *testing.T) {
	t.Parallel()

	home := filepath.Join(t.TempDir(), "kit")
	paths := FromHome(home)

	checks := map[string]string{
		"database":   filepath.Join(home, "kit.db"),
		"auth":       filepath.Join(home, "auth.json"),
		"settings":   filepath.Join(home, "settings.json"),
		"cache":      filepath.Join(home, "cache"),
		"models":     filepath.Join(home, ".cache", "models.dev.json"),
		"codex":      filepath.Join(home, ".cache", "openai-codex-models.json"),
		"droids":     filepath.Join(home, "droids"),
		"executable": filepath.Join(home, "run", "kit-daemon"),
		"registry":   filepath.Join(home, "run", "server.json"),
		"token":      filepath.Join(home, "run", "server.token"),
		"log":        filepath.Join(home, "logs", "server.log"),
		"server id":  filepath.Join(home, "server-id"),
		"machine id": filepath.Join(home, "machine-id"),
		"servers":    filepath.Join(home, "servers.json"),
		"tokens":     filepath.Join(home, "server-tokens.json"),
		"versions":   filepath.Join(home, "server", "Versions"),
		"current":    filepath.Join(home, "server", "Current"),
	}
	actual := map[string]string{
		"database":   paths.Database,
		"auth":       paths.Auth,
		"settings":   paths.Settings,
		"cache":      paths.Cache,
		"models":     paths.ModelCatalogCache,
		"codex":      paths.OpenAICodexModelCache,
		"droids":     paths.Droids,
		"executable": paths.ServerExecutable,
		"registry":   paths.ServerRegistry,
		"token":      paths.ServerToken,
		"log":        paths.ServerLog,
		"server id":  paths.ServerID,
		"machine id": paths.MachineID,
		"servers":    paths.SavedServers,
		"tokens":     paths.ServerTokens,
		"versions":   paths.ServerVersions,
		"current":    paths.ServerCurrent,
	}
	for name, want := range checks {
		if got := actual[name]; got != want {
			t.Errorf("%s path = %q, want %q", name, got, want)
		}
	}
}

func TestEnsureCreatesPrivateDirectories(t *testing.T) {
	t.Parallel()

	paths := FromHome(filepath.Join(t.TempDir(), "kit"))
	if err := paths.Ensure(); err != nil {
		t.Fatalf("Ensure() error = %v", err)
	}

	for _, directory := range []string{paths.Home, paths.Cache, filepath.Dir(paths.ModelCatalogCache), paths.Droids, paths.Run, paths.Logs, paths.Plugins} {
		info, err := os.Stat(directory)
		if err != nil {
			t.Fatalf("stat %q: %v", directory, err)
		}
		if !info.IsDir() {
			t.Errorf("%q is not a directory", directory)
		}
		if info.Mode().Perm() != 0o700 {
			t.Errorf("mode for %q = %o, want 700", directory, info.Mode().Perm())
		}
	}
}

func TestDevHomeSeparatesChannels(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)

	dev, err := DevHome("dev")
	if err != nil {
		t.Fatalf("DevHome(dev) error = %v", err)
	}
	review, err := DevHome("review")
	if err != nil {
		t.Fatalf("DevHome(review) error = %v", err)
	}
	if want := filepath.Join(home, DevStateDirectory, "dev", "home"); dev != want {
		t.Errorf("dev home = %q, want %q", dev, want)
	}
	if dev == review {
		t.Fatalf("channels must not share a home: %q", dev)
	}
	// The layout is complete before anything is written, so a home can be
	// described and reported without side effects.
	if _, err := os.Stat(dev); !os.IsNotExist(err) {
		t.Errorf("DevHome created a directory: stat error = %v", err)
	}
}

func TestDevHomeRejectsEscapingChannels(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	for _, channel := range []string{"../production", "/absolute", "a/b", ".", ".."} {
		if _, err := DevHome(channel); err == nil {
			t.Errorf("DevHome(%q) succeeded, want a channel error", channel)
		}
	}
}

func TestAnEmptyChannelIsNotAChannel(t *testing.T) {
	// An empty channel means "no channel", which selects the shared home. It
	// must never resolve to a state directory or error.
	t.Setenv("HOME", t.TempDir())
	t.Setenv(EnvHome, "")
	t.Setenv(EnvDevHome, "")
	version.Channel = ""

	paths, err := Resolve("")
	if err != nil {
		t.Fatalf("Resolve() error = %v", err)
	}
	if got := paths.Home; got != filepath.Join(os.Getenv("HOME"), DefaultDirectory) {
		t.Fatalf("Home = %q, want the shared home", got)
	}
}

func TestIgnoredHomeNamesAChosenKITHOME(t *testing.T) {
	// IgnoredHome reads version.Channel, so this test owns it.
	user := t.TempDir()
	t.Setenv("HOME", user)
	t.Setenv(EnvDevHome, "")
	channelHome := filepath.Join(user, DevStateDirectory, "dev", "home")
	scratch := filepath.Join(t.TempDir(), "scratch")
	cases := []struct {
		name    string
		channel string
		kitHome string
		want    string
		ignored bool
	}{
		{name: "a scratch home is named", channel: "dev", kitHome: scratch, want: scratch, ignored: true},
		{name: "the inherited shared home is not", channel: "dev", kitHome: filepath.Join(user, DefaultDirectory)},
		{name: "the channel's own home is not", channel: "dev", kitHome: channelHome + "/"},
		{name: "an unset KIT_HOME is not", channel: "dev"},
		{name: "a build without a channel reads it", kitHome: scratch},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			t.Setenv(EnvHome, test.kitHome)
			version.Channel = test.channel
			defer func() { version.Channel = "" }()
			paths, err := Resolve("")
			if err != nil {
				t.Fatalf("Resolve() error = %v", err)
			}
			got, ignored := IgnoredHome(paths)
			if got != test.want || ignored != test.ignored {
				t.Fatalf("IgnoredHome() = %q, %v; want %q, %v", got, ignored, test.want, test.ignored)
			}
		})
	}
}

func TestHomeVariableIsTheOneTheBuildReads(t *testing.T) {
	// HomeVariable reads version.Channel, so this test owns it.
	version.Channel = ""
	if got := HomeVariable(); got != "KIT_HOME" {
		t.Errorf("HomeVariable() without a channel = %q, want KIT_HOME", got)
	}
	version.Channel = "dev"
	defer func() { version.Channel = "" }()
	if got := HomeVariable(); got != "KIT_DEV_HOME" {
		t.Errorf("HomeVariable() with a channel = %q, want KIT_DEV_HOME", got)
	}
}
