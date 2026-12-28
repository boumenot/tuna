package runner

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestAttemptCommandHelper(t *testing.T) {
	switch os.Getenv("TUNA_ATTEMPT_HELPER") {
	case "success":
		os.Exit(0)
	case "wait":
		time.Sleep(time.Minute)
		os.Exit(0)
	}
}

func attemptTestCommand(mode string) *exec.Cmd {
	cmd := exec.Command(os.Args[0], "-test.run=^TestAttemptCommandHelper$")
	cmd.Env = append(os.Environ(), "TUNA_ATTEMPT_HELPER="+mode)
	return cmd
}

type blockedCancelAck struct {
	pb.RunnerServiceClient
	entered  chan struct{}
	finished chan struct{}
}

func (c *blockedCancelAck) AcknowledgeCancel(ctx context.Context, _ *pb.AcknowledgeCancelRequest, _ ...grpc.CallOption) (*pb.Job, error) {
	close(c.entered)
	<-ctx.Done()
	return nil, ctx.Err()
}

func (c *blockedCancelAck) ReportFinished(context.Context, *pb.ReportFinishedRequest, ...grpc.CallOption) (*pb.Job, error) {
	close(c.finished)
	return &pb.Job{}, nil
}

type blockedSeal struct {
	pb.RunnerServiceClient
	entered chan struct{}
}

func (c *blockedSeal) SealLaunch(ctx context.Context, _ *pb.SealLaunchRequest, _ ...grpc.CallOption) (*pb.Job, error) {
	close(c.entered)
	<-ctx.Done()
	return nil, ctx.Err()
}

func (*blockedSeal) ReportStarted(context.Context, *pb.ReportStartedRequest, ...grpc.CallOption) (*pb.Job, error) {
	return &pb.Job{}, nil
}

func (*blockedSeal) AcknowledgeCancel(context.Context, *pb.AcknowledgeCancelRequest, ...grpc.CallOption) (*pb.Job, error) {
	return &pb.Job{}, nil
}

type delayedClaimClient struct {
	pb.RunnerServiceClient
	entered  chan struct{}
	release  chan struct{}
	sealed   chan bool
	failed   chan bool
	ack      chan struct{}
	ackErr   error
	attempts atomic.Int32
}

func (c *delayedClaimClient) ClaimLaunch(_ context.Context, req *pb.ClaimLaunchRequest, _ ...grpc.CallOption) (*pb.ClaimLaunchResponse, error) {
	if c.attempts.Add(1) == 1 {
		close(c.entered)
	}
	<-c.release
	return &pb.ClaimLaunchResponse{Grant: &pb.Grant{GrantId: req.GrantId}}, nil
}

func (c *delayedClaimClient) SealLaunch(_ context.Context, req *pb.SealLaunchRequest, _ ...grpc.CallOption) (*pb.Job, error) {
	c.sealed <- req.GetNoCommandSpawned()
	return &pb.Job{}, nil
}

func (c *delayedClaimClient) ReportLaunchFailed(_ context.Context, req *pb.ReportLaunchFailedRequest, _ ...grpc.CallOption) (*pb.Job, error) {
	c.failed <- req.GetCancelled()
	return &pb.Job{}, nil
}

func (c *delayedClaimClient) AcknowledgeCancel(context.Context, *pb.AcknowledgeCancelRequest, ...grpc.CallOption) (*pb.Job, error) {
	close(c.ack)
	if c.ackErr != nil {
		return nil, c.ackErr
	}
	return &pb.Job{}, nil
}

type blockedNoLaunchSeal struct {
	pb.RunnerServiceClient
	entered chan struct{}
	ack     chan struct{}
}

type blockedFinish struct {
	pb.RunnerServiceClient
	events  chan *pb.JobEvent
	entered chan struct{}
	release chan struct{}
	ack     chan struct{}
	stopped chan struct{}
	reply   *pb.Job
	request *pb.ReportFinishedRequest
}

