// Package codemode runs JavaScript programs that call the read-only tools of
// a conversation's MCP namespaces, and offers them to the model as the
// codemode tool (ADR 0094).
package codemode

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/akonwi/kit/droids/mcp"
	"modernc.org/quickjs"
)

// Limits bound one run, across every namespace it calls.
type Limits struct {
	// SourceBytes bounds the program's source.
	SourceBytes int
	// Calls bounds the remote calls a run makes.
	Calls int
	// Time bounds the run's wall-clock time, not counting time spent
	// waiting for the person.
	Time time.Duration
	// MemoryBytes bounds the engine's memory.
	MemoryBytes int
	// ResultBytes bounds the remote result bytes a run receives in all.
	ResultBytes int
	// Frames bounds the program's call depth.
	Frames int
	// AnswerBytes bounds the answer returned to the model.
	AnswerBytes int
}

// DefaultLimits returns ADR 0094's bounds.
func DefaultLimits() Limits {
	return Limits{
		SourceBytes: 64 << 10,
		Calls:       200,
		Time:        60 * time.Second,
		MemoryBytes: 64 << 20,
		ResultBytes: 8 << 20,
		Frames:      5000,
		AnswerBytes: 32 << 10,
	}
}

// Outcome is how a run ended.
type Outcome string

// Run outcomes.
const (
	// OutcomeAnswered is a run that returned an answer.
	OutcomeAnswered Outcome = "answered"
	// OutcomeSyntaxError is a program that failed to compile, which called
	// nothing.
	OutcomeSyntaxError Outcome = "syntax_error"
	// OutcomeError is a program that threw or failed.
	OutcomeError Outcome = "error"
	// OutcomeLimit is a run stopped by one of its bounds.
	OutcomeLimit Outcome = "limit"
)

// Bounds a run can reach, as Details.Limit names them.
const (
	LimitSource  = "source"
	LimitCalls   = "calls"
	LimitTime    = "time"
	LimitMemory  = "memory"
	LimitResults = "results"
	LimitDepth   = "depth"
	LimitAnswer  = "answer"
)

// Call records one remote call a run made. Its result is not kept.
type Call struct {
	Namespace string `json:"namespace"`
	Tool      string `json:"tool"`
	// Args are the call's arguments, or nil when their JSON is longer than
	// maxRecordedArgs, which ArgsBytes then gives.
	Args      map[string]any `json:"args"`
	ArgsBytes int            `json:"args_bytes,omitempty"`
	OK        bool           `json:"ok"`
	Bytes     int            `json:"bytes"`
}

// maxRecordedArgs bounds the arguments one call's record keeps, so the
// records of a run stay small whatever its programs send.
const maxRecordedArgs = 4 << 10

// Details are persisted with a codemode result for the UI and for assessing
// code mode. They do not keep results.
type Details struct {
	Outcome Outcome `json:"outcome"`
	// Limit names the bound a run with OutcomeLimit reached.
	Limit       string `json:"limit,omitempty"`
	Calls       []Call `json:"calls"`
	RemoteBytes int    `json:"remote_bytes"`
}

// Remote calls a conversation's namespaces. *mcp.RemoteCalls implements it.
type Remote interface {
	Tools(ctx context.Context, namespace string) ([]mcp.RemoteTool, error)
	Call(ctx context.Context, namespace, tool string, arguments map[string]any) (mcp.RemoteResult, error)
}

// Result is what one run produced.
type Result struct {
	// Text is what the model reads: the answer, or the error that stopped
	// the run.
	Text    string
	Details Details
}

// sourceName is the file name diagnostics give the model's program.
const sourceName = "program.js"

// maxFrames is how many program frames an error lists.
const maxFrames = 8

// wrapperPrefix opens the program as the body of an async function, after
// defining the namespace objects. It ends without a newline, so the
// program's lines keep their numbers.
const wrapperPrefix = `(() => { __kit_setup(); globalThis.__kit_done = null; (async () => {`

