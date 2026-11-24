//go:build darwin

package daemonctl

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"fmt"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/akonwi/kit/internal/apphome"
)

// launchdLabelPrefix begins the label of every home's server agent.
const launchdLabelPrefix = "com.akonwi.kit.server."

// launchctlTimeout bounds one launchctl command.
const launchctlTimeout = 10 * time.Second

// launchctlFunc runs launchctl with arguments and returns its combined
// output. Tests replace it.
type launchctlFunc func(ctx context.Context, arguments ...string) ([]byte, error)

// launcher starts and removes a home's server agent through launchd.
type launcher struct {
	launchctl launchctlFunc
	uid       int
	// environment is the starter's environment, which the agent is given.
	environment []string
	// detached starts a daemon when there is no GUI domain.
	detached func(context.Context, daemonSpec) error
}

func defaultLauncher() launcher {
	return launcher{
		launchctl:   runLaunchctl,
		uid:         os.Getuid(),
		environment: os.Environ(),
		detached:    startDetached,
	}
}

// startDaemon starts spec as a per-user launchd agent in the user's GUI
// domain, or as a detached process where there is none, such as on a Mac
// reached over SSH that nobody is logged in to (ADR 0076).
func startDaemon(ctx context.Context, spec daemonSpec) error {
	return defaultLauncher().start(ctx, spec)
}

// removeLauncherJob removes the home's agent from launchd once its server
// has exited, so a later start can submit it again.
func removeLauncherJob(ctx context.Context, paths apphome.Paths) error {
	return defaultLauncher().remove(ctx, paths)
}

func (l launcher) start(ctx context.Context, spec daemonSpec) error {
	domain := l.domain()
	if _, err := l.launchctl(ctx, "print", domain); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return l.detached(ctx, spec)
	}
	label := launchdLabel(spec.Paths)
	// The coordinator launches only when no server holds the home's lifetime
	// lock, so a job still loaded under this label has nothing running.
	if err := l.bootout(ctx, label); err != nil {
		return err
	}
	description, err := launchdJob(label, spec, l.agentEnvironment())
	if err != nil {
		return err
	}
	jobPath := filepath.Join(spec.Paths.Run, label+".plist")
	if err := os.WriteFile(jobPath, description, 0o600); err != nil {
		return fmt.Errorf("write launchd job: %w", err)
	}
	// launchd reads the description while bootstrapping, so it isn't kept.
	defer os.Remove(jobPath)
	if output, err := l.launchctl(ctx, "bootstrap", domain, jobPath); err != nil {
		return fmt.Errorf("launchctl bootstrap %s: %w%s", label, err, outputSuffix(output))
	}
	return nil
}

func (l launcher) remove(ctx context.Context, paths apphome.Paths) error {
	if _, err := l.launchctl(ctx, "print", l.domain()); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return nil
	}
	return l.bootout(ctx, launchdLabel(paths))
}

// bootout removes label from the GUI domain. A label that isn't loaded is
// already removed.
func (l launcher) bootout(ctx context.Context, label string) error {
	target := l.domain() + "/" + label
	if _, err := l.launchctl(ctx, "print", target); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return nil
	}
	if output, err := l.launchctl(ctx, "bootout", target); err != nil {
		return fmt.Errorf("launchctl bootout %s: %w%s", label, err, outputSuffix(output))
	}
	return nil
}

func (l launcher) domain() string { return "gui/" + strconv.Itoa(l.uid) }

// notPassed are variables of the starter that describe the starting
// process itself, not the user, so the agent isn't given them.
var notPassed = map[string]bool{
	"KIT_SESSION_ID":       true,
	"PWD":                  true,
	"OLDPWD":               true,
	"SHLVL":                true,
	"_":                    true,
	"XPC_SERVICE_NAME":     true,
	"XPC_FLAGS":            true,
	"__CFBundleIdentifier": true,
}

// agentEnvironment is the starter's environment, which the agent is given
// as a server started directly would inherit it. The server then lays its
// login-shell environment over it.
func (l launcher) agentEnvironment() map[string]string {
	environment := map[string]string{}
	for _, entry := range l.environment {
		key, value, ok := strings.Cut(entry, "=")
		if !ok || key == "" || notPassed[key] {
			continue
		}
		environment[key] = value
	}
	return environment
}

// launchdLabel names a home's server agent. Each home has its own label, so
// a development or test home never touches another home's agent.
func launchdLabel(paths apphome.Paths) string {
	home := filepath.Clean(paths.Home)
	if resolved, err := filepath.EvalSymlinks(home); err == nil {
		home = resolved
	}
	sum := sha256.Sum256([]byte(home))
	return launchdLabelPrefix + hex.EncodeToString(sum[:16])
}

// launchdJob describes the agent that runs spec. It runs once when loaded and
// is never restarted or started at login.
func launchdJob(label string, spec daemonSpec, environment map[string]string) ([]byte, error) {
	var body bytes.Buffer
	key := func(name string) {
		body.WriteString("<key>")
		_ = xml.EscapeText(&body, []byte(name))
		body.WriteString("</key>")
	}
	text := func(value string) error {
		if strings.ContainsRune(value, 0) {
			return fmt.Errorf("launchd job value contains NUL")
		}
		body.WriteString("<string>")
		if err := xml.EscapeText(&body, []byte(value)); err != nil {
			return err
		}
		body.WriteString("</string>")
		return nil
	}
	key("Label")
	if err := text(label); err != nil {
		return nil, err
	}
	key("ProgramArguments")
	body.WriteString("<array>")
	for _, argument := range append([]string{spec.Executable}, spec.Arguments...) {
		if err := text(argument); err != nil {
			return nil, err
		}
	}
	body.WriteString("</array>")
	key("WorkingDirectory")
	if err := text(spec.Paths.Home); err != nil {
		return nil, err
	}
	key("StandardInPath")
	if err := text(os.DevNull); err != nil {
		return nil, err
	}
	for _, name := range []string{"StandardOutPath", "StandardErrorPath"} {
		key(name)
		if err := text(spec.Paths.ServerLog); err != nil {
			return nil, err
		}
	}
	key("RunAtLoad")
	body.WriteString("<true/>")
	key("KeepAlive")
	body.WriteString("<false/>")
	key("ProcessType")
	if err := text("Interactive"); err != nil {
		return nil, err
	}
	if len(environment) > 0 {
		key("EnvironmentVariables")
		body.WriteString("<dict>")
		for _, name := range slices.Sorted(maps.Keys(environment)) {
			key(name)
			if err := text(environment[name]); err != nil {
				return nil, err
			}
		}
		body.WriteString("</dict>")
	}
	return []byte(`<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>` + body.String() + "</dict></plist>\n"), nil
}

func runLaunchctl(ctx context.Context, arguments ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, launchctlTimeout)
	defer cancel()
	command := exec.CommandContext(ctx, "/bin/launchctl", arguments...)
	output, err := command.CombinedOutput()
	if err != nil && ctx.Err() != nil {
		return output, fmt.Errorf("launchctl %s: %w", strings.Join(arguments, " "), ctx.Err())
	}
	return output, err
}

func outputSuffix(output []byte) string {
	text := strings.TrimSpace(string(output))
	if text == "" {
		return ""
	}
	if lines := strings.Split(text, "\n"); len(lines) > 3 {
		text = strings.Join(lines[len(lines)-3:], "\n")
	}
	return ": " + text
}
