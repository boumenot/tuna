package storage

import (
	"database/sql"
	"errors"
	"fmt"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/output"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// ErrOutputSequence rejects an output frame after a gap or the final frame.
var ErrOutputSequence = errors.New("output frame out of sequence")

// OutputFrame is one decoded-and-validated frame offered for storage.
type OutputFrame struct {
	Seq     uint64
	Data    []byte // compressed; empty for none
	Stats   output.Stats
	Capture *pb.OutputCapture
	Final   bool
}

// StoredFrame is a retained frame's position and compressed data.
type StoredFrame struct {
	Seq         int64
	FirstRecord uint64
	Records     uint64
	Data        []byte
}

var outputModes = map[pb.OutputCaptureMode]string{
	pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_CAPTURED:  "captured",
	pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_TERMINAL:  "terminal",
	pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_OPTED_OUT: "opted_out",
}

func outputMode(text string) pb.OutputCaptureMode {
	for mode, name := range outputModes {
		if name == text {
			return mode
		}
	}
	return pb.OutputCaptureMode_OUTPUT_CAPTURE_MODE_UNSPECIFIED
}

// AppendOutput stores one frame from the grant's assigned runner and
// evicts the oldest non-head frames beyond the cap. A sequence already
// stored is a duplicate.
func (tx *Tx) AppendOutput(id, grant string, runner *pb.RunnerIncarnation, f OutputFrame) (duplicate bool, err error) {
	// Validate before writing: a failed statement would make the store's
	// failure sticky and stop admission for observational output.
	c := f.Capture
	stdout, okOut := outputModes[c.GetStdout()]
	stderr, okErr := outputModes[c.GetStderr()]
	switch {
	case !okOut || !okErr:
		return false, errors.New("output capture modes are required")
	case c.GetStartedAt().CheckValid() != nil:
		return false, errors.New("output capture start time is required")
	case c.Error != nil && (len(*c.Error) == 0 || len(*c.Error) > 4096):
		return false, errors.New("output capture error must be 1 to 4096 bytes")
	case len(f.Data) > output.MaxFrameBytes || (len(f.Data) == 0) != (f.Stats.Records == 0):
		return false, errors.New("invalid output frame")
	case f.Seq > 1<<62:
		return false, ErrOutputSequence
	}
	_, res, err := tx.assigned(id, grant, runner)
	if err != nil {
		return false, err
	}
	if res.ClaimedAt == nil {
		return false, ErrTransition
	}
	var nextSeq, records, headBytes, stored int64
	var final, headClosed bool
	var expired sql.NullInt64
	err = tx.scan(`SELECT next_seq, final, records, head_bytes, head_closed, stored_bytes, expired_at_ns
		FROM job_output WHERE job_id=?`, []any{id}, &nextSeq, &final, &records, &headBytes, &headClosed, &stored, &expired)
	exists := err == nil
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return false, err
	}
	seq := int64(f.Seq)
	if exists && seq < nextSeq {
		return true, nil
	}
	if seq != nextSeq || final || expired.Valid {
		return false, ErrOutputSequence
	}
	size := int64(len(f.Data))
	head := false
	if size > 0 && !headClosed {
		head = headBytes+size <= output.HeadBytes
		headClosed = !head
	}
	var headAdd int64
	if head {
		headAdd = size
	}
	// Evict before adding so stored_bytes never exceeds the cap; a head
	// prefix of at most 1 MiB plus one frame of at most 4 MiB always fits.
	for stored+size > output.StoredCapBytes {
		var evict, first, count, raw, lines, length int64
		if err := tx.scan(`SELECT seq, first_record, records, raw_bytes, lines, length(data) FROM job_output_frames
			WHERE job_id=? AND head=0 ORDER BY seq LIMIT 1`, []any{id}, &evict, &first, &count, &raw, &lines, &length); err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				return false, fmt.Errorf("output for job %s exceeds its cap without evictable frames", id)
			}
			return false, err
		}
		if err := tx.exec("DELETE FROM job_output_frames WHERE job_id=? AND seq=?", id, evict); err != nil {
			return false, err
		}
		if err := tx.exec(`UPDATE job_output SET stored_bytes=stored_bytes-?2,
				skipped_from_record=CASE WHEN skipped_records=0 THEN ?3 ELSE skipped_from_record END,
				skipped_records=skipped_records+?4, skipped_bytes=skipped_bytes+?5, skipped_lines=skipped_lines+?6
			WHERE job_id=?1`, id, length, first, count, raw, lines); err != nil {
			return false, err
		}
		stored -= length
	}
	startedAt := c.StartedAt.AsTime().UnixNano()
	if !exists {
		err = tx.exec(`INSERT INTO job_output (job_id, stdout_mode, stderr_mode, started_at_ns, capture_error,
				next_seq, final, records, raw_bytes, lines, compressed_bytes, stored_bytes, head_bytes, head_closed,
				skipped_from_record, skipped_records, skipped_bytes, skipped_lines, updated_at_ns)
			VALUES (?1,?2,?3,?4,?5,1,?6,?7,?8,?9,?10,?10,?11,?12,0,0,0,0,?13)`,
			id, stdout, stderr, startedAt, c.Error, f.Final, f.Stats.Records, f.Stats.RawBytes, f.Stats.Lines,
			size, headAdd, headClosed, tx.at)
	} else {
		err = tx.exec(`UPDATE job_output SET stdout_mode=?2, stderr_mode=?3, started_at_ns=?4,
				capture_error=coalesce(capture_error, ?5), next_seq=next_seq+1, final=?6,
				records=records+?7, raw_bytes=raw_bytes+?8, lines=lines+?9,
				compressed_bytes=compressed_bytes+?10, stored_bytes=stored_bytes+?10,
				head_bytes=head_bytes+?11, head_closed=?12, updated_at_ns=?13
			WHERE job_id=?1`,
			id, stdout, stderr, startedAt, c.Error, f.Final, f.Stats.Records, f.Stats.RawBytes, f.Stats.Lines,
			size, headAdd, headClosed, tx.at)
	}
	if err != nil {
		return false, err
	}
	if size == 0 {
		return false, nil
	}
	if err := tx.exec(`INSERT INTO job_output_frames (job_id, seq, first_record, records, raw_bytes, lines, head, data)
		VALUES (?,?,?,?,?,?,?,?)`, id, seq, records, f.Stats.Records, f.Stats.RawBytes, f.Stats.Lines, head, f.Data); err != nil {
		return false, err
	}
	return false, nil
}

