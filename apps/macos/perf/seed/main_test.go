package main

import (
	"os"
	"path/filepath"
	"testing"
)

// The seeder refuses ~/.kit, a home inside it, and either reached through a
// symlink, even one whose remainder doesn't exist yet; it accepts others.
func TestIsProductionHome(t *testing.T) {
	user := t.TempDir()
	t.Setenv("HOME", user)
	production := filepath.Join(user, ".kit")
	if err := os.Mkdir(production, 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(user, "perf-link")
	if err := os.Symlink(production, link); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		home string
		want bool
	}{
		{production, true},
		{filepath.Join(production, "inner"), true},
		{link, true},
		{filepath.Join(link, "new", "home"), true},
		{filepath.Join(user, ".kit-perf", "home"), false},
		{filepath.Join(user, "perf", "home"), false},
	} {
		got, err := isProductionHome(c.home)
		if err != nil {
			t.Fatalf("%s: %v", c.home, err)
		}
		if got != c.want {
			t.Errorf("isProductionHome(%s) = %v, want %v", c.home, got, c.want)
		}
	}
}