type testJobStream struct {
	grpc.ServerStreamingClient[pb.JobEvent]
	ctx     context.Context
	events  <-chan *pb.JobEvent
	stopped chan struct{}
}

func (s *testJobStream) Recv() (*pb.JobEvent, error) {
	select {
	case event := <-s.events:
		return event, nil
	case <-s.ctx.Done():
		if s.stopped != nil {
			close(s.stopped)
		}
		return nil, s.ctx.Err()
	}
}

func (c *blockedFinish) WatchJob(ctx context.Context, _ *pb.WatchJobRequest, _ ...grpc.CallOption) (grpc.ServerStreamingClient[pb.JobEvent], error) {
	return &testJobStream{ctx: ctx, events: c.events, stopped: c.stopped}, nil
}

func (c *blockedFinish) ReportFinished(ctx context.Context, req *pb.ReportFinishedRequest, _ ...grpc.CallOption) (*pb.Job, error) {
	c.request = req
	close(c.entered)
	select {
	case <-c.release:
		return c.reply, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func (c *blockedFinish) AcknowledgeCancel(context.Context, *pb.AcknowledgeCancelRequest, ...grpc.CallOption) (*pb.Job, error) {
	close(c.ack)
	return &pb.Job{}, nil
}

func (c *blockedNoLaunchSeal) SealLaunch(ctx context.Context, _ *pb.SealLaunchRequest, _ ...grpc.CallOption) (*pb.Job, error) {
	close(c.entered)
	<-ctx.Done()
	return nil, ctx.Err()
}

func (c *blockedNoLaunchSeal) ReportLaunchFailed(context.Context, *pb.ReportLaunchFailedRequest, ...grpc.CallOption) (*pb.Job, error) {
	return &pb.Job{}, nil
}

func (c *blockedNoLaunchSeal) AcknowledgeCancel(context.Context, *pb.AcknowledgeCancelRequest, ...grpc.CallOption) (*pb.Job, error) {
	close(c.ack)
	return &pb.Job{}, nil
}

func TestCancelFencesLateClaimResponse(t *testing.T) {
	client := &delayedClaimClient{
		entered: make(chan struct{}), release: make(chan struct{}), sealed: make(chan bool, 1),
		failed: make(chan bool, 1), ack: make(chan struct{}),
	}
	a := &attempt{
		r: &runner{
			client: client, o: Options{ReconnectWindow: time.Second}, inc: &pb.RunnerIncarnation{},
			logf: func(string, ...any) {}, interrupt: context.Background(),
		},
		jobID: "job", grant: &pb.Grant{GrantId: "grant"},
	}
	a.launch()
	claims := a.claims
	var releaseOnce sync.Once
	release := func() { releaseOnce.Do(func() { close(client.release) }) }
	t.Cleanup(release)
	select {
	case <-client.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("claim did not start")
	}
	a.launch()
	if a.claims != claims {
		t.Fatal("duplicate grant replaced the pending claim")
	}
	result, done := a.cancel(context.Background())
	if !done || result.code != ExitCancelled || !a.fenced {
		t.Fatalf("cancel did not fence the launch: %+v", result)
	}
	if !<-client.sealed || !<-client.failed {
		t.Fatal("cancel did not report no spawn")
	}
	a.waitReports(context.Background())
	if client.attempts.Load() != 1 {
		t.Fatalf("duplicate grant started %d claim calls", client.attempts.Load())
	}
	release()
	select {
	case claim := <-claims:
		if _, done := a.claimCompleted(context.Background(), claim); done || a.cmd != nil {
			t.Fatal("a late claim response launched a command")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("late claim response was not delivered")
	}
}

func TestCancelAcknowledgesWhileNoLaunchSealStalls(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	client := &blockedNoLaunchSeal{entered: make(chan struct{}), ack: make(chan struct{})}
	a := &attempt{
		r: &runner{
			client: client, o: Options{ReconnectWindow: time.Minute}, inc: &pb.RunnerIncarnation{},
			logf: func(string, ...any) {},
		},
		jobID: "job", grant: &pb.Grant{GrantId: "grant"}, claims: make(chan claimResult, 1),
	}
	done := make(chan struct{})
	go func() {
		a.cancel(ctx)
		close(done)
	}()
	defer func() {
		cancel()
		<-done
		a.waitReports(context.Background())
	}()
	select {
	case <-client.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("no-launch seal did not begin")
	}
	select {
	case <-client.ack:
	case <-time.After(2 * time.Second):
		t.Fatal("cancellation acknowledgment waited for the seal")
	}
}

func TestCancelAcknowledgesAfterChildExit(t *testing.T) {
	client := &delayedClaimClient{ack: make(chan struct{})}
	a := &attempt{
		r: &runner{
			client: client, o: Options{ReconnectWindow: time.Second}, inc: &pb.RunnerIncarnation{},
			logf: func(string, ...any) {},
		},
		jobID: "job", grant: &pb.Grant{GrantId: "grant"}, claimed: true, fenced: true, ran: true,
	}
	a.cancel(context.Background())
	a.waitReports(context.Background())
	select {
	case <-client.ack:
	default:
		t.Fatal("cancellation after child exit was not acknowledged")
	}
}

func TestCancelAcknowledgesWhileFinishReportIsBlocked(t *testing.T) {
	for _, scenario := range []struct {
		name       string
		withSignal bool
		fromReply  bool
	}{
		{name: "event while finish is blocked"},
		{name: "event after signal", withSignal: true},
		{name: "cancellation in finish reply", fromReply: true},
	} {
		t.Run(scenario.name, func(t *testing.T) {
			cmd := attemptTestCommand("success")
			if err := cmd.Run(); err != nil {
				t.Fatal(err)
			}
			client := &blockedFinish{
				events: make(chan *pb.JobEvent, 1), entered: make(chan struct{}),
				release: make(chan struct{}), ack: make(chan struct{}),
				reply: &pb.Job{},
			}
			if scenario.fromReply {
				at := int64(1)
				client.reply.CancelRequestedAt = contract.Timestamp(at)
			}
			interrupt, stopInterrupt := context.WithCancel(context.Background())
			defer stopInterrupt()
			a := &attempt{
				r: &runner{
					client: client, o: Options{ReconnectWindow: time.Minute},
					inc: &pb.RunnerIncarnation{}, logf: func(string, ...any) {},
					interrupt: interrupt,
				},
				jobID: "job", grant: &pb.Grant{GrantId: "grant"}, claimed: true, fenced: true,
				running: true, cmd: cmd, proc: &pb.ProcessIdentity{Pid: int64(cmd.Process.Pid), StartTime: contract.Timestamp(1)},
				exited: make(chan childExit, 1), heartbeat: defaultHeartbeat,
			}
			done := make(chan result, 1)
			var once sync.Once
			release := func() { once.Do(func() { close(client.release) }) }
			waited := false
			defer func() {
				release()
				if !waited {
					select {
					case <-done:
					case <-time.After(5 * time.Second):
						t.Error("runner did not finish after the report was released")
					}
				}
			}()
			go func() { done <- a.loop(context.Background()) }()
			a.exited <- childExit{state: cmd.ProcessState}
			select {
			case <-client.entered:
			case <-time.After(2 * time.Second):
				t.Fatal("finish report did not begin")
			}
			if scenario.withSignal {
				a.r.mu.Lock()
				a.r.signal, a.r.anySignal = syscall.SIGTERM, true
				a.r.mu.Unlock()
				stopInterrupt()
			}
			if scenario.fromReply {
				release()
			} else {
				client.events <- &pb.JobEvent{Event: &pb.JobEvent_CancelRequested{CancelRequested: &pb.CancelRequested{}}}
			}
			select {
			case <-client.ack:
			case <-time.After(time.Second):
				t.Fatal("cancellation was not acknowledged")
			}
			release()
			select {
			case result := <-done:
				waited = true
				if result.code != 0 || result.retryable {
					t.Fatalf("finished command result = %+v", result)
				}
			case <-time.After(5 * time.Second):
				t.Fatal("runner did not finish after the report was released")
			}
		})
	}
}

// TestSignalWhileFinishReportPendingBoundsDelivery covers a runner signal
// arriving after the command exited on its own, while its finish report is
// already in flight (#117).
func TestSignalWhileFinishReportPendingBoundsDelivery(t *testing.T) {
	for _, replies := range []bool{false, true} {
		name := "broker unresponsive"
		if replies {
			name = "broker replies within grace"
		}
		t.Run(name, func(t *testing.T) {
			cmd := attemptTestCommand("success")
			if err := cmd.Run(); err != nil {
				t.Fatal(err)
			}
			client := &blockedFinish{
				events: make(chan *pb.JobEvent), entered: make(chan struct{}),
				release: make(chan struct{}), reply: &pb.Job{},
			}
			var releaseOnce sync.Once
			release := func() { releaseOnce.Do(func() { close(client.release) }) }
			defer release()
			var logMu sync.Mutex
			var logs strings.Builder
			signals := make(chan os.Signal, 1)
			r := &runner{
				client: client, o: Options{ReconnectWindow: 10 * time.Second, Signals: signals},
				inc: &pb.RunnerIncarnation{},
				logf: func(format string, args ...any) {
					logMu.Lock()
					defer logMu.Unlock()
					fmt.Fprintf(&logs, format+"\n", args...)
				},
			}
			r.interrupt, r.stopInterrupt = context.WithCancel(context.Background())
			defer r.stopInterrupt()
			r.routeSignals()
			a := &attempt{
				r: r, jobID: "job", grant: &pb.Grant{GrantId: "grant"}, claimed: true, fenced: true,
				running: true, cmd: cmd, proc: &pb.ProcessIdentity{Pid: int64(cmd.Process.Pid), StartTime: contract.Timestamp(1)},
				exited: make(chan childExit, 1), heartbeat: defaultHeartbeat,
			}
			done := make(chan result, 1)
			go func() { done <- a.loop(context.Background()) }()
			a.exited <- childExit{state: cmd.ProcessState}
			select {
			case <-client.entered:
			case <-time.After(2 * time.Second):
				t.Fatal("finish report did not begin")
			}
			if outcome := client.request.GetOutcome(); outcome == nil ||
				outcome.GetKind() != pb.OutcomeKind_OUTCOME_KIND_EXITED ||
				outcome.ExitCode == nil || outcome.GetExitCode() != 0 {
				t.Fatalf("reported outcome = %v, want exit code 0", outcome)
			}
			select {
			case got := <-done:
				t.Fatalf("runner returned %+v before its finish report or a signal", got)
			case <-time.After(200 * time.Millisecond):
			}
			signals <- syscall.SIGTERM
			if replies {
				time.Sleep(250 * time.Millisecond)
				release()
			}
			select {
			case got := <-done:
				if got.code != 0 || got.retryable {
					t.Fatalf("result = %+v", got)
				}
			case <-time.After(3 * time.Second):
				release()
				<-done
				t.Fatal("a runner signal did not bound the pending finish report")
			}
			logMu.Lock()
			defer logMu.Unlock()
			if dropped := strings.Contains(logs.String(), "finish report for job job not delivered"); dropped == replies {
				t.Fatalf("undelivered finish report logged = %v; log:\n%s", dropped, logs.String())
			}
		})
	}
}

func TestFinishedEventBeforeFinishReplyKeepsRetryEvidence(t *testing.T) {
	for _, cancelled := range []bool{false, true} {
		a := &attempt{
			r: &runner{logf: func(string, ...any) {}}, jobID: "job", ran: true,
			code: 7, finishPending: true, retryEligible: true,
		}
		code := int64(7)
		job := &pb.Job{State: pb.JobState_JOB_STATE_FINISHED, Outcome: &pb.Outcome{
			Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: &code,
		}}
		if cancelled {
			at := int64(1)
			job.CancelRequestedAt = contract.Timestamp(at)
		}
		if _, done := a.finished(job); done {
			t.Fatal("finished event ended the attempt before the report reply")
		}
		result, done := a.finishReported(nil)
		if !done || result.code != 7 || result.retryable == cancelled {
			t.Fatalf("cancelled=%v: finished result = %+v, done=%v", cancelled, result, done)
		}
	}
}

func TestWaitReportsAcknowledgesCancellationAfterChildExit(t *testing.T) {
	client := &delayedClaimClient{ack: make(chan struct{})}
	at := int64(1)
	a := &attempt{
		r: &runner{
			client: client, o: Options{ReconnectWindow: time.Second}, inc: &pb.RunnerIncarnation{},
			logf: func(string, ...any) {},
		},
		jobID: "job", grant: &pb.Grant{GrantId: "grant"}, claimed: true, fenced: true, ran: true,
		reports: make(chan reportResult, 2), pending: 2,
	}
	a.reports <- reportResult{name: "start", job: &pb.Job{CancelRequestedAt: contract.Timestamp(at)}}
	a.reports <- reportResult{name: "seal", job: &pb.Job{CancelRequestedAt: contract.Timestamp(at)}}
	a.waitReports(context.Background())
	select {
	case <-client.ack:
	default:
		t.Fatal("cancellation in a pending lifecycle reply was ignored")
	}
}

func TestWaitReportsLogsFailedCancellationAcknowledgment(t *testing.T) {
	client := &delayedClaimClient{ack: make(chan struct{}), ackErr: status.Error(codes.PermissionDenied, "denied")}
	var logs strings.Builder
	at := int64(1)
	a := &attempt{
		r: &runner{
			client: client, o: Options{ReconnectWindow: time.Second}, inc: &pb.RunnerIncarnation{},
			logf: func(format string, args ...any) { fmt.Fprintf(&logs, format, args...) },
		},
		jobID: "job", grant: &pb.Grant{GrantId: "grant"}, claimed: true, fenced: true, ran: true,
		reports: make(chan reportResult, 1), pending: 1,
	}
	a.reports <- reportResult{name: "start", job: &pb.Job{CancelRequestedAt: contract.Timestamp(at)}}
	a.waitReports(context.Background())
	if !strings.Contains(logs.String(), "cancellation acknowledgment report for job job not delivered:") ||
		!strings.Contains(logs.String(), "denied") {
		t.Fatalf("failed acknowledgment was not reported: %q", logs.String())
	}
}

func TestLoopDrainsCancellationReplyBeforeReturning(t *testing.T) {
	client := &blockedFinish{
		events: make(chan *pb.JobEvent), stopped: make(chan struct{}), ack: make(chan struct{}),
	}
	a := &attempt{
		r: &runner{
			client: client, o: Options{ReconnectWindow: time.Second}, inc: &pb.RunnerIncarnation{},
			logf: func(string, ...any) {}, interrupt: context.Background(),
		},
		jobID: "job", grant: &pb.Grant{GrantId: "grant"}, claimed: true, fenced: true,
		ran: true, code: 7, finishPending: true, heartbeat: defaultHeartbeat,
	}
	release := make(chan struct{})
	var releaseOnce sync.Once
	releaseReport := func() { releaseOnce.Do(func() { close(release) }) }
	a.report("start", func() (*pb.Job, error) {
		<-release
		at := int64(1)
		return &pb.Job{CancelRequestedAt: contract.Timestamp(at)}, nil
	})
	a.report("finish", func() (*pb.Job, error) { return &pb.Job{}, nil })
	done := make(chan result, 1)
	go func() { done <- a.loop(context.Background()) }()
	waited := false
	defer func() {
		releaseReport()
		if !waited {
			select {
			case <-done:
			case <-time.After(2 * time.Second):
				t.Error("runner did not exit after releasing the report")
			}
		}
	}()

	select {
	case <-client.stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("runner did not begin draining the remaining report")
	}
	releaseReport()
	select {
	case got := <-done:
		waited = true
		if got.code != 7 || got.retryable || a.pending != 0 {
			t.Fatalf("drained result = %+v, pending reports = %d", got, a.pending)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("runner did not finish draining reports")
	}
	select {
	case <-client.ack:
	default:
		t.Fatal("cancellation in the drained report was ignored")
	}
}

func TestCancelStopsChildWhileAcknowledgmentIsBlocked(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	client := &blockedCancelAck{entered: make(chan struct{}), finished: make(chan struct{})}
	cmd := attemptTestCommand("wait")
	start := time.Now()
	if err := startCommand(cmd); err != nil {
		t.Fatal(err)
	}
	defer closeCommand(cmd)
	identity, err := commandIdentity(cmd)
	if err != nil {
		t.Fatal(err)
	}
	if err := resumeCommand(cmd, nil); err != nil {
		t.Fatal(err)
	}

	exited := make(chan childExit, 1)
	done := make(chan struct{})
	a := &attempt{
		r: &runner{
			client:          client,
			o:               Options{ReconnectWindow: time.Minute},
			inc:             &pb.RunnerIncarnation{},
			logf:            func(string, ...any) {},
			child:           cmd.Process,
			childSignalable: true,
			interrupt:       context.Background(),
		},
		jobID:   "job",
		grant:   &pb.Grant{GrantId: "grant"},
		running: true,
		cmd:     cmd,
		proc:    identity,
	}
	go func() {
		exited <- waitForCommand(cmd, start, func() { a.r.disarmChild(cmd.Process) }, a.r.logf)
	}()
	go func() {
		a.cancel(ctx)
		close(done)
	}()
	defer func() {
		cancel()
		select {
		case <-exited:
		default:
			_ = a.r.killChild(cmd.Process)
			<-exited
		}
		<-done
		a.waitReports(context.Background())
	}()
	select {
	case <-client.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("cancellation did not attempt acknowledgment")
	}
	select {
	case exit := <-exited:
		exited <- exit
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Fatal("cancellation blocked the runner loop on acknowledgment")
		}
		if _, done := a.childExited(exit); done {
			t.Fatal("finished command completed before its report")
		}
		select {
		case <-client.finished:
		case <-time.After(2 * time.Second):
			t.Fatal("finish report waited for cancellation acknowledgment")
		}
		select {
		case report := <-a.reports:
			a.finishReport(report)
			if _, done := a.finishReported(report.err); !done {
				t.Fatal("finished command did not complete after its report")
			}
		case <-time.After(2 * time.Second):
			t.Fatal("finish report did not complete")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("child still running while cancellation acknowledgment is blocked")
	}
}

func TestSpawnDoesNotBlockCancellationWhileSealReportStalls(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	client := &blockedSeal{entered: make(chan struct{})}
	a := &attempt{
		r: &runner{
			client: client,
			o: Options{Command: []string{os.Args[0], "-test.run=^TestAttemptCommandHelper$"},
				Env: append(os.Environ(), "TUNA_ATTEMPT_HELPER=wait"), ReconnectWindow: time.Minute},
			inc:  &pb.RunnerIncarnation{},
			logf: func(string, ...any) {},
		},
		jobID:   "job",
		grant:   &pb.Grant{GrantId: "grant"},
		exited:  make(chan childExit, 1),
		claimed: true,
	}
	done := make(chan struct{})
	go func() {
		a.spawn(ctx)
		close(done)
	}()
	defer func() {
		cancel()
		<-done
		select {
		case <-a.exited:
		default:
			_ = a.r.killChild(a.cmd.Process)
			<-a.exited
		}
		a.waitReports(context.Background())
	}()
	select {
	case <-client.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("seal report did not begin")
	}
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("spawn blocked the cancellation loop on the seal report")
	}
	a.cancel(ctx)
	select {
	case state := <-a.exited:
		a.exited <- state
	case <-time.After(2 * time.Second):
		t.Fatal("command did not exit after cancellation")
	}
}

// droppingBroker serves one stream that ends after its events, then is
// unreachable.
type droppingBroker struct {
	pb.RunnerServiceClient
	pb.ControlServiceClient
	mu      sync.Mutex
	first   []*pb.JobEvent
	watches int
	health  *pb.Health
}

type finiteJobStream struct {
	grpc.ServerStreamingClient[pb.JobEvent]
	events []*pb.JobEvent
}

func (s *finiteJobStream) Recv() (*pb.JobEvent, error) {
	if len(s.events) == 0 {
		return nil, io.EOF
	}
	event := s.events[0]
	s.events = s.events[1:]
	return event, nil
}

func (b *droppingBroker) WatchJob(context.Context, *pb.WatchJobRequest, ...grpc.CallOption) (grpc.ServerStreamingClient[pb.JobEvent], error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.watches++
	if b.watches == 1 {
		return &finiteJobStream{events: b.first}, nil
	}
	return nil, status.Error(codes.Unavailable, "connection refused")
}

func (b *droppingBroker) GetHealth(context.Context, *pb.GetHealthRequest, ...grpc.CallOption) (*pb.Health, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.watches > 0 {
		return nil, status.Error(codes.Unavailable, "connection refused")
	}
	return b.health, nil
}

func TestQueuedJobWaitsLongerOnlyAfterMaintenanceNotice(t *testing.T) {
	position := uint32(0)
	queued := &pb.JobEvent{Event: &pb.JobEvent_Snapshot{Snapshot: &pb.Job{JobId: "job",
		State: pb.JobState_JOB_STATE_QUEUED, QueuePosition: &position}}}
	health := &pb.Health{ServiceIdentity: contract.ServiceIdentity, Live: true, Ready: true,
		ProtocolVersion: contract.ProtocolVersion, MinProtocolVersion: contract.ProtocolVersion}
	run := func(events ...*pb.JobEvent) (result, time.Duration) {
		broker := &droppingBroker{first: events, health: health}
		a := &attempt{
			r: &runner{client: broker, control: broker, inc: &pb.RunnerIncarnation{}, logf: func(string, ...any) {},
				interrupt: context.Background(),
				o:         Options{ReconnectWindow: 200 * time.Millisecond, MaintenanceReconnectWindow: 1500 * time.Millisecond}},
			jobID: "job", exited: make(chan childExit, 1), heartbeat: defaultHeartbeat,
		}
		start := time.Now()
		res := a.loop(context.Background())
		return res, time.Since(start)
	}
	got, short := run(queued)
	if got.code != ExitUnavailable || short > time.Second {
		t.Fatalf("without a notice: %+v after %v", got, short)
	}
	for _, kind := range []pb.BrokerNoticeKind{pb.BrokerNoticeKind_BROKER_NOTICE_KIND_MAINTENANCE, pb.BrokerNoticeKind_BROKER_NOTICE_KIND_SHUTDOWN} {
		got, long := run(queued, &pb.JobEvent{Event: &pb.JobEvent_Notice{Notice: &pb.BrokerNotice{Kind: kind}}})
		if got.code != ExitUnavailable || long < 1500*time.Millisecond {
			t.Fatalf("after %v notice: %+v after %v", kind, got, long)
		}
	}
}

func TestReconnectRefusesIncompatibleBroker(t *testing.T) {
	incompatible := &pb.Health{ServiceIdentity: contract.ServiceIdentity, Live: true, Ready: true,
		ProtocolVersion: contract.ProtocolVersion + 2, MinProtocolVersion: contract.ProtocolVersion + 1}
	broker := &droppingBroker{health: incompatible}
	a := &attempt{
		r: &runner{client: broker, control: broker, inc: &pb.RunnerIncarnation{}, logf: func(string, ...any) {},
			interrupt: context.Background(), o: Options{ReconnectWindow: time.Minute}},
		jobID: "job", exited: make(chan childExit, 1), heartbeat: defaultHeartbeat,
	}
	done := make(chan result, 1)
	go func() { done <- a.loop(context.Background()) }()
	select {
	case got := <-done:
		if got.code != ExitSoftware {
			t.Fatalf("incompatible broker: %+v", got)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("runner kept retrying an incompatible broker")
	}
}

type abandonRecorder struct {
	pb.RunnerServiceClient
	pb.ControlServiceClient
	cancelErr error
	claimErr  error
	calls     []string
	reason    string
	cancelled bool
	detail    string
}

func (c *abandonRecorder) CancelJob(_ context.Context, req *pb.CancelJobRequest, _ ...grpc.CallOption) (*pb.Job, error) {
	c.calls = append(c.calls, "cancel")
	c.reason = req.GetReason()
	return &pb.Job{}, c.cancelErr
}

func (c *abandonRecorder) ClaimLaunch(context.Context, *pb.ClaimLaunchRequest, ...grpc.CallOption) (*pb.ClaimLaunchResponse, error) {
	c.calls = append(c.calls, "claim")
	if c.claimErr != nil {
		return nil, c.claimErr
	}
	return &pb.ClaimLaunchResponse{}, nil
}

func (c *abandonRecorder) AcknowledgeCancel(context.Context, *pb.AcknowledgeCancelRequest, ...grpc.CallOption) (*pb.Job, error) {
	c.calls = append(c.calls, "ack")
	return &pb.Job{}, nil
}

func (c *abandonRecorder) SealLaunch(context.Context, *pb.SealLaunchRequest, ...grpc.CallOption) (*pb.Job, error) {
	c.calls = append(c.calls, "seal")
	return &pb.Job{}, nil
}

func (c *abandonRecorder) ReportLaunchFailed(_ context.Context, req *pb.ReportLaunchFailedRequest, _ ...grpc.CallOption) (*pb.Job, error) {
	c.calls = append(c.calls, "failed")
	c.cancelled, c.detail = req.GetCancelled(), req.GetError()
	return &pb.Job{}, nil
}

// An interrupted runner cancels its job with the signal as the reason; a
// grant it may have claimed is fenced as cancelled before launch, and only a
// refused cancellation falls back to a launch failure.
func TestAbandonCancelsWithSignal(t *testing.T) {
	refused := status.Error(codes.Unavailable, "down")
	fenced := status.Error(codes.FailedPrecondition, "grant fenced")
	for _, tc := range []struct {
		name      string
		grant     bool
		cancelErr error
		claimErr  error
		calls     string
		cancelled bool
	}{
		{name: "queued", calls: "cancel"},
		{name: "queued broker down", cancelErr: refused, calls: "cancel"},
		{name: "unclaimed grant closed by cancel", grant: true, claimErr: fenced, calls: "cancel claim"},
		{name: "claimed grant", grant: true, calls: "cancel claim ack seal failed", cancelled: true},
		{name: "claimed grant broker refuses cancel", grant: true, cancelErr: refused, calls: "cancel claim seal failed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := &abandonRecorder{cancelErr: tc.cancelErr, claimErr: tc.claimErr}
			r := &runner{client: c, control: c, logf: func(string, ...any) {}, inc: &pb.RunnerIncarnation{}, signal: syscall.SIGTERM}
			a := &attempt{r: r, jobID: "job"}
			if tc.grant {
				a.grant = &pb.Grant{GrantId: "grant"}
			}
			res := a.abandon(context.Background())
			if res.code != 128+int(syscall.SIGTERM) {
				t.Fatalf("exit %d", res.code)
			}
			if got := strings.Join(c.calls, " "); got != tc.calls {
				t.Fatalf("calls %q, want %q", got, tc.calls)
			}
			if c.reason != "runner interrupted by SIGTERM before launch" {
				t.Fatalf("cancel reason %q", c.reason)
			}
			if c.cancelled != tc.cancelled || strings.Contains(tc.calls, "failed") && c.detail != c.reason {
				t.Fatalf("launch failure cancelled=%v detail=%q", c.cancelled, c.detail)
			}
		})
	}
}
