package cli

import (
	"bytes"
	"context"
	"net"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/grpc"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/durationpb"
)

type outputServer struct {
	compatibilityServer
	summary  *pb.OutputSummary
	lines    []*pb.OutputLine
	pageSize int
	noOutput bool
	mu       sync.Mutex
	requests []*pb.GetJobOutputRequest
}

func (s *outputServer) GetJob(_ context.Context, req *pb.GetJobRequest) (*pb.Job, error) {
	return &pb.Job{JobId: req.JobId, State: pb.JobState_JOB_STATE_FINISHED, Command: "go test",
		Attribution: &pb.Attribution{Purpose: proto.String("Verify output")}}, nil
}

// GetJobOutput serves s.lines as the broker does: forward pages or a tail,
// filtered by stream.
func (s *outputServer) GetJobOutput(_ context.Context, req *pb.GetJobOutputRequest) (*pb.GetJobOutputResponse, error) {
	s.mu.Lock()
	s.requests = append(s.requests, proto.Clone(req).(*pb.GetJobOutputRequest))
	s.mu.Unlock()
	if s.noOutput {
		return &pb.GetJobOutputResponse{}, nil
	}
	var lines []*pb.OutputLine
	for _, l := range s.lines {
		if req.Stream == pb.OutputStream_OUTPUT_STREAM_UNSPECIFIED || l.Stream == req.Stream {
			lines = append(lines, l)
		}
	}
	resp := &pb.GetJobOutputResponse{Summary: s.summary}
	if req.Tail > 0 {
		resp.Lines = lines[max(0, len(lines)-int(req.Tail)):]
		return resp, nil
	}
	for _, l := range lines {
		if l.Index < req.StartIndex {
			continue
		}
		if len(resp.Lines) == s.pageSize {
			resp.More, resp.NextIndex = true, l.Index
			break
		}
		resp.Lines = append(resp.Lines, l)
	}
	return resp, nil
}

func serveOutput(t *testing.T, s *outputServer) string {
	t.Helper()
	s.version = contract.ServiceVersion
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	g := grpc.NewServer()
	pb.RegisterControlServiceServer(g, s)
	go g.Serve(listener)
	t.Cleanup(g.Stop)
	return strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
}

const sampleStart = int64(1_790_000_000_000_000_000)

func sampleLine(index uint64, stream pb.OutputStream, elapsed time.Duration, text string, newline bool) *pb.OutputLine {
	return &pb.OutputLine{Index: index, Stream: stream, Elapsed: durationpb.New(elapsed),
		At: contract.Timestamp(sampleStart + int64(elapsed)), Text: text, Newline: newline}
}

// sampleOutput has a skipped middle of records [2, 5).
func sampleOutput() *outputServer {
	out, errs := pb.OutputStream_OUTPUT_STREAM_STDOUT, pb.OutputStream_OUTPUT_STREAM_STDERR
	captured := pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED
	return &outputServer{pageSize: 2,
		summary: &pb.OutputSummary{Capture: &pb.OutputCapture{Stdout: captured, Stderr: captured}, Complete: true,
			Records: 8, RawBytes: 85_354_086, StoredBytes: 5 << 20, SkippedFromIndex: 2, SkippedRecords: 3,
			SkippedBytes: 40_055_603, SkippedLines: 412_903},
		lines: []*pb.OutputLine{
			sampleLine(0, out, 1842317*time.Microsecond, "=== RUN   TestConcurrentAdmission", true),
			sampleLine(1, errs, 1851279*time.Microsecond, "WARNING: DATA RACE", true),
			sampleLine(5, out, 229304377*time.Microsecond, "--- FAIL: TestConcurrentAdmission (227.46s)", true),
			sampleLine(6, out, 229361870*time.Microsecond, "partial ", false),
			sampleLine(7, out, 229361900*time.Microsecond, "FAIL", true),
		}}
}

func runControl(t *testing.T, port string, args ...string) (int, string, string) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	code, handled := Run(context.Background(), append(args, "--port", port), &stdout, &stderr, contract.ServiceVersion)
	if !handled {
		t.Fatalf("%v was not handled", args)
	}
	return code, stdout.String(), stderr.String()
}

