package droids

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strings"
	"unicode/utf8"
)

// memory_index.go — the optional derived index behind SearchMemory. A Store
// that implements MemoryIndex keeps remembered text, lowercased, keyed by
// history sequence. Droids builds the index from history as searches need
// it, so it can be discarded and rebuilt at any time, and verifies every
// candidate the index returns against the message itself.

const (
	// memoryIndexVersion identifies how droids derives indexed text. A change
	// to that derivation increments it, and the next search rebuilds the index.
	memoryIndexVersion = 2

	// maxMemoryCatchUpMessages and maxMemoryCatchUpBytes bound the history,
	// in messages and stored bytes, one search adds to the index before it
	// searches.
	maxMemoryCatchUpMessages = 5000
	maxMemoryCatchUpBytes    = 8 << 20
	// maxMemoryIndexBatchBytes bounds the text of one IndexMemory call.
	maxMemoryIndexBatchBytes = 2 << 20
	// memoryCandidatePage is how many candidates one index query returns.
	memoryCandidatePage = 64
	// MaxMemoryIndexQueryLimit is the largest MemoryIndexQuery.Limit.
	MaxMemoryIndexQueryLimit = 1000
)

// MemoryIndex is an optional Store capability that indexes remembered text so
// SearchMemory reads only candidate messages rather than every message. The
// index is derived from history: droids extends it as searches need it, and
// a Store may discard it, which a later search rebuilds.
type MemoryIndex interface {
	// MemoryIndexState reports the index's version and the history sequence
	// it covers. An empty index reports zeros.
	MemoryIndexState(context.Context) (MemoryIndexState, error)
	// IndexMemory atomically extends the index. It returns ErrConflict, and
	// changes nothing, when the batch does not continue the stored index.
	IndexMemory(context.Context, MemoryIndexBatch) error
	// SearchMemoryIndex returns indexed sequences below Before (zero for no
	// bound), newest first, at most Limit. It must include every entry whose
	// text contains every term, and may include entries that do not.
	SearchMemoryIndex(context.Context, MemoryIndexQuery) ([]uint64, error)
}

// MemoryIndexState is how far a MemoryIndex reaches.
type MemoryIndexState struct {
	Version        uint16
	IndexedThrough uint64
}

// MemoryIndexBatch extends an index from After through Through. Entries hold
// the text of messages in (After, Through], in ascending sequence order;
// messages with nothing to remember have no entry. A batch whose Version
// differs from the stored one replaces the index, and must have After zero.
type MemoryIndexBatch struct {
	Version uint16
	After   uint64
	Through uint64
	Entries []MemoryIndexEntry
}

// MemoryIndexEntry is one message's remembered text, lowercased.
type MemoryIndexEntry struct {
	Sequence uint64
	Text     string
}

// MemoryIndexQuery finds index entries that contain every lowercase term.
type MemoryIndexQuery struct {
	Terms  []string
	Before uint64
	Limit  int
}

// ValidateMemoryIndexBatch checks a batch's shape against the stored state.
// Store implementations call it inside the transaction that applies the batch.
func ValidateMemoryIndexBatch(stored MemoryIndexState, batch MemoryIndexBatch) error {
	if batch.Version == 0 || batch.Through < batch.After {
		return fmt.Errorf("droids: invalid memory index batch")
	}
	previous := batch.After
	for _, entry := range batch.Entries {
		if entry.Sequence <= previous || entry.Sequence > batch.Through || entry.Text == "" || !utf8.ValidString(entry.Text) {
			return fmt.Errorf("droids: invalid memory index entry %d", entry.Sequence)
		}
		previous = entry.Sequence
	}
	if batch.Version != stored.Version {
		if batch.After != 0 {
			return ErrConflict
		}
		return nil
	}
	if batch.After != stored.IndexedThrough {
		return ErrConflict
	}
	return nil
}

// ValidateMemoryIndexQuery checks a query's bounds.
func ValidateMemoryIndexQuery(query MemoryIndexQuery) error {
	if query.Limit < 1 || query.Limit > MaxMemoryIndexQueryLimit {
		return fmt.Errorf("droids: memory index limit must be between 1 and %d", MaxMemoryIndexQueryLimit)
	}
	for _, term := range query.Terms {
		if term == "" || !utf8.ValidString(term) {
			return fmt.Errorf("droids: memory index terms must be non-empty text")
		}
	}
	return nil
}

