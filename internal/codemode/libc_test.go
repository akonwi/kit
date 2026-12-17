package codemode

import (
	"os/exec"
	"strings"
	"testing"
)

// The JavaScript engine and Kit's SQLite store are C translated to Go on
// modernc.org/libc. Each translated release must run on exactly the libc
// version it was generated against, and Go builds every package with one
// libc, the highest any dependency requires, without complaint when they
// differ. Upgrade modernc.org/sqlite, modernc.org/quickjs and
// modernc.org/libquickjs together, to releases that require the same libc.
//
// The check covers the root module and apps/cli, the separate module the
// released kit executable is built from, which selects its own versions.
func TestTranslatedPackagesRunOnTheLibcTheyRequire(t *testing.T) {
	goTool, err := exec.LookPath("go")
	if err != nil {
		t.Fatalf("this test needs the go command: %v", err)
	}
	for _, module := range []string{"../..", "../../apps/cli"} {
		t.Run(module, func(t *testing.T) {
			command := func(args ...string) string {
				t.Helper()
				run := exec.Command(goTool, args...)
				run.Dir = module
				output, err := run.Output()
				if err != nil {
					t.Fatalf("go %s: %v", strings.Join(args, " "), err)
				}
				return string(output)
			}
			selected := map[string]string{}
			for _, line := range strings.Split(strings.TrimSpace(command("list", "-m", "modernc.org/libc", "modernc.org/sqlite", "modernc.org/libquickjs")), "\n") {
				path, version, _ := strings.Cut(line, " ")
				selected[path] = version
			}
			required := map[string]string{}
			for _, line := range strings.Split(command("mod", "graph"), "\n") {
				from, to, ok := strings.Cut(line, " ")
				if !ok || !strings.HasPrefix(to, "modernc.org/libc@") {
					continue
				}
				for _, path := range []string{"modernc.org/sqlite", "modernc.org/libquickjs"} {
					if from == path+"@"+selected[path] {
						required[path] = strings.TrimPrefix(to, "modernc.org/libc@")
					}
				}
			}
			for _, path := range []string{"modernc.org/sqlite", "modernc.org/libquickjs"} {
				if required[path] != selected["modernc.org/libc"] {
					t.Errorf("%s %s requires modernc.org/libc %s, but the build selects %s", path, selected[path], required[path], selected["modernc.org/libc"])
				}
			}
		})
	}
}
