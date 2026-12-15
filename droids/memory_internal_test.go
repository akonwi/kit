package droids

import (
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"
)

// seedMemory appends user messages with the given texts to a spawned
// droid's store, oldest first, and returns their sequences.
func seedMemory(t *testing.T, droid *Droid, texts []string) []uint64 {
	t.Helper()
	state, err := droid.sdk.store.State(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	mutations := make([]EncodedMutation, 0, len(texts))
	for index, text := range texts {
		mutation, err := messageHistoryMutation(MessageEnvelope{
			ID: MessageID(fmt.Sprintf("message_seed_%d_%05d", state.Revision, index)), ConversationID: droid.sdk.conversation, TurnID: TurnID(fmt.Sprintf("turn_seed_%d_%05d", state.Revision, index)),
			CreatedAt: time.Unix(int64(index)+1, 0).UTC(),
			Message:   UserMessage{Content: []InputContent{TextInput{Text: text}}},
		})
		if err != nil {
			t.Fatal(err)
		}
		mutations = append(mutations, mutation)
	}
	if _, err := droid.sdk.store.Commit(t.Context(), CommitRequest{ExpectedRevision: state.Revision, Mutations: mutations}); err != nil {
		t.Fatal(err)
	}
	var sequences []uint64
	for after := uint64(0); ; {
		page, err := droid.History(t.Context(), HistoryQuery{After: after, Limit: 1000})
		if err != nil {
			t.Fatal(err)
		}
		for _, envelope := range page.Messages {
			sequences = append(sequences, envelope.Sequence)
			after = envelope.Sequence
		}
		if !page.HasMore {
			break
		}
	}
	if len(sequences) < len(texts) {
		t.Fatalf("seeded %d messages, read %d", len(texts), len(sequences))
	}
	return sequences[len(sequences)-len(texts):]
}

func spawnMemoryTestDroid(t *testing.T) *Droid {
	t.Helper()
	return spawnCompactionTestDroid(t, newCompactionTestProvider(128_000), NewMemoryStore())
}

// unindexedStore hides a Store's MemoryIndex, so searches read every message.
type unindexedStore struct{ Store }

func spawnUnindexedMemoryTestDroid(t *testing.T) *Droid {
	t.Helper()
	return spawnCompactionTestDroid(t, newCompactionTestProvider(128_000), unindexedStore{NewMemoryStore()})
}

func TestSearchMemoryStopsAtItsMessageBudgetAndContinues(t *testing.T) {
	droid := spawnUnindexedMemoryTestDroid(t)
	texts := make([]string, maxMemoryScanMessages+100)
	for index := range texts {
		texts[index] = "filler"
	}
	texts[0] = "the oldest needle"
	sequences := seedMemory(t, droid, texts)

	first, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle"})
	if err != nil {
		t.Fatal(err)
	}
	stoppedAt := sequences[len(sequences)-maxMemoryScanMessages]
	if len(first.Hits) != 0 || first.Stopped != MemoryStopScanBudget || first.Next != stoppedAt || first.ScannedThrough != stoppedAt {
		t.Fatalf("first search = %+v, want a budget stop at %d", first, stoppedAt)
	}
	second, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle", Before: first.Next})
	if err != nil {
		t.Fatal(err)
	}
	if len(second.Hits) != 1 || second.Hits[0].Ref.Sequence != sequences[0] || second.Stopped != MemoryStopExhausted || second.Next != 0 {
		t.Fatalf("continued search = %+v", second)
	}
}

func TestSearchMemoryStopsAtItsByteBudget(t *testing.T) {
	droid := spawnUnindexedMemoryTestDroid(t)
	const size = 1 << 20
	texts := make([]string, 20)
	for index := range texts {
		texts[index] = strings.Repeat("x", size)
	}
	sequences := seedMemory(t, droid, texts)
	search, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle"})
	if err != nil {
		t.Fatal(err)
	}
	scanned := maxMemoryScanBytes / size
	if want := sequences[len(sequences)-scanned]; search.Stopped != MemoryStopScanBudget || search.Next != want {
		t.Fatalf("search = %+v, want a budget stop at %d", search, want)
	}
}

func TestReadMemorySharesItsByteBudgetAcrossAWindow(t *testing.T) {
	droid := spawnMemoryTestDroid(t)
	texts := make([]string, 25)
	for index := range texts {
		texts[index] = strings.Repeat(string(rune('a'+index)), 5_000)
	}
	sequences := seedMemory(t, droid, texts)
	window, err := droid.ReadMemory(t.Context(), MemoryRead{Ref: MemoryRef{Sequence: sequences[12]}, Before: 10, After: 10})
	if err != nil {
		t.Fatal(err)
	}
	if len(window.Entries) != 21 {
		t.Fatalf("entries = %d, want 21", len(window.Entries))
	}
	share := maxMemoryReadBytes / 21
	total := 0
	for index, entry := range window.Entries {
		if entry.Ref.Sequence != sequences[2+index] || len(entry.Text) != share || entry.NextOffset != share {
			t.Fatalf("entry %d = seq %d, %d bytes, next %d; want seq %d, %d bytes", index, entry.Ref.Sequence, len(entry.Text), entry.NextOffset, sequences[2+index], share)
		}
		total += len(entry.Text)
	}
	if total > maxMemoryReadBytes {
		t.Fatalf("window text = %d bytes, over %d", total, maxMemoryReadBytes)
	}
	narrow, err := droid.ReadMemory(t.Context(), MemoryRead{Ref: MemoryRef{Sequence: sequences[12]}, Before: 1, After: 1})
	if err != nil {
		t.Fatal(err)
	}
	for _, entry := range narrow.Entries {
		if len(entry.Text) != maxMemoryEntryBytes {
			t.Fatalf("narrow entry = %d bytes, want %d", len(entry.Text), maxMemoryEntryBytes)
		}
	}
}

func TestMatchMemoryIgnoresCaseAndKeepsOriginalText(t *testing.T) {
	text := strings.Repeat("Ⱥ", 200) + " Straße ÜBER Brücke " + strings.Repeat("tail ", 100)
	snippet, matches, ok := matchMemory(text, []string{"über brücke"})
	if !ok || matches != 1 {
		t.Fatalf("match = %q, %d, %v", snippet, matches, ok)
	}
	if !strings.Contains(snippet, "Straße ÜBER Brücke") || !strings.HasPrefix(snippet, "…") || !strings.HasSuffix(snippet, "…") {
		t.Fatalf("snippet = %q", snippet)
	}
	if body := strings.TrimSuffix(strings.TrimPrefix(snippet, "…"), "…"); len(body) > maxMemorySnippetBytes {
		t.Fatalf("snippet body = %d bytes", len(body))
	}
	if _, _, ok := matchMemory(text, []string{"über", "missing"}); ok {
		t.Fatal("matched a query with a missing term")
	}
}

func TestMemoryTermsParsesPhrasesAndDeduplicates(t *testing.T) {
	terms, err := memoryTerms(`  Build "Failed WITH"  build  "unclosed phrase`)
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(terms, "|"); got != "build|failed with|unclosed phrase" {
		t.Fatalf("terms = %q", got)
	}
}

func fillers(count int) []string {
	texts := make([]string, count)
	for index := range texts {
		texts[index] = fmt.Sprintf("filler %d", index)
	}
	return texts
}

func memoryIndexState(t *testing.T, droid *Droid) MemoryIndexState {
	t.Helper()
	state, err := droid.sdk.store.(MemoryIndex).MemoryIndexState(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	return state
}

func TestSearchMemoryReadsOnlyIndexCandidates(t *testing.T) {
	droid := spawnMemoryTestDroid(t)
	texts := fillers(maxMemoryScanMessages + 1000)
	texts[0] = "the oldest needle"
	sequences := seedMemory(t, droid, texts)
	search, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle"})
	if err != nil {
		t.Fatal(err)
	}
	if len(search.Hits) != 1 || search.Hits[0].Ref.Sequence != sequences[0] || search.Stopped != MemoryStopExhausted || search.ScannedThrough != 1 {
		t.Fatalf("indexed search = %+v", search)
	}
	if state := memoryIndexState(t, droid); state != (MemoryIndexState{Version: memoryIndexVersion, IndexedThrough: sequences[len(sequences)-1]}) {
		t.Fatalf("index state = %+v", state)
	}
}

func TestSearchMemoryExtendsTheIndexInStepsAndScansTheRest(t *testing.T) {
	droid := spawnMemoryTestDroid(t)
	texts := fillers(maxMemoryCatchUpMessages + 1000)
	texts[0] = "the oldest needle"
	texts[len(texts)-1] = "the newest needle"
	sequences := seedMemory(t, droid, texts)
	search, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle"})
	if err != nil {
		t.Fatal(err)
	}
	if len(search.Hits) != 2 || search.Hits[0].Ref.Sequence != sequences[len(sequences)-1] || search.Hits[1].Ref.Sequence != sequences[0] || search.Stopped != MemoryStopExhausted {
		t.Fatalf("first search = %+v", search)
	}
	if state := memoryIndexState(t, droid); state.IndexedThrough != sequences[maxMemoryCatchUpMessages-1] {
		t.Fatalf("index after one search reaches %d, want %d", state.IndexedThrough, sequences[maxMemoryCatchUpMessages-1])
	}
	if _, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle"}); err != nil {
		t.Fatal(err)
	}
	if state := memoryIndexState(t, droid); state.IndexedThrough != sequences[len(sequences)-1] {
		t.Fatalf("index after two searches reaches %d, want %d", state.IndexedThrough, sequences[len(sequences)-1])
	}

	appended := seedMemory(t, droid, []string{"a later needle"})
	later, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "later needle"})
	if err != nil {
		t.Fatal(err)
	}
	if len(later.Hits) != 1 || later.Hits[0].Ref.Sequence != appended[len(appended)-1] {
		t.Fatalf("search after appending = %+v", later)
	}
}

