package scheduler

import (
	"math"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/storage"
)

func TestWindowsLoadSeedsAndSmoothsByElapsedTime(t *testing.T) {
	var loads windowsLoadAverage
	start := time.Unix(0, 0)
	got, ok := loads.update(start, 0.75, 8, 4)
	if !ok || got != [3]float64{10, 10, 10} {
		t.Fatalf("first sample = %v, %v; want 10 in each window", got, ok)
	}
	got, ok = loads.update(start.Add(60*time.Second), 0.25, 8, 0)
	for i, want := range [3]float64{4.943035529, 8.549846025, 9.484055880} {
		if !ok || math.Abs(got[i]-want) > 1e-8 {
			t.Errorf("window %d = %v, %v; want %.9f", i, got[i], ok, want)
		}
	}
}

func TestWindowsLoadQueueFallback(t *testing.T) {
	for _, queue := range []float64{0, -1, 0.5, math.NaN(), math.Inf(1), math.MaxUint32 + 1} {
		var loads windowsLoadAverage
		if got, ok := loads.update(time.Unix(0, 0), 0.5, 128, queue); !ok || got != [3]float64{64, 64, 64} {
			t.Errorf("queue %v: got %v, %v; want CPU-only load 64", queue, got, ok)
		}
	}
	var loads windowsLoadAverage
	if got, ok := loads.update(time.Unix(0, 0), 1, 128, 200); !ok || got != [3]float64{328, 328, 328} {
		t.Errorf("queue above 100: got %v, %v; want 328 in each window", got, ok)
	}
}

func TestWindowsLoadRejectsInvalidObservationsWithoutAdvancing(t *testing.T) {
	var loads windowsLoadAverage
	start := time.Unix(0, 0)
	if _, ok := loads.update(start, math.NaN(), 8, 1); ok {
		t.Fatal("invalid CPU reading seeded the averages")
	}
	loads.update(start, 1, 8, 0)
	for _, cpu := range []float64{-0.1, 1.1, math.NaN(), math.Inf(1)} {
		if _, ok := loads.update(start.Add(30*time.Second), cpu, 8, 0); ok {
			t.Errorf("accepted invalid CPU fraction %v", cpu)
		}
	}
	if _, ok := loads.update(start.Add(30*time.Second), 0, 0, 1); ok {
		t.Error("accepted zero processors")
	}
	if _, ok := loads.update(start, 0, 8, 0); ok {
		t.Error("accepted a sample with no elapsed time")
	}
	got, ok := loads.update(start.Add(time.Minute), 0, 8, 0)
	if !ok || math.Abs(got[0]-8/math.E) > 1e-8 {
		t.Fatalf("after rejected observations: got %v, %v; want 1m = 8/e", got, ok)
	}
}

func TestWindowsLoadProjectionAndSharing(t *testing.T) {
	h := newHarness(t, 2, nil)
	cfg := DefaultConfig(2)
	h.s.lastSample = &Sample{TotalMemoryBytes: 100, AvailableMemoryBytes: 90, LoadAverageUnavailable: true}
	if decision := cfg.sharing(h.s.lastSample, cfg.Settle); decision.Block.GetCheck() != pb.ResourceBlock_SAMPLE_UNAVAILABLE {
		t.Fatalf("sharing with only a memory reading: %+v", decision)
	}

	snap, err := h.s.Snapshot(h.ctx)
	if err != nil || snap.Status.FreeMemoryBytes == nil || snap.Status.CpuLoadPercent != nil {
		t.Fatalf("memory-only status: %v, %v", snap, err)
	}
	var load windowsLoadAverage
	sample, ok := load.sample(time.Unix(0, 0), 0.75, 128, 64)
	if !ok {
		t.Fatal("valid CPU and queue counters rejected")
	}
	sample.TotalMemoryBytes, sample.AvailableMemoryBytes = 100, 90
	h.s.lastSample = &sample
	if decision := cfg.sharing(&sample, cfg.Settle); decision.Block.GetCheck() != pb.ResourceBlock_CPU_LOAD ||
		decision.Block.GetObservedPercent() != 125 {
		t.Fatalf("sharing with a load of 125%%: %+v", decision)
	}
	cfg.MaxCPULoadPercent = 125
	if !cfg.sharing(&sample, cfg.Settle).Allowed {
		t.Fatal("sharing rejected load equal to configured limit")
	}
	snap, err = h.s.Snapshot(h.ctx)
	if err != nil {
		t.Fatal(err)
	}
	status := snap.Status
	if status.GetProcessorCount() != 128 || status.GetCpuLoadPercent() != 125 ||
		status.GetLoadAverage_1M() != 160 || status.GetLoadAverage_5M() != 160 || status.GetLoadAverage_15M() != 160 {
		t.Fatalf("incorrect projected Windows load: %v", status)
	}
}

func TestWindowsLoadPublicationRetriesAfterStorageFailure(t *testing.T) {
	h := newHarness(t, 2, nil)
	if err := h.store.Close(); err != nil {
		t.Fatal(err)
	}
	seq := h.s.EventSeq()
	if err := h.s.refreshResourceSample(h.ctx); err == nil {
		t.Fatal("expected the first publication to fail on closed storage")
	}
	store, err := storage.Open(h.ctx, h.path)
	if err != nil {
		t.Fatal(err)
	}
	h.store, h.s.store = store, store
	if err := h.s.refreshResourceSample(h.ctx); err != nil {
		t.Fatal(err)
	}
	if got := h.s.EventSeq(); got != seq+1 {
		t.Fatalf("event sequence = %d; want %d after retrying the load publication", got, seq+1)
	}
	if err := h.s.refreshResourceSample(h.ctx); err != nil {
		t.Fatal(err)
	}
	if got := h.s.EventSeq(); got != seq+1 {
		t.Fatalf("event sequence = %d; want no duplicate after successful publication", got)
	}
}
