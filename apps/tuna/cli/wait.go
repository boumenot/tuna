package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"regexp"
	"runtime"
	"sync/atomic"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

var waitUUID = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)

func waitConnection() grpc.DialOption {
	// gRPC can redial between successful reads, silently crossing a broker restart.
	var dialed atomic.Bool
	return grpc.WithContextDialer(func(ctx context.Context, address string) (net.Conn, error) {
		if !dialed.CompareAndSwap(false, true) {
			return nil, errors.New("wait does not reconnect to the broker")
		}
		return new(net.Dialer).DialContext(ctx, "tcp", address)
	})
}

func waitError(ctx context.Context, id string, rpcCode codes.Code, err error) (int, error) {
	ctxErr := ctx.Err()
	if ctxErr == nil && rpcCode == codes.DeadlineExceeded {
		if deadline, ok := ctx.Deadline(); ok && time.Until(deadline) <= 0 {
			ctxErr = context.DeadlineExceeded
		}
	}
	switch ctxErr {
	case context.DeadlineExceeded:
		return 75, fmt.Errorf("wait for job %s timed out", id)
	case context.Canceled:
		return 130, fmt.Errorf("wait for job %s interrupted", id)
	default:
		return 69, err
	}
}

func waitForJob(ctx context.Context, client pb.ControlServiceClient, id string) (int, error) {
	req := &pb.GetJobRequest{JobId: id}
	for {
		job, err := client.GetJob(ctx, req)
		if err != nil {
			switch code := status.Code(err); code {
			case codes.NotFound:
				return 66, fmt.Errorf("job %s not found: %w", id, describeError(err))
			case codes.Unavailable, codes.DeadlineExceeded, codes.Canceled:
				return waitError(ctx, id, code, fmt.Errorf("cannot read job %s: %w", id, describeError(err)))
			default:
				return 70, fmt.Errorf("cannot read job %s: %w", id, describeError(err))
			}
		}
		if job.GetJobId() != id || job.State < pb.JobState_JOB_STATE_QUEUED || job.State > pb.JobState_JOB_STATE_FINISHED {
			return 70, fmt.Errorf("broker returned invalid state for job %s", id)
		}
		if job.State == pb.JobState_JOB_STATE_FINISHED {
			return waitedOutcome(job)
		}
		select {
		case <-ctx.Done():
			return waitError(ctx, id, codes.OK, ctx.Err())
		case <-time.After(time.Second):
		}
	}
}

func waitedOutcome(job *pb.Job) (int, error) {
	o := job.GetOutcome()
	switch o.GetKind() {
	case pb.OutcomeKind_OUTCOME_KIND_EXITED:
		if o.ExitCode != nil && o.SignalNumber == nil && o.SignalName == nil && nativeWaitExitCode(*o.ExitCode) {
			return int(*o.ExitCode), nil
		}
	case pb.OutcomeKind_OUTCOME_KIND_SIGNALED:
		if n := o.GetSignalNumber(); o.ExitCode == nil && n > 0 && n < 128 {
			return 128 + int(n), nil
		}
	case pb.OutcomeKind_OUTCOME_KIND_CANCELLED_BEFORE_START:
		return 130, fmt.Errorf("job %s was cancelled before it started", job.JobId)
	case pb.OutcomeKind_OUTCOME_KIND_REMOVED_DISCONNECTED:
		return 70, fmt.Errorf("job %s was removed after its runner disconnected", job.JobId)
	case pb.OutcomeKind_OUTCOME_KIND_LAUNCH_FAILED:
		if o.GetDetail() != "" {
			return 70, fmt.Errorf("job %s failed to launch: %s", job.JobId, o.GetDetail())
		}
		return 70, fmt.Errorf("job %s failed to launch", job.JobId)
	}
	return 70, fmt.Errorf("job %s finished with an unknown or invalid outcome", job.JobId)
}

func nativeWaitExitCode(code int64) bool {
	if runtime.GOOS == "windows" {
		return code >= -2147483648 && code <= 4294967295
	}
	return code >= 0 && code <= 255
}
