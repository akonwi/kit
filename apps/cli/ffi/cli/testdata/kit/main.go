// Command kit runs the Go implementations of the commands Kit's subprocess
// tests start, `acp`, `server`, `version`, and the daemon's hidden
// `__server`, without the terminal client or the Ard command tree, which a
// Go test can't build. Like `kit`, it first hands the command to an
// installed Kit Server when it is the kit Kit for Mac includes.
package main

import (
	"context"
	"fmt"
	"os"

	"github.com/akonwi/kit/apps/cli/ffi/cli"
	"github.com/akonwi/kit/internal/version"
)

func main() {
	ctx := context.Background()
	args := os.Args[1:]
	if !cli.ForwardToInstalledKit(ctx, os.Stderr) {
		os.Exit(1)
	}
	cli.ReportIgnoredHome(args, os.Stderr)
	command := ""
	if len(args) > 0 {
		command = args[0]
	}
	switch command {
	case "acp":
		os.Exit(cli.RunACP(ctx, cli.ACPOptions{}, os.Stdin, os.Stdout, os.Stderr))
	case "server":
		os.Exit(cli.RunServer(ctx, args[1:], os.Stdout, os.Stderr))
	case "__server":
		os.Exit(cli.RunInternalServer(ctx, args[1:], os.Stderr))
	case "version":
		// The tests read only the first line `kit version` prints.
		fmt.Printf("kit %s (%s)\n", version.Version, version.Commit)
	default:
		os.Stderr.WriteString("kit test binary: only acp, server, version, and __server are built in\n")
		os.Exit(2)
	}
}
