package broker

import (
	"context"
	"fmt"
	"io"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/genproto/googleapis/rpc/errdetails"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/durationpb"
	"google.golang.org/protobuf/types/known/timestamppb"
)

func TestReportFinishedRejectsInvalidMeasurements(t *testing.T) {
	for _, field := range []string{"elapsed", "root CPU"} {
		for _, invalid := range []*durationpb.Duration{
			contract.MillisecondDuration(-1), {Nanos: 1}, {Seconds: 1, Nanos: -1},
		} {
			request := &pb.ReportFinishedRequest{JobId: "job", GrantId: "grant",
				Runner:  &pb.RunnerIncarnation{IncarnationId: "1b4e28ba-2fa1-41d2-883f-0016d3cca427", Process: &pb.ProcessIdentity{Pid: 1, StartTime: contract.Timestamp(1)}},
				Process: &pb.ProcessIdentity{Pid: 2, StartTime: contract.Timestamp(2)},
				Outcome: &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: proto.Int64(0)}}
			if field == "elapsed" {
				request.Elapsed = invalid
			} else {
				request.RootCpuTime = invalid
			}
			if _, err := (&Runner{}).ReportFinished(context.Background(), request); status.Code(err) != codes.InvalidArgument {
				t.Errorf("invalid %s %v returned %v", field, invalid, err)
			}
		}
	}
}

func TestSubmitRejectsOutOfRangeProcessTimestamp(t *testing.T) {
	req := &pb.SubmitJobRequest{
		IdempotencyKey: "1b4e28ba-2fa1-41d2-883f-0016d3cca427", Command: "job", Weight: 1,
		Runner: &pb.RunnerIncarnation{IncarnationId: "1b4e28ba-2fa1-41d2-883f-0016d3cca427",
			Process: &pb.ProcessIdentity{Pid: 1, StartTime: &timestamppb.Timestamp{Seconds: 9223372036, Nanos: 854775808}}},
	}
	if _, err := (&Runner{}).SubmitJob(context.Background(), req); status.Code(err) != codes.InvalidArgument {
		t.Fatalf("out-of-range process timestamp returned %v", err)
	}
}

type jobStream struct {
	ctx    context.Context
	events chan *pb.JobEvent
}

func (s *jobStream) Send(event *pb.JobEvent) error { s.events <- event; return nil }
func (s *jobStream) Context() context.Context      { return s.ctx }
func (*jobStream) SetHeader(metadata.MD) error     { return nil }
func (*jobStream) SendHeader(metadata.MD) error    { return nil }
func (*jobStream) SetTrailer(metadata.MD)          {}
func (*jobStream) SendMsg(any) error               { return nil }
func (*jobStream) RecvMsg(any) error               { return io.EOF }

func TestJobStreamsAnnounceMaintenanceAndShutdown(t *testing.T) {
	c, s, _, _ := controlServer(t, 100000)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if _, err := s.MarkReady(ctx); err != nil {
		t.Fatal(err)
	}
	r, err := NewRunner(s, c.opts.Hub, RunnerOptions{HeartbeatInterval: time.Hour})
	if err != nil {
		t.Fatal(err)
	}
	runner := &pb.RunnerIncarnation{IncarnationId: "1b4e28ba-2fa1-41d2-883f-0016d3cca427",
		Process: &pb.ProcessIdentity{Pid: 1, StartTime: contract.Timestamp(1)}}
	jobs := 0
	watch := func(weight uint32) (*jobStream, chan error) {
		t.Helper()
		jobs++
		key := fmt.Sprintf("00000000-0000-4000-8000-%012d", jobs)
		submitted, err := r.SubmitJob(ctx, &pb.SubmitJobRequest{IdempotencyKey: key, Command: "job", Weight: weight, Runner: runner})
		if err != nil {
			t.Fatal(err)
		}
		stream := &jobStream{ctx: ctx, events: make(chan *pb.JobEvent, 16)}
		done := make(chan error, 1)
		go func() { done <- r.WatchJob(&pb.WatchJobRequest{JobId: submitted.Job.JobId, Runner: runner}, stream) }()
		if e := <-stream.events; e.GetSnapshot() == nil {
			t.Fatalf("first event %v", e)
		}
		return stream, done
	}
	next := func(stream *jobStream, want func(*pb.JobEvent) bool) {
		t.Helper()
		for {
			select {
			case e := <-stream.events:
				if want(e) {
					return
				}
			case <-ctx.Done():
				t.Fatal("event not received")
			}
		}
	}
	isNotice := func(kind pb.BrokerNoticeKind) func(*pb.JobEvent) bool {
		return func(e *pb.JobEvent) bool { return e.GetNotice().GetKind() == kind }
	}
	// Capacity 2 is fully used, so the second job stays queued.
	watch(2)
	queued, _ := watch(1)
	if _, err := c.BeginMaintenance(ctx, &pb.BeginMaintenanceRequest{}); err != nil {
		t.Fatal(err)
	}
	next(queued, isNotice(pb.BrokerNoticeKind_BROKER_NOTICE_KIND_MAINTENANCE))
	late, done := watch(1)
	if e := <-late.events; !isNotice(pb.BrokerNoticeKind_BROKER_NOTICE_KIND_MAINTENANCE)(e) {
		t.Fatalf("event after snapshot during maintenance: %v", e)
	}
	r.Shutdown(5 * time.Second)
	next(late, isNotice(pb.BrokerNoticeKind_BROKER_NOTICE_KIND_SHUTDOWN))
	if err := <-done; err != nil {
		t.Fatalf("stream after shutdown: %v", err)
	}
}

