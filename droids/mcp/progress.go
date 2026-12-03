package mcp

import (
	"context"
	"fmt"
	"math"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/akonwi/kit/droids"
	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"
)

// progress.go shows a server's progress notifications for a remote tool call
// in that call's output while it runs.

// progressInterval is the least time between two progress lines of a call.
const progressInterval = time.Second

// progressSink receives one call's progress until the call returns.
type progressSink struct {
	mu     sync.Mutex
	update droids.ToolUpdate
	closed bool
	// shown is the key of the last line written, and shownAt when.
	shown   string
	shownAt time.Time
}

// trackProgress gives a remote call a progress token and routes the
// server's progress for it to the call's output until the returned function
// is called. It returns no token when the call has no output to write to.
func (ns *namespace) trackProgress(ctx context.Context) (string, func()) {
	update, ok := ctx.Value(progressContextKey{}).(droids.ToolUpdate)
	if !ok || update == nil {
		return "", func() {}
	}
	sink := &progressSink{update: update}
	ns.mu.Lock()
	ns.nextProgress++
	token := "droids-progress-" + strconv.FormatUint(ns.nextProgress, 10)
	if ns.progress == nil {
		ns.progress = make(map[string]*progressSink)
	}
	ns.progress[token] = sink
	ns.mu.Unlock()
	return token, func() {
		ns.mu.Lock()
		delete(ns.progress, token)
		ns.mu.Unlock()
		// Wait out a line being written, so none is written after the call
		// returns.
		sink.mu.Lock()
		sink.closed = true
		sink.mu.Unlock()
	}
}

// receiveProgress writes a progress notification to the output of the call
// it belongs to. A line is written when the message or the whole percentage
// changes, at most once per progressInterval; others are dropped.
func (ns *namespace) receiveProgress(_ context.Context, request *sdkmcp.ProgressNotificationClientRequest) {
	if request == nil || request.Params == nil {
		return
	}
	token, ok := request.Params.ProgressToken.(string)
	if !ok {
		return
	}
	ns.mu.Lock()
	sink := ns.progress[token]
	now := ns.now
	ns.mu.Unlock()
	if sink == nil {
		return
	}
	line, key := progressLine(request.Params)
	if line == "" {
		return
	}
	at := time.Now()
	if now != nil {
		at = now()
	}
	sink.mu.Lock()
	defer sink.mu.Unlock()
	if sink.closed || key == sink.shown || (!sink.shownAt.IsZero() && at.Sub(sink.shownAt) < progressInterval) {
		return
	}
	sink.shown, sink.shownAt = key, at
	sink.update(droids.ToolResultDelta{Content: []droids.ResultContent{droids.TextContent{Text: line + "\n"}}})
}

// progressLine is the line shown for a notification, and the key that tells
// whether it differs from the last one shown.
func progressLine(params *sdkmcp.ProgressNotificationParams) (line, key string) {
	// One line: whitespace of any kind, newlines included, becomes one space.
	message := clean(strings.Join(strings.Fields(params.Message), " "), maxTitleBytes)
	if math.IsNaN(params.Progress) || math.IsInf(params.Progress, 0) || params.Progress < 0 {
		return "", ""
	}
	if params.Total > 0 && !math.IsInf(params.Total, 0) {
		count := fmt.Sprintf("%s/%s", formatNumber(params.Progress), formatNumber(params.Total))
		percent := int(math.Floor(100 * math.Min(params.Progress/params.Total, 1)))
		if message == "" {
			return count, fmt.Sprintf("%d%%", percent)
		}
		return message + " (" + count + ")", fmt.Sprintf("%s\x00%d%%", message, percent)
	}
	if message == "" {
		return "Progress: " + formatNumber(params.Progress), formatNumber(params.Progress)
	}
	return message, message
}
