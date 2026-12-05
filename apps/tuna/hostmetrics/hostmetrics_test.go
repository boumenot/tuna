package hostmetrics

import (
	"errors"
	"math"
	"testing"
	"time"
)

type fakeSource struct {
	cpu    CPUCounters
	cpuErr error
	mem    Memory
	memErr error
}

func (f *fakeSource) CPU() (CPUCounters, error) { return f.cpu, f.cpuErr }
func (f *fakeSource) Memory() (Memory, error)   { return f.mem, f.memErr }

func TestBusyPercent(t *testing.T) {
	for _, c := range []struct {
		name      string
		prev, cur CPUCounters
		want      float64
		ok        bool
	}{
		{"advance", CPUCounters{10, 10, 64}, CPUCounters{40, 80, 64}, 30, true},
		{"reset", CPUCounters{100, 100, 64}, CPUCounters{10, 200, 64}, 0, false},
		{"stalled", CPUCounters{1, 1, 64}, CPUCounters{1, 1, 64}, 0, false},
		{"wrap32", CPUCounters{math.MaxUint32 - 9, 5, 32}, CPUCounters{10, 25, 32}, 50, true},
		{"width change", CPUCounters{1, 1, 32}, CPUCounters{2, 2, 64}, 0, false},
		{"out of range", CPUCounters{1 << 33, 1, 32}, CPUCounters{1, 2, 32}, 0, false},
	} {
		got, ok := BusyPercent(c.prev, c.cur)
		if ok != c.ok || (ok && math.Abs(got-c.want) > 1e-9) {
			t.Errorf("%s: got %v %v, want %v %v", c.name, got, ok, c.want, c.ok)
		}
	}
}

func TestSamplerLeavesCPUUnsetWithoutComparableReading(t *testing.T) {
	src := &fakeSource{cpu: CPUCounters{0, 0, 64}, mem: Memory{100, 40}}
	s := NewSampler(src)
	t0 := time.Now()
	first, ok := s.Sample(t0, "boot")
	if !ok || first.CPUBusyPercent != nil || *first.MemoryAvailableBytes != 40 || first.Interval != Interval {
		t.Fatalf("first sample: %+v %v", first, ok)
	}
	src.cpu = CPUCounters{30, 30, 64}
	second, _ := s.Sample(t0.Add(time.Minute), "boot")
	if second.CPUBusyPercent == nil || *second.CPUBusyPercent != 50 || second.Interval != time.Minute {
		t.Fatalf("second sample: %+v", second)
	}
	src.cpu = CPUCounters{60, 60, 64}
	if gap, _ := s.Sample(t0.Add(time.Minute+MaxCPUInterval+time.Second), "boot"); gap.CPUBusyPercent != nil {
		t.Fatal("long gap produced a busy share")
	}
	src.cpu = CPUCounters{70, 70, 64}
	if reboot, _ := s.Sample(t0.Add(3*time.Minute), "other"); reboot.CPUBusyPercent != nil {
		t.Fatal("boot change produced a busy share")
	}
	src.cpu = CPUCounters{80, 80, 64}
	if unknown, _ := s.Sample(t0.Add(4*time.Minute), ""); unknown.CPUBusyPercent != nil {
		t.Fatal("unknown boot produced a busy share")
	}
	src.cpu = CPUCounters{90, 90, 64}
	s.Sample(t0.Add(5*time.Minute), "boot")
	src.cpu = CPUCounters{1, 1, 64}
	if reset, _ := s.Sample(t0.Add(6*time.Minute), "boot"); reset.CPUBusyPercent != nil {
		t.Fatal("counter reset produced a busy share")
	}
}

func TestSamplerReportsNothingWhenUnavailable(t *testing.T) {
	src := &fakeSource{cpuErr: ErrUnavailable, memErr: errors.New("no")}
	s := NewSampler(src)
	if _, ok := s.Sample(time.Now(), "b"); ok {
		t.Fatal("sample without metrics")
	}
	src.memErr, src.mem = nil, Memory{10, 11}
	if _, ok := s.Sample(time.Now(), "b"); ok {
		t.Fatal("inconsistent memory accepted")
	}
}

func TestParseProcStat(t *testing.T) {
	got, err := ParseProcStat("cpu  1 2 3 4 5 6 7 8 9 10\ncpu0 1 1 1 1 1 1 1 1\n")
	if err != nil || got != (CPUCounters{Busy: 1 + 2 + 3 + 6 + 7 + 8, Idle: 9, Bits: 64}) {
		t.Fatalf("got %+v %v", got, err)
	}
	if _, err := ParseProcStat("cpu0 1 2 3 4\n"); err == nil {
		t.Fatal("missing aggregate line accepted")
	}
}

func TestParseMeminfo(t *testing.T) {
	got, err := ParseMeminfo("MemTotal: 4 kB\nMemFree: 1 kB\nMemAvailable: 2 kB\n")
	if err != nil || got != (Memory{4096, 2048}) {
		t.Fatalf("got %+v %v", got, err)
	}
	if _, err := ParseMeminfo("MemTotal: 4 kB\n"); err == nil {
		t.Fatal("missing MemAvailable accepted")
	}
}