func contractReason(err error) pb.ErrorReason {
	for _, d := range status.Convert(err).Details() {
		if info, ok := d.(*errdetails.ErrorInfo); ok {
			return pb.ErrorReason(pb.ErrorReason_value[info.Reason])
		}
	}
	return pb.ErrorReason_ERROR_REASON_UNSPECIFIED
}

func expectContractError(t *testing.T, what string, err error, code codes.Code, reason pb.ErrorReason) {
	t.Helper()
	if status.Code(err) != code || contractReason(err) != reason {
		t.Errorf("%s: got %v (%v), want %v %v", what, status.Code(err), err, code, reason)
	}
}

type runnerFixture struct {
	ctx     context.Context
	control *Control
	runner  *Runner
	jobs    int
}

func newRunnerFixture(t *testing.T) *runnerFixture {
	t.Helper()
	c, s, _, _ := controlServer(t, 100000)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	t.Cleanup(cancel)
	if _, err := s.MarkReady(ctx); err != nil {
		t.Fatal(err)
	}
	r, err := NewRunner(s, c.opts.Hub, RunnerOptions{HeartbeatInterval: time.Hour})
	if err != nil {
		t.Fatal(err)
	}
	return &runnerFixture{ctx: ctx, control: c, runner: r}
}

func (f *runnerFixture) submit(t *testing.T, runner *pb.RunnerIncarnation, weight uint32) *pb.Job {
	t.Helper()
	f.jobs++
	key := fmt.Sprintf("00000000-0000-4000-8000-%012d", f.jobs)
	submitted, err := f.runner.SubmitJob(f.ctx, &pb.SubmitJobRequest{IdempotencyKey: key, Command: "job", Weight: weight, Runner: runner})
	if err != nil {
		t.Fatal(err)
	}
	return submitted.Job
}

func (f *runnerFixture) grant(t *testing.T, job *pb.Job, runner *pb.RunnerIncarnation) *pb.Grant {
	t.Helper()
	ctx, cancel := context.WithCancel(f.ctx)
	stream := &jobStream{ctx: ctx, events: make(chan *pb.JobEvent, 16)}
	done := make(chan error, 1)
	go func() {
		done <- f.runner.WatchJob(&pb.WatchJobRequest{JobId: job.JobId, Runner: runner}, stream)
		close(done)
	}()
	t.Cleanup(func() { cancel(); <-done })
	for {
		select {
		case e := <-stream.events:
			if g := e.GetSnapshot().GetGrant(); g != nil {
				return g
			}
			if g := e.GetGranted(); g != nil {
				return g
			}
		case err := <-done:
			t.Fatalf("watch ended before a grant: %v", err)
		case <-f.ctx.Done():
			t.Fatal("job was not granted")
		}
	}
}

func testRunner(id string) *pb.RunnerIncarnation {
	return &pb.RunnerIncarnation{IncarnationId: id, Process: &pb.ProcessIdentity{Pid: 1, StartTime: contract.Timestamp(1)}}
}

