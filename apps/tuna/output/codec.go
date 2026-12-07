// Package output encodes and decodes captured job output frames: zstd
// frames of serialized OutputFrame messages (see docs/tuna.proto).
package output

import (
	"errors"
	"fmt"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/klauspost/compress/zstd"
	"google.golang.org/protobuf/proto"
)

const (
	// MaxFrameBytes bounds one frame both compressed and decompressed.
	MaxFrameBytes = 4 << 20
	// MaxRecordBytes splits longer lines into several records.
	MaxRecordBytes = 64 << 10
	// FlushRawBytes is the raw output size at which a runner flushes a frame.
	FlushRawBytes = 1 << 20
	// StoredCapBytes caps a job's retained compressed frames.
	StoredCapBytes = 5 << 20
	// HeadBytes is the compressed prefix kept when the cap evicts frames.
	HeadBytes = 1 << 20
)

var (
	encoder, _ = zstd.NewWriter(nil, zstd.WithEncoderConcurrency(1), zstd.WithEncoderLevel(zstd.SpeedDefault))
	decoder, _ = zstd.NewReader(nil, zstd.WithDecoderConcurrency(0), zstd.WithDecoderMaxMemory(MaxFrameBytes),
		zstd.WithDecoderMaxWindow(MaxFrameBytes))
)

// Stats are the raw counts of a frame's records.
type Stats struct {
	Records  int64
	RawBytes int64 // record bytes plus one per newline
	Lines    int64 // newline-terminated records
}

// Count returns the raw counts of records.
func Count(records []*pb.OutputRecord) Stats {
	var s Stats
	for _, r := range records {
		s.Records++
		s.RawBytes += int64(len(r.Data))
		if r.Newline {
			s.RawBytes++
			s.Lines++
		}
	}
	return s
}

// Encode compresses records as one independent zstd frame.
func Encode(records []*pb.OutputRecord) ([]byte, error) {
	if len(records) == 0 {
		return nil, nil
	}
	raw, err := proto.Marshal(&pb.OutputFrame{Records: records})
	if err != nil {
		return nil, err
	}
	if len(raw) > MaxFrameBytes {
		return nil, fmt.Errorf("output frame of %d bytes exceeds %d", len(raw), MaxFrameBytes)
	}
	return encoder.EncodeAll(raw, nil), nil
}

// Decode decompresses and validates a frame produced by Encode. Empty data
// is a frame without records.
func Decode(data []byte) ([]*pb.OutputRecord, Stats, error) {
	if len(data) == 0 {
		return nil, Stats{}, nil
	}
	if len(data) > MaxFrameBytes {
		return nil, Stats{}, fmt.Errorf("compressed frame exceeds %d bytes", MaxFrameBytes)
	}
	raw, err := decoder.DecodeAll(data, nil)
	if err != nil {
		return nil, Stats{}, fmt.Errorf("decompress output frame: %w", err)
	}
	if len(raw) > MaxFrameBytes {
		return nil, Stats{}, fmt.Errorf("decompressed frame exceeds %d bytes", MaxFrameBytes)
	}
	var frame pb.OutputFrame
	if err := proto.Unmarshal(raw, &frame); err != nil {
		return nil, Stats{}, fmt.Errorf("decode output frame: %w", err)
	}
	if len(frame.Records) == 0 {
		return nil, Stats{}, errors.New("output frame has no records")
	}
	for _, r := range frame.Records {
		switch {
		case r.Stream != pb.OutputStream_OUTPUT_STREAM_STDOUT && r.Stream != pb.OutputStream_OUTPUT_STREAM_STDERR:
			return nil, Stats{}, errors.New("output record has no stream")
		case r.ElapsedNs < 0:
			return nil, Stats{}, errors.New("output record has a negative elapsed time")
		case len(r.Data) > MaxRecordBytes:
			return nil, Stats{}, fmt.Errorf("output record exceeds %d bytes", MaxRecordBytes)
		case len(r.Data) == 0 && !r.Newline:
			return nil, Stats{}, errors.New("output record is empty")
		}
	}
	return frame.Records, Count(frame.Records), nil
}
