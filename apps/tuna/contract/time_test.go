package contract

import (
	"math"
	"testing"

	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/types/known/durationpb"
	"google.golang.org/protobuf/types/known/timestamppb"
)

func TestTimestampPreservesUnixNanoseconds(t *testing.T) {
	for _, want := range []int64{math.MinInt64, -1, 0, 1, 1764121200123456789, math.MaxInt64} {
		got, err := UnixNano(Timestamp(want))
		if err != nil || got != want {
			t.Errorf("round trip %d = %d, %v", want, got, err)
		}
	}
	for _, invalid := range []*timestamppb.Timestamp{
		nil, {Seconds: 9223372036, Nanos: 854775808}, {Seconds: -9223372037, Nanos: 145224191},
		{Seconds: 0, Nanos: -1},
	} {
		if _, err := UnixNano(invalid); err == nil {
			t.Errorf("accepted out-of-range timestamp %v", invalid)
		}
	}
}

func TestDurationMillisecondPrecision(t *testing.T) {
	for _, want := range []int64{-1234, 0, 1, 1234} {
		got, err := Milliseconds(MillisecondDuration(want))
		if err != nil || got != want {
			t.Errorf("round trip %d = %d, %v", want, got, err)
		}
	}
	for _, invalid := range []*durationpb.Duration{
		nil, {Nanos: 1}, {Seconds: 1, Nanos: -1}, {Seconds: 315576000001},
	} {
		if _, err := Milliseconds(invalid); err == nil {
			t.Errorf("accepted invalid or sub-millisecond duration %v", invalid)
		}
	}
}

func TestRunningFor(t *testing.T) {
	now := time.Date(2027, 1, 1, 15, 16, 0, 0, time.UTC)
	admitted := Timestamp(now.Add(-3*time.Hour - 13*time.Minute).UnixNano())
	started := Timestamp(now.Add(-3*time.Hour - 12*time.Minute).UnixNano())
	for _, tt := range []struct {
		name string
		job  *pb.Job
		want time.Duration
	}{
		{"started", &pb.Job{AdmittedAt: admitted, StartedAt: started}, 3*time.Hour + 12*time.Minute},
		{"admitted only", &pb.Job{AdmittedAt: admitted}, 3*time.Hour + 13*time.Minute},
		{"neither", &pb.Job{}, 0},
		{"clock behind start", &pb.Job{StartedAt: Timestamp(now.Add(time.Minute).UnixNano())}, 0},
	} {
		if got := RunningFor(tt.job, now); got != tt.want {
			t.Errorf("%s: RunningFor = %v, want %v", tt.name, got, tt.want)
		}
	}
}
