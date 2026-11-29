//go:build !linux

package runner

import (
	"context"
	"os/exec"
)

// jobLeaf is Linux job cgroup containment; other platforms have none.
type jobLeaf struct{}

func (r *runner) prepareLeaf(string) (*jobLeaf, error)            { return nil, nil }
func leafContext(ctx context.Context, _ *jobLeaf) context.Context { return ctx }
func placeCommand(*exec.Cmd, *jobLeaf) error                      { return nil }
func (*jobLeaf) close() error                                     { return nil }
