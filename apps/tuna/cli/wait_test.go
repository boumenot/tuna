package cli

import (
	"bytes"
	"context"
	"net"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/proto"
)

const waitJobID = "12345678-1234-4123-8123-123456789abc"

type waitServer struct {
	compatibilityServer
	get func(context.Context, *pb.GetJobRequest) (*pb.Job, error)
}

func (s waitServer) GetJob(ctx context.Context, req *pb.GetJobRequest) (*pb.Job, error) {
	return s.get(ctx, req)
}

func serveWait(t *testing.T, s waitServer) (*grpc.Server, string) {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	g := grpc.NewServer()
	pb.RegisterControlServiceServer(g, s)
	go g.Serve(listener)
	t.Cleanup(g.Stop)
	return g, strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
}

func checkWait(t *testing.T, want int, diagnostic string, args ...string) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	code, handled := Run(context.Background(), append([]string{"wait"}, args...), &stdout, &stderr, contract.ServiceVersion)
	if !handled || code != want || stdout.Len() != 0 ||
		(diagnostic == "" && stderr.Len() != 0) || !strings.Contains(stderr.String(), diagnostic) {
		t.Fatalf("wait = %d, handled %v; want %d with stderr containing %q; stdout=%q stderr=%q",
			code, handled, want, diagnostic, stdout.String(), stderr.String())
	}
}

func TestWaitReturnsRecordedOutcome(t *testing.T) {
	for _, tt := range []struct {
		name       string
		outcome    *pb.Outcome
		code       int
		diagnostic string
	}{
		{"success", &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: proto.Int64(0)}, 0, ""},
		{"overlapping code", &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: proto.Int64(75)}, 75, ""},
		{"signaled", &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_SIGNALED, SignalNumber: proto.Int32(15)}, 143, ""},
		{"contradictory fields", &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: proto.Int64(0), SignalNumber: proto.Int32(15)}, 70, "invalid outcome"},
		{"signal would wrap to success", &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_SIGNALED, SignalNumber: proto.Int32(128)}, 70, "invalid outcome"},
		{"cancelled", &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_CANCELLED_BEFORE_START}, 130, "cancelled"},
		{"disconnected", &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_REMOVED_DISCONNECTED}, 70, "disconnected"},
		{"launch failed", &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_LAUNCH_FAILED, Detail: proto.String("missing executable")}, 70, "missing executable"},
		{"unknown", &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_UNKNOWN}, 70, "unknown"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			_, port := serveWait(t, waitServer{get: func(_ context.Context, req *pb.GetJobRequest) (*pb.Job, error) {
				if req.JobId != waitJobID {
					return nil, status.Error(codes.InvalidArgument, "wrong job")
				}
				return &pb.Job{JobId: req.JobId, State: pb.JobState_JOB_STATE_FINISHED, Outcome: tt.outcome}, nil
			}})
			checkWait(t, tt.code, tt.diagnostic, waitJobID, "--port", port, "--timeout", "900ms")
		})
	}
}

func TestWaitPreservesRepresentableNativeExitStatus(t *testing.T) {
	const recorded = 256
	_, port := serveWait(t, waitServer{get: func(_ context.Context, req *pb.GetJobRequest) (*pb.Job, error) {
		return &pb.Job{JobId: req.JobId, State: pb.JobState_JOB_STATE_FINISHED,
			Outcome: &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: proto.Int64(recorded)}}, nil
	}})
	if runtime.GOOS == "windows" {
		checkWait(t, recorded, "", waitJobID, "--port", port)
	} else {
		checkWait(t, 70, "invalid outcome", waitJobID, "--port", port)
	}
}

func TestWaitPollsUntilDurablyFinished(t *testing.T) {
	var calls atomic.Int32
	_, port := serveWait(t, waitServer{get: func(_ context.Context, req *pb.GetJobRequest) (*pb.Job, error) {
		if calls.Add(1) == 1 {
			return &pb.Job{JobId: req.JobId, State: pb.JobState_JOB_STATE_FINISHING,
				Outcome: &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_UNKNOWN}}, nil
		}
		return &pb.Job{JobId: req.JobId, State: pb.JobState_JOB_STATE_FINISHED,
			Outcome: &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: proto.Int64(42)}}, nil
	}})
	checkWait(t, 42, "", waitJobID, "--port", port, "--timeout", "5s")
	if got := calls.Load(); got != 2 {
		t.Fatalf("GetJob calls = %d; want 2", got)
	}
}

