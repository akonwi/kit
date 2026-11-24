//go:build darwin || linux

// Package shellenv reads the user's login-shell environment, so a server
// that launchd or a detached process started runs its tools with the same
// PATH, proxies, and settings as the user's terminal (ADR 0076).
package shellenv

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// Timeout is how long a login shell has to print its environment.
const Timeout = 10 * time.Second

// outputLimit bounds what a shell may print before its environment is
// discarded.
const outputLimit = 4 << 20

// pipeWait is how long reading continues after the shell exits, for
// background processes its rc files started that still hold its output.
const pipeWait = time.Second

// homebrewPaths are added to PATH when the login shell can't be read, so
// the commonest tools are still found.
var homebrewPaths = []string{"/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"}

// kept are variables of the inherited environment that a session provides,
// kept when the shell doesn't set them.
var kept = map[string]bool{
	"SSH_AUTH_SOCK":           true,
	"TMPDIR":                  true,
	"__CF_USER_TEXT_ENCODING": true,
}

// Reader runs a login shell and reads the environment it prints.
type Reader struct {
	// Shell is the shell executable.
	Shell string
	// Dir is the directory the shell starts in, normally the user's home.
	Dir string
	// Environment is what the shell inherits.
	Environment []string
	// Timeout bounds the shell, or Timeout when zero.
	Timeout time.Duration
}

// Read runs the shell as an interactive login shell and returns the
// environment it prints. The shell runs in a new session with no
// controlling terminal and input from /dev/null, so an rc file that prompts
// reads end-of-file instead of waiting. When the shell outlives its timeout,
// its whole process group is killed.
func (r Reader) Read(ctx context.Context) ([]string, error) {
	timeout := r.Timeout
	if timeout <= 0 {
		timeout = Timeout
	}
	marker, err := newMarker()
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	// Plain words and separators, so every common shell, fish included, runs
	// it the same way.
	script := "printf '%s' " + marker + "; /usr/bin/env -0; printf '%s' " + marker
	command := exec.CommandContext(ctx, r.Shell, "-l", "-i", "-c", script)
	command.Dir = r.Dir
	command.Env = r.Environment
	command.Stdin = nil // /dev/null
	output := &limitedBuffer{limit: outputLimit}
	diagnostics := &limitedBuffer{limit: 64 << 10}
	command.Stdout = output
	command.Stderr = diagnostics
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	command.Cancel = func() error {
		// A new session leads its own process group.
		return syscall.Kill(-command.Process.Pid, syscall.SIGKILL)
	}
	command.WaitDelay = pipeWait
	runErr := command.Run()
	if ctx.Err() != nil {
		return nil, fmt.Errorf("%s didn't print its environment within %s", r.Shell, timeout)
	}
	environment, parseErr := parse(output.Bytes(), marker)
	if parseErr == nil && !output.truncated {
		return environment, nil
	}
	if runErr != nil && !errors.Is(runErr, exec.ErrWaitDelay) {
		return nil, fmt.Errorf("%s %v%s", r.Shell, runErr, lastLine(diagnostics.Bytes()))
	}
	if output.truncated {
		return nil, fmt.Errorf("%s printed more than %d bytes", r.Shell, outputLimit)
	}
	return nil, fmt.Errorf("%s: %w%s", r.Shell, parseErr, lastLine(diagnostics.Bytes()))
}

// Resolve reads the login-shell environment of the user's shell and merges it
// with inherited. When the shell can't be read it returns Fallback(inherited)
// and the reason, which the caller reports.
func Resolve(ctx context.Context, inherited []string) ([]string, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return Fallback(inherited), fmt.Errorf("find the home directory: %w", err)
	}
	shell := UserShell(ctx, lookup(inherited, "SHELL"))
	environment, err := Reader{Shell: shell, Dir: home, Environment: inherited}.Read(ctx)
	if err != nil {
		return Fallback(inherited), err
	}
	return Merge(inherited, environment), nil
}

// UserShell returns the account's login shell, else fallback when it is an
// absolute path, else /bin/zsh.
func UserShell(ctx context.Context, fallback string) string {
	if shell := accountShell(ctx); shell != "" {
		return shell
	}
	if filepath.IsAbs(fallback) {
		return fallback
	}
	return "/bin/zsh"
}

// accountShell reads the account's shell from Directory Services, or
// returns "" when it can't.
func accountShell(ctx context.Context) string {
	account, err := user.Current()
	if err != nil {
		return ""
	}
	if _, err := os.Stat("/usr/bin/dscl"); err != nil {
		return ""
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, "/usr/bin/dscl", ".", "-read", "/Users/"+account.Username, "UserShell").Output()
	if err != nil {
		return ""
	}
	_, shell, ok := strings.Cut(strings.TrimSpace(string(output)), "UserShell:")
	shell = strings.TrimSpace(shell)
	if !ok || !filepath.IsAbs(shell) {
		return ""
	}
	return shell
}