// wrapperSuffix settles the program's promise into globalThis.__kit_done,
// then declares the setup, after the program so that none of its frames
// fall within the program's lines. Setup defines the namespace objects over
// the host functions, which it then hides from the program. Arguments and
// results cross as JSON text. Reading a method a namespace lacks throws;
// reading then or toJSON is undefined, so a namespace object is not
// mistaken for a promise.
const wrapperSuffix = `
})().then(
  (v) => {
    if (v === undefined) { globalThis.__kit_done = { undef: true }; return }
    try {
      const answer = typeof v === "string" ? v : JSON.stringify(v)
      globalThis.__kit_done = answer === undefined ? { err: "the answer could not be encoded as JSON: it is a " + typeof v } : { ok: answer }
    } catch (e) { globalThis.__kit_done = { err: "the answer could not be encoded as JSON: " + String(e) } }
  },
  (e) => { globalThis.__kit_done = { err: e instanceof Error ? String(e) + (e.stack ? "\n" + e.stack : "") : "uncaught " + String(e) } },
)
function __kit_setup() {
  const names = __KIT_NAMES__, globals = __KIT_GLOBALS__
  const call = globalThis.__kit_call, lookup = globalThis.__kit_lookup
  delete globalThis.__kit_call
  delete globalThis.__kit_lookup
  const make = (ns) => {
    const methods = new Map()
    return new Proxy(Object.freeze(Object.create(null)), {
      get(target, key) {
        if (typeof key !== "string" || key === "then" || key === "toJSON") return undefined
        let method = methods.get(key)
        if (method) return method
        const problem = lookup(ns, key)
        if (problem) throw new TypeError(problem)
        method = async (args) => {
          const reply = JSON.parse(call(ns, key, JSON.stringify(args === undefined ? {} : args)))
          if (reply.error !== undefined) throw new Error(reply.error)
          return reply.ok
        }
        methods.set(key, method)
        return method
      },
    })
  }
  const namespaces = Object.create(null)
  for (const ns of names) namespaces[ns] = make(ns)
  Object.defineProperty(globalThis, "mcp", { value: Object.freeze(namespaces) })
  for (const [name, ns] of globals) Object.defineProperty(globalThis, name, { value: namespaces[ns] })
}
})()`

// run is one program's execution.
type run struct {
	ctx     context.Context
	limits  Limits
	remote  Remote
	clock   *clock
	publish func(string)

	tools   map[string]map[string]mcp.RemoteTool
	details Details
	notes   []string

	mu     sync.Mutex
	limit  string
	vm     *quickjs.VM
	closed bool
	// interrupter, once the run is stopped, repeats the interrupt until the
	// engine closes, and is closed when it has finished.
	interrupter chan struct{}
}

// interruptEvery is how often a stopped run's engine is interrupted again.
// The engine clears a pending interrupt whenever it starts evaluating, so a
// single interrupt could be lost between evaluations.
const interruptEvery = 5 * time.Millisecond

// runProgram compiles program and runs it against the namespaces, calling
// their tools through remote. publish, when set, is told of each remote
// call as it begins. The clock pauses while remote waits for the person. A
// cancelled ctx ends the run with ctx's error.
func runProgram(ctx context.Context, program string, namespaces []mcp.Namespace, remote Remote, limits Limits, clock *clock, publish func(string)) (Result, error) {
	r := &run{ctx: ctx, limits: limits, remote: remote, clock: clock, publish: publish, tools: map[string]map[string]mcp.RemoteTool{}}
	r.details.Calls = []Call{}
	text := r.execute(program, namespaces)
	limit := r.reached()
	if err := context.Cause(ctx); err != nil && limit == "" {
		return Result{}, err
	}
	if limit != "" {
		r.details.Outcome = OutcomeLimit
		r.details.Limit = limit
	}
	if len(r.notes) > 0 {
		text += "\n\n" + strings.Join(r.notes, "\n")
	}
	return Result{Text: text, Details: r.details}, nil
}

