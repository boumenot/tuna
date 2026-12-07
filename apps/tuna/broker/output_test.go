package broker

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/output"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
)

func TestOutputAppendAndRead(t *testing.T) {
	c, s, client, port := controlServer(t, 100000)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if _, err := s.MarkReady(ctx); err != nil {
		t.Fatal(err)
	}
	runner, err := NewRunner(s, c.opts.Hub, RunnerOptions{})
	if err != nil {
		t.Fatal(err)
	}
	incarnation := &pb.RunnerIncarnation{IncarnationId: "1b4e28ba-2fa1-41d2-883f-0016d3cca427",
		Process: &pb.ProcessIdentity{Pid: 1, StartTime: contract.Timestamp(1)}}
	submitted, err := runner.SubmitJob(ctx, &pb.SubmitJobRequest{IdempotencyKey: "2b4e28ba-2fa1-41d2-883f-0016d3cca427",
		Command: "go test ./...", Weight: 1, Runner: incarnation})
	if err != nil {
		t.Fatal(err)
	}
	stream := &jobStream{ctx: ctx, events: make(chan *pb.JobEvent, 16)}
	go func() {
		_ = runner.WatchJob(&pb.WatchJobRequest{JobId: submitted.Job.JobId, Runner: incarnation}, stream)
	}()
	var job *pb.Job
	for job.GetGrant() == nil {
		select {
		case e := <-stream.events:
			if snapshot := e.GetSnapshot(); snapshot != nil {
				job = snapshot
			} else if grant := e.GetGranted(); grant != nil {
				job.Grant = grant
			}
		case <-ctx.Done():
			t.Fatal("job not granted")
		}
	}
	capture := &pb.OutputCapture{Stdout: pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED,
		Stderr: pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED, StartedAt: contract.Timestamp(1_000_000_000)}
	appendFrame := func(seq uint64, final bool, records ...*pb.OutputRecord) (*pb.AppendOutputResponse, error) {
		data, err := output.Encode(records)
		if err != nil {
			t.Fatal(err)
		}
		return runner.AppendOutput(ctx, &pb.AppendOutputRequest{JobId: job.JobId, GrantId: job.Grant.GrantId,
			Runner: incarnation, Sequence: seq, Data: data, Capture: capture, Final: final})
	}
	stdout, stderr := pb.OutputStream_OUTPUT_STREAM_STDOUT, pb.OutputStream_OUTPUT_STREAM_STDERR
	if _, err := appendFrame(0, false, &pb.OutputRecord{Stream: stdout, Data: []byte("ok")}); status.Code(err) != codes.FailedPrecondition {
		t.Fatalf("unclaimed append: %v", err)
	}
	if _, err := runner.ClaimLaunch(ctx, &pb.ClaimLaunchRequest{JobId: job.JobId, GrantId: job.Grant.GrantId, Runner: incarnation}); err != nil {
		t.Fatal(err)
	}
	if _, err := runner.AppendOutput(ctx, &pb.AppendOutputRequest{JobId: job.JobId, GrantId: job.Grant.GrantId,
		Runner: incarnation, Data: []byte("not zstd"), Capture: capture}); status.Code(err) != codes.InvalidArgument {
		t.Fatalf("corrupt frame: %v", err)
	}
	if _, err := appendFrame(0, false,
		&pb.OutputRecord{Stream: stdout, ElapsedNs: 1_000, Data: []byte("=== RUN TestA"), Newline: true},
		&pb.OutputRecord{Stream: stderr, ElapsedNs: 2_000, Data: []byte("bad \xff byte"), Newline: true},
	); err != nil {
		t.Fatal(err)
	}
	if resp, err := appendFrame(0, false, &pb.OutputRecord{Stream: stdout, Data: []byte("x")}); err != nil || !resp.Duplicate {
		t.Fatalf("duplicate: %v %v", resp, err)
	}
	if _, err := appendFrame(2, false, &pb.OutputRecord{Stream: stdout, Data: []byte("x")}); status.Code(err) != codes.FailedPrecondition {
		t.Fatalf("gap: %v", err)
	}
	if _, err := appendFrame(1, true, &pb.OutputRecord{Stream: stdout, ElapsedNs: 3_000, Data: []byte("FAIL")}); err != nil {
		t.Fatal(err)
	}

	all, err := client.GetJobOutput(ctx, &pb.GetJobOutputRequest{JobId: job.JobId})
	if err != nil {
		t.Fatal(err)
	}
	s0 := all.Summary
	if !s0.Complete || s0.Records != 3 || s0.Lines != 2 || s0.RawBytes != int64(len("=== RUN TestA\nbad \xff byte\nFAIL")) {
		t.Fatalf("summary: %v", s0)
	}
	if len(all.Lines) != 3 || all.More || all.NextIndex != 3 || all.Lines[1].Text != "bad \uFFFD byte" ||
		all.Lines[2].Newline || all.Lines[1].Elapsed.AsDuration() != 2*time.Microsecond ||
		all.Lines[1].At.AsTime().UnixNano() != 1_000_002_000 {
		t.Fatalf("lines: %v", all.Lines)
	}
	page, err := client.GetJobOutput(ctx, &pb.GetJobOutputRequest{JobId: job.JobId, StartIndex: 1, Limit: 1})
	if err != nil || len(page.Lines) != 1 || page.Lines[0].Index != 1 || !page.More || page.NextIndex != 2 {
		t.Fatalf("page: %v %v", page, err)
	}
	tail, err := client.GetJobOutput(ctx, &pb.GetJobOutputRequest{JobId: job.JobId, Tail: 5, Stream: stdout})
	if err != nil || len(tail.Lines) != 2 || tail.Lines[0].Index != 0 || tail.Lines[1].Index != 2 {
		t.Fatalf("tail: %v %v", tail, err)
	}
	code, data := rest(t, port, http.MethodGet, "/jobs/"+job.JobId+"/output?tail=5&stream=stdout", "")
	var restTail pb.GetJobOutputResponse
	if code != http.StatusOK || protojson.Unmarshal(data, &restTail) != nil || !proto.Equal(tail, &restTail) {
		t.Fatalf("REST differs: %d %s", code, data)
	}
	if !strings.Contains(string(data), `"elapsed":"0.000001s"`) {
		t.Fatalf("REST elapsed: %s", data)
	}

	missing, err := client.GetJobOutput(ctx, &pb.GetJobOutputRequest{JobId: "3b4e28ba-2fa1-41d2-883f-0016d3cca427"})
	if status.Code(err) != codes.NotFound {
		t.Fatalf("unknown job: %v %v", missing, err)
	}
	if _, err := client.GetJobOutput(ctx, &pb.GetJobOutputRequest{JobId: job.JobId, Tail: 1, StartIndex: 1}); status.Code(err) != codes.InvalidArgument {
		t.Fatalf("tail with start: %v", err)
	}
}
