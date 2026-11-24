//go:build darwin || linux

// Package shellenv reads the user's login-shell environment, so a server
// that launchd or a detached process started runs its tools with the same
// PATH, proxies, and settings as the user's terminal (ADR 0076).
package shellenv

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"time"

	"github.com/akonwi/kit/internal/childproc"
)

// Timeout is how long a login shell has to print its environment.
const Timeout = 10 * time.Second

// outputLimit bounds the environment a shell may print.
const outputLimit = 4 << 20

// homebrewPaths are added to PATH when the login shell can't be read, so
// the commonest tools are still found.
var homebrewPaths = []string{"/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin"}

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
// controlling terminal and its input closed, so an rc file that prompts
// reads end-of-file instead of waiting. Its whole process group is killed
// once it exits or outlives its timeout, so nothing its rc files started
// is left behind. A shell that exits unsuccessfully reports an error even
// when it printed an environment.
func (r Reader) Read(ctx context.Context) ([]string, error) {
	timeout := r.Timeout
	if timeout <= 0 {
		timeout = Timeout
	}
	// The shell writes its environment to a file of its own, so nothing its
	// rc files print can be mistaken for it, and it is complete once the
	// shell exits.
	directory, err := os.MkdirTemp("", "kit-shellenv-")
	if err != nil {
		return nil, fmt.Errorf("create environment directory: %w", err)
	}
	defer os.RemoveAll(directory)
	target := filepath.Join(directory, "environment")
	if strings.ContainsAny(target, "'\n") {
		return nil, fmt.Errorf("temporary directory %q can't be quoted for a shell", directory)
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	// Plain words and a redirection, so every common shell, fish included,
	// runs it the same way. The file doesn't exist yet, so a shell set not
	// to clobber files still writes it.
	script := "/usr/bin/env -0 > '" + target + "'"
	environment := r.Environment
	if environment == nil {
		environment = []string{}
	}
	process, err := childproc.Start(ctx, childproc.Spec{
		Path:       r.Shell,
		Args:       []string{"-l", "-i", "-c", script},
		Dir:        r.Dir,
		Env:        environment,
		NewSession: true,
	})
	if err != nil {
		return nil, fmt.Errorf("start %s: %w", r.Shell, err)
	}
	_ = process.Input().Close()
	drained := make(chan struct{})
	go func() {
		defer close(drained)
		// What rc files print is drained so they never block on a full
		// pipe. The supervisor closes it once the group is gone.
		_, _ = io.Copy(io.Discard, process.Output())
	}()
	<-process.Done()
	<-drained
	runErr := process.Wait(context.Background())
	if ctx.Err() != nil {
		return nil, fmt.Errorf("%s didn't print its environment within %s", r.Shell, timeout)
	}
	if runErr != nil {
		return nil, fmt.Errorf("%s %v%s", r.Shell, firstError(runErr), lastLine([]byte(process.Stderr())))
	}
	info, err := os.Stat(target)
	if err != nil {
		return nil, fmt.Errorf("%s printed no environment%s", r.Shell, lastLine([]byte(process.Stderr())))
	}
	if info.Size() > outputLimit {
		return nil, fmt.Errorf("%s printed more than %d bytes", r.Shell, outputLimit)
	}
	printed, err := os.ReadFile(target)
	if err != nil {
		return nil, fmt.Errorf("read the environment %s printed: %w", r.Shell, err)
	}
	parsed, err := parse(printed)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", r.Shell, err)
	}
	return parsed, nil
}

// firstError is the leader's own exit error from a joined supervision error.
func firstError(err error) error {
	if joined, ok := err.(interface{ Unwrap() []error }); ok {
		if errs := joined.Unwrap(); len(errs) > 0 && errs[0] != nil {
			return errs[0]
		}
	}
	return err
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

// Merge lays shell, the environment a login shell printed, over inherited,
// the environment the server was started with. The shell's values win, so
// every server finds the same tools; variables only the starter set, such
// as an API key exported in one terminal, still reach the server. Kit's own
// variables keep their inherited values, because they describe this server.
func Merge(inherited, shell []string) []string {
	merged := make([]string, 0, len(inherited)+len(shell))
	index := map[string]int{}
	set := func(entry string, overwrite bool) {
		key, _, _ := strings.Cut(entry, "=")
		if position, ok := index[key]; ok {
			if overwrite {
				merged[position] = entry
			}
			return
		}
		index[key] = len(merged)
		merged = append(merged, entry)
	}
	for _, entry := range inherited {
		set(entry, true)
	}
	for _, entry := range shell {
		key, _, _ := strings.Cut(entry, "=")
		set(entry, !strings.HasPrefix(key, "KIT_"))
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

// parse splits a NUL-separated environment.
func parse(printed []byte) ([]string, error) {
	var environment []string
	for _, entry := range bytes.Split(printed, []byte{0}) {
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
