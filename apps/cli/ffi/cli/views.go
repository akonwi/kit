package cli

import (
	"strconv"

	protocol "github.com/akonwi/kit/api/contract"
	"github.com/akonwi/kit/internal/apphome"
	"github.com/akonwi/kit/internal/identifier"
)

// envExecutable starts a view with an explicit Kit home, since Rex starts
// commands with the login shell's environment rather than the caller's.
const envExecutable = "/usr/bin/env"

// viewCommand is the command line that shows view of sessionID on target's
// server, run by executable with the Kit home home: plain `kit` for that
// home's own server, and `kit attach` for another. A view never starts a
// server. executable is this kit, so it names home in the variable this
// build reads.
func viewCommand(executable, home string, target attachTarget, sessionID string, view View) []string {
	command := []string{envExecutable, apphome.HomeVariable() + "=" + home, executable}
	if !target.own() {
		command = append(command, "attach", attachArgument(target))
	}
	command = append(command, "--session", sessionID, "--view", view.Kind)
	if view.Path != "" {
		command = append(command, "--path", view.Path)
	}
	if view.Line > 0 {
		command = append(command, "--line", strconv.Itoa(view.Line))
	}
	if view.Conversation != "" {
		command = append(command, "--conversation", view.Conversation)
	}
	if view.Annotation != 0 {
		command = append(command, "--annotation", strconv.FormatUint(view.Annotation, 10))
	}
	if view.ID != "" {
		command = append(command, "--view-id", view.ID)
	}
	return command
}

// NewViewID returns a new view identifier for a view the client opens, or
// empty if the system has no randomness to give, in which case the view
// can't be revealed in place (ADR 0068).
func NewViewID() string {
	id, err := identifier.New(protocol.ViewIDPrefix)
	if err != nil {
		return ""
	}
	return id
}

// attachArgument names another server for `kit attach`: its home, URL,
// saved SSH server name, or SSH destination.
func attachArgument(target attachTarget) string {
	server := target.Home
	switch {
	case target.URL != "":
		server = target.URL
	case target.SSH != "" && target.Name != target.SSH:
		server = target.Name
	case target.SSH != "":
		server = target.SSH
	}
	return server
}

// ViewLauncher builds the command lines that show workspace views of
// sessions on the client's server, for the client to run in panes.
type ViewLauncher struct {
	executable string
	home       string
	target     attachTarget
}

// Command returns the command line that shows view of sessionID, or nil
// from a nil ViewLauncher.
func (l *ViewLauncher) Command(sessionID string, view View) []string {
	if l == nil {
		return nil
	}
	return viewCommand(l.executable, l.home, l.target, sessionID, view)
}