// execute runs program and returns what the model reads. It sets the
// outcome, except for a bound reached, which r.limit records.
func (r *run) execute(program string, namespaces []mcp.Namespace) string {
	if len(program) > r.limits.SourceBytes {
		r.stop(LimitSource)
		return fmt.Sprintf("The program is %d bytes, over the limit of %s. Nothing ran.", len(program), formatBytes(r.limits.SourceBytes))
	}
	ctx, cancel := context.WithCancel(r.ctx)
	defer cancel()
	r.ctx = ctx

	vm, err := quickjs.NewVM()
	if err != nil {
		r.details.Outcome = OutcomeError
		return "The JavaScript engine could not start: " + err.Error()
	}
	r.vm = vm
	defer r.close()
	stopCancel := context.AfterFunc(ctx, r.interrupt)
	defer stopCancel()
	vm.SetMemoryLimit(uintptr(r.limits.MemoryBytes))
	// Bound call depth explicitly. The translated engine recurses on the
	// goroutine's stack, and libquickjs releases before v0.16.0 start with a
	// limit too large to stop recursion before that stack overflows, which
	// ends the process instead of raising an error.
	vm.SetMaxStackSize(uintptr(r.limits.Frames))

	suffix, err := r.setup(namespaces)
	if err != nil {
		r.details.Outcome = OutcomeError
		return "The JavaScript engine could not start: " + err.Error()
	}
	r.clock.start(func() {
		r.stop(LimitTime)
		cancel()
	})
	defer r.clock.stop()
	lines := strings.Count(program, "\n") + 1
	bytecode, err := vm.Compile(wrapperPrefix+program+suffix, quickjs.EvalGlobal)
	if err != nil {
		message := r.engineError(err, lines)
		if r.stopped() {
			return r.limitMessage()
		}
		r.details.Outcome = OutcomeSyntaxError
		return message + "\nNothing ran."
	}

	if _, err := vm.EvalBytecode(bytecode); err != nil {
		return r.failed(r.engineError(err, lines))
	}
	if r.stopped() {
		return r.failed("")
	}
	if _, err := vm.ExecutePendingJobs(); err != nil {
		return r.failed(r.engineError(err, lines))
	}
	if r.stopped() {
		return r.failed("")
	}
	raw, err := vm.Eval(`JSON.stringify(globalThis.__kit_done)`, quickjs.EvalGlobal)
	if err != nil {
		return r.failed(r.engineError(err, lines))
	}
	encoded, _ := raw.(string)
	var done struct {
		OK    *string `json:"ok"`
		Err   *string `json:"err"`
		Undef bool    `json:"undef"`
	}
	if encoded == "" || encoded == "null" || json.Unmarshal([]byte(encoded), &done) != nil {
		return r.failed("The program never finished: it awaited something that cannot settle.")
	}
	switch {
	case done.Err != nil:
		if bound := engineBound(*done.Err); bound != "" {
			r.stop(bound)
			return r.failed("")
		}
		return r.failed(stackDiagnostic(*done.Err, lines))
	case done.Undef:
		return r.failed("The program returned nothing. Return the answer.")
	case done.OK == nil:
		return r.failed("The program's answer could not be read.")
	}
	if len(*done.OK) > r.limits.AnswerBytes {
		r.stop(LimitAnswer)
		return fmt.Sprintf("The answer is %d bytes, over the limit of %s. Return less.", len(*done.OK), formatBytes(r.limits.AnswerBytes))
	}
	r.details.Outcome = OutcomeAnswered
	return *done.OK
}

// setup registers the host functions and returns the wrapper's suffix for
// the namespaces.
func (r *run) setup(namespaces []mcp.Namespace) (string, error) {
	if err := r.vm.RegisterHostFunc("__kit_call", r.hostCall); err != nil {
		return "", err
	}
	if err := r.vm.RegisterHostFunc("__kit_lookup", r.hostLookup); err != nil {
		return "", err
	}
	names := make([]string, 0, len(namespaces))
	for _, ns := range namespaces {
		names = append(names, ns.Tool)
	}
	globals := [][2]string{}
	for _, ns := range namespaces {
		if name := globalName(ns.Tool, names); name != "" {
			globals = append(globals, [2]string{name, ns.Tool})
		}
	}
	encodedNames, err := json.Marshal(names)
	if err != nil {
		return "", err
	}
	encodedGlobals, err := json.Marshal(globals)
	if err != nil {
		return "", err
	}
	return strings.NewReplacer("__KIT_NAMES__", string(encodedNames), "__KIT_GLOBALS__", string(encodedGlobals)).Replace(wrapperSuffix), nil
}

