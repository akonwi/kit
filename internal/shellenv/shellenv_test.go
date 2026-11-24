//go:build darwin || linux

package shellenv

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"
)

// fakeShell writes a shell that runs prelude, then the script Read passes
// with -l -i -c, under /bin/sh.
func fakeShell(t *testing.T, prelude string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "shell")
	script := "#!/bin/sh\n" +
		"[ \"$1 $2 $3\" = \"-l -i -c\" ] || { echo \"unexpected arguments: $*\" >&2; exit 64; }\n" +
		prelude + "\n" +
		"exec /bin/sh -c \"$4\"\n"
	if err := os.WriteFile(path, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestReadReturnsTheEnvironmentTheShellPrints(t *testing.T) {
	shell := fakeShell(t, `echo "Welcome back"; export GREETING='two
lines'; export PATH=/opt/homebrew/bin:/usr/bin:/bin`)
	environment, err := Reader{Shell: shell, Dir: t.TempDir(), Environment: []string{"PATH=/usr/bin:/bin", "HOME=/home/me"}}.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"GREETING=two\nlines", "PATH=/opt/homebrew/bin:/usr/bin:/bin", "HOME=/home/me"} {
		if !slices.Contains(environment, want) {
			t.Errorf("environment lacks %q: %q", want, environment)
		}
	}
}

func TestReadAnswersAPromptingRCFileWithEndOfFile(t *testing.T) {
	shell := fakeShell(t, `printf 'Update now? [y/N] '; read answer; export ANSWER="[$answer]"`)
	// A prompt that waited for an answer would outlive the timeout.
	environment, err := Reader{Shell: shell, Dir: t.TempDir(), Environment: []string{"PATH=/usr/bin:/bin"}, Timeout: 5 * time.Second}.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(environment, "ANSWER=[]") {
		t.Errorf("environment = %q, want ANSWER=[]", environment)
	}
}

func TestReadRunsTheShellWithoutAControllingTerminal(t *testing.T) {
	shell := fakeShell(t, `if (exec </dev/tty) 2>/dev/null; then export TERMINAL=yes; else export TERMINAL=no; fi`)
	environment, err := Reader{Shell: shell, Dir: t.TempDir(), Environment: []string{"PATH=/usr/bin:/bin"}}.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(environment, "TERMINAL=no") {
		t.Errorf("environment = %q, want TERMINAL=no", environment)
	}
}

func TestReadKillsAShellThatHangsAtItsTimeout(t *testing.T) {
	directory := t.TempDir()
	pidFile := filepath.Join(directory, "sleeper.pid")
	shell := fakeShell(t, "sleep 30 &\necho $! > "+pidFile+"\nwait")
	started := time.Now()
	_, err := Reader{Shell: shell, Dir: directory, Environment: []string{"PATH=/usr/bin:/bin"}, Timeout: 2 * time.Second}.Read(context.Background())
	if err == nil || !strings.Contains(err.Error(), "didn't print its environment within 2s") {
		t.Fatalf("Read error = %v, want a timeout", err)
	}
	if elapsed := time.Since(started); elapsed > 6*time.Second {
		t.Errorf("a hanging shell took %s to give up on", elapsed)
	}
	// The process group is killed, so the shell's background child is gone.
	waitForExit(t, pidFile)
}

func TestReadEndsWhatTheShellLeftRunning(t *testing.T) {
	directory := t.TempDir()
	pidFile := filepath.Join(directory, "background.pid")
	shell := fakeShell(t, "sleep 30 &\necho $! > "+pidFile)
	started := time.Now()
	environment, err := Reader{Shell: shell, Dir: directory, Environment: []string{"PATH=/usr/bin:/bin", "A=1"}}.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(environment, "A=1") {
		t.Errorf("environment = %q, want A=1", environment)
	}
	if elapsed := time.Since(started); elapsed > 5*time.Second {
		t.Errorf("a background process held Read for %s", elapsed)
	}
	waitForExit(t, pidFile)
}

func TestReadRejectsAnEnvironmentFromAShellThatFailed(t *testing.T) {
	// The environment is printed, then the shell fails.
	shell := fakeShell(t, `/bin/sh -c "$4"; exit 4`)
	_, err := Reader{Shell: shell, Dir: t.TempDir(), Environment: []string{"PATH=/usr/bin:/bin"}}.Read(context.Background())
	if err == nil || err.Error() != shell+" exit status 4" {
		t.Fatalf("Read error = %v, want exit status 4", err)
	}
}

func TestReadIgnoresWhatRCFilesPrint(t *testing.T) {
	shell := fakeShell(t, `printf 'banner\0NOT=ENV\0'; echo "warning" >&2`)
	environment, err := Reader{Shell: shell, Dir: t.TempDir(), Environment: []string{"PATH=/usr/bin:/bin", "A=1"}}.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"A=1", "PATH=/usr/bin:/bin"}; !slices.Equal(slices.Sorted(slices.Values(withoutShellVariables(environment))), want) {
		t.Errorf("environment = %q, want %q", environment, want)
	}
}

