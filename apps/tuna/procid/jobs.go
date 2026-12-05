package procid

import (
	"context"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

// JobContainment supplements, never replaces, tracked-process exit proof.
//
// The runner sends its platform value under ContainmentMetadata. Adopt
// verifies it against the live runner incarnation and, when root is known,
// the job's root process. It returns a durable reference that the scheduler
// records with the reservation before acknowledging the request, or "" when
// nothing outlives the broker's in-memory state. Empty, Terminate and Forget
// receive that recorded reference, so a restarted broker can still inspect
// and stop containment it did not adopt itself. The job carries the runner's
// boot identity needed to interpret durable platform references.
type JobContainment interface {
	Adopt(ctx context.Context, id string, runner *pb.RunnerIncarnation, root *pb.ProcessIdentity, value string) (string, error)
	Empty(ctx context.Context, job *pb.Job, ref string) (bool, error)
	Terminate(ctx context.Context, job *pb.Job, ref string) error
	Forget(job *pb.Job, ref string) error
	Close() error
}