func TestLogsPrintsOutputWithSkippedMarker(t *testing.T) {
	oldLocal := time.Local
	time.Local = time.UTC
	t.Cleanup(func() { time.Local = oldLocal })
	server := sampleOutput()
	port := serveOutput(t, server)
	for _, tt := range []struct {
		args []string
		want string
	}{
		{[]string{"logs", "job"}, "=== RUN   TestConcurrentAdmission\nWARNING: DATA RACE\n" +
			"··· 38.2 MiB, 412,903 lines skipped ···\n--- FAIL: TestConcurrentAdmission (227.46s)\npartial FAIL\n"},
		{[]string{"logs", "job", "--streams"}, "out │ === RUN   TestConcurrentAdmission\nerr │ WARNING: DATA RACE\n" +
			"··· 38.2 MiB, 412,903 lines skipped ···\nout │ --- FAIL: TestConcurrentAdmission (227.46s)\nout │ partial FAIL\n"},
		{[]string{"logs", "job", "--timestamps"}, "+0:01.842317 === RUN   TestConcurrentAdmission\n+0:01.851279 WARNING: DATA RACE\n" +
			"··· 38.2 MiB, 412,903 lines skipped ···\n+3:49.304377 --- FAIL: TestConcurrentAdmission (227.46s)\n+3:49.361870 partial FAIL\n"},
		{[]string{"logs", "job", "--timestamps=wall", "--streams", "--stderr"}, "14:13:21.851279 err │ WARNING: DATA RACE\n" +
			"··· 38.2 MiB, 412,903 lines skipped ···\n"},
		{[]string{"logs", "job", "--timestamps=utc", "--streams", "--stderr"}, "14:13:21.851279Z err │ WARNING: DATA RACE\n" +
			"··· 38.2 MiB, 412,903 lines skipped ···\n"},
		{[]string{"logs", "job", "--tail", "2"}, "partial FAIL\n"},
		{[]string{"logs", "job", "--tail", "4"}, "WARNING: DATA RACE\n··· 38.2 MiB, 412,903 lines skipped ···\n" +
			"--- FAIL: TestConcurrentAdmission (227.46s)\npartial FAIL\n"},
	} {
		code, stdout, stderr := runControl(t, port, tt.args...)
		if code != 0 || stdout != tt.want || stderr != "" {
			t.Errorf("%v = %d\nstdout:\n%s\nwant:\n%s\nstderr: %q", tt.args, code, stdout, tt.want, stderr)
		}
	}
	runControl(t, port, "logs", "job", "--stdout", "--tail", "3")
	last := server.requests[len(server.requests)-1]
	if last.JobId != "job" || last.Tail != 3 || last.Stream != pb.OutputStream_OUTPUT_STREAM_STDOUT {
		t.Fatalf("request = %v", last)
	}
}

func TestLogsReportsUncapturedOutput(t *testing.T) {
	server := &outputServer{noOutput: true}
	code, stdout, stderr := runControl(t, serveOutput(t, server), "logs", "job")
	if code != 0 || stdout != "" || !strings.Contains(stderr, "no output was captured") {
		t.Fatalf("= %d %q %q", code, stdout, stderr)
	}

	opted := pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT
	server = &outputServer{summary: &pb.OutputSummary{Capture: &pb.OutputCapture{Stdout: opted, Stderr: opted}, Complete: true}}
	code, _, stderr = runControl(t, serveOutput(t, server), "logs", "job")
	if code != 0 || stderr != "tuna: Output not captured (opted out)\n" {
		t.Fatalf("= %d %q", code, stderr)
	}
}

func TestLogsUTCDoesNotUseTheLocalZone(t *testing.T) {
	oldLocal := time.Local
	time.Local = time.FixedZone("local-test", -8*60*60)
	t.Cleanup(func() { time.Local = oldLocal })
	port := serveOutput(t, sampleOutput())
	for _, tt := range []struct {
		mode, prefix string
	}{
		{"wall", "06:13:21.851279 "},
		{"utc", "14:13:21.851279Z "},
	} {
		code, stdout, stderr := runControl(t, port, "logs", "job", "--timestamps="+tt.mode, "--stderr")
		if code != 0 || !strings.HasPrefix(stdout, tt.prefix) || stderr != "" {
			t.Fatalf("%s = %d %q %q", tt.mode, code, stdout, stderr)
		}
	}
}

