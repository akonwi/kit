package sqlitestore

import (
	"path/filepath"
	"slices"
	"testing"

	"github.com/akonwi/kit/droids"
)

// A database written before the memory index existed, or by a release that
// does not know it, has no index tables. Reading treats the index as empty,
// and opening the database for writing creates the tables without changing
// its schema version.
func TestMemoryIndexTablesAreCreatedOnOpenOutsideMigrations(t *testing.T) {
	path := filepath.Join(t.TempDir(), "droid.sqlite")
	store, err := Open(t.Context(), Options{Path: path})
	if err != nil {
		t.Fatal(err)
	}
	var version int
	if err := store.db.QueryRowContext(t.Context(), `SELECT MAX(version) FROM schema_migrations`).Scan(&version); err != nil || version != len(migrations) {
		t.Fatalf("schema version = %d, %v; want %d", version, err, len(migrations))
	}
	if _, err := store.db.ExecContext(t.Context(), `DROP TABLE memory_index; DROP TABLE memory_index_state`); err != nil {
		t.Fatal(err)
	}
	if state, err := store.MemoryIndexState(t.Context()); err != nil || state != (droids.MemoryIndexState{}) {
		t.Fatalf("state without index tables = %+v, %v", state, err)
	}
	if found, err := store.SearchMemoryIndex(t.Context(), droids.MemoryIndexQuery{Terms: []string{"needle"}, Limit: 10}); err != nil || len(found) != 0 {
		t.Fatalf("search without index tables = %v, %v", found, err)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}

	store, err = Open(t.Context(), Options{Path: path})
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if err := store.IndexMemory(t.Context(), droids.MemoryIndexBatch{Version: 1, Through: 2, Entries: []droids.MemoryIndexEntry{{Sequence: 2, Text: "a needle"}}}); err != nil {
		t.Fatal(err)
	}
	found, err := store.SearchMemoryIndex(t.Context(), droids.MemoryIndexQuery{Terms: []string{"needle"}, Limit: 10})
	if err != nil || !slices.Equal(found, []uint64{2}) {
		t.Fatalf("search after reopening = %v, %v", found, err)
	}
}

func TestMemoryIndexMatchAsksForEveryTrigramOnce(t *testing.T) {
	if got, want := memoryIndexMatch([]string{`a"bcb"`, "ab", "über"}), `"a""b" AND """bc" AND "bcb" AND "cb""" AND "übe" AND "ber"`; got != want {
		t.Fatalf("match = %s, want %s", got, want)
	}
}
