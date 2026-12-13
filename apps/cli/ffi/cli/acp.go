package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"sync"

	"github.com/akonwi/kit/apps/cli/ffi/acp"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/identifier"
	"github.com/akonwi/kit/internal/version"
)

// ACPOptions are `kit acp`'s flags.
type ACPOptions struct {
	Temporary bool
}

// RunACP serves ACP on stdin and stdout against this home's server.
func RunACP(ctx context.Context, options ACPOptions, stdin io.Reader, stdout, stderr io.Writer) int {
	out := stdout
	if file, ok := stdout.(*os.File); ok && file == os.Stdout {
		protocolOut, err := reserveStdout()
		if err != nil {
			fmt.Fprintf(stderr, "kit: %v\n", err)
			return 1
		}
		if protocolOut != nil {
			defer protocolOut.Close()
			out = protocolOut
		}
	}
	paths, err := apphome.Resolve("")
	if err != nil {
		fmt.Fprintf(stderr, "kit: %v\n", err)
		return 1
	}
	var connected struct {
		sync.Mutex
		closers []io.Closer
	}
	defer func() {
		connected.Lock()
		defer connected.Unlock()
		for _, closer := range connected.closers {
			_ = closer.Close()
		}
	}()
	return serveACP(ctx, options, stdin, out, stderr, func(ctx context.Context) (acp.Backend, error) {
		client, err := bootstrapLocalClient(ctx, paths)
		if err != nil {
			return nil, err
		}
		connected.Lock()
		connected.closers = append(connected.closers, client)
		connected.Unlock()
		return acp.ClientBackend{Client: client}, nil
	})
}

// serveACP runs one ACP connection and reports its exit code.
func serveACP(
	ctx context.Context, options ACPOptions, stdin io.Reader, stdout, stderr io.Writer,
	connect func(context.Context) (acp.Backend, error),
) int {
	logger := slog.New(slog.NewTextHandler(stderr, nil)).With("component", "kit acp")
	err := acp.Serve(ctx, acp.Options{
		In: stdin, Out: stdout, Logger: logger, Connect: connect, Temporary: options.Temporary,
		NewSessionID: func() (string, error) { return identifier.New("session_") },
		Version:      version.Version,
	})
	if err != nil && !errors.Is(err, context.Canceled) {
		fmt.Fprintf(stderr, "kit: acp: %v\n", err)
		return 1
	}
	if ctx.Err() != nil {
		return 130
	}
	return 0
}
