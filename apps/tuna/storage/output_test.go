package storage

import (
	"bytes"
	"errors"
	"math"
	"testing"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/output"
	"google.golang.org/protobuf/proto"
)

func outputCapture() *pb.OutputCapture {
	return &pb.OutputCapture{Stdout: pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED,
		Stderr: pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_TERMINAL, StartedAt: contract.Timestamp(1000)}
}

func outputFrame(seq uint64, size int, records uint64) OutputFrame {
	f := OutputFrame{Seq: seq, Capture: outputCapture()}
	if size > 0 {
		f.Data = bytes.Repeat([]byte{byte(seq)}, size)
		f.Stats = output.Stats{Records: int64(records), RawBytes: int64(size) * 8, Lines: int64(records)}
	}
	return f
}

func (f *fixture) claimed() (*pb.Job, *pb.SubmitJobRequest) {
	f.t.Helper()
	req := f.request()
	j := f.submit(req, contract.AdmissionNoWait, &Admission{}).Job
	f.write(func(tx *Tx) error { _, err := tx.Claim(j.JobId, j.Grant.GrantId, req.Runner); return err })
	return j, req
}

func (f *fixture) appendOutput(j *pb.Job, req *pb.SubmitJobRequest, frame OutputFrame) (bool, error) {
	var duplicate bool
	_, err := f.store.Write(f.ctx, func(tx *Tx) error {
		var err error
		duplicate, err = tx.AppendOutput(j.JobId, j.Grant.GrantId, req.Runner, frame)
		return err
	})
	return duplicate, err
}

func (f *fixture) outputSummary(id string) *pb.OutputSummary {
	f.t.Helper()
	var s *pb.OutputSummary
	if err := f.store.View(f.ctx, func(r *Reader) error { var err error; s, err = r.OutputSummary(id); return err }); err != nil {
		f.t.Fatal(err)
	}
	return s
}

func TestOutputSequencingAndIdentity(t *testing.T) {
	f := setup(t)
	j, req := f.claimed()
	if s := f.outputSummary(j.JobId); s != nil {
		t.Fatalf("summary before capture: %v", s)
	}
	if _, err := f.appendOutput(j, req, outputFrame(1, 10, 1)); !errors.Is(err, ErrOutputSequence) {
		t.Fatalf("gap: %v", err)
	}
	if dup, err := f.appendOutput(j, req, outputFrame(0, 10, 2)); dup || err != nil {
		t.Fatalf("first: %v %v", dup, err)
	}
	if dup, err := f.appendOutput(j, req, outputFrame(0, 10, 2)); !dup || err != nil {
		t.Fatalf("duplicate: %v %v", dup, err)
	}
	wrong := proto.Clone(req.Runner).(*pb.RunnerIncarnation)
	wrong.IncarnationId = "00000000-0000-4000-8000-000000000000"
	if _, err := f.store.Write(f.ctx, func(tx *Tx) error {
		_, err := tx.AppendOutput(j.JobId, j.Grant.GrantId, wrong, outputFrame(1, 10, 1))
		return err
	}); !errors.Is(err, ErrIdentity) {
		t.Fatalf("wrong runner: %v", err)
	}
	bad := outputFrame(1, 10, 1)
	bad.Capture.Stdout = pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_UNSPECIFIED
	if _, err := f.appendOutput(j, req, bad); err == nil {
		t.Fatal("unspecified mode accepted")
	}
	failed := outputFrame(1, 0, 0)
	failed.Final = true
	failed.Capture.Error = proto.String("pipe closed")
	if _, err := f.appendOutput(j, req, failed); err != nil {
		t.Fatal(err)
	}
	if _, err := f.appendOutput(j, req, outputFrame(2, 10, 1)); !errors.Is(err, ErrOutputSequence) {
		t.Fatalf("after final: %v", err)
	}
	s := f.outputSummary(j.JobId)
	if s.Complete || s.Capture.GetError() != "pipe closed" || s.Records != 2 || s.RawBytes != 80 || s.CompressedBytes != 10 ||
		s.StoredBytes != 10 || s.SkippedRecords != 0 {
		t.Fatalf("summary: %v", s)
	}
	// Admission keeps working after rejected frames.
	f.claimed()
}

