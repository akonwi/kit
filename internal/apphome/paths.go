// Package apphome owns Kit's on-disk path layout.
package apphome

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/akonwi/kit/internal/securefs"
	"github.com/akonwi/kit/internal/version"
)

const (
	// EnvHome overrides the data directory of a build bound to no channel.
	EnvHome = "KIT_HOME"
	// EnvDevHome overrides the data directory of a build bound to a channel.
	// Kit never sets it for the processes it starts, so unlike KIT_HOME, which
	// every agent shell under a server inherits, it is only ever a deliberate
	// choice.
	EnvDevHome = "KIT_DEV_HOME"
	// DefaultDirectory is Kit's directory beneath the user home.
	DefaultDirectory = ".kit"
)

// Paths contains every application-owned path derived from one Kit home.
type Paths struct {
	Home string

	Database  string
	Auth      string
	MCPAuth   string
	Settings  string
	MCPConfig string
	ServerID  string
	MachineID string
	// SavedServers lists the servers this home's clients can attach to.
	SavedServers string
	// ServerTokens holds the device tokens of saved URL servers.
	ServerTokens string

	Agents            string
	Attachments       string
	Cache             string
	ModelCatalogCache string
	// OpenAICodexModelCache holds the OpenAI Codex account's model listing.
	OpenAICodexModelCache string
	Droids                string
	Logs                  string
	Plugins               string
	Prompts               string
	Scratchpads           string
	Skills                string
	// Tasks holds background task logs, one directory per session.
	Tasks  string
	Themes string

	// Server holds the installed Kit Server versions (ADR 0076):
	// ServerVersions holds each version, ServerCurrent links the one that
	// runs, ServerInstallLock serializes installing and activating them, and
	// ServerUpdateLock is held through a whole server update (ADR 0079).
	Server            string
	ServerVersions    string
	ServerCurrent     string
	ServerInstallLock string
	ServerUpdateLock  string

	Run              string
	ServerExecutable string
	ServerRegistry   string
	ServerToken      string
	ServerLog        string
	StartupLock      string
	ServerLock       string
}

// Resolve selects an explicit home, then the environment's, then the build's
// default. A build bound to no channel reads KIT_HOME and defaults to the
// shared ~/.kit. A build bound to a channel reads KIT_DEV_HOME instead and
// defaults to that channel's isolated home: it ignores KIT_HOME, which a
// server sets for every process it starts, so a development build run from
// an agent's shell never reaches the home that server serves (ADR 0047).
//
// A channel's own home keeps its provider and MCP credentials in
// DevCredentials rather than in the home, so development builds log in
// once. Any other home, including a scratch KIT_DEV_HOME, keeps its own
// (ADR 0102).
func Resolve(explicit string) (Paths, error) {
	home, err := resolveHome(explicit)
	if err != nil {
		return Paths{}, err
	}
	return withDevCredentials(FromHome(home)), nil
}

func resolveHome(explicit string) (string, error) {
	home := explicit
	if home == "" {
		home = os.Getenv(HomeVariable())
	}
	if home != "" {
		absolute, err := filepath.Abs(home)
		if err != nil {
			return "", fmt.Errorf("resolve Kit home %q: %w", home, err)
		}
		return absolute, nil
	}
	if version.Channel != "" {
		isolated, err := DevHome(version.Channel)
		if err != nil {
			return "", fmt.Errorf("resolve development Kit home: %w", err)
		}
		return isolated, nil
	}
	userHome, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("resolve user home: %w", err)
	}
	return filepath.Join(userHome, DefaultDirectory), nil
}

// withDevCredentials points the credential files of a channel's own home at
// the shared development credential directory. Other homes are unchanged.
func withDevCredentials(paths Paths) Paths {
	if version.Channel == "" {
		return paths
	}
	own, err := DevHome(version.Channel)
	if err != nil || filepath.Clean(paths.Home) != own {
		return paths
	}
	shared, err := DevCredentials()
	if err != nil {
		return paths
	}
	paths.Auth = filepath.Join(shared, "auth.json")
	paths.MCPAuth = filepath.Join(shared, "mcp-auth.json")
	return paths
}

// HomeVariable names the environment variable that chooses this build's
// home: KIT_DEV_HOME for a build bound to a channel, KIT_HOME otherwise. A
// command line that runs this build in another home sets it.
func HomeVariable() string {
	if version.Channel != "" {
		return EnvDevHome
	}
	return EnvHome
}

// IgnoredHome reports the KIT_HOME a build bound to a channel ignored in
// resolving home, when it looks chosen rather than inherited: it names
// neither home nor the shared ~/.kit, which an agent's shell inherits from
// the server it runs under. Such a KIT_HOME is likely meant for this build,
// which reads KIT_DEV_HOME instead.
func IgnoredHome(home Paths) (string, bool) {
	value := os.Getenv(EnvHome)
	if version.Channel == "" || value == "" {
		return "", false
	}
	absolute, err := filepath.Abs(value)
	if err != nil {
		return value, true
	}
	if absolute == filepath.Clean(home.Home) {
		return "", false
	}
	if userHome, err := os.UserHomeDir(); err == nil && absolute == filepath.Join(userHome, DefaultDirectory) {
		return "", false
	}
	return value, true
}

