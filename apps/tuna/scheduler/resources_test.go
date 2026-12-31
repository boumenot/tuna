package scheduler

import (
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

func TestParseDarwinSample(t *testing.T) {
	s, err := ParseDarwinSample("34359738368\n{ 2.50 2.00 1.50 }\n40\n", 10)
	if err != nil {
		t.Fatal(err)
	}
	if s.TotalMemoryBytes != 34359738368 || s.AvailableMemoryBytes != 34359738368*40/100 ||
		s.LoadAverage1m != 2.5 || s.CPULoadPercent != 25 {
		t.Fatalf("sample = %+v", s)
	}
	for _, bad := range []string{
		"", "0\n{ 1 1 1 }\n40", "1\n{ x 1 1 }\n40", "1\n{ 1 1 1 }\n101",
		"1\n{ 1 1 }\n40", "1\n{ 1 NaN 1 }\n40", "1\n{ 1 1 +Inf }\n40", "1\n{ 1 1 1 }",
	} {
		if _, err := ParseDarwinSample(bad, 10); err == nil {
			t.Errorf("parsed %q", bad)
		}
	}
}

func TestParseLinuxSample(t *testing.T) {
	meminfo := "MemTotal:       32768000 kB\nMemFree:         1000000 kB\nMemAvailable:   16384000 kB\nBuffers:          100 kB\n"
	s, err := ParseLinuxSample(meminfo, "2.50 2.00 1.50 3/900 12345\n", 10)
	if err != nil {
		t.Fatal(err)
	}
	if s.TotalMemoryBytes != 32768000*1024 || s.AvailableMemoryBytes != 16384000*1024 || s.FreeMemoryPercent() != 50 ||
		s.LoadAverage1m != 2.5 || s.LoadAverage5m != 2 || s.LoadAverage15m != 1.5 || s.CPULoadPercent != 25 {
		t.Fatalf("sample = %+v", s)
	}
	const load = "1 1 1 1/1 1"
	for _, bad := range []struct{ meminfo, loadavg string }{
		{"MemTotal: 100 kB\nMemFree: 50 kB\n", load},
		{"MemAvailable: 50 kB\n", load},
		{"MemTotal: 0 kB\nMemAvailable: 0 kB\n", load},
		{"MemTotal: 100 kB\nMemAvailable: 101 kB\n", load},
		{"MemTotal: 100 MB\nMemAvailable: 50 kB\n", load},
		{"MemTotal: x kB\nMemAvailable: 50 kB\n", load},
		{"MemTotal: 18446744073709551615 kB\nMemAvailable: 50 kB\n", load},
		{"MemTotal: 100 kB\nMemAvailable: 50 kB\n", "1 1"},
		{"MemTotal: 100 kB\nMemAvailable: 50 kB\n", "1 NaN 1 1/1 1"},
		{"MemTotal: 100 kB\nMemAvailable: 50 kB\n", "-1 1 1 1/1 1"},
	} {
		if _, err := ParseLinuxSample(bad.meminfo, bad.loadavg, 10); err == nil {
			t.Errorf("parsed %q %q", bad.meminfo, bad.loadavg)
		}
	}
	if _, err := ParseLinuxSample(meminfo, load, 0); err == nil {
		t.Error("parsed with no processors")
	}
}

func TestDarwinSampleRetainsAllLoadAverages(t *testing.T) {
	sample, err := ParseDarwinSample("34359738368\n{ 2.50 2.00 1.50 }\n40\n", 10)
	if err != nil {
		t.Fatal(err)
	}
	if sample.LoadAverage1m != 2.5 || sample.LoadAverage5m != 2 || sample.LoadAverage15m != 1.5 ||
		sample.CPULoadPercent != 25 {
		t.Fatalf("sample = %+v", sample)
	}
}

func TestSharingUsesOnlyOneMinuteLoad(t *testing.T) {
	c := DefaultConfig(2)
	for _, tt := range []struct {
		loads string
		allow bool
	}{
		{"{ 1 50 100 }", true},
		{"{ 10 0 0 }", true},
		{"{ 10.1 0 0 }", false},
	} {
		sample, err := ParseDarwinSample("1000\n"+tt.loads+"\n90\n", 10)
		if err != nil {
			t.Fatal(err)
		}
		if allowed := c.sharing(&sample, time.Minute).Allowed; allowed != tt.allow {
			t.Errorf("loads %s: allow = %t", tt.loads, allowed)
		}
	}
}

func TestSharingRefusalKeepsCheckOrderAndThresholds(t *testing.T) {
	c := DefaultConfig(4)
	ok := &Sample{TotalMemoryBytes: 100, AvailableMemoryBytes: 25, CPULoadPercent: 100}
	if r := c.sharing(ok, time.Minute); !r.Allowed {
		t.Fatalf("boundary sample refused: %v", r.Block)
	}
	if r := c.sharing(ok, time.Minute-time.Nanosecond); r.Block.GetCheck() != pb.ResourceBlock_SETTLING ||
		r.Block.GetSettleInterval().AsDuration() != time.Minute {
		t.Fatalf("settle not first: %v", r.Block)
	}
	if r := c.sharing(nil, time.Minute); r.Block.GetCheck() != pb.ResourceBlock_SAMPLE_UNAVAILABLE {
		t.Fatalf("missing sample allowed: %v", r.Block)
	}
	lowMemory := &Sample{TotalMemoryBytes: 100, AvailableMemoryBytes: 24, CPULoadPercent: 101}
	if r := c.sharing(lowMemory, time.Minute).Block; r.GetCheck() != pb.ResourceBlock_FREE_MEMORY ||
		r.GetObservedPercent() != 24 || r.GetThresholdPercent() != 25 {
		t.Fatalf("memory check = %v", r)
	}
	lowMemory.AvailableMemoryBytes = 90
	if r := c.sharing(lowMemory, time.Minute).Block; r.GetCheck() != pb.ResourceBlock_CPU_LOAD ||
		r.GetObservedPercent() != 101 || r.GetThresholdPercent() != 100 {
		t.Fatalf("CPU check = %v", r)
	}
}

func TestDefaultCapacityMatchesV1(t *testing.T) {
	for _, c := range []struct {
		cpus int
		mem  uint64
		want uint32
	}{{4, 8 << 30, 2}, {12, 32 << 30, 4}, {30, 24 << 30, 6}, {64, 512 << 30, 8}} {
		if got := DefaultCapacity(c.cpus, c.mem); got != c.want {
			t.Errorf("DefaultCapacity(%d, %d) = %d, want %d", c.cpus, c.mem, got, c.want)
		}
	}
}
