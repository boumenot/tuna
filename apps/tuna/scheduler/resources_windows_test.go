//go:build windows

package scheduler

import (
	"context"
	"math"
	"testing"
)

func TestWindowsResourcesHaveMemoryAndNoLoadAverage(t *testing.T) {
	sample, err := (&WindowsSampler{}).Sample(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if sample.TotalMemoryBytes == 0 || sample.AvailableMemoryBytes > sample.TotalMemoryBytes {
		t.Fatalf("invalid memory sample: %+v", sample)
	}
	if !sample.LoadAverageUnavailable || math.IsNaN(sample.CPULoadPercent) || sample.CPULoadPercent < 0 || sample.CPULoadPercent > 100 {
		t.Fatalf("invalid Windows CPU/load availability: %+v", sample)
	}
	h, _ := launchHarness(t, 1, &fakeProbe{})
	h.s.lastSample = &sample
	snapshot, err := h.s.Snapshot(h.ctx)
	if err != nil {
		t.Fatal(err)
	}
	if snapshot.Status.FreeMemoryBytes == nil || snapshot.Status.LoadAverage_1M != nil ||
		snapshot.Status.LoadAverage_5M != nil || snapshot.Status.LoadAverage_15M != nil {
		t.Fatalf("Windows status invented Unix load averages: %v", snapshot.Status)
	}
	if snapshot.Status.CpuLoadPercent == nil || snapshot.Status.GetCpuLoadPercent() != sample.CPULoadPercent {
		t.Fatalf("Windows status lost sampled CPU utilization: %v", snapshot.Status)
	}
}
