package broker

import (
	"context"
	"fmt"
	"io"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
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
