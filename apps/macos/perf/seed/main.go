// Command seed builds a long, deterministic Kit session for measuring the
// macOS transcript, and can serve it afterwards.
//
// It runs a Kit server in-process for an explicit, isolated Kit home, with
// the Anthropic provider pointed at a local fake model that answers each
// prompt with scripted Markdown, tool calls (read, bash, show_image) and
// code. Every message goes through the server's own session API, so the
// stored session is exactly what a real one would be.
//
//	go run ./apps/macos/perf/seed -home ~/.local/state/kit/perf/home -turns 2000
//	go run ./apps/macos/perf/seed -home … -serve   # serve, no new turns
//
// With -serve the server keeps running (in the foreground) until
// interrupted, and the fake model answers live prompts, streaming slowly
// when -stream-delay is set, so a client can be measured during a live turn.
package main

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"image"
	"image/color"
	"image/png"
	"io"
	"log"
	"log/slog"
	"math/rand"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	api "github.com/akonwi/kit/api"
	"github.com/akonwi/kit/droids"
	"github.com/akonwi/kit/internal/apphome"
	kitserver "github.com/akonwi/kit/internal/server"
)

func main() {
	home := flag.String("home", "", "isolated Kit home (required; never ~/.kit)")
	turns := flag.Int("turns", 0, "prompts to send to a new session")
	serve := flag.Bool("serve", false, "keep serving after seeding, until interrupted")
	name := flag.String("name", "Transcript perf", "session name")
	addr := flag.String("addr", "127.0.0.1:0", "fake model listen address (a seeded session keeps its model's address)")
	proseOnly := flag.Bool("prose-only", false, "serve a deterministic long reply without tool calls")
	streamDelay := flag.Duration("stream-delay", 0, "delay between streamed text chunks for live prompts")
	state := flag.String("state", "", "with -turns, where to write a windows.json that opens the seeded session")
	flag.Parse()
	if *home == "" {
		log.Fatal("seed: -home is required")
	}
	abs, err := filepath.Abs(*home)
	if err != nil {
		log.Fatal(err)
	}
	if production, err := isProductionHome(abs); err != nil || production {
		log.Fatalf("seed: refusing to use the production Kit home (%v)", err)
	}
	ctx, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()

	model := &fakeModel{delay: *streamDelay, proseOnly: *proseOnly}
	listener, err := net.Listen("tcp", *addr)
	if err != nil {
		log.Fatal(err)
	}
	go func() { _ = http.Serve(listener, model) }()
	baseURL := "http://" + listener.Addr().String()

	providers, err := droids.NewProviders(droids.Anthropic{APIKey: "fake", BaseURL: baseURL})
	if err != nil {
		log.Fatal(err)
	}
	paths := apphome.FromHome(abs)
	serverCtx, stopServer := context.WithCancel(ctx)
	defer stopServer()
	serverDone := make(chan error, 1)
	go func() {
		serverDone <- kitserver.Run(serverCtx, kitserver.RunOptions{
			Paths: paths, Providers: providers, Foreground: true,
			Logger: slog.New(slog.NewTextHandler(io.Discard, nil)),
		})
	}()

	client, err := connect(ctx, abs, serverDone)
	if err != nil {
		log.Fatal(err)
	}
	defer client.Close()

	if *turns > 0 {
		// The session's files live in the isolated home, never beside it.
		cwd := filepath.Join(abs, "perf-workspace")
		if err := writeWorkspace(cwd); err != nil {
			log.Fatal(err)
		}
		id, err := seed(ctx, client, model, cwd, *name, *turns)
		if err != nil {
			log.Fatal(err)
		}
		if *state != "" {
			if err := writeWindowState(*state, id); err != nil {
				log.Fatal(err)
			}
		}
	}
	if *serve {
		model.live.Store(true)
		fmt.Println("serving; interrupt to stop")
		select {
		case <-ctx.Done():
		case err := <-serverDone:
			log.Fatal(err)
		}
	}
	stopServer()
	if err := <-serverDone; err != nil && !errors.Is(err, context.Canceled) {
		log.Print(err)
	}
}

func connect(ctx context.Context, home string, serverDone <-chan error) (*api.Client, error) {
	deadline := time.Now().Add(30 * time.Second)
	for {
		select {
		case err := <-serverDone:
			return nil, fmt.Errorf("server stopped: %w", err)
		default:
		}
		client, err := api.Connect(ctx, api.Home(home))
		if err == nil {
			return client, nil
		}
		if time.Now().After(deadline) {
			return nil, err
		}
		time.Sleep(200 * time.Millisecond)
	}
}

