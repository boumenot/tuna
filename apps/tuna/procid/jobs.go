package procid

import (
	"context"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

const JobHandleMetadata = "tuna-windows-job-handle"

// JobContainment supplements, never replaces, tracked-process exit proof.
type JobContainment interface {
	Adopt(context.Context, string, *pb.RunnerIncarnation, *pb.ProcessIdentity, uint64) error
	Empty(context.Context, *pb.Job) (bool, error)
	Terminate(context.Context, *pb.Job) error
	Forget(string) error
	Close() error
}