// Merge returns shell, the environment a login shell printed, with
// variables of inherited that must survive: Kit's own variables, which win,
// and those a session provides, kept when the shell doesn't set them.
func Merge(inherited, shell []string) []string {
	merged := make([]string, 0, len(shell)+4)
	set := make(map[string]bool, len(shell))
	own := map[string]string{}
	for _, entry := range inherited {
		key, _, _ := strings.Cut(entry, "=")
		if strings.HasPrefix(key, "KIT_") {
			own[key] = entry
		}
	}
	for _, entry := range shell {
		key, _, _ := strings.Cut(entry, "=")
		if _, ok := own[key]; ok {
			continue
		}
		set[key] = true
		merged = append(merged, entry)
	}
	for _, entry := range inherited {
		key, _, _ := strings.Cut(entry, "=")
		if _, ok := own[key]; ok || (kept[key] && !set[key]) {
			merged = append(merged, entry)
		}
	}
	return merged
}

// Fallback returns inherited with Homebrew's directories added to the front
// of PATH where they are missing.
func Fallback(inherited []string) []string {
	result := make([]string, 0, len(inherited)+1)
	found := false
	for _, entry := range inherited {
		key, value, _ := strings.Cut(entry, "=")
		if key != "PATH" {
			result = append(result, entry)
			continue
		}
		found = true
		result = append(result, "PATH="+withPaths(value))
	}
	if !found {
		result = append(result, "PATH="+withPaths("/usr/bin:/bin:/usr/sbin:/sbin"))
	}
	return result
}

func withPaths(path string) string {
	present := map[string]bool{}
	for _, directory := range filepath.SplitList(path) {
		present[directory] = true
	}
	var missing []string
	for _, directory := range homebrewPaths {
		if !present[directory] {
			missing = append(missing, directory)
		}
	}
	if len(missing) == 0 {
		return path
	}
	if path == "" {
		return strings.Join(missing, string(filepath.ListSeparator))
	}
	return strings.Join(missing, string(filepath.ListSeparator)) + string(filepath.ListSeparator) + path
}

// Replace makes environment the process environment.
func Replace(environment []string) error {
	os.Clearenv()
	for _, entry := range environment {
		key, value, _ := strings.Cut(entry, "=")
		if err := os.Setenv(key, value); err != nil {
			return fmt.Errorf("set %s: %w", key, err)
		}
	}
	return nil
}

// parse extracts the NUL-separated environment printed between two markers.
// Anything rc files print before or after is ignored.
func parse(output []byte, marker string) ([]string, error) {
	start := bytes.Index(output, []byte(marker))
	end := bytes.LastIndex(output, []byte(marker))
	if start < 0 || end <= start {
		return nil, errors.New("printed no environment")
	}
	body := output[start+len(marker) : end]
	var environment []string
	for _, entry := range bytes.Split(body, []byte{0}) {
		if len(entry) == 0 {
			continue
		}
		key, _, ok := bytes.Cut(entry, []byte("="))
		if !ok || len(key) == 0 {
			return nil, fmt.Errorf("printed an invalid environment entry %q", truncate(string(entry), 80))
		}
		environment = append(environment, string(entry))
	}
	if len(environment) == 0 {
		return nil, errors.New("printed an empty environment")
	}
	return environment, nil
}

func lookup(environment []string, name string) string {
	for i := len(environment) - 1; i >= 0; i-- {
		if key, value, ok := strings.Cut(environment[i], "="); ok && key == name {
			return value
		}
	}
	return ""
}

func newMarker() (string, error) {
	random := make([]byte, 16)
	if _, err := rand.Read(random); err != nil {
		return "", fmt.Errorf("create environment marker: %w", err)
	}
	return "KITENV" + hex.EncodeToString(random), nil
}

// lastLine returns the last non-empty line of output as ": line", or "".
func lastLine(output []byte) string {
	lines := strings.Split(strings.TrimSpace(string(output)), "\n")
	line := strings.TrimSpace(lines[len(lines)-1])
	if line == "" {
		return ""
	}
	return ": " + truncate(line, 200)
}

func truncate(text string, limit int) string {
	runes := []rune(text)
	if len(runes) <= limit {
		return text
	}
	return string(runes[:limit]) + "…"
}

// limitedBuffer keeps the first limit bytes written to it.
type limitedBuffer struct {
	buffer    bytes.Buffer
	limit     int
	truncated bool
}

func (b *limitedBuffer) Write(data []byte) (int, error) {
	room := b.limit - b.buffer.Len()
	if room <= 0 {
		b.truncated = b.truncated || len(data) > 0
		return len(data), nil
	}
	if len(data) > room {
		b.buffer.Write(data[:room])
		b.truncated = true
		return len(data), nil
	}
	b.buffer.Write(data)
	return len(data), nil
}

func (b *limitedBuffer) Bytes() []byte { return b.buffer.Bytes() }
