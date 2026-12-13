package cli

import "fmt"

// usageError is a failure the command line was used wrongly for, which
// exits with 2.
type usageError struct{ message string }

func (e usageError) Error() string { return e.message }

func usagef(format string, arguments ...any) error {
	return usageError{message: fmt.Sprintf(format, arguments...)}
}