// catchUpMemoryIndex extends index toward newest within one search's budget
// and returns the sequence the index then covers.
func (rt *sdkRuntime) catchUpMemoryIndex(ctx context.Context, index MemoryIndex, newest uint64) (uint64, error) {
	state, err := index.MemoryIndexState(ctx)
	if err != nil {
		return 0, err
	}
	through := state.IndexedThrough
	if state.Version != memoryIndexVersion {
		through = 0
	}
	if through >= newest {
		return through, nil
	}
	// Indexed text is a superset of what any search shows: it leaves out only
	// what memory always leaves out, so it does not depend on which tools are
	// memory tools now.
	view := newMemoryView()
	messages, size := 0, 0
	batch := MemoryIndexBatch{Version: memoryIndexVersion, After: through, Through: through}
	batchBytes := 0
	flush := func() error {
		if batch.Through == batch.After {
			return nil
		}
		if err := index.IndexMemory(ctx, batch); err != nil {
			return err
		}
		through = batch.Through
		batch = MemoryIndexBatch{Version: memoryIndexVersion, After: through, Through: through}
		batchBytes = 0
		return nil
	}
	for stopped := false; batch.Through < newest && !stopped; {
		page, err := rt.memoryRecords(ctx, RecordQuery{After: batch.Through, Before: newest + 1, Limit: memoryHistoryPage})
		if err != nil {
			return through, err
		}
		for _, record := range page.Records {
			// The budget counts stored bytes and is checked before a message
			// is decoded, so one search decodes at most its budget, or a
			// single larger message.
			if messages == maxMemoryCatchUpMessages || messages > 0 && size+len(record.Payload) > maxMemoryCatchUpBytes {
				stopped = true
				break
			}
			if record.Sequence <= batch.Through {
				return through, fmt.Errorf("droids: memory history pagination did not advance")
			}
			envelope, err := rt.decodeMemoryRecord(record)
			if err != nil {
				return through, err
			}
			size += len(record.Payload)
			message := view.remember(envelope.Message)
			var text string
			if !message.omitted {
				text = strings.ToLower(message.searchable())
			}
			// One batch holds at most its bound, or a single larger message.
			if batchBytes > 0 && batchBytes+len(text) > maxMemoryIndexBatchBytes {
				if err := flush(); err != nil {
					return rt.memoryIndexAfterConflict(ctx, index, through, err)
				}
			}
			if text != "" {
				batch.Entries = append(batch.Entries, MemoryIndexEntry{Sequence: envelope.Sequence, Text: text})
				batchBytes += len(text)
			}
			batch.Through = envelope.Sequence
			messages++
		}
		if !page.HasMore && !stopped {
			batch.Through = newest
		} else if len(page.Records) == 0 {
			return through, fmt.Errorf("droids: memory history pagination did not advance")
		}
		if err := ctx.Err(); err != nil {
			return through, err
		}
	}
	if err := flush(); err != nil {
		return rt.memoryIndexAfterConflict(ctx, index, through, err)
	}
	return through, nil
}

// memoryIndexAfterConflict accepts a concurrent search having extended the
// index first, and reports how far the index reaches now.
func (rt *sdkRuntime) memoryIndexAfterConflict(ctx context.Context, index MemoryIndex, through uint64, err error) (uint64, error) {
	if !errors.Is(err, ErrConflict) {
		return through, err
	}
	state, stateErr := index.MemoryIndexState(ctx)
	if stateErr != nil {
		return through, stateErr
	}
	if state.Version != memoryIndexVersion {
		return 0, nil
	}
	return state.IndexedThrough, nil
}

// memoryIndex is MemoryStore's MemoryIndex.
type memoryIndex struct {
	version   uint16
	through   uint64
	sequences []uint64
	texts     map[uint64]string
}

// MemoryIndexState reports how far the in-memory index reaches.
func (s *MemoryStore) MemoryIndexState(ctx context.Context) (MemoryIndexState, error) {
	if err := contextError(ctx); err != nil {
		return MemoryIndexState{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return MemoryIndexState{Version: s.memory.version, IndexedThrough: s.memory.through}, nil
}

// IndexMemory extends the in-memory index.
func (s *MemoryStore) IndexMemory(ctx context.Context, batch MemoryIndexBatch) error {
	if err := contextError(ctx); err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.opened {
		return ErrStoreUninitialized
	}
	if err := ValidateMemoryIndexBatch(MemoryIndexState{Version: s.memory.version, IndexedThrough: s.memory.through}, batch); err != nil {
		return err
	}
	if batch.Version != s.memory.version {
		s.memory = memoryIndex{version: batch.Version}
	}
	if s.memory.texts == nil {
		s.memory.texts = map[uint64]string{}
	}
	for _, entry := range batch.Entries {
		s.memory.sequences = append(s.memory.sequences, entry.Sequence)
		s.memory.texts[entry.Sequence] = entry.Text
	}
	s.memory.through = batch.Through
	return nil
}

// SearchMemoryIndex returns the indexed sequences whose text contains every
// term, newest first.
func (s *MemoryStore) SearchMemoryIndex(ctx context.Context, query MemoryIndexQuery) ([]uint64, error) {
	if err := contextError(ctx); err != nil {
		return nil, err
	}
	if err := ValidateMemoryIndexQuery(query); err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	end := len(s.memory.sequences)
	if query.Before > 0 {
		end = sort.Search(end, func(index int) bool { return s.memory.sequences[index] >= query.Before })
	}
	var found []uint64
	for index := end - 1; index >= 0 && len(found) < query.Limit; index-- {
		sequence := s.memory.sequences[index]
		text := s.memory.texts[sequence]
		matched := true
		for _, term := range query.Terms {
			if !strings.Contains(text, term) {
				matched = false
				break
			}
		}
		if matched {
			found = append(found, sequence)
		}
	}
	return found, nil
}
