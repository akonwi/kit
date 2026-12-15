package droids

import (
	"context"
	"errors"
	"fmt"
	"slices"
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

func storedBytes(t *testing.T, droid *Droid, sequence uint64) int {
	t.Helper()
	page, err := droid.sdk.memoryRecords(t.Context(), RecordQuery{After: sequence - 1, Limit: 1})
	if err != nil || len(page.Records) != 1 {
		t.Fatalf("read record %d: %+v, %v", sequence, page, err)
	}
	return len(page.Records[0].Payload)
}

// searchPages runs a search to exhaustion, checking that every page moves
// its cursor strictly older and reports where it stopped consistently.
func searchPages(t *testing.T, droid *Droid, query MemoryQuery) []MemorySearch {
	t.Helper()
	var pages []MemorySearch
	for {
		search, err := droid.SearchMemory(t.Context(), query)
		if err != nil {
			t.Fatal(err)
		}
		pages = append(pages, search)
		if search.Stopped == MemoryStopExhausted {
			if search.Next != 0 {
				t.Fatalf("exhausted search has Next %d", search.Next)
			}
			return pages
		}
		if search.Next == 0 || search.ScannedThrough != search.Next || query.Before != 0 && search.Next >= query.Before {
			t.Fatalf("search page = %+v after before=%d", search, query.Before)
		}
		query.Before = search.Next
	}
}

func TestSearchMemoryStopsAtItsByteBudget(t *testing.T) {
	droid := spawnUnindexedMemoryTestDroid(t)
	texts := make([]string, 20)
	for index := range texts {
		texts[index] = strings.Repeat("x", 1<<20)
	}
	sequences := seedMemory(t, droid, texts)
	perMessage := storedBytes(t, droid, sequences[0])
	scanned := maxMemoryScanBytes / perMessage
	pages := searchPages(t, droid, MemoryQuery{Text: "needle"})
	if want := sequences[len(sequences)-scanned]; pages[0].Stopped != MemoryStopScanBudget || pages[0].Next != want {
		t.Fatalf("first search = %+v, want a budget stop at %d", pages[0], want)
	}
	if want := (len(sequences) + scanned - 1) / scanned; len(pages) != want {
		t.Fatalf("searches = %d, want %d", len(pages), want)
	}
	for _, page := range pages {
		if len(page.Hits) != 0 {
			t.Fatalf("search found %+v", page.Hits)
		}
	}
}

func TestReadMemoryGivesTheMessageReadMostOfTheWindow(t *testing.T) {
	droid := spawnMemoryTestDroid(t)
	texts := make([]string, 25)
	for index := range texts {
		texts[index] = strings.Repeat(string(rune('a'+index)), 20_000)
	}
	sequences := seedMemory(t, droid, texts)
	for _, test := range []struct {
		span, neighbor int
	}{
		{span: 10, neighbor: (maxMemoryReadBytes - maxMemoryChunkBytes) / 20},
		{span: 1, neighbor: maxMemoryEntryBytes},
	} {
		window, err := droid.ReadMemory(t.Context(), MemoryRead{Ref: MemoryRef{Sequence: sequences[12]}, Before: test.span, After: test.span})
		if err != nil {
			t.Fatal(err)
		}
		if len(window.Entries) != 2*test.span+1 {
			t.Fatalf("entries = %d, want %d", len(window.Entries), 2*test.span+1)
		}
		total := 0
		for index, entry := range window.Entries {
			want := test.neighbor
			if index == test.span {
				want = maxMemoryChunkBytes
			}
			if entry.Ref.Sequence != sequences[12-test.span+index] || len(entry.Text) != want || entry.NextOffset != want {
				t.Fatalf("span %d entry %d = seq %d, %d bytes, next %d; want seq %d, %d bytes", test.span, index, entry.Ref.Sequence, len(entry.Text), entry.NextOffset, sequences[12-test.span+index], want)
			}
			total += len(entry.Text)
		}
		if total > maxMemoryReadBytes {
			t.Fatalf("span %d window text = %d bytes, over %d", test.span, total, maxMemoryReadBytes)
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
	if len(snippet) > maxMemorySnippetBytes {
		t.Fatalf("snippet = %d bytes, over %d", len(snippet), maxMemorySnippetBytes)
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

func TestSearchMemoryStopsBeforeAMessageThatWouldCrossItsByteBudget(t *testing.T) {
	droid := spawnUnindexedMemoryTestDroid(t)
	sequences := seedMemory(t, droid, []string{"the old needle", strings.Repeat("x", maxMemoryScanBytes+1), "newest filler"})
	pages := searchPages(t, droid, MemoryQuery{Text: "needle"})
	// The large message stops the first search before it, is examined alone
	// by the second, and the third reaches the needle.
	if len(pages) != 3 ||
		pages[0].Stopped != MemoryStopScanBudget || pages[0].Next != sequences[2] || len(pages[0].Hits) != 0 ||
		pages[1].Stopped != MemoryStopScanBudget || pages[1].Next != sequences[1] || len(pages[1].Hits) != 0 ||
		len(pages[2].Hits) != 1 || pages[2].Hits[0].Ref.Sequence != sequences[0] || pages[2].ScannedThrough != 1 {
		t.Fatalf("searches = %+v", pages)
	}
}

// recordingIndex records the batches a MemoryIndex receives.
type recordingIndex struct {
	*MemoryStore
	mu      sync.Mutex
	batches []MemoryIndexBatch
}

func (r *recordingIndex) IndexMemory(ctx context.Context, batch MemoryIndexBatch) error {
	r.mu.Lock()
	r.batches = append(r.batches, batch)
	r.mu.Unlock()
	return r.MemoryStore.IndexMemory(ctx, batch)
}

func TestCatchUpStopsBeforeAMessageThatWouldCrossItsBounds(t *testing.T) {
	store := &recordingIndex{MemoryStore: NewMemoryStore()}
	droid := spawnCompactionTestDroid(t, newCompactionTestProvider(128_000), store)
	// Two messages do not fit in one batch.
	const size = maxMemoryIndexBatchBytes * 3 / 4
	texts := make([]string, maxMemoryCatchUpBytes/size+1)
	for index := range texts {
		texts[index] = strings.Repeat(string(rune('a'+index)), size)
	}
	sequences := seedMemory(t, droid, texts)
	if _, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle"}); err != nil {
		t.Fatal(err)
	}
	indexed := maxMemoryCatchUpBytes / size
	if state := memoryIndexState(t, droid); state.IndexedThrough != sequences[indexed-1] {
		t.Fatalf("index reaches %d, want %d, before the message that would cross the budget", state.IndexedThrough, sequences[indexed-1])
	}
	for _, batch := range store.batches {
		total := 0
		for _, entry := range batch.Entries {
			total += len(entry.Text)
		}
		if total > maxMemoryIndexBatchBytes {
			t.Fatalf("batch through %d holds %d bytes, over %d", batch.Through, total, maxMemoryIndexBatchBytes)
		}
	}
	if len(store.batches) != indexed {
		t.Fatalf("batches = %d, want one per message", len(store.batches))
	}
}

func TestSearchMemoryBeforeTheFirstMessageCoversNothing(t *testing.T) {
	droid := spawnMemoryTestDroid(t)
	seedMemory(t, droid, []string{"a needle"})
	search, err := droid.SearchMemory(t.Context(), MemoryQuery{Text: "needle", Before: 1})
	if err != nil {
		t.Fatal(err)
	}
	if len(search.Hits) != 0 || search.ScannedThrough != 0 || search.Stopped != MemoryStopExhausted {
		t.Fatalf("search before the first message = %+v", search)
	}
}

func TestReadMemoryRejectsAnOffsetInsideACharacter(t *testing.T) {
	droid := spawnMemoryTestDroid(t)
	sequences := seedMemory(t, droid, []string{"ü" + strings.Repeat("é", 10_000)})
	if _, err := droid.ReadMemory(t.Context(), MemoryRead{Ref: MemoryRef{Sequence: sequences[0]}, Offset: 1}); !errors.Is(err, ErrInvalidMemoryRequest) {
		t.Fatalf("offset inside a character error = %v, want ErrInvalidMemoryRequest", err)
	}
	first, err := droid.ReadMemory(t.Context(), MemoryRead{Ref: MemoryRef{Sequence: sequences[0]}})
	if err != nil {
		t.Fatal(err)
	}
	next := first.Entries[0].NextOffset
	rest, err := droid.ReadMemory(t.Context(), MemoryRead{Ref: MemoryRef{Sequence: sequences[0]}, Offset: next})
	if err != nil {
		t.Fatal(err)
	}
	if first.Entries[0].Text+rest.Entries[0].Text != "ü"+strings.Repeat("é", 10_000) {
		t.Fatal("reading in two pieces did not return the exact text")
	}
}

// An index changes how many messages a search reads, never what it finds.
func TestIndexedAndUnindexedSearchesFindTheSameMessages(t *testing.T) {
	corpus := []string{
		"The build FAILED with SENTINEL-7f3a in pkg/ünïcode",
		"failed again, without a sentinel",
		`say "hello" twice`,
		"Straße ÜBER Brücke",
		"ab ab ab",
		"Ⱥⱥ mixed-width letters ⱥȺ",
		"tabs\tand\nnewlines inside",
		"needle in a haystack of needles",
	}
	queries := []string{
		"failed", "sentinel failed", `"failed with"`, "SENTINEL-7F3A", `"hello"`, "über brücke", "straße",
		"ab", "ⱥⱥ", "needle haystack", `"needles"`, "absent", "in", "pkg/ü",
	}
	indexed := spawnMemoryTestDroid(t)
	unindexed := spawnUnindexedMemoryTestDroid(t)
	seedMemory(t, indexed, corpus)
	seedMemory(t, unindexed, corpus)
	for _, query := range queries {
		for _, limit := range []int{1, 3, 20} {
			var results [2][]string
			for side, droid := range []*Droid{indexed, unindexed} {
				request := MemoryQuery{Text: query, Limit: limit}
				for {
					search, err := droid.SearchMemory(t.Context(), request)
					if err != nil {
						t.Fatalf("SearchMemory(%q): %v", query, err)
					}
					for _, hit := range search.Hits {
						results[side] = append(results[side], fmt.Sprintf("%d %s %d", hit.Ref.Sequence, hit.Snippet, hit.Matches))
					}
					if search.Stopped == MemoryStopExhausted {
						break
					}
					request.Before = search.Next
				}
			}
			if !slices.Equal(results[0], results[1]) {
				t.Fatalf("query %q, limit %d: indexed %q, unindexed %q", query, limit, results[0], results[1])
			}
		}
	}
}

// While the index covers only part of history, and searches stop at their
// budgets, paging through an indexed search still finds what an unindexed
// one finds.
func TestPartlyIndexedSearchesFindWhatUnindexedSearchesFind(t *testing.T) {
	texts := fillers(maxMemoryCatchUpMessages + 300)
	for index := 0; index < len(texts); index += 397 {
		texts[index] = fmt.Sprintf("needle %d", index)
	}
	indexed := spawnMemoryTestDroid(t)
	unindexed := spawnUnindexedMemoryTestDroid(t)
	seedMemory(t, indexed, texts)
	seedMemory(t, unindexed, texts)
	var found [2][]string
	for side, droid := range []*Droid{indexed, unindexed} {
		for _, page := range searchPages(t, droid, MemoryQuery{Text: "needle", Limit: 3}) {
			for _, hit := range page.Hits {
				found[side] = append(found[side], fmt.Sprintf("%d %s", hit.Ref.Sequence, hit.Snippet))
			}
		}
	}
	if len(found[0]) != (len(texts)+396)/397 || !slices.Equal(found[0], found[1]) {
		t.Fatalf("indexed %q, unindexed %q", found[0], found[1])
	}
	if state := memoryIndexState(t, indexed); state.IndexedThrough == 0 {
		t.Fatal("searches did not use the index")
	}
}