// failed ends a run that didn't answer: with the bound it reached, when it
// reached one, and otherwise with message.
func (r *run) failed(message string) string {
	if r.stopped() {
		return r.limitMessage()
	}
	r.details.Outcome = OutcomeError
	if len(r.details.Calls) > 0 {
		message += fmt.Sprintf("\n(The program made %d remote calls before it stopped.)", len(r.details.Calls))
	}
	return message
}

// reached returns the bound the run reached, if any.
func (r *run) reached() string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.limit
}

func (r *run) limitMessage() string {
	var message string
	switch r.reached() {
	case LimitCalls:
		message = fmt.Sprintf("The program reached the limit of %d remote calls.", r.limits.Calls)
	case LimitTime:
		message = fmt.Sprintf("The program reached the limit of %s of running time.", r.limits.Time)
	case LimitMemory:
		message = fmt.Sprintf("The program reached the engine's memory limit of %s.", formatBytes(r.limits.MemoryBytes))
	case LimitResults:
		message = fmt.Sprintf("The program reached the limit of %s of remote results.", formatBytes(r.limits.ResultBytes))
	case LimitDepth:
		message = fmt.Sprintf("The program reached the call depth limit of %d frames.", r.limits.Frames)
	}
	return message + fmt.Sprintf("\n(The program made %d remote calls before it stopped.)", len(r.details.Calls))
}

// stop ends the run at bound, the first bound it reaches.
func (r *run) stop(bound string) {
	r.mu.Lock()
	if r.limit == "" {
		r.limit = bound
	}
	r.mu.Unlock()
	r.interrupt()
}

func (r *run) stopped() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.limit != "" || r.ctx.Err() != nil
}

// interrupt stops the program at its next instruction, and keeps
// interrupting it until the engine closes. It is safe from any goroutine
// and does nothing once the engine is closed.
func (r *run) interrupt() {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.vm == nil || r.closed {
		return
	}
	r.vm.Interrupt()
	if r.interrupter != nil {
		return
	}
	r.interrupter = make(chan struct{})
	go func(done chan struct{}) {
		defer close(done)
		ticker := time.NewTicker(interruptEvery)
		defer ticker.Stop()
		for range ticker.C {
			r.mu.Lock()
			if r.closed {
				r.mu.Unlock()
				return
			}
			r.vm.Interrupt()
			r.mu.Unlock()
		}
	}(r.interrupter)
}

// close closes the engine once no interrupt can reach it.
func (r *run) close() {
	r.mu.Lock()
	r.closed = true
	interrupter := r.interrupter
	r.mu.Unlock()
	if interrupter != nil {
		<-interrupter
	}
	_ = r.vm.Close()
}

// reply is a host function's answer to the prelude: ok holds the result,
// and error a message the method throws.
func reply(ok any, problem string) (any, error) {
	var encoded []byte
	var err error
	if problem != "" {
		encoded, err = json.Marshal(map[string]string{"error": problem})
	} else {
		encoded, err = json.Marshal(map[string]any{"ok": ok})
	}
	if err != nil {
		return nil, err
	}
	return string(encoded), nil
}

// hostLookup checks that a namespace has a tool before the program reads
// its method, and returns why not, or nothing.
func (r *run) hostLookup(args []any) (any, error) {
	ns, _ := argument(args, 0)
	tool, _ := argument(args, 1)
	if r.stopped() {
		return "the run has stopped", nil
	}
	_, problem := r.tool(ns, tool)
	return problem, nil
}

