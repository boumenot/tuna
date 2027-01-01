//go:build windows

package service

import (
	"bufio"
	"bytes"
	"context"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/cli"
	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/runner"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
)

func TestWindowsServiceChild(t *testing.T) {
	switch os.Getenv("TUNA_WINDOWS_SERVICE_HELPER") {
	case "broker":
		ctx, cancel := context.WithCancel(context.Background())
		go func() { _, _ = io.Copy(io.Discard, os.Stdin); cancel() }()
		dir := os.Getenv("TUNA_WINDOWS_SERVICE_DIRECTORY")
		listener, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			os.Exit(74)
		}
		port := listener.Addr().(*net.TCPAddr).Port
		if err := listener.Close(); err != nil {
			os.Exit(74)
		}
		err = Run(ctx, Options{Port: port, LockDir: dir, DataDir: dir, Capacity: 2,
			ServiceVersion: contract.ServiceVersion, Log: os.Stderr,
			Ready: func(port int) { fmt.Println(port) }})
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(75)
		}
		os.Exit(0)
	case "runner":
		port, _ := strconv.Atoi(os.Getenv("TUNA_WINDOWS_SERVICE_PORT"))
		code := runner.Run(context.Background(), runner.Options{Port: port, Version: contract.ServiceVersion, Log: os.Stderr,
			Env:     append(os.Environ(), "TUNA_WINDOWS_SERVICE_HELPER=work"),
			Command: []string{os.Args[0], "-test.run=^TestWindowsServiceChild$"}})
		os.Exit(code)
	case "work":
		fmt.Println(os.Getenv(runner.MarkerVariable))
		_, _ = io.Copy(io.Discard, os.Stdin)
		os.Exit(17)
	}
}

type windowsBrokerChild struct {
	cmd   *exec.Cmd
	input io.WriteCloser
	port  int
}

func windowsServiceEnvironment(values ...string) []string {
	var env []string
	for _, value := range os.Environ() {
		name, _, _ := strings.Cut(value, "=")
		if !strings.EqualFold(name, runner.MarkerVariable) {
			env = append(env, value)
		}
	}
	return append(env, values...)
}

func startWindowsBroker(t *testing.T, ctx context.Context, dir string) *windowsBrokerChild {
	t.Helper()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestWindowsServiceChild$")
	cmd.Env = windowsServiceEnvironment("TUNA_WINDOWS_SERVICE_HELPER=broker", "TUNA_WINDOWS_SERVICE_DIRECTORY="+dir)
	input, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	child := &windowsBrokerChild{cmd: cmd, input: input}
	t.Cleanup(func() { _ = input.Close(); _ = cmd.Process.Kill(); _ = cmd.Wait() })
	line, err := bufio.NewReader(out).ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	child.port, err = strconv.Atoi(strings.TrimSpace(line))
	if err != nil || child.port <= 0 {
		t.Fatalf("broker readiness: %q %v", line, err)
	}
	return child
}

