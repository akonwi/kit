package codingtools

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/akonwi/kit/droids"
)

const (
	defaultBashTimeout = 120 * time.Second
	maxBashTimeout     = 24 * time.Hour
	maxBashOutputBytes = 30_000
)

type bashArgs struct {
	Command    string `json:"command"`
	Timeout    *int64 `json:"timeout,omitempty"`
	Background string `json:"background,omitempty"`
}

// DirectBashResult is the shared low-level result used by direct composer
// execution and the model-facing bash tool.
type DirectBashResult = CommandExecution

// RunDirectBash executes one direct composer command of sessionID with Kit's
// standard shell, timeout, and bounded output policy.
func RunDirectBash(ctx context.Context, command, cwd, sessionID string) (DirectBashResult, error) {
	shell := os.Getenv("SHELL")
	if shell == "" {
		shell = "bash"
	}
	return RunCommand(ctx, shell, command, cwd, sessionID, defaultBashTimeout, maxBashOutputBytes)
}

type bashDetails struct {
	ExitCode     *int   `json:"exitCode,omitempty"`
	Truncated    bool   `json:"truncated"`
	TimedOut     bool   `json:"timedOut,omitempty"`
	OutputPath   string `json:"outputPath,omitempty"`
	OutputCapped bool   `json:"outputCapped,omitempty"`
}

func newBashTool(cwd string) droids.Tool[bashArgs] {
	cwd = filepath.Clean(cwd)
	return newBashToolWithCWD(func() string { return cwd }, "", nil)
}

// NewBashTool returns the bash tool of the session sessionID, rooted at the
// cwd read at the start of each call. With background, the tool also starts
// commands as background tasks (ADR 0091).
func NewBashTool(cwd CWDProvider, sessionID string, background BackgroundStarter) droids.AnyTool {
	if cwd == nil {
		panic("codingtools: cwd provider is required")
	}
	return droids.MustTool(newBashToolWithCWD(cwd, sessionID, background))
}

// bashDescription tells the model how to use the tool, and, in a session,
// how a command can reach it again and how background tasks work.
func bashDescription(sessionID string, background bool) string {
	description := "Run a shell command in the project directory. Use for file operations, building, testing, git, etc. Avoid interactive commands."
	if sessionID != "" {
		description += " Commands see this session's ID in $" + SessionIDVariable + "."
	}
	if background {
		description += " With background set to a key you choose, such as tests or build:web, the command runs as a background task and the call returns at once with its log path." +
			" The task's outcome arrives later as a [task_result] message for that key; don't poll or sleep for it." +
			" A background task has no timeout unless you set one. Read its output with the tasks tool."
	}
	return description
}

func newBashToolWithCWD(currentCWD CWDProvider, sessionID string, background BackgroundStarter) droids.Tool[bashArgs] {
	properties := map[string]any{
		"command": stringSchema("The shell command to run"),
		"timeout": numberSchema("Timeout in milliseconds (default 120000; none for a background task)"),
	}
	if background != nil {
		properties["background"] = stringSchema("Run the command as a background task under this key: 1-64 ASCII letters, digits, '.', '_', ':' or '-'")
	}
	return droids.Tool[bashArgs]{
		Name:        BashToolName,
		Description: bashDescription(sessionID, background != nil),
		Parameters:  objectSchema(properties, "command"),
		Mode:        droids.ModeSequential,
		Execute: func(ctx context.Context, call droids.ToolContext, args bashArgs, _ droids.ToolUpdate) (droids.ToolResult, error) {
			cwd := currentCWD()
			if strings.TrimSpace(args.Command) == "" {
				return errorResult(fmt.Errorf("command is required"), bashDetails{}), nil
			}
			var timeout time.Duration
			if args.Timeout != nil {
				if *args.Timeout <= 0 {
					return errorResult(fmt.Errorf("timeout must be positive"), bashDetails{}), nil
				}
				if *args.Timeout > maxBashTimeout.Milliseconds() {
					return errorResult(fmt.Errorf("timeout must not exceed %d milliseconds", maxBashTimeout.Milliseconds()), bashDetails{}), nil
				}
				timeout = time.Duration(*args.Timeout) * time.Millisecond
			}
			if args.Background != "" {
				if background == nil {
					return errorResult(fmt.Errorf("background tasks are not available here"), bashDetails{}), nil
				}
				return startBackground(ctx, background, call, BackgroundRequest{Key: args.Background, Command: args.Command, CWD: cwd, Timeout: timeout})
			}
			if timeout == 0 {
				timeout = defaultBashTimeout
			}

			shell := os.Getenv("SHELL")
			if shell == "" {
				shell = "bash"
			}
			execution, err := RunCommand(ctx, shell, args.Command, cwd, sessionID, timeout, maxBashOutputBytes)
			if err != nil {
				if ctx.Err() != nil {
					return droids.ToolResult{}, ctx.Err()
				}
				return errorResult(err, bashDetails{}), nil
			}
			output := strings.TrimRight(execution.Output, "\r\n")
			if execution.TimedOut {
				if output != "" {
					output += "\n"
				}
				output += "[timed out]"
			}
			if execution.ExitCode != nil && *execution.ExitCode != 0 && !execution.TimedOut {
				output += fmt.Sprintf("\n[exit code: %d]", *execution.ExitCode)
			}
			if execution.Truncated {
				notice := "output truncated"
				if execution.OutputPath != "" {
					notice += " — captured output at " + execution.OutputPath
				}
				if execution.OutputCapped {
					notice += fmt.Sprintf(" (capture capped at %d MiB)", maxSpooledOutput>>20)
				}
				output += "\n[" + notice + "]"
			}
			return textResult(output, bashDetails{
				ExitCode: execution.ExitCode, Truncated: execution.Truncated,
				TimedOut: execution.TimedOut, OutputPath: execution.OutputPath,
				OutputCapped: execution.OutputCapped,
			}), nil
		},
	}
}

// backgroundDetails are the details of a background call's result.
type backgroundDetails struct {
	TaskID  string `json:"taskId"`
	Key     string `json:"key"`
	LogPath string `json:"logPath"`
}

func startBackground(ctx context.Context, starter BackgroundStarter, call droids.ToolContext, request BackgroundRequest) (droids.ToolResult, error) {
	started, err := starter.StartBackground(ctx, call, request)
	if err != nil {
		if ctx.Err() != nil {
			return droids.ToolResult{}, ctx.Err()
		}
		return errorResult(err, bashDetails{}), nil
	}
	details, err := droids.EncodeDetails(backgroundDetails{TaskID: started.ID, Key: started.Key, LogPath: started.LogPath})
	if err != nil {
		return droids.ToolResult{}, fmt.Errorf("encode background task details: %w", err)
	}
	result := droids.ToolText(fmt.Sprintf("Started task %q in the background. Output: %s", started.Key, started.LogPath))
	result.Details = details
	return result, nil
}