// tool returns a namespace's tool, or why it has none. A namespace's tools
// are loaded once per run.
func (r *run) tool(ns, name string) (mcp.RemoteTool, string) {
	tools, ok := r.tools[ns]
	if !ok {
		listed, err := r.remote.Tools(r.ctx, ns)
		if err != nil {
			return mcp.RemoteTool{}, err.Error()
		}
		tools = make(map[string]mcp.RemoteTool, len(listed))
		for _, tool := range listed {
			tools[tool.Name] = tool
		}
		r.tools[ns] = tools
	}
	if tool, ok := tools[name]; ok {
		return tool, ""
	}
	return mcp.RemoteTool{}, missingTool(ns, name, tools)
}

// hostCall calls one remote tool for the program.
func (r *run) hostCall(args []any) (any, error) {
	ns, _ := argument(args, 0)
	name, _ := argument(args, 1)
	input, _ := argument(args, 2)
	if r.stopped() {
		return reply(nil, "the run has stopped")
	}
	tool, problem := r.tool(ns, name)
	if problem != "" {
		return reply(nil, problem)
	}
	if !tool.ReadOnly {
		return reply(nil, fmt.Sprintf("%s.%s is not marked read-only, so a program cannot call it. Call it with the %s tool's call action instead.", ns, name, ns))
	}
	arguments, err := decodeArguments(input)
	if err != nil {
		return reply(nil, fmt.Sprintf("%s.%s: %v", ns, name, err))
	}
	if len(r.details.Calls) >= r.limits.Calls {
		r.stop(LimitCalls)
		return reply(nil, "the run reached its limit of remote calls")
	}
	if r.publish != nil {
		r.publish(callLine(ns, name, input))
	}
	result, err := r.remote.Call(r.ctx, ns, name, arguments)
	call := Call{Namespace: ns, Tool: name, Args: arguments}
	if len(input) > maxRecordedArgs {
		call.Args, call.ArgsBytes = nil, len(input)
	}
	if err != nil {
		r.details.Calls = append(r.details.Calls, call)
		if r.stopped() {
			return reply(nil, "the run has stopped")
		}
		return reply(nil, err.Error())
	}
	var value any = result.Text
	call.Bytes = len(result.Text)
	if result.Structured != nil && !result.IsError {
		encoded, err := json.Marshal(result.Structured)
		if err != nil {
			r.details.Calls = append(r.details.Calls, call)
			return reply(nil, fmt.Sprintf("%s.%s returned a result that could not be encoded: %v", ns, name, err))
		}
		value, call.Bytes = json.RawMessage(encoded), len(encoded)
	}
	call.OK = !result.IsError
	r.details.Calls = append(r.details.Calls, call)
	r.details.RemoteBytes += call.Bytes
	r.addNotes(result.Notes)
	if r.details.RemoteBytes > r.limits.ResultBytes {
		r.stop(LimitResults)
		return reply(nil, "the run reached its limit of remote result bytes")
	}
	if result.IsError {
		message := result.Text
		if strings.TrimSpace(message) == "" {
			message = fmt.Sprintf("%s.%s failed", ns, name)
		}
		return reply(nil, message)
	}
	return reply(value, "")
}

func (r *run) addNotes(notes []string) {
	for _, note := range notes {
		seen := false
		for _, existing := range r.notes {
			seen = seen || existing == note
		}
		if !seen {
			r.notes = append(r.notes, note)
		}
	}
}

func argument(args []any, index int) (string, bool) {
	if index >= len(args) {
		return "", false
	}
	text, ok := args[index].(string)
	return text, ok
}

// decodeArguments decodes a method's arguments, which must be one object.
// Numbers keep their exact text.
func decodeArguments(input string) (map[string]any, error) {
	decoder := json.NewDecoder(strings.NewReader(input))
	decoder.UseNumber()
	var value any
	if err := decoder.Decode(&value); err != nil {
		return nil, fmt.Errorf("arguments could not be encoded as JSON: %w", err)
	}
	arguments, ok := value.(map[string]any)
	if !ok {
		return nil, errors.New("arguments must be one object")
	}
	return arguments, nil
}

