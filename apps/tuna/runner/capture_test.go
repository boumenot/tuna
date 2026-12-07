package runner

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/output"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

func TestCaptureCommandHelper(t *testing.T) {
	switch os.Getenv("TUNA_CAPTURE_HELPER") {
	case "mixed":
		fmt.Fprint(os.Stdout, "first\n")
		time.Sleep(20 * time.Millisecond)
		fmt.Fprint(os.Stderr, "boom\n")
		time.Sleep(20 * time.Millisecond)
		os.Stdout.Write(append(bytes.Repeat([]byte("x"), output.MaxRecordBytes+10), '\n'))
		os.Stdout.Write([]byte{0, 0xff, 'b', 'i', 'n'})
		os.Exit(3)
	case "background":
		cmd := exec.Command(os.Args[0], "-test.run=^TestCaptureCommandHelper$")
		cmd.Env = append(os.Environ(), "TUNA_CAPTURE_HELPER=hold")
		cmd.Stdout, cmd.Stderr = os.Stdout, os.Stderr
		if err := cmd.Start(); err != nil {
			os.Exit(2)
		}
		fmt.Fprintf(os.Stdout, "pid %d\n", cmd.Process.Pid)
		os.Exit(0)
	case "hold":
		time.Sleep(time.Minute)
		os.Exit(0)
	}
}

type outputClient struct {
	pb.RunnerServiceClient
	mu            sync.Mutex
	unimplemented bool
	requests      []*pb.AppendOutputRequest
}

func (c *outputClient) AppendOutput(_ context.Context, req *pb.AppendOutputRequest, _ ...grpc.CallOption) (*pb.AppendOutputResponse, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.requests = append(c.requests, req)
	if c.unimplemented {
		return nil, status.Error(codes.Unimplemented, "unknown method")
	}
	return &pb.AppendOutputResponse{}, nil
}

// runCaptured runs the helper in mode with buffered (non-terminal) output.
func runCaptured(t *testing.T, client *outputClient, mode string, noCapture bool) (stdout, stderr *bytes.Buffer, exit childExit) {
	t.Helper()
	r := &runner{client: client, o: Options{NoCapture: noCapture, ReconnectWindow: time.Second},
		inc: &pb.RunnerIncarnation{}, logf: func(string, ...any) {}}
	stdout, stderr = &bytes.Buffer{}, &bytes.Buffer{}
	cmd := exec.Command(os.Args[0], "-test.run=^TestCaptureCommandHelper$")
	cmd.Env = append(os.Environ(), "TUNA_CAPTURE_HELPER="+mode)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = nil, stdout, stderr
	c := newCapture(r, "job", "grant", cmd)
	start := time.Now()
	if err := startCommand(cmd); err != nil {
		c.abort()
		t.Fatal(err)
	}
	c.started(context.Background())
	if err := resumeCommand(cmd, nil); err != nil {
		t.Fatal(err)
	}
	exit = waitForCommand(cmd, start, func() {}, r.logf)
	// As in an attempt, output is drained before containment closes.
	c.finish(context.Background())
	_ = closeCommand(cmd)
	return stdout, stderr, exit
}

func decodeAll(t *testing.T, requests []*pb.AppendOutputRequest) []*pb.OutputRecord {
	t.Helper()
	var all []*pb.OutputRecord
	for i, req := range requests {
		if req.GetSequence() != uint64(i) || req.GetJobId() != "job" || req.GetGrantId() != "grant" {
			t.Fatalf("request %d = seq %d job %q grant %q", i, req.GetSequence(), req.GetJobId(), req.GetGrantId())
		}
		if req.GetFinal() != (i == len(requests)-1) {
			t.Fatalf("request %d final = %v of %d", i, req.GetFinal(), len(requests))
		}
		records, _, err := output.Decode(req.GetData())
		if err != nil {
			t.Fatal(err)
		}
		all = append(all, records...)
	}
	return all
}

