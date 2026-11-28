//go:build !windows

package supervisor

import (
	"fmt"
	"io"
)

// Run reports that supervision belongs to the host service manager.
func Run(_ Options, stderr io.Writer) int {
	_, _ = fmt.Fprintln(stderr, "tuna supervise: only supported on Windows; use the per-user launchd agent")
	return 69
}
