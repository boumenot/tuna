//go:build darwin || linux

package service

import (
	"context"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/runner"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type brokerProxy interface {
	pb.RunnerServiceServer
	pb.ControlServiceServer
}

func serveProxy(t *testing.T, proxy brokerProxy) int {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := grpc.NewServer()
	pb.RegisterRunnerServiceServer(server, proxy)
	pb.RegisterControlServiceServer(server, proxy)
	go func() { _ = server.Serve(listener) }()
	t.Cleanup(server.Stop)
	return listener.Addr().(*net.TCPAddr).Port
}

func through(port int, window time.Duration) func(*runner.Options) {
	return func(o *runner.Options) { o.Port, o.ReconnectWindow = port, window }
}

func notRun(t *testing.T, marker string, inv *invocation) {
	t.Helper()
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("command ran; log:\n%s", inv.log.String())
	}
}

type lostSubmitReplyBroker struct{ *composite }

func (b *lostSubmitReplyBroker) SubmitJob(ctx context.Context, req *pb.SubmitJobRequest) (*pb.SubmitJobResponse, error) {
	if _, err := b.composite.SubmitJob(ctx, req); err != nil {
		return nil, err
	}
	return nil, status.Error(codes.Unavailable, "submission reply lost")
}

func TestRunnerReportsUnknownSubmissionOutcome(t *testing.T) {
	b := startBroker(t, 2)
	port := serveProxy(t, &lostSubmitReplyBroker{b.domain})
	marker := filepath.Join(t.TempDir(), "ran")
	code, inv := b.run(t, through(port, 500*time.Millisecond), "/usr/bin/touch", marker)
	if code != runner.ExitUnavailable {
		t.Fatalf("exit %d, want %d; log:\n%s", code, runner.ExitUnavailable, inv.log.String())
	}
	notRun(t, marker, inv)
	jobs, err := b.domain.ListJobs(context.Background(), &pb.ListJobsRequest{})
	if err != nil {
		t.Fatal(err)
	}
	if len(jobs.Jobs) != 1 || !strings.Contains(inv.log.String(),
		"submission outcome unknown (idempotency key "+jobs.Jobs[0].IdempotencyKey+")") {
		t.Fatalf("retransmission must reuse the idempotency key and commit one job; jobs %v; log:\n%s", jobs.Jobs, inv.log.String())
	}
}

type deletingRetryBroker struct{ *composite }

func (b *deletingRetryBroker) TrySubmitAndWatch(req *pb.SubmitJobRequest, stream grpc.ServerStreamingServer[pb.JobEvent]) error {
	if req.RetryOfJobId != nil {
		if _, err := b.composite.DeleteJob(stream.Context(), &pb.DeleteJobRequest{JobId: *req.RetryOfJobId}); err != nil {
			return err
		}
	}
	return b.composite.TrySubmitAndWatch(req, stream)
}

func TestRunnerRetryRefusedAfterConcurrentDeleteExitsSoftware(t *testing.T) {
	b := startBroker(t, 2)
	port := serveProxy(t, &deletingRetryBroker{b.domain})
	file, count := counter(t)
	code, inv := b.run(t, func(o *runner.Options) { through(port, 5*time.Second)(o); o.Retries = 1 },
		"/bin/sh", "-c", `printf x >> "$0"; exit 3`, file)
	if code != runner.ExitSoftware || count() != 1 || !strings.Contains(inv.log.String(), "retry refused: retry not eligible (RETRY_NOT_ELIGIBLE)") {
		t.Fatalf("exit %d after %d runs; log:\n%s", code, count(), inv.log.String())
	}
}

type claimBroker struct {
	*composite
	claim func(*composite, context.Context, *pb.ClaimLaunchRequest) (*pb.ClaimLaunchResponse, error)
}

func (b *claimBroker) ClaimLaunch(ctx context.Context, req *pb.ClaimLaunchRequest) (*pb.ClaimLaunchResponse, error) {
	return b.claim(b.composite, ctx, req)
}

func TestRunnerDoesNotLaunchWithoutAConfirmedClaim(t *testing.T) {
	for _, tt := range []struct {
		name  string
		claim func(*composite, context.Context, *pb.ClaimLaunchRequest) (*pb.ClaimLaunchResponse, error)
		code  int
		log   string
	}{
		{"claim by another incarnation", func(d *composite, ctx context.Context, req *pb.ClaimLaunchRequest) (*pb.ClaimLaunchResponse, error) {
			req.Runner.IncarnationId = "00000000-0000-4000-8000-000000000001"
			return d.ClaimLaunch(ctx, req)
		}, runner.ExitSoftware, "refused: grant belongs to a different runner incarnation (CLAIM_MISMATCH)"},
		{"different grant", func(d *composite, ctx context.Context, req *pb.ClaimLaunchRequest) (*pb.ClaimLaunchResponse, error) {
			resp, err := d.ClaimLaunch(ctx, req)
			if err == nil {
				resp.Grant.GrantId = "00000000-0000-4000-8000-000000000002"
			}
			return resp, err
		}, runner.ExitSoftware, "broker returned a different grant"},
		{"unconfirmed", func(*composite, context.Context, *pb.ClaimLaunchRequest) (*pb.ClaimLaunchResponse, error) {
			return nil, status.Error(codes.Unavailable, "claim reply lost")
		}, runner.ExitUnavailable, "is unconfirmed; not launching"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			b := startBroker(t, 2)
			port := serveProxy(t, &claimBroker{composite: b.domain, claim: tt.claim})
			marker := filepath.Join(t.TempDir(), "ran")
			code, inv := b.run(t, through(port, 500*time.Millisecond), "/usr/bin/touch", marker)
			if code != tt.code || !strings.Contains(inv.log.String(), tt.log) {
				t.Fatalf("exit %d, want %d and %q in log:\n%s", code, tt.code, tt.log, inv.log.String())
			}
			notRun(t, marker, inv)
		})
	}
}