func TestLogsRejectsInvalidArguments(t *testing.T) {
	for _, args := range [][]string{
		{"logs"},
		{"logs", "job", "--stdout", "--stderr"},
		{"logs", "job", "--json"},
		{"logs", "job", "--timestamps=invalid"},
		{"logs", "job", "--tail", "10001"},
		{"job", "a", "--job", "b"},
	} {
		var stdout, stderr bytes.Buffer
		code, handled := Run(context.Background(), args, &stdout, &stderr, contract.ServiceVersion)
		if !handled || code != 64 || stdout.Len() != 0 {
			t.Errorf("%v = %d,%v stdout=%q stderr=%q", args, code, handled, stdout.String(), stderr.String())
		}
	}
}

func TestJobShowsCaptureAndLastLines(t *testing.T) {
	server := sampleOutput()
	code, stdout, stderr := runControl(t, serveOutput(t, server), "job", "job")
	want := "  Capture: Truncated · 81.4 MiB raw · 5.0 MiB stored · 38.2 MiB skipped\n" +
		"  Output (last 5 lines):\n" +
		"  === RUN   TestConcurrentAdmission\n  WARNING: DATA RACE\n  ··· 38.2 MiB, 412,903 lines skipped ···\n" +
		"  --- FAIL: TestConcurrentAdmission (227.46s)\n  partial FAIL\n"
	if code != 0 || !strings.HasSuffix(stdout, want) || !strings.Contains(stdout, "  Purpose: Verify output\n") || stderr != "" {
		t.Fatalf("= %d\n%s\nwant suffix:\n%s\nstderr %q", code, stdout, want, stderr)
	}
	if last := server.requests[len(server.requests)-1]; last.Tail != 10 {
		t.Fatalf("job requested %v", last)
	}
}

func TestCaptureStatus(t *testing.T) {
	captured, terminal, opted := pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED,
		pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_TERMINAL, pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT
	mib := func(tenths int64) int64 { return tenths * (1 << 20) / 10 }
	sizes := func(c *pb.OutputCapture) *pb.OutputSummary {
		return &pb.OutputSummary{Capture: c, Complete: true, RawBytes: mib(123), StoredBytes: mib(11)}
	}
	expired := sizes(&pb.OutputCapture{Stdout: captured, Stderr: captured})
	expired.ExpiredAt = contract.Timestamp(sampleStart)
	partial := sizes(&pb.OutputCapture{Stdout: terminal, Stderr: captured})
	partial.RawBytes, partial.StoredBytes = 284*1024, 42*1024
	failed := sizes(&pb.OutputCapture{Stdout: captured, Stderr: captured, Error: proto.String("broker stopped accepting output")})
	failed.Complete = false
	for _, tt := range []struct {
		summary *pb.OutputSummary
		want    string
	}{
		{sizes(&pb.OutputCapture{Stdout: captured, Stderr: captured}), "12.3 MiB raw · 1.1 MiB stored"},
		{sampleOutput().summary, "Truncated · 81.4 MiB raw · 5.0 MiB stored · 38.2 MiB skipped"},
		{sizes(&pb.OutputCapture{Stdout: terminal, Stderr: terminal}), "Not captured (terminal)"},
		{sizes(&pb.OutputCapture{Stdout: opted, Stderr: opted}), "Output not captured (opted out)"},
		{expired, "Output expired · 30-day retention · 12.3 MiB raw · 1.1 MiB stored (at capture)"},
		{partial, "Partial capture: stderr only · stdout not captured (terminal) · 284 KiB raw · 42 KiB stored"},
		{sizes(&pb.OutputCapture{Stdout: captured, Stderr: terminal}), "Partial capture: stdout only · stderr not captured (terminal) · 12.3 MiB raw · 1.1 MiB stored"},
		{failed, "Capture incomplete · broker stopped accepting output · 12.3 MiB raw · 1.1 MiB stored"},
	} {
		if got, ok := CaptureStatus(tt.summary, true); !ok || got != tt.want {
			t.Errorf("CaptureStatus = %q, want %q", got, tt.want)
		}
	}
	if _, ok := CaptureStatus(nil, true); ok {
		t.Error("no summary has a status")
	}
	if got := FormatElapsed(3*time.Hour + 2*time.Minute + 1500*time.Microsecond); got != "+3:02:00.001500" {
		t.Errorf("FormatElapsed = %q", got)
	}
}
