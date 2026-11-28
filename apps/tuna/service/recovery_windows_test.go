//go:build windows

package service

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
)

func TestWindowsBrokerRecoversCapacityAfterRunnerDeath(t *testing.T) {
	t.Setenv("TUNA_JOB_ID", "00000000-0000-4000-8000-000000000001")
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	broker := startWindowsBroker(t, ctx, filepath.Join(t.TempDir(), "broker"))
	connection, err := grpc.NewClient(fmt.Sprintf("127.0.0.1:%d", broker.port), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	control := pb.NewControlServiceClient(connection)
	work := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestWindowsServiceChild$")
	work.Env = windowsServiceEnvironment("TUNA_WINDOWS_SERVICE_HELPER=runner", "TUNA_WINDOWS_SERVICE_PORT="+strconv.Itoa(broker.port))
	work.Stderr = os.Stderr
	input, err := work.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	defer input.Close()
	output, err := work.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := work.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = work.Process.Kill(); _ = work.Wait() }()
	line, err := bufio.NewReader(output).ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	id := strings.TrimSpace(line)
	job, err := control.GetJob(ctx, &pb.GetJobRequest{JobId: id})
	if err != nil || job.Process == nil {
		t.Fatalf("root identity: %v %v", job, err)
	}
	root := job.Process
	if err := work.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = work.Wait()
	for {
		job, err = control.GetJob(ctx, &pb.GetJobRequest{JobId: id})
		if err != nil {
			t.Fatal(err)
		}
		if job.State == pb.JobState_JOB_STATE_FINISHED {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("runner death left capacity held")
		case <-time.After(20 * time.Millisecond):
		}
	}
	if exited, err := procid.Exited(root); err != nil || !exited {
		t.Fatalf("takeover left root alive: %v %v", exited, err)
	}
	status, err := control.GetStatus(ctx, &pb.GetStatusRequest{})
	if err != nil || status.GetOccupied() != 0 {
		t.Fatalf("capacity not recovered: %v %v", status, err)
	}
	if job.Outcome.GetKind() != pb.OutcomeKind_OUTCOME_KIND_UNKNOWN {
		t.Fatalf("invented native outcome after runner death: %v", job.Outcome)
	}
}