// isProductionHome reports whether home is, or lies inside, ~/.kit once
// symlinks are resolved, through the nearest part of it that exists.
func isProductionHome(home string) (bool, error) {
	userHome, err := os.UserHomeDir()
	if err != nil {
		return true, err
	}
	production, err := filepath.EvalSymlinks(filepath.Join(userHome, ".kit"))
	if err != nil {
		production = filepath.Join(userHome, ".kit")
	}
	existing, rest := home, ""
	for {
		resolved, err := filepath.EvalSymlinks(existing)
		if err == nil {
			existing = filepath.Join(resolved, rest)
			break
		}
		if !os.IsNotExist(err) || filepath.Dir(existing) == existing {
			return true, err
		}
		rest = filepath.Join(filepath.Base(existing), rest)
		existing = filepath.Dir(existing)
	}
	return existing == production || strings.HasPrefix(existing+string(filepath.Separator), production+string(filepath.Separator)), nil
}

// writeWindowState writes a perf bundle's saved window state showing the
// session id, for bench.py's --state.
func writeWindowState(path, id string) error {
	ref := map[string]string{"session": id, "server": "local"}
	state := map[string]any{"version": 2, "windows": []any{map[string]any{
		"id": "5E0C1D6B-2A4B-4F1E-9C51-7A0D3B2E9F10", "sessions": []any{ref}, "selected": ref,
		"sidebar": map[string]any{"width": 248, "hidden": true},
	}}}
	data, err := json.Marshal(state)
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}

func seed(ctx context.Context, client *api.Client, model *fakeModel, cwd, name string, turns int) (string, error) {
	info, err := client.CreateSession(ctx, api.CreateSessionInput{CWD: cwd, Name: name, Model: "anthropic/claude-sonnet-4-6"})
	if err != nil {
		return "", fmt.Errorf("create session: %w", err)
	}
	session, err := client.Attach(ctx, info.ID)
	if err != nil {
		return "", err
	}
	started := time.Now()
	for i := range turns {
		script := scriptFor(i)
		model.set(script)
		turn, err := session.StartPrompt(ctx, script.prompt)
		if err != nil {
			return "", fmt.Errorf("turn %d: %w", i, err)
		}
		if _, err := turn.Wait(ctx); err != nil {
			return "", fmt.Errorf("turn %d: %w", i, err)
		}
		if (i+1)%100 == 0 {
			fmt.Printf("%d/%d turns, %s\n", i+1, turns, time.Since(started).Round(time.Second))
		}
	}
	fmt.Printf("session %s: %d turns in %s\n", info.ID, turns, time.Since(started).Round(time.Second))
	return info.ID, nil
}

// script is what the fake model does for one prompt: tool rounds, then a reply.
type script struct {
	prompt string
	rounds [][]toolCall
	reply  string
}

type toolCall struct {
	name  string
	input map[string]any
}

var languages = []string{"swift", "go", "rust", "ts", "python", "zig"}

var words = strings.Fields(`the transcript row height layout table view cell reuse measure cache scroll
anchor viewport markdown block paragraph heading list code fence image gallery tool call result session
server client stream event snapshot history page render text selection accessibility voiceover keyboard
focus contrast motion width column gutter estimate content revision parse inline link emphasis strong`)

func sentence(r *rand.Rand) string {
	n := 6 + r.Intn(14)
	parts := make([]string, n)
	for i := range n {
		w := words[r.Intn(len(words))]
		switch r.Intn(28) {
		case 0:
			w = "**" + w + "**"
		case 1:
			w = "*" + w + "*"
		case 2:
			w = "`" + w + "()`"
		case 3:
			w = "[" + w + "](https://example.com/" + w + ")"
		}
		parts[i] = w
	}
	s := strings.Join(parts, " ")
	return strings.ToUpper(s[:1]) + s[1:] + "."
}

func paragraph(r *rand.Rand) string {
	n := 1 + r.Intn(5)
	s := make([]string, n)
	for i := range n {
		s[i] = sentence(r)
	}
	return strings.Join(s, " ")
}

