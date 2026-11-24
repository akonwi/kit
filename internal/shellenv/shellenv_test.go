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
	pid, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatal(err)
	}
	// The process group is killed, so the shell's background child is gone.
	deadline := time.Now().Add(2 * time.Second)
	for exec.Command("/bin/kill", "-0", strings.TrimSpace(string(pid))).Run() == nil {
		if time.Now().After(deadline) {
			t.Fatalf("the hanging shell's child %s is still running", strings.TrimSpace(string(pid)))
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestReadDoesNotWaitForBackgroundProcessesHoldingItsOutput(t *testing.T) {
	shell := fakeShell(t, "sleep 30 &")
	started := time.Now()
	environment, err := Reader{Shell: shell, Dir: t.TempDir(), Environment: []string{"PATH=/usr/bin:/bin", "A=1"}, Timeout: 10 * time.Second}.Read(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(environment, "A=1") {
		t.Errorf("environment = %q, want A=1", environment)
	}
	if elapsed := time.Since(started); elapsed > 4*time.Second {
		t.Errorf("a background process held Read for %s", elapsed)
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

func TestParseIgnoresWhatRCFilesPrintAroundTheEnvironment(t *testing.T) {
	marker := "KITENVabc"
	output := "banner " + marker + "A=1\x00B=x=y\x00" + marker + " goodbye"
	environment, err := parse([]byte(output), marker)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"A=1", "B=x=y"}; !slices.Equal(environment, want) {
		t.Errorf("environment = %q, want %q", environment, want)
	}
	if _, err := parse([]byte("no markers"), marker); err == nil || err.Error() != "printed no environment" {
		t.Errorf("parse without markers = %v", err)
	}
}

func TestMergeKeepsKitAndSessionVariables(t *testing.T) {
	inherited := []string{
		"PATH=/usr/bin:/bin",
		"SSH_AUTH_SOCK=/launchd/Listeners",
		"TMPDIR=/var/folders/x/T/",
		"KIT_HOME=/Users/me/.kit",
		"XPC_SERVICE_NAME=com.akonwi.kit.server.abc",
	}
	shell := []string{
		"PATH=/opt/homebrew/bin:/usr/bin:/bin",
		"TMPDIR=/tmp/mine/",
		"KIT_HOME=/elsewhere",
		"EDITOR=vim",
	}
	want := []string{
		"PATH=/opt/homebrew/bin:/usr/bin:/bin",
		"TMPDIR=/tmp/mine/",
		"EDITOR=vim",
		"SSH_AUTH_SOCK=/launchd/Listeners",
		"KIT_HOME=/Users/me/.kit",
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
