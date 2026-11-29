package scheduler

import (
	"context"
	"fmt"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"github.com/boumenot/tuna/apps/tuna/storage"
	"google.golang.org/grpc/metadata"
	"google.golang.org/protobuf/proto"
)

// AdoptContainment verifies immutable grant ownership before interpreting
// any process-local containment value sent over the runner connection.
// The value is optional until the job has a root process and required
// afterwards. A durable reference returned by the platform is recorded with
// the reservation before the caller acknowledges the request.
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
	if job.Process != nil && !proto.Equal(job.Process, root) {
		return storage.ErrIdentity
	}
	md, _ := metadata.FromIncomingContext(ctx)
	values := md.Get(procid.ContainmentMetadata)
	switch {
	case len(values) == 0 && root == nil:
		return nil
	case len(values) != 1:
		return fmt.Errorf("exactly one %s value is required", procid.ContainmentMetadata)
	}
	ref, err := s.containment.Adopt(ctx, id, runner, root, values[0])
	if err != nil || ref == "" {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return err
	}
	_, err = s.write(ctx, func(tx *storage.Tx) error {
		return tx.RecordContainment(id, job.Grant.GrantId, runner, ref)
	})
	return err
}