// callLine describes a remote call as it begins.
func callLine(ns, tool, input string) string {
	if input == "{}" {
		input = ""
	}
	const maxArgs = 200
	if len(input) > maxArgs {
		input = strings.ToValidUTF8(input[:maxArgs], "") + "…"
	}
	return fmt.Sprintf("%s.%s(%s)\n", ns, tool, input)
}

// missingTool says that a namespace has no tool name, and names the closest
// it has or lists them.
func missingTool(ns, name string, tools map[string]mcp.RemoteTool) string {
	names := make([]string, 0, len(tools))
	for tool := range tools {
		names = append(names, tool)
	}
	sort.Strings(names)
	message := fmt.Sprintf("%s has no tool %q", ns, name)
	if len(names) == 0 {
		return message + "; it has no tools"
	}
	best, bestDistance := "", -1
	for _, candidate := range names {
		distance := editDistance(strings.ToLower(name), strings.ToLower(candidate))
		if bestDistance < 0 || distance < bestDistance {
			best, bestDistance = candidate, distance
		}
	}
	if bestDistance <= max(2, len(name)/3) {
		return message + fmt.Sprintf("; did you mean %q?", best)
	}
	const maxListed = 20
	listed := names
	more := ""
	if len(listed) > maxListed {
		listed, more = listed[:maxListed], fmt.Sprintf(" and %d more", len(names)-maxListed)
	}
	return message + "; its tools are " + strings.Join(listed, ", ") + more
}

func editDistance(a, b string) int {
	ar, br := []rune(a), []rune(b)
	previous := make([]int, len(br)+1)
	current := make([]int, len(br)+1)
	for j := range previous {
		previous[j] = j
	}
	for i := 1; i <= len(ar); i++ {
		current[0] = i
		for j := 1; j <= len(br); j++ {
			cost := 1
			if ar[i-1] == br[j-1] {
				cost = 0
			}
			current[j] = min(previous[j]+1, current[j-1]+1, previous[j-1]+cost)
		}
		previous, current = current, previous
	}
	return previous[len(br)]
}

// engineError describes an error the engine returned: a syntax error at its
// position in the program, a bound reached, or an uncaught error with its
// program frames.
func (r *run) engineError(err error, lines int) string {
	var e *quickjs.Error
	if !errors.As(err, &e) {
		return err.Error()
	}
	if bound := engineBound(e.Name + ": " + e.Message); bound != "" {
		r.stop(bound)
		return ""
	}
	if e.Name == "SyntaxError" && e.LineNumber > 0 {
		return fmt.Sprintf("%s: %s at %s", e.Name, e.Message, location(e.LineNumber, e.ColumnNumber, lines))
	}
	return stackDiagnostic(e.Name+": "+e.Message+"\n"+e.Stack, lines)
}

// engineBound returns the bound an engine error means the run reached, or
// nothing. The engine raises them as errors a program could catch.
func engineBound(text string) string {
	switch {
	case strings.HasPrefix(text, "InternalError: out of memory"):
		return LimitMemory
	case strings.HasPrefix(text, "InternalError: stack overflow"), strings.HasPrefix(text, "RangeError: Maximum call stack size exceeded"):
		return LimitDepth
	}
	return ""
}

// framePattern matches a source position in an engine stack frame.
var framePattern = regexp.MustCompile(`<eval>:(\d+)(?::(\d+))?`)