func TestOutputCapKeepsHeadAndEvictsOldestTail(t *testing.T) {
	f := setup(t)
	j, req := f.claimed()
	const mib = 1 << 20
	for seq := uint64(0); seq < 8; seq++ {
		if _, err := f.appendOutput(j, req, outputFrame(seq, mib, 10)); err != nil {
			t.Fatalf("frame %d: %v", seq, err)
		}
	}
	final := outputFrame(8, 0, 0)
	final.Final = true
	if _, err := f.appendOutput(j, req, final); err != nil {
		t.Fatal(err)
	}
	s := f.outputSummary(j.JobId)
	if !s.Complete || s.Records != 80 || s.RawBytes != 64*mib || s.CompressedBytes != 8*mib || s.StoredBytes != 5*mib ||
		s.SkippedFromIndex != 10 || s.SkippedRecords != 30 || s.SkippedBytes != 24*mib || s.SkippedLines != 30 {
		t.Fatalf("summary: %v", s)
	}
	var frames []StoredFrame
	if err := f.store.View(f.ctx, func(r *Reader) error { var err error; frames, err = r.OutputFrameIndex(j.JobId); return err }); err != nil {
		t.Fatal(err)
	}
	var seqs []int64
	for _, frame := range frames {
		seqs = append(seqs, frame.Seq)
	}
	if want := []int64{0, 4, 5, 6, 7}; !equalInts(seqs, want) || frames[1].FirstRecord != 40 {
		t.Fatalf("retained %v %v", seqs, frames)
	}
}

func equalInts(a, b []int64) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func TestOutputExpiresAndDeletesWithHistory(t *testing.T) {
	f := setup(t)
	j, req := f.claimed()
	if _, err := f.appendOutput(j, req, outputFrame(0, 10, 1)); err != nil {
		t.Fatal(err)
	}
	f.write(func(tx *Tx) error { n, err := tx.ExpireOutput(math.MaxInt64); assertCount(t, n, 0); return err })
	f.write(func(tx *Tx) error {
		code := int64(1)
		root := &pb.ProcessIdentity{Pid: 2, StartTime: contract.Timestamp(3)}
		if err := tx.ReportFinished(j.JobId, j.Grant.GrantId, req.Runner, root, &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: &code}); err != nil {
			return err
		}
		if err := tx.Seal(j.JobId, j.Grant.GrantId, req.Runner, false); err != nil {
			return err
		}
		if err := tx.VerifyProcessExited(j.JobId, root); err != nil {
			return err
		}
		return tx.Release(j.JobId, "processes_exited")
	})
	if _, err := f.appendOutput(j, req, outputFrame(1, 10, 1)); err != nil {
		t.Fatalf("after finish: %v", err)
	}
	f.write(func(tx *Tx) error { n, err := tx.ExpireOutput(0); assertCount(t, n, 0); return err })
	f.write(func(tx *Tx) error { n, err := tx.ExpireOutput(math.MaxInt64); assertCount(t, n, 1); return err })
	s := f.outputSummary(j.JobId)
	if s.ExpiredAt == nil || s.StoredBytes != 20 || s.Records != 2 {
		t.Fatalf("expired summary: %v", s)
	}
	if _, err := f.appendOutput(j, req, outputFrame(2, 10, 1)); !errors.Is(err, ErrOutputSequence) {
		t.Fatalf("after expiry: %v", err)
	}
	f.write(func(tx *Tx) error { return tx.DeleteJob(j.JobId) })
	if err := f.store.View(f.ctx, func(r *Reader) error { _, err := r.OutputSummary(j.JobId); return err }); !errors.Is(err, ErrNotFound) {
		t.Fatalf("deleted: %v", err)
	}
	var rows int64
	if err := f.store.View(f.ctx, func(r *Reader) error {
		return r.scan("SELECT (SELECT count(*) FROM job_output)+(SELECT count(*) FROM job_output_frames)", nil, &rows)
	}); err != nil || rows != 0 {
		t.Fatalf("rows %d %v", rows, err)
	}
}

func assertCount(t *testing.T, got, want int) {
	t.Helper()
	if got != want {
		t.Errorf("count %d, want %d", got, want)
	}
}
