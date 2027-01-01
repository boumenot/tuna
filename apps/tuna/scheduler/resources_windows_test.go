//go:build windows

package scheduler

import (
	"context"
	"math"
	"testing"
	"time"
)

func TestWindowsResourcesWarmUpAndProjectLoad(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	sampler := &WindowsSampler{}
	defer cancel()
	startup, err := sampler.Sample(ctx)
	if err != nil || !startup.LoadAverageUnavailable || startup.TotalMemoryBytes == 0 {
		t.Fatalf("startup sample: %+v, %v", startup, err)
	}
	updated := make(chan struct{}, 1)
	done := make(chan struct{})
	go func() {
		defer close(done)
		sampler.run(ctx, func() {
			select {
			case updated <- struct{}{}:
			default:
			}
		}, t.Logf)
	}()
	defer func() { cancel(); <-done }()
	var sample Sample
	for {
		select {
		case <-ctx.Done():
			t.Fatal("Windows CPU load never became available")
		case <-updated:
		}
		sample, err = sampler.Sample(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if !sample.LoadAverageUnavailable {
			break
		}
	}
	if sample.TotalMemoryBytes == 0 || sample.AvailableMemoryBytes > sample.TotalMemoryBytes {
		t.Fatalf("invalid memory sample: %+v", sample)
	}
	for _, load := range []float64{sample.LoadAverage1m, sample.LoadAverage5m, sample.LoadAverage15m, sample.CPULoadPercent} {
		if math.IsNaN(load) || math.IsInf(load, 0) || load < 0 {
			t.Fatalf("invalid Windows CPU load: %+v", sample)
		}
	}
	if sample.ProcessorCount == 0 || sample.CPULoadPercent != sample.LoadAverage1m/float64(sample.ProcessorCount)*100 {
		t.Fatalf("invalid normalized Windows CPU load: %+v", sample)
	}
	h, _ := launchHarness(t, 1, &fakeProbe{})
	h.s.lastSample = &sample
	snapshot, err := h.s.Snapshot(h.ctx)
	if err != nil {
		t.Fatal(err)
	}
	status := snapshot.Status
	if status.FreeMemoryBytes == nil || status.LoadAverage_1M == nil || status.LoadAverage_5M == nil ||
		status.LoadAverage_15M == nil || status.CpuLoadPercent == nil ||
		status.GetProcessorCount() != sample.ProcessorCount || status.GetCpuLoadPercent() != sample.CPULoadPercent {
		t.Fatalf("Windows status lost sampled load averages: %v", status)
	}
}
