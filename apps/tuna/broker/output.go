package broker

import (
	"context"
	"errors"
	"strings"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/output"
	"github.com/boumenot/tuna/apps/tuna/storage"
	"google.golang.org/grpc/codes"
	"google.golang.org/protobuf/types/known/durationpb"
)

const (
	// OutputRetention is how long captured output outlives its job's finish.
	OutputRetention = 30 * 24 * time.Hour

	defaultOutputLimit = 1000
	maxOutputLimit     = 10000
	// maxOutputResponse bounds the text in one GetJobOutput page.
	maxOutputResponse = 2 << 20
)

// AppendOutput stores one captured-output frame from the job's runner.
func (b *Runner) AppendOutput(ctx context.Context, req *pb.AppendOutputRequest) (*pb.AppendOutputResponse, error) {
	if err := validGrant(req.GetJobId(), req.GetGrantId(), req.GetRunner()); err != nil {
		return nil, err
	}
	c := req.Capture
	validMode := func(m pb.OutputCaptureMode) bool {
		return m >= pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED && m <= pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT
	}
	switch {
	case c == nil:
		return nil, invalid("capture", "capture is required")
	case !validMode(c.Stdout):
		return nil, invalid("capture.stdout", "a capture mode is required")
	case !validMode(c.Stderr):
		return nil, invalid("capture.stderr", "a capture mode is required")
	case c.StartedAt.CheckValid() != nil:
		return nil, invalid("capture.started_at", "a valid start time is required")
	case c.Error != nil && (len(*c.Error) == 0 || len(*c.Error) > 4096):
		return nil, invalid("capture.error", "must be 1 to 4096 bytes when set")
	case req.Sequence > 1<<62:
		return nil, invalid("sequence", "out of range")
	}
	_, stats, err := output.Decode(req.Data)
	if err != nil {
		return nil, invalid("data", err.Error())
	}
	duplicate, err := b.sched.AppendOutput(ctx, req.JobId, req.GrantId, req.Runner, storage.OutputFrame{
		Seq: req.Sequence, Data: req.Data, Stats: stats, Capture: c, Final: req.Final})
	if errors.Is(err, storage.ErrOutputSequence) {
		return nil, contract.Error(codes.FailedPrecondition, pb.ErrorReason_REPORT_CONFLICT, err.Error(), nil)
	}
	if err != nil {
		return nil, b.lifecycleError(ctx, req.JobId, req.GrantId, req.Runner, err)
	}
	return &pb.AppendOutputResponse{Duplicate: duplicate}, nil
}

// GetJobOutput serves decompressed captured output. It reads a consistent
// snapshot and does not take the scheduler lock.
func (c *Control) GetJobOutput(ctx context.Context, req *pb.GetJobOutputRequest) (*pb.GetJobOutputResponse, error) {
	if req == nil {
		return nil, invalid("request", "request is required")
	}
	if err := validID(req.JobId, "job_id"); err != nil {
		return nil, err
	}
	limit := int(req.Limit)
	switch {
	case req.Limit > maxOutputLimit:
		return nil, invalid("limit", "must be at most 10000")
	case req.Tail > maxOutputLimit:
		return nil, invalid("tail", "must be at most 10000")
	case req.Tail > 0 && req.StartIndex > 0:
		return nil, invalid("tail", "tail and start_index are exclusive")
	case req.Stream > pb.OutputStream_OUTPUT_STREAM_STDERR:
		return nil, invalid("stream", "unknown stream")
	case limit == 0:
		limit = defaultOutputLimit
	}
	resp := &pb.GetJobOutputResponse{}
	err := c.store.View(ctx, func(r *storage.Reader) error {
		summary, err := r.OutputSummary(req.JobId)
		if err != nil || summary == nil {
			return err
		}
		resp.Summary = summary
		frames, err := r.OutputFrameIndex(req.JobId)
		if err != nil {
			return err
		}
		read := func(f storage.StoredFrame) ([]*pb.OutputRecord, error) {
			data, err := r.OutputFrameData(req.JobId, f.Seq)
			if err != nil {
				return nil, err
			}
			records, _, err := output.Decode(data)
			if err == nil && uint64(len(records)) != f.Records {
				err = errors.New("stored output frame disagrees with its index")
			}
			return records, err
		}
		started := summary.Capture.StartedAt.AsTime()
		line := func(index uint64, rec *pb.OutputRecord) *pb.OutputLine {
			elapsed := time.Duration(rec.ElapsedNs)
			return &pb.OutputLine{Index: index, Stream: rec.Stream, Elapsed: durationpb.New(elapsed),
				At: contract.Timestamp(started.Add(elapsed).UnixNano()), Text: strings.ToValidUTF8(string(rec.Data), "\uFFFD"),
				Newline: rec.Newline}
		}
		match := func(rec *pb.OutputRecord) bool {
			return req.Stream == pb.OutputStream_OUTPUT_STREAM_UNSPECIFIED || rec.Stream == req.Stream
		}
		if req.Tail > 0 {
			// Walk frames from the end until enough matching records are found.
			var lines []*pb.OutputLine
			size := 0
			for i := len(frames) - 1; i >= 0 && len(lines) < int(req.Tail) && size < maxOutputResponse; i-- {
				records, err := read(frames[i])
				if err != nil {
					return err
				}
				for j := len(records) - 1; j >= 0 && len(lines) < int(req.Tail) && size < maxOutputResponse; j-- {
					if match(records[j]) {
						l := line(frames[i].FirstRecord+uint64(j), records[j])
						size += len(l.Text)
						lines = append(lines, l)
					}
				}
			}
			for i, j := 0, len(lines)-1; i < j; i, j = i+1, j-1 {
				lines[i], lines[j] = lines[j], lines[i]
			}
			resp.Lines = lines
			if len(frames) > 0 {
				last := frames[len(frames)-1]
				resp.NextIndex = last.FirstRecord + last.Records
			}
			return nil
		}
		size := 0
		resp.NextIndex = req.StartIndex
		for _, f := range frames {
			end := f.FirstRecord + f.Records
			if end <= req.StartIndex {
				continue
			}
			if len(resp.Lines) >= limit || size >= maxOutputResponse {
				resp.More = true
				return nil
			}
			records, err := read(f)
			if err != nil {
				return err
			}
			for j, rec := range records {
				index := f.FirstRecord + uint64(j)
				if index < req.StartIndex {
					continue
				}
				if len(resp.Lines) >= limit || size >= maxOutputResponse {
					resp.More = true
					return nil
				}
				resp.NextIndex = index + 1
				if match(rec) {
					l := line(index, rec)
					size += len(l.Text)
					resp.Lines = append(resp.Lines, l)
				}
			}
		}
		return nil
	})
	if err != nil {
		return nil, controlError(err)
	}
	return resp, nil
}