// DevStateDirectory is the machine-wide root of isolated development state. It
// is the same on every platform: Kit's supported systems are single-user
// developer machines, and one path keeps dev homes predictable when moving
// between them.
const DevStateDirectory = ".local/state/kit"

// DevCredentials is the directory whose auth.json and mcp-auth.json every
// channel's own home uses, so development builds share one login per
// provider and MCP server. Production and scratch homes never use it. The
// credential store's lock beside each file serializes every server that
// shares it, as it does the servers of one home.
func DevCredentials() (string, error) {
	userHome, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("resolve user home: %w", err)
	}
	return filepath.Join(userHome, DevStateDirectory, "credentials"), nil
}

// DevHome is the isolated home a channel such as "dev" binds to. Each channel
// owns its own home beneath the user's state directory, so its daemon,
// database, credentials, and logs never share state with the shared default or
// with another channel. The home is derived, never created: Resolve only
// selects a path, and the directory appears when a command needs it.
func DevHome(channel string) (string, error) {
	userHome, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("resolve user home: %w", err)
	}
	// A channel names a home directory namespace, so it must be exactly one
	// path segment. This keeps a channel such as "dev" or a worktree name
	// from escaping the state directory.
	if channel == "." || channel == ".." || channel != filepath.Base(filepath.Clean(channel)) || strings.ContainsAny(channel, "/\\") {
		return "", fmt.Errorf("invalid Kit channel %q: want a single directory name", channel)
	}
	return filepath.Join(userHome, DevStateDirectory, channel, "home"), nil
}

// FromHome derives the full path layout from home without touching disk.
func FromHome(home string) Paths {
	home = filepath.Clean(home)
	run := filepath.Join(home, "run")
	logs := filepath.Join(home, "logs")
	modelCache := filepath.Join(home, ".cache")
	return Paths{
		Home: home,

		Database:  filepath.Join(home, "kit.db"),
		Auth:      filepath.Join(home, "auth.json"),
		MCPAuth:   filepath.Join(home, "mcp-auth.json"),
		Settings:  filepath.Join(home, "settings.json"),
		MCPConfig: filepath.Join(home, "mcp.json"),
		ServerID:  filepath.Join(home, "server-id"),
		MachineID: filepath.Join(home, "machine-id"),

		SavedServers: filepath.Join(home, "servers.json"),
		ServerTokens: filepath.Join(home, "server-tokens.json"),

		Agents:                filepath.Join(home, "agents"),
		Attachments:           filepath.Join(home, "attachments"),
		Cache:                 filepath.Join(home, "cache"),
		ModelCatalogCache:     filepath.Join(modelCache, "models.dev.json"),
		OpenAICodexModelCache: filepath.Join(modelCache, "openai-codex-models.json"),
		Droids:                filepath.Join(home, "droids"),
		Logs:                  logs,
		Plugins:               filepath.Join(home, "plugins"),
		Prompts:               filepath.Join(home, "prompts"),
		Scratchpads:           filepath.Join(home, "scratchpads"),
		Skills:                filepath.Join(home, "skills"),
		Tasks:                 filepath.Join(home, "tasks"),
		Themes:                filepath.Join(home, "themes"),

		Server:            filepath.Join(home, "server"),
		ServerVersions:    filepath.Join(home, "server", "Versions"),
		ServerCurrent:     filepath.Join(home, "server", "Current"),
		ServerInstallLock: filepath.Join(home, "server", "install.lock"),
		ServerUpdateLock:  filepath.Join(home, "server", "update.lock"),

		Run:              run,
		ServerExecutable: filepath.Join(run, "kit-daemon"),
		ServerRegistry:   filepath.Join(run, "server.json"),
		ServerToken:      filepath.Join(run, "server.token"),
		ServerLog:        filepath.Join(logs, "server.log"),
		StartupLock:      filepath.Join(run, "startup.lock"),
		ServerLock:       filepath.Join(run, "server.lock"),
	}
}

// Ensure creates application directories with user-only permissions.
func (p Paths) Ensure() error {
	if p.Home == "" {
		return errors.New("Kit home is empty")
	}

	directories := []string{
		p.Home,
		p.Agents,
		p.Attachments,
		p.Cache,
		filepath.Dir(p.ModelCatalogCache),
		p.Droids,
		p.Logs,
		p.Plugins,
		p.Prompts,
		p.Run,
		p.Scratchpads,
		p.Skills,
		p.Themes,
	}
	for _, directory := range directories {
		if err := securefs.MakePrivateDir(directory); err != nil {
			return fmt.Errorf("create private Kit directory %q: %w", directory, err)
		}
	}
	return nil
}