func TestWaitReportsObserverErrors(t *testing.T) {
	checkWait(t, 64, "UUID", "12345678")
	checkWait(t, 64, "invalid", waitJobID, "--timeout", "0s")
	for _, tt := range []struct {
		name       string
		err        error
		code       int
		diagnostic string
	}{
		{"missing", status.Error(codes.NotFound, "job not found"), 66, "job not found"},
		{"unavailable", status.Error(codes.Unavailable, "transport lost"), 69, "transport lost"},
		{"early deadline error", status.Error(codes.DeadlineExceeded, "broker deadline"), 69, "broker deadline"},
		{"stalled", nil, 75, "timed out"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			_, port := serveWait(t, waitServer{get: func(ctx context.Context, _ *pb.GetJobRequest) (*pb.Job, error) {
				if tt.err != nil {
					return nil, tt.err
				}
				<-ctx.Done()
				return nil, ctx.Err()
			}})
			checkWait(t, tt.code, tt.diagnostic, waitJobID, "--port", port, "--timeout", "900ms")
		})
	}
}

type waitDeadlinePendingContext struct {
	context.Context
	deadline time.Time
}

func (c waitDeadlinePendingContext) Deadline() (time.Time, bool) { return c.deadline, true }

func TestWaitReportsTimeoutBeforeLocalCancellation(t *testing.T) {
	received := make(chan struct{})
	_, port := serveWait(t, waitServer{get: func(ctx context.Context, _ *pb.GetJobRequest) (*pb.Job, error) {
		close(received)
		<-ctx.Done()
		return nil, ctx.Err()
	}})
	conn, err := grpc.NewClient("127.0.0.1:"+port, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })

	client := pb.NewControlServiceClient(conn)
	health, stop := context.WithTimeout(t.Context(), 5*time.Second)
	defer stop()
	if _, err := client.GetHealth(health, &pb.GetHealthRequest{}); err != nil {
		t.Fatal(err)
	}

	local, cancel := context.WithCancel(t.Context())
	defer cancel()
	guard := time.AfterFunc(5*time.Second, cancel)
	defer guard.Stop()
	ctx := waitDeadlinePendingContext{Context: local, deadline: time.Now().Add(250 * time.Millisecond)}
	code, err := waitForJob(ctx, client, waitJobID)
	select {
	case <-received:
	default:
		t.Fatal("GetJob did not reach the server")
	}
	if code != 75 || err == nil || !strings.Contains(err.Error(), "timed out") || ctx.Err() != nil {
		t.Fatalf("wait = %d, %v; local context = %v; want 75 with a timeout diagnostic before local cancellation", code, err, ctx.Err())
	}
}

func TestWaitStopsOnBrokerLossAfterFirstRead(t *testing.T) {
	var calls atomic.Int32
	_, port := serveWait(t, waitServer{get: func(_ context.Context, req *pb.GetJobRequest) (*pb.Job, error) {
		switch calls.Add(1) {
		case 1:
			return &pb.Job{JobId: req.JobId, State: pb.JobState_JOB_STATE_RUNNING}, nil
		case 2:
			return nil, status.Error(codes.Unavailable, "transport lost")
		default:
			return &pb.Job{JobId: req.JobId, State: pb.JobState_JOB_STATE_FINISHED,
				Outcome: &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: proto.Int64(0)}}, nil
		}
	}})
	checkWait(t, 69, "transport lost", waitJobID, "--port", port, "--timeout", "5s")
	if got := calls.Load(); got != 2 {
		t.Fatalf("GetJob calls = %d; want 2", got)
	}
}

func TestWaitInterruptedDuringRead(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	_, port := serveWait(t, waitServer{get: func(ctx context.Context, _ *pb.GetJobRequest) (*pb.Job, error) {
		cancel()
		<-ctx.Done()
		return nil, ctx.Err()
	}})
	var stdout, stderr bytes.Buffer
	code, handled := Run(ctx, []string{"wait", waitJobID, "--port", port, "--timeout", "5s"}, &stdout, &stderr, contract.ServiceVersion)
	if !handled || code != 130 || stdout.Len() != 0 || !strings.Contains(stderr.String(), "interrupted") {
		t.Fatalf("wait = %d, handled %v; stdout=%q stderr=%q", code, handled, stdout.String(), stderr.String())
	}
}