// OutputSummary returns the job's capture summary, or nil when none was
// recorded. It returns ErrNotFound for an unknown job.
func (r *Reader) OutputSummary(id string) (*pb.OutputSummary, error) {
	var exists bool
	if err := r.scan("SELECT EXISTS(SELECT 1 FROM jobs WHERE id=?)", []any{id}, &exists); err != nil {
		return nil, err
	}
	if !exists {
		return nil, ErrNotFound
	}
	var stdout, stderr string
	var captureError sql.NullString
	var expired sql.NullInt64
	var startedAt int64
	var final bool
	s := &pb.OutputSummary{}
	err := r.scan(`SELECT stdout_mode, stderr_mode, started_at_ns, capture_error, final, records, raw_bytes, lines,
			compressed_bytes, stored_bytes, skipped_from_record, skipped_records, skipped_bytes, skipped_lines, expired_at_ns
		FROM job_output WHERE job_id=?`, []any{id}, &stdout, &stderr, &startedAt, &captureError, &final, &s.Records,
		&s.RawBytes, &s.Lines, &s.CompressedBytes, &s.StoredBytes, &s.SkippedFromIndex, &s.SkippedRecords,
		&s.SkippedBytes, &s.SkippedLines, &expired)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	s.Capture = &pb.OutputCapture{Stdout: outputMode(stdout), Stderr: outputMode(stderr), StartedAt: nsTimestamp(startedAt)}
	if captureError.Valid {
		s.Capture.Error = &captureError.String
	}
	s.Complete = final && !captureError.Valid
	if expired.Valid {
		s.ExpiredAt = nsTimestamp(expired.Int64)
	}
	return s, nil
}

// OutputFrameIndex lists retained frames in sequence order, without data.
func (r *Reader) OutputFrameIndex(id string) ([]StoredFrame, error) {
	rows, err := r.q.QueryContext(r.ctx, `SELECT seq, first_record, records FROM job_output_frames
		WHERE job_id=? ORDER BY seq`, id)
	if err != nil {
		r.err = errors.Join(r.err, err)
		return nil, err
	}
	var frames []StoredFrame
	for rows.Next() {
		var f StoredFrame
		if err = rows.Scan(&f.Seq, &f.FirstRecord, &f.Records); err != nil {
			break
		}
		frames = append(frames, f)
	}
	if err = errors.Join(err, rows.Err(), rows.Close()); err != nil {
		r.err = errors.Join(r.err, err)
	}
	return frames, err
}

// OutputFrameData returns one retained frame's compressed data.
func (r *Reader) OutputFrameData(id string, seq int64) ([]byte, error) {
	var data []byte
	err := r.scan("SELECT data FROM job_output_frames WHERE job_id=? AND seq=?", []any{id, seq}, &data)
	return data, err
}

// ExpireOutput deletes the retained frames of jobs that finished before
// cutoff, keeping their summaries and sizes.
func (tx *Tx) ExpireOutput(cutoff int64) (int, error) {
	ids, err := tx.ids(`SELECT o.job_id FROM job_output o JOIN jobs j ON j.id=o.job_id
		WHERE o.expired_at_ns IS NULL AND j.state='finished' AND j.finished_at_ns<?`, cutoff)
	if err != nil {
		return 0, err
	}
	for _, id := range ids {
		if err := tx.exec("DELETE FROM job_output_frames WHERE job_id=?", id); err != nil {
			return 0, err
		}
		if err := tx.exec("UPDATE job_output SET expired_at_ns=?, updated_at_ns=? WHERE job_id=?", tx.at, tx.at, id); err != nil {
			return 0, err
		}
	}
	return len(ids), nil
}

func nsTimestamp(ns int64) *timestamppb.Timestamp { return contract.Timestamp(ns) }