func TestCaptureForwardsAndRecordsBothStreams(t *testing.T) {
	client := &outputClient{}
	stdout, stderr, exit := runCaptured(t, client, "mixed", false)
	if exit.state == nil || exit.state.ExitCode() != 3 {
		t.Fatalf("exit = %+v", exit)
	}
	long := strings.Repeat("x", output.MaxRecordBytes+10)
	if want := "first\n" + long + "\n\x00\xffbin"; stdout.String() != want {
		t.Fatalf("stdout forwarded %d bytes, want %d", stdout.Len(), len(want))
	}
	if stderr.String() != "boom\n" {
		t.Fatalf("stderr = %q", stderr.String())
	}
	last := client.requests[len(client.requests)-1].GetCapture()
	if last.GetStdout() != pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED ||
		last.GetStderr() != pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED || last.Error != nil || last.GetStartedAt() == nil {
		t.Fatalf("capture = %v", last)
	}
	type rec struct {
		stream  pb.OutputStream
		data    string
		newline bool
	}
	var got []rec
	var elapsed int64
	for _, r := range decodeAll(t, client.requests) {
		if r.GetElapsedNs() < elapsed {
			t.Fatalf("elapsed went backwards: %d < %d", r.GetElapsedNs(), elapsed)
		}
		elapsed = r.GetElapsedNs()
		got = append(got, rec{r.GetStream(), string(r.GetData()), r.GetNewline()})
	}
	out, errs := pb.OutputStream_OUTPUT_STREAM_STDOUT, pb.OutputStream_OUTPUT_STREAM_STDERR
	want := []rec{{out, "first", true}, {errs, "boom", true}, {out, long[:output.MaxRecordBytes], false},
		{out, long[output.MaxRecordBytes:], true}, {out, "\x00\xffbin", false}}
	if fmt.Sprint(got) != fmt.Sprint(want) {
		t.Fatalf("records = %v", got)
	}
}

func TestCaptureOptOutSendsOnlyModes(t *testing.T) {
	client := &outputClient{}
	stdout, _, _ := runCaptured(t, client, "mixed", true)
	if !strings.HasPrefix(stdout.String(), "first\n") {
		t.Fatalf("stdout = %q", stdout.String()[:20])
	}
	if len(client.requests) != 1 || !client.requests[0].GetFinal() || len(client.requests[0].GetData()) != 0 ||
		client.requests[0].GetCapture().GetStdout() != pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT ||
		client.requests[0].GetCapture().GetStderr() != pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT {
		t.Fatalf("requests = %v", client.requests)
	}
}

func TestCaptureStopsQuietlyOnOldBroker(t *testing.T) {
	client := &outputClient{unimplemented: true}
	stdout, _, exit := runCaptured(t, client, "mixed", false)
	if exit.state == nil || exit.state.ExitCode() != 3 || !strings.HasPrefix(stdout.String(), "first\n") {
		t.Fatalf("exit = %+v, stdout prefix = %q", exit, stdout.String()[:6])
	}
	if len(client.requests) != 1 {
		t.Fatalf("requests after UNIMPLEMENTED = %d", len(client.requests))
	}
}

func TestCaptureDrainIsBoundedWhenDescendantHoldsOutput(t *testing.T) {
	defer func(d time.Duration) { captureDrain = d }(captureDrain)
	captureDrain = 300 * time.Millisecond
	client := &outputClient{}
	began := time.Now()
	stdout, _, _ := runCaptured(t, client, "background", false)
	if took := time.Since(began); took > 10*time.Second {
		t.Fatalf("finish took %v", took)
	}
	if pid, err := strconv.Atoi(strings.TrimSpace(strings.TrimPrefix(stdout.String(), "pid "))); err == nil {
		if p, err := os.FindProcess(pid); err == nil {
			_ = p.Kill()
			_, _ = p.Wait()
		}
	}
	last := client.requests[len(client.requests)-1]
	if !last.GetFinal() || !strings.Contains(last.GetCapture().GetError(), "still open") {
		t.Fatalf("final capture = %v", last.GetCapture())
	}
	records := decodeAll(t, client.requests)
	if len(records) != 1 || !strings.HasPrefix(string(records[0].GetData()), "pid ") {
		t.Fatalf("records = %v", records)
	}
}