func TestWindowsBrokerIdleLoadResourcesMetricsAndRestart(t *testing.T) {
	t.Setenv("TUNA_JOB_ID", "00000000-0000-4000-8000-000000000001")
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	dir := filepath.Join(t.TempDir(), "broker")
	child := startWindowsBroker(t, ctx, dir)
	connection, err := grpc.NewClient(fmt.Sprintf("127.0.0.1:%d", child.port), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	defer connection.Close()
	control := pb.NewControlServiceClient(connection)
	health, err := control.GetHealth(ctx, &pb.GetHealthRequest{})
	if err != nil || !health.GetReady() {
		t.Fatalf("broker health: %v %v", health, err)
	}
	response, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/health", child.port))
	if err != nil {
		t.Fatal(err)
	}
	_ = response.Body.Close()
	if response.StatusCode != 200 {
		t.Fatalf("/health returned %d", response.StatusCode)
	}
	var statusOut, statusErr bytes.Buffer
	if code, handled := cli.Run(ctx, []string{"status", "--port", strconv.Itoa(child.port)}, &statusOut, &statusErr, contract.ServiceVersion); !handled || code != 0 {
		t.Fatalf("status CLI: code=%d handled=%v %s", code, handled, statusErr.String())
	}
	loadCtx, stopLoad := context.WithTimeout(ctx, 15*time.Second)
	defer stopLoad()
	events, err := control.WatchEvents(loadCtx, &pb.WatchEventsRequest{})
	if err != nil {
		t.Fatal(err)
	}
	for {
		event, err := events.Recv()
		if err != nil {
			t.Fatalf("waiting for idle Windows broker load: %v", err)
		}
		status := event.GetStatusChanged()
		if snapshot := event.GetSnapshot(); snapshot != nil {
			status = snapshot.GetStatus()
		}
		if status != nil && status.LoadAverage_1M != nil {
			if status.FreeMemoryBytes == nil || status.LoadAverage_5M == nil || status.LoadAverage_15M == nil ||
				status.CpuLoadPercent == nil || status.GetProcessorCount() == 0 ||
				math.Abs(status.GetCpuLoadPercent()-status.GetLoadAverage_1M()/float64(status.GetProcessorCount())*100) > 1e-8 {
				t.Fatalf("invalid idle Windows resource status: %v", status)
			}
			break
		}
	}
	stopLoad()
	second := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestWindowsServiceChild$")
	second.Env = child.cmd.Env
	if err := second.Run(); err == nil {
		t.Fatal("second broker started with the same singleton directory")
	}
	work := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestWindowsServiceChild$")
	work.Env = windowsServiceEnvironment("TUNA_WINDOWS_SERVICE_HELPER=runner", "TUNA_WINDOWS_SERVICE_PORT="+strconv.Itoa(child.port))
	work.Stderr = os.Stderr
	workInput, err := work.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	defer workInput.Close()
	workOutput, err := work.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := work.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = work.Process.Kill(); _ = work.Wait() }()
	line, err := bufio.NewReader(workOutput).ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	id := strings.TrimSpace(line)
	if _, err := control.GetJob(ctx, &pb.GetJobRequest{JobId: id}); err != nil {
		t.Fatal(err)
	}
	if err := workInput.Close(); err != nil {
		t.Fatal(err)
	}
	err = work.Wait()
	if err == nil || work.ProcessState.ExitCode() != 17 {
		t.Fatalf("native runner exit: %v %v", work.ProcessState, err)
	}
	job, err := control.GetJob(ctx, &pb.GetJobRequest{JobId: id})
	if err != nil {
		t.Fatal(err)
	}
	for job.State != pb.JobState_JOB_STATE_FINISHED {
		select {
		case <-ctx.Done():
			t.Fatal("job capacity was not reconciled after the native root exited")
		case <-time.After(20 * time.Millisecond):
		}
		job, err = control.GetJob(ctx, &pb.GetJobRequest{JobId: id})
		if err != nil {
			t.Fatal(err)
		}
	}
	if job.State != pb.JobState_JOB_STATE_FINISHED || job.Outcome.GetExitCode() != 17 || job.Resources.GetCpuTime() == nil ||
		job.Resources.GetTotalCpuSource() != pb.CpuTotalSource_CPU_TOTAL_SOURCE_JOB_OBJECT || job.Resources.GetTotalCpuTime() == nil {
		t.Fatalf("native job or resources not recorded: %v", job)
	}
	if job.GetClient().GetOs() != pb.ClientOS_CLIENT_OS_WINDOWS || job.GetClient().GetOsVersion() == "" {
		t.Fatalf("Windows client attribution missing: %v", job.Client)
	}
	if err := child.input.Close(); err != nil {
		t.Fatal(err)
	}
	if err := child.cmd.Wait(); err != nil {
		t.Fatal(err)
	}
	restarted := startWindowsBroker(t, ctx, dir)
	reconnected, err := grpc.NewClient(fmt.Sprintf("127.0.0.1:%d", restarted.port), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	defer reconnected.Close()
	persisted, err := pb.NewControlServiceClient(reconnected).GetJob(ctx, &pb.GetJobRequest{JobId: id})
	if err != nil || persisted.GetOutcome().GetExitCode() != 17 || persisted.GetResources().GetCpuTime() == nil {
		t.Fatalf("Windows restart lost history: %v %v", persisted, err)
	}
}