func codeBlock(r *rand.Rand, i int) string {
	lang := languages[i%len(languages)]
	lines := 4 + r.Intn(37)
	var b strings.Builder
	fmt.Fprintf(&b, "```%s\n", lang)
	for l := range lines {
		indent := strings.Repeat("    ", r.Intn(3))
		fmt.Fprintf(&b, "%slet value%d = compute(%q, %d) // %s\n", indent, l, words[r.Intn(len(words))], r.Intn(1000), words[r.Intn(len(words))])
	}
	b.WriteString("```")
	return b.String()
}

func scriptFor(i int) script {
	r := rand.New(rand.NewSource(int64(20240611 + i)))
	s := script{prompt: sentence(r)}
	if i%6 == 0 {
		s.prompt += " " + paragraph(r)
	}
	if i%9 == 4 {
		s.prompt += "\n\n" + codeBlock(r, i)
	}
	// Tool rounds: reads and commands on two of every five turns; an image
	// on one in forty.
	if i%5 == 1 || i%5 == 3 {
		round := []toolCall{{"read", map[string]any{"path": fmt.Sprintf("src/file%02d.swift", i%20)}}}
		if i%10 == 3 {
			round = append(round, toolCall{"bash", map[string]any{"command": fmt.Sprintf("seq 1 %d", 5+i%30)}})
		}
		s.rounds = append(s.rounds, round)
		if i%15 == 1 {
			s.rounds = append(s.rounds, []toolCall{{"read", map[string]any{"path": fmt.Sprintf("src/file%02d.swift", (i+7)%20)}}})
		}
	}
	if i%40 == 17 {
		s.rounds = append(s.rounds, []toolCall{{"show_image", map[string]any{"path": fmt.Sprintf("images/%d.png", i%10), "caption": "Figure " + fmt.Sprint(i)}}})
	}
	var blocks []string
	paragraphs := 1 + r.Intn(4)
	if i%50 == 10 {
		paragraphs = 12 // a long, sectioned reply
	}
	for p := range paragraphs {
		if (i%13 == 1 && p == 0) || (i%50 == 10 && p%3 == 0) {
			blocks = append(blocks, "## "+strings.TrimSuffix(sentence(r), "."))
		}
		blocks = append(blocks, paragraph(r))
		if i%7 == 3 && p == 0 {
			var list []string
			for range 2 + r.Intn(4) {
				list = append(list, "- "+sentence(r))
			}
			blocks = append(blocks, strings.Join(list, "\n"))
		}
		if i%5 == 2 && p == paragraphs-1 {
			blocks = append(blocks, codeBlock(r, i))
		}
	}
	s.reply = strings.Join(blocks, "\n\n")
	return s
}

func writeWorkspace(cwd string) error {
	if err := os.MkdirAll(filepath.Join(cwd, "src"), 0o755); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Join(cwd, "images"), 0o755); err != nil {
		return err
	}
	for f := range 20 {
		r := rand.New(rand.NewSource(int64(f)))
		var b strings.Builder
		for l := range 60 + r.Intn(120) {
			fmt.Fprintf(&b, "func helper%d_%d() -> Int { %s }\n", f, l, strings.TrimSuffix(sentence(r), "."))
		}
		if err := os.WriteFile(filepath.Join(cwd, "src", fmt.Sprintf("file%02d.swift", f)), []byte(b.String()), 0o644); err != nil {
			return err
		}
	}
	for n := range 10 {
		img := image.NewRGBA(image.Rect(0, 0, 800, 450))
		for y := range 450 {
			for x := range 800 {
				img.Set(x, y, color.RGBA{uint8(x * 255 / 800), uint8(y * 255 / 450), uint8(n * 25), 255})
			}
		}
		file, err := os.Create(filepath.Join(cwd, "images", fmt.Sprintf("%d.png", n)))
		if err != nil {
			return err
		}
		err = png.Encode(file, img)
		file.Close()
		if err != nil {
			return err
		}
	}
	return nil
}

// fakeModel answers Anthropic Messages API streams from the current script.
type fakeModel struct {
	mu        sync.Mutex
	script    script
	live      atomicBool
	delay     time.Duration
	liveN     int
	proseOnly bool
}

type atomicBool struct {
	mu sync.Mutex
	v  bool
}

func (b *atomicBool) Store(v bool) { b.mu.Lock(); b.v = v; b.mu.Unlock() }
func (b *atomicBool) Load() bool   { b.mu.Lock(); defer b.mu.Unlock(); return b.v }

func (m *fakeModel) set(s script) {
	m.mu.Lock()
	m.script = s
	m.mu.Unlock()
}

type request struct {
	Messages []struct {
		Role    string          `json:"role"`
		Content json.RawMessage `json:"content"`
	} `json:"messages"`
	Tools []json.RawMessage `json:"tools"`
}

