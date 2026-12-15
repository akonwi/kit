package sqlitestore

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"

	"github.com/akonwi/kit/droids"
)

// The memory index is derived from history and can be rebuilt from it, so
// its tables are created when a writable Store opens rather than by a
// migration. An older release that does not know them leaves them alone and
// can still open the database; the next search indexes what it appended.
//
// The full-text table is contentless, indexes trigrams of the lowercased
// text droids supplies, and keeps no positions (detail=none), which keeps it
// to a small fraction of the text's size. A query therefore asks for every
// trigram of every term, which finds a superset of the matches; droids
// verifies each candidate against its message.
const memoryIndexSchema = `
CREATE TABLE IF NOT EXISTS memory_index_state (
    singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
    version INTEGER NOT NULL CHECK (version >= 1),
    indexed_through INTEGER NOT NULL CHECK (indexed_through >= 0)
);
CREATE VIRTUAL TABLE IF NOT EXISTS memory_index USING fts5(
    text, content='', tokenize='trigram case_sensitive 1', detail=none
);
`

// maxMemoryIndexTokens bounds the trigrams one query asks for. Asking for
// fewer only widens the superset.
const maxMemoryIndexTokens = 64

var _ droids.MemoryIndex = (*Store)(nil)

func ensureMemoryIndex(ctx context.Context, db *sql.DB) error {
	if _, err := db.ExecContext(ctx, memoryIndexSchema); err != nil {
		return fmt.Errorf("droids sqlite: create memory index: %w", err)
	}
	return nil
}

// MemoryIndexState reports how far the memory index reaches.
func (s *Store) MemoryIndexState(ctx context.Context) (droids.MemoryIndexState, error) {
	conn, err := s.connection(ctx)
	if err != nil {
		return droids.MemoryIndexState{}, err
	}
	defer conn.Close()
	return memoryIndexState(ctx, conn)
}

func memoryIndexState(ctx context.Context, conn *sql.Conn) (droids.MemoryIndexState, error) {
	var state droids.MemoryIndexState
	err := conn.QueryRowContext(ctx, `SELECT version, indexed_through FROM memory_index_state WHERE singleton = 1`).Scan(&state.Version, &state.IndexedThrough)
	if errors.Is(err, sql.ErrNoRows) || err != nil && strings.Contains(err.Error(), "no such table") {
		return droids.MemoryIndexState{}, nil
	}
	if err != nil {
		return droids.MemoryIndexState{}, fmt.Errorf("droids sqlite: read memory index state: %w", err)
	}
	return state, nil
}

// IndexMemory atomically extends the memory index.
func (s *Store) IndexMemory(ctx context.Context, batch droids.MemoryIndexBatch) error {
	return s.immediate(ctx, func(conn *sql.Conn) error {
		stored, err := memoryIndexState(ctx, conn)
		if err != nil {
			return err
		}
		if err := droids.ValidateMemoryIndexBatch(stored, batch); err != nil {
			return err
		}
		if batch.Version != stored.Version {
			if _, err := conn.ExecContext(ctx, `INSERT INTO memory_index(memory_index) VALUES ('delete-all')`); err != nil {
				return fmt.Errorf("droids sqlite: reset memory index: %w", err)
			}
		}
		for _, entry := range batch.Entries {
			if _, err := conn.ExecContext(ctx, `INSERT INTO memory_index(rowid, text) VALUES (?, ?)`, entry.Sequence, entry.Text); err != nil {
				return fmt.Errorf("droids sqlite: index memory %d: %w", entry.Sequence, err)
			}
		}
		if _, err := conn.ExecContext(ctx, `
			INSERT INTO memory_index_state(singleton, version, indexed_through) VALUES (1, ?, ?)
			ON CONFLICT(singleton) DO UPDATE SET version = excluded.version, indexed_through = excluded.indexed_through
		`, batch.Version, batch.Through); err != nil {
			return fmt.Errorf("droids sqlite: update memory index state: %w", err)
		}
		return nil
	})
}

// SearchMemoryIndex returns indexed sequences that may contain every term,
// newest first.
func (s *Store) SearchMemoryIndex(ctx context.Context, query droids.MemoryIndexQuery) ([]uint64, error) {
	if err := droids.ValidateMemoryIndexQuery(query); err != nil {
		return nil, err
	}
	conn, err := s.connection(ctx)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	statement := `SELECT rowid FROM memory_index WHERE `
	var args []any
	if match := memoryIndexMatch(query.Terms); match != "" {
		statement += `memory_index MATCH ? AND `
		args = append(args, match)
	}
	statement += `rowid < ? ORDER BY rowid DESC LIMIT ?`
	before := query.Before
	if before == 0 {
		before = 1 << 62
	}
	args = append(args, before, query.Limit)
	rows, err := conn.QueryContext(ctx, statement, args...)
	if err != nil {
		if strings.Contains(err.Error(), "no such table") {
			return nil, nil
		}
		return nil, fmt.Errorf("droids sqlite: search memory index: %w", err)
	}
	defer rows.Close()
	var sequences []uint64
	for rows.Next() {
		var sequence uint64
		if err := rows.Scan(&sequence); err != nil {
			return nil, fmt.Errorf("droids sqlite: read memory index: %w", err)
		}
		sequences = append(sequences, sequence)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("droids sqlite: read memory index: %w", err)
	}
	return sequences, nil
}

// memoryIndexMatch asks for every distinct trigram of every term of three or
// more characters. Shorter terms have no trigram and narrow nothing.
func memoryIndexMatch(terms []string) string {
	seen := map[string]struct{}{}
	var tokens []string
	for _, term := range terms {
		runes := []rune(term)
		for start := 0; start+3 <= len(runes) && len(tokens) < maxMemoryIndexTokens; start++ {
			token := string(runes[start : start+3])
			if _, duplicate := seen[token]; duplicate {
				continue
			}
			seen[token] = struct{}{}
			tokens = append(tokens, `"`+strings.ReplaceAll(token, `"`, `""`)+`"`)
		}
	}
	return strings.Join(tokens, " AND ")
}