// stackDiagnostic keeps an error's message and its frames inside the
// program, at the program's own lines and columns. Consecutive repeats of a
// frame, as deep recursion leaves, collapse into one, and at most maxFrames
// frames are listed.
func stackDiagnostic(text string, lines int) string {
	var kept []string
	frames, repeats, omitted := 0, 0, 0
	flushRepeats := func() {
		if repeats > 0 {
			kept[len(kept)-1] += fmt.Sprintf(" (repeated %d more times)", repeats)
			repeats = 0
		}
	}
	for _, line := range strings.Split(strings.TrimSpace(text), "\n") {
		if !strings.HasPrefix(strings.TrimSpace(line), "at ") {
			kept = append(kept, line)
			continue
		}
		match := framePattern.FindStringSubmatchIndex(line)
		if match == nil {
			continue
		}
		row, _ := strconv.Atoi(line[match[2]:match[3]])
		column := 0
		if match[4] >= 0 {
			column, _ = strconv.Atoi(line[match[4]:match[5]])
		}
		if row > lines {
			continue // the wrapper around the program
		}
		frame := "    at " + location(row, column, lines)
		if frames > 0 && strings.HasPrefix(kept[len(kept)-1], frame) && omitted == 0 {
			repeats++
			continue
		}
		flushRepeats()
		if frames == maxFrames {
			omitted++
			continue
		}
		kept = append(kept, frame)
		frames++
	}
	flushRepeats()
	if omitted > 0 {
		kept = append(kept, fmt.Sprintf("    … %d more frames", omitted))
	}
	return strings.Join(kept, "\n")
}

// location is a position in the program. The wrapper's prefix shares the
// program's first line, so first-line columns shift back by its length. A
// position past the program is its end.
func location(row, column, lines int) string {
	if row > lines {
		return sourceName + ": end of program"
	}
	if row == 1 && column > len(wrapperPrefix) {
		column -= len(wrapperPrefix)
	}
	if column > 0 {
		return fmt.Sprintf("%s:%d:%d", sourceName, row, column)
	}
	return fmt.Sprintf("%s:%d", sourceName, row)
}

func formatBytes(n int) string {
	switch {
	case n >= 1<<20 && n%(1<<20) == 0:
		return fmt.Sprintf("%d MiB", n>>20)
	case n >= 1<<10 && n%(1<<10) == 0:
		return fmt.Sprintf("%d KiB", n>>10)
	}
	return fmt.Sprintf("%d bytes", n)
}

var identifierPattern = regexp.MustCompile(`^[A-Za-z_$][A-Za-z0-9_$]*$`)

// reservedWords can't name a global binding.
var reservedWords = map[string]bool{
	"await": true, "break": true, "case": true, "catch": true, "class": true, "const": true, "continue": true,
	"debugger": true, "default": true, "delete": true, "do": true, "else": true, "enum": true, "export": true,
	"extends": true, "false": true, "finally": true, "for": true, "function": true, "if": true, "implements": true,
	"import": true, "in": true, "instanceof": true, "interface": true, "let": true, "new": true, "null": true,
	"package": true, "private": true, "protected": true, "public": true, "return": true, "static": true,
	"super": true, "switch": true, "this": true, "throw": true, "true": true, "try": true, "typeof": true,
	"var": true, "void": true, "while": true, "with": true, "yield": true, "arguments": true, "eval": true,
	"undefined": true, "NaN": true, "Infinity": true, "async": true, "of": true, "get": true, "set": true,
}

// globalName is the global a namespace is also reachable as: its tool name
// with - replaced by _, when that is an identifier that names no built-in,
// no other namespace's global, and isn't mcp. Otherwise it is empty.
func globalName(tool string, namespaces []string) string {
	name := strings.ReplaceAll(tool, "-", "_")
	if !identifierPattern.MatchString(name) || reservedWords[name] || name == "mcp" || builtinGlobals()[name] {
		return ""
	}
	for _, other := range namespaces {
		if other != tool && strings.ReplaceAll(other, "-", "_") == name {
			return ""
		}
	}
	return name
}

// builtinGlobals are the names the engine's global object has before a
// program runs, read once from a fresh engine.
var builtinGlobals = sync.OnceValue(func() map[string]bool {
	names := map[string]bool{}
	vm, err := quickjs.NewVM()
	if err != nil {
		return names
	}
	defer vm.Close()
	raw, err := vm.Eval(`JSON.stringify(Object.getOwnPropertyNames(globalThis))`, quickjs.EvalGlobal)
	if err != nil {
		return names
	}
	encoded, _ := raw.(string)
	var list []string
	if json.Unmarshal(bytes.TrimSpace([]byte(encoded)), &list) == nil {
		for _, name := range list {
			names[name] = true
		}
	}
	return names
})