// withoutShellVariables drops what sh itself adds to the environment.
func withoutShellVariables(environment []string) []string {
	var kept []string
	for _, entry := range environment {
		key, _, _ := strings.Cut(entry, "=")
		if key == "PWD" || key == "SHLVL" || key == "OLDPWD" || key == "_" {
			continue
		}
		kept = append(kept, entry)
	}
	return kept
}

// waitForExit waits for the process whose pid is in pidFile to be gone.
func waitForExit(t *testing.T, pidFile string) {
	t.Helper()
	pid, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(3 * time.Second)
	for exec.Command("/bin/kill", "-0", strings.TrimSpace(string(pid))).Run() == nil {
		if time.Now().After(deadline) {
			t.Fatalf("process %s is still running", strings.TrimSpace(string(pid)))
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestReadReportsAShellThatFails(t *testing.T) {
	shell := fakeShell(t, `echo "zshrc:12: command not found: nvm" >&2; exit 3`)
	_, err := Reader{Shell: shell, Dir: t.TempDir(), Environment: []string{"PATH=/usr/bin:/bin"}}.Read(context.Background())
	if err == nil || err.Error() != shell+" exit status 3: zshrc:12: command not found: nvm" {
		t.Fatalf("Read error = %v", err)
	}
}

func TestReadUsesInteractiveLoginZshFiles(t *testing.T) {
	if _, err := os.Stat("/bin/zsh"); err != nil {
		t.Skip("zsh is not installed")
	}
	dotdir := t.TempDir()
	write := func(name, content string) {
		if err := os.WriteFile(filepath.Join(dotdir, name), []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write(".zprofile", "export FROM_PROFILE=1\n")
	write(".zshrc", "export FROM_RC=1\n")
	environment, err := Reader{
		Shell:       "/bin/zsh",
		Dir:         dotdir,
		Environment: []string{"PATH=/usr/bin:/bin", "HOME=" + dotdir, "ZDOTDIR=" + dotdir},
	}.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"FROM_PROFILE=1", "FROM_RC=1"} {
		if !slices.Contains(environment, want) {
			t.Errorf("environment lacks %q", want)
		}
	}
}

func TestParseSplitsTheEnvironment(t *testing.T) {
	environment, err := parse([]byte("A=1\x00B=x=y\x00C=two\nlines\x00"))
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"A=1", "B=x=y", "C=two\nlines"}; !slices.Equal(environment, want) {
		t.Errorf("environment = %q, want %q", environment, want)
	}
	if _, err := parse(nil); err == nil || err.Error() != "printed an empty environment" {
		t.Errorf("parse(nil) = %v", err)
	}
	if _, err := parse([]byte("=1\x00")); err == nil || err.Error() != `printed an invalid environment entry "=1"` {
		t.Errorf("parse without a name = %v", err)
	}
}

func TestMergeLaysTheShellOverWhatTheServerInherited(t *testing.T) {
	inherited := []string{
		"PATH=/usr/bin:/bin",
		"SSH_AUTH_SOCK=/launchd/Listeners",
		"KIT_HOME=/Users/me/.kit",
		"OPENAI_API_KEY=exported-in-a-terminal",
	}
	shell := []string{
		"PATH=/opt/homebrew/bin:/usr/bin:/bin",
		"KIT_HOME=/elsewhere",
		"EDITOR=vim",
	}
	want := []string{
		"PATH=/opt/homebrew/bin:/usr/bin:/bin",
		"SSH_AUTH_SOCK=/launchd/Listeners",
		"KIT_HOME=/Users/me/.kit",
		"OPENAI_API_KEY=exported-in-a-terminal",
		"EDITOR=vim",
	}
	if got := Merge(inherited, shell); !slices.Equal(got, want) {
		t.Errorf("Merge = %q, want %q", got, want)
	}
}

func TestFallbackAddsHomebrewToPath(t *testing.T) {
	tests := []struct {
		inherited []string
		want      []string
	}{
		{[]string{"HOME=/h", "PATH=/usr/bin:/bin"}, []string{"HOME=/h", "PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin"}},
		{[]string{"PATH=/usr/local/bin:/usr/bin"}, []string{"PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin"}},
		{[]string{"HOME=/h"}, []string{"HOME=/h", "PATH=/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"}},
	}
	for _, test := range tests {
		if got := Fallback(test.inherited); !slices.Equal(got, test.want) {
			t.Errorf("Fallback(%q) = %q, want %q", test.inherited, got, test.want)
		}
	}
}

func TestUserShellFallsBackToAnAbsoluteShell(t *testing.T) {
	// The account's shell wins where Directory Services answers; either
	// way the result is an absolute path.
	if shell := UserShell(context.Background(), "zsh"); !filepath.IsAbs(shell) {
		t.Errorf("UserShell = %q, want an absolute path", shell)
	}
}