func TestRejoinJobValidatesAndReturnsOnlyTheOwnersJob(t *testing.T) {
	f := newRunnerFixture(t)
	owner := testRunner("1b4e28ba-2fa1-41d2-883f-0016d3cca427")
	other := testRunner("2b4e28ba-2fa1-41d2-883f-0016d3cca427")

	_, err := f.runner.RejoinJob(f.ctx, &pb.RejoinJobRequest{Runner: owner})
	expectContractError(t, "missing job", err, codes.InvalidArgument, pb.ErrorReason_INVALID_ARGUMENT_FIELD)
	_, err = f.runner.RejoinJob(f.ctx, &pb.RejoinJobRequest{JobId: "job", Runner: testRunner("not-a-uuid")})
	expectContractError(t, "invalid runner", err, codes.InvalidArgument, pb.ErrorReason_INVALID_ARGUMENT_FIELD)
	_, err = f.runner.RejoinJob(f.ctx, &pb.RejoinJobRequest{JobId: "00000000-0000-4000-8000-999999999999", Runner: owner})
	expectContractError(t, "unknown job", err, codes.NotFound, pb.ErrorReason_JOB_NOT_FOUND)

	granted := f.submit(t, owner, 2)
	f.grant(t, granted, owner)
	queued := f.submit(t, owner, 1)
	if granted, err = f.runner.RejoinJob(f.ctx, &pb.RejoinJobRequest{JobId: granted.JobId, Runner: owner}); err != nil || granted.Grant == nil ||
		queued.State != pb.JobState_JOB_STATE_QUEUED {
		t.Fatalf("setup: granted=%v (%v) queued=%v", granted, err, queued)
	}
	for _, job := range []*pb.Job{granted, queued} {
		got, err := f.runner.RejoinJob(f.ctx, &pb.RejoinJobRequest{JobId: job.JobId, Runner: owner})
		if err != nil || got.JobId != job.JobId || got.State != job.State {
			t.Errorf("owner rejoin of %v job = %v, %v", job.State, got, err)
		}
		_, err = f.runner.RejoinJob(f.ctx, &pb.RejoinJobRequest{JobId: job.JobId, Runner: other})
		expectContractError(t, "other runner rejoining "+job.State.String(), err, codes.FailedPrecondition, pb.ErrorReason_CLAIM_MISMATCH)
	}

	if _, err := f.control.CancelJob(f.ctx, &pb.CancelJobRequest{JobId: queued.JobId}); err != nil {
		t.Fatal(err)
	}
	got, err := f.runner.RejoinJob(f.ctx, &pb.RejoinJobRequest{JobId: queued.JobId, Runner: other})
	if err != nil || got.State != pb.JobState_JOB_STATE_FINISHED {
		t.Fatalf("finished job rejoin = %v, %v", got, err)
	}
}

func TestReportCancelFailedValidatesAndMapsConflicts(t *testing.T) {
	f := newRunnerFixture(t)
	owner := testRunner("1b4e28ba-2fa1-41d2-883f-0016d3cca427")
	other := testRunner("2b4e28ba-2fa1-41d2-883f-0016d3cca427")
	job := f.submit(t, owner, 1)
	grant := f.grant(t, job, owner).GrantId
	report := func(grant string, runner *pb.RunnerIncarnation, detail string) (*pb.Job, error) {
		return f.runner.ReportCancelFailed(f.ctx, &pb.ReportCancelFailedRequest{JobId: job.JobId, GrantId: grant, Runner: runner, Error: detail})
	}

	for name, req := range map[string]*pb.ReportCancelFailedRequest{
		"job":    {GrantId: grant, Runner: owner, Error: "x"},
		"grant":  {JobId: job.JobId, Runner: owner, Error: "x"},
		"runner": {JobId: job.JobId, GrantId: grant, Error: "x"},
		"error":  {JobId: job.JobId, GrantId: grant, Runner: owner},
	} {
		_, err := f.runner.ReportCancelFailed(f.ctx, req)
		expectContractError(t, "missing "+name, err, codes.InvalidArgument, pb.ErrorReason_INVALID_ARGUMENT_FIELD)
	}
	_, err := report(grant, owner, "signal failed")
	expectContractError(t, "unclaimed launch", err, codes.FailedPrecondition, pb.ErrorReason_REPORT_CONFLICT)

	if _, err := f.runner.ClaimLaunch(f.ctx, &pb.ClaimLaunchRequest{JobId: job.JobId, GrantId: grant, Runner: owner}); err != nil {
		t.Fatal(err)
	}
	if _, err := f.control.CancelJob(f.ctx, &pb.CancelJobRequest{JobId: job.JobId}); err != nil {
		t.Fatal(err)
	}
	_, err = report("00000000-0000-4000-8000-999999999999", owner, "signal failed")
	expectContractError(t, "wrong grant", err, codes.FailedPrecondition, pb.ErrorReason_GRANT_MISMATCH)
	_, err = report(grant, other, "signal failed")
	expectContractError(t, "wrong runner", err, codes.FailedPrecondition, pb.ErrorReason_CLAIM_MISMATCH)

	for _, attempt := range []string{"first report", "repeated report"} {
		got, err := report(grant, owner, "signal failed")
		if err != nil || got.GetCancelFailureDetail() != "signal failed" {
			t.Fatalf("%s = %v, %v", attempt, got, err)
		}
	}
	_, err = report(grant, owner, "different detail")
	expectContractError(t, "different detail", err, codes.FailedPrecondition, pb.ErrorReason_REPORT_CONFLICT)
}