// round counts the tool-result messages since the latest prompt, and
// reports whether the latest user message was a prompt.
func (q request) round() int {
	rounds := 0
	for i := len(q.Messages) - 1; i >= 0; i-- {
		message := q.Messages[i]
		if message.Role != "user" {
			continue
		}
		var blocks []struct {
			Type string `json:"type"`
		}
		if json.Unmarshal(message.Content, &blocks) != nil {
			return rounds
		}
		result := false
		for _, block := range blocks {
			if block.Type == "tool_result" {
				result = true
			}
		}
		if !result {
			return rounds
		}
		rounds++
	}
	return rounds
}

func (m *fakeModel) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || !strings.HasSuffix(r.URL.Path, "/v1/messages") {
		http.NotFound(w, r)
		return
	}
	var q request
	if err := json.NewDecoder(r.Body).Decode(&q); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	m.mu.Lock()
	s := m.script
	delay := time.Duration(0)
	if m.live.Load() {
		round := q.round()
		if round == 0 {
			m.liveN++
		}
		s = scriptFor(100000 + m.liveN)
		s.reply = strings.Repeat(s.reply+"\n\n", 3)
		if m.proseOnly {
			s.rounds = nil
			s.reply = "## A paced reply\n\n" + strings.Repeat("The first words arrive while the rest of the response is still being prepared. Each phrase joins the previous one on the same line, so there is time to read before the next part appears.\n\n", 8) + "**The final paragraph is formatted Markdown.**\n\n```swift\nlet previewCompleted = true\n```"
		}
		delay = m.delay
	}
	m.mu.Unlock()
	w.Header().Set("Content-Type", "text/event-stream")
	out := bufio.NewWriter(w)
	flusher, _ := w.(http.Flusher)
	send := func(event string, data any) {
		body, _ := json.Marshal(data)
		fmt.Fprintf(out, "event: %s\ndata: %s\n\n", event, body)
	}
	flush := func() {
		out.Flush()
		if flusher != nil {
			flusher.Flush()
		}
	}
	send("message_start", map[string]any{"type": "message_start", "message": map[string]any{
		"id": "msg_fake", "type": "message", "role": "assistant", "model": "claude-sonnet-4-6",
		"content": []any{}, "stop_reason": nil, "stop_sequence": nil,
		"usage": map[string]any{"input_tokens": 100, "output_tokens": 1},
	}})
	round := q.round()
	stop := "end_turn"
	if len(q.Tools) > 0 && round < len(s.rounds) {
		stop = "tool_use"
		for index, call := range s.rounds[round] {
			input, _ := json.Marshal(call.input)
			send("content_block_start", map[string]any{"type": "content_block_start", "index": index,
				"content_block": map[string]any{"type": "tool_use", "id": fmt.Sprintf("toolu_%d_%d_%d", time.Now().UnixNano(), round, index), "name": call.name, "input": map[string]any{}}})
			send("content_block_delta", map[string]any{"type": "content_block_delta", "index": index,
				"delta": map[string]any{"type": "input_json_delta", "partial_json": string(input)}})
			send("content_block_stop", map[string]any{"type": "content_block_stop", "index": index})
		}
	} else {
		reply := s.reply
		if len(q.Tools) == 0 {
			reply = "Transcript perf"
		}
		send("content_block_start", map[string]any{"type": "content_block_start", "index": 0,
			"content_block": map[string]any{"type": "text", "text": ""}})
		for chunk := range chunks(reply, 48) {
			send("content_block_delta", map[string]any{"type": "content_block_delta", "index": 0,
				"delta": map[string]any{"type": "text_delta", "text": chunk}})
			if delay > 0 {
				flush()
				time.Sleep(delay)
			}
		}
		send("content_block_stop", map[string]any{"type": "content_block_stop", "index": 0})
	}
	send("message_delta", map[string]any{"type": "message_delta",
		"delta": map[string]any{"stop_reason": stop, "stop_sequence": nil}, "usage": map[string]any{"output_tokens": 50}})
	send("message_stop", map[string]any{"type": "message_stop"})
	flush()
}

func chunks(s string, size int) func(func(string) bool) {
	return func(yield func(string) bool) {
		runes := []rune(s)
		for start := 0; start < len(runes); start += size {
			end := min(start+size, len(runes))
			if !yield(string(runes[start:end])) {
				return
			}
		}
	}
}