func TestSearchMemoryRebuildsAnIndexOfAnotherVersion(t *testing.T) {
	droid := spawnMemoryTestDroid(t)
	sequences := seedMemory(t, droid, []string{"first needle", "second filler"})
	index := droid.sdk.store.(MemoryIndex)
	if err := index.IndexMemory(t.Context(), MemoryIndexBatch{Version: memoryIndexVersion + 1, Through: sequences[1], Entries: []MemoryIndexEntry{{Sequence: sequences[1], Text: "stale needle"}}}); err != nil {
		t.Fatal(err)
	}
	search, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle"})
	if err != nil {
		t.Fatal(err)
	}
	if len(search.Hits) != 1 || search.Hits[0].Ref.Sequence != sequences[0] {
		t.Fatalf("search over a stale index = %+v", search)
	}
	if state := memoryIndexState(t, droid); state.Version != memoryIndexVersion || state.IndexedThrough != sequences[1] {
		t.Fatalf("rebuilt index state = %+v", state)
	}
}

func TestConcurrentSearchMemoryBuildsTheIndexOnce(t *testing.T) {
	droid := spawnMemoryTestDroid(t)
	texts := fillers(3000)
	texts[10] = "a needle"
	sequences := seedMemory(t, droid, texts)
	var wait sync.WaitGroup
	results := make([]MemorySearch, 4)
	failures := make([]error, 4)
	for worker := range results {
		wait.Go(func() {
			results[worker], failures[worker] = droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle"})
		})
	}
	wait.Wait()
	for worker := range results {
		if failures[worker] != nil || len(results[worker].Hits) != 1 || results[worker].Hits[0].Ref.Sequence != sequences[10] {
			t.Fatalf("search %d = %+v, %v", worker, results[worker], failures[worker])
		}
	}
	if state := memoryIndexState(t, droid); state.IndexedThrough != sequences[len(sequences)-1] {
		t.Fatalf("index state = %+v", state)
	}
}
