//go:build !windows && !linux

package runner

import (
	"context"
	"os"
	"os/exec"
)

func startCommand(cmd *exec.Cmd) error                                { return cmd.Start() }
func closeCommand(*exec.Cmd) error                                    { return nil }
func commandContext(ctx context.Context, _ *exec.Cmd) context.Context { return ctx }

// stopContained reports that no platform containment applies.
func (r *runner) stopContained(*os.Process) (bool, error) { return false, nil }
