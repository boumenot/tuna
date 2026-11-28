package scheduler

import (
	"context"
	"fmt"
	"strconv"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"github.com/boumenot/tuna/apps/tuna/storage"
	"google.golang.org/grpc/metadata"
	"google.golang.org/protobuf/proto"
)

// AdoptContainment verifies immutable grant ownership before interpreting
// any process-local handle sent over the runner connection.
func (s *Scheduler) AdoptContainment(ctx context.Context, id, grant string, runner *pb.RunnerIncarnation, root *pb.ProcessIdentity) error {
	if s.containment == nil {
		return nil
	}
	job, err := s.Job(ctx, id)
	if err != nil {
		return err
	}
	if job.Grant == nil {
		return nil
	}
	if (grant != "" && job.Grant.GrantId != grant) || !proto.Equal(job.Grant.Runner, runner) {
		return storage.ErrIdentity
	}
	if job.State == pb.JobState_JOB_STATE_FINISHED {
		return nil
	}
	if root == nil {
		root = job.Process
	}
	if root == nil {
		return nil
	}
	if job.Process != nil && !proto.Equal(job.Process, root) {
		return storage.ErrIdentity
	}
	md, _ := metadata.FromIncomingContext(ctx)
	values := md.Get(procid.JobHandleMetadata)
	if len(values) != 1 {
		return fmt.Errorf("exactly one Windows job handle is required")
	}
	handle, err := strconv.ParseUint(values[0], 10, 64)
	if err != nil || handle == 0 {
		return fmt.Errorf("invalid Windows job handle %q", values[0])
	}
	return s.containment.Adopt(ctx, id, runner, root, handle)
}
