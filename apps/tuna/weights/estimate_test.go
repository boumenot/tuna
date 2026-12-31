package weights

import (
	"math"
	"testing"
)

// newestFirst numbers observations so the first value is the newest.
func newestFirst(values ...float64) []Observation {
	observations := make([]Observation, len(values))
	for i, v := range values {
		observations[i] = Observation{Seq: int64(len(values) - i), Cores: v}
	}
	return observations
}

func TestEstimateFallsBackWithoutEnoughUsableRuns(t *testing.T) {
	d := Estimate(Input{Observations: newestFirst(4, 4, 4, 4), Since: 4, Capacity: 4, CoresPerSlot: 1.5})
	if d.Basis != BasisDefault || d.Weight != DefaultWeight || d.Runs != 4 || d.Next != nil {
		t.Fatalf("decision = %+v", d)
	}
}

func TestEstimateRaisesToP90AtOnce(t *testing.T) {
	// Nearest-rank p90 of 20 runs is the 18th smallest, 4.3 cores; the
	// median is the 10th smallest, 2.6.
	values := []float64{4.3, 5.5, 2.0, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 2.9, 3.0, 3.1, 3.2, 3.3, 3.4, 9.0, 1.0, 1.1}
	d := Estimate(Input{Observations: newestFirst(values...), Since: 20, Capacity: 4, CoresPerSlot: 1.5})
	if d.Basis != BasisHistory || d.Runs != 20 || math.Abs(d.P90Cores-4.3) > 1e-9 || math.Abs(d.MedianCores-2.7) > 1e-9 {
		t.Fatalf("decision = %+v", d)
	}
	if d.Target != 3 || d.Weight != 3 || d.Previous != DefaultWeight || d.Next == nil || *d.Next != (State{Weight: 3, StepSeq: 20}) {
		t.Fatalf("decision = %+v next=%+v", d, d.Next)
	}
}

func TestEstimateCapsTargetAtCapacity(t *testing.T) {
	d := Estimate(Input{Observations: newestFirst(9, 9, 9, 9, 9), Since: 5, Capacity: 4, CoresPerSlot: 1.5})
	if d.Target != 4 || d.Weight != 4 || !d.Capped {
		t.Fatalf("decision = %+v", d)
	}
}

func TestEstimateExactMultipleDoesNotRoundUp(t *testing.T) {
	d := Estimate(Input{Observations: newestFirst(3, 3, 3, 3, 3), Since: 5, Capacity: 4, CoresPerSlot: 1.5})
	if d.Target != 2 {
		t.Fatalf("decision = %+v", d)
	}
}

func TestEstimateLowersOneStepPerFiveNewRuns(t *testing.T) {
	light := newestFirst(0.2, 0.3, 0.25, 0.2, 0.1, 0.3)
	state := &State{Weight: 4, StepSeq: 1}
	held := Estimate(Input{Observations: light, State: state, Since: 4, Capacity: 4, CoresPerSlot: 1.5})
	if held.Weight != 4 || held.Target != 1 || !held.LoweringLimited || held.Next != nil {
		t.Fatalf("held = %+v", held)
	}
	lowered := Estimate(Input{Observations: light, State: state, Since: 5, Capacity: 4, CoresPerSlot: 1.5})
	if lowered.Weight != 3 || !lowered.LoweringLimited || lowered.Next == nil || *lowered.Next != (State{Weight: 3, StepSeq: 6}) {
		t.Fatalf("lowered = %+v next=%+v", lowered, lowered.Next)
	}
	// The same history again cannot lower a second time.
	again := Estimate(Input{Observations: light, State: lowered.Next, Since: 0, Capacity: 4, CoresPerSlot: 1.5})
	if again.Weight != 3 || again.Next != nil {
		t.Fatalf("again = %+v", again)
	}
}

func TestEstimateFirstDecisionStartsFromTheDefault(t *testing.T) {
	d := Estimate(Input{Observations: newestFirst(0.25, 0.3, 0.2, 0.9, 0.95), Since: 5, Capacity: 4, CoresPerSlot: 1.5})
	if d.Previous != DefaultWeight || d.Target != 1 || d.Weight != 1 || d.LoweringLimited {
		t.Fatalf("decision = %+v", d)
	}
}

func TestEstimateUsesOnlyTheNewestWindow(t *testing.T) {
	values := make([]float64, 0, 25)
	for range Window {
		values = append(values, 1)
	}
	for range 5 {
		values = append(values, 9)
	}
	d := Estimate(Input{Observations: newestFirst(values...), Since: 25, Capacity: 4, CoresPerSlot: 1.5})
	if d.Runs != Window || d.Target != 1 {
		t.Fatalf("decision = %+v", d)
	}
}

func TestEstimateKeepsAnUnchangedWeight(t *testing.T) {
	d := Estimate(Input{Observations: newestFirst(2.5, 2.6, 2.7, 2.8, 2.9), State: &State{Weight: 2, StepSeq: 3}, Since: 2, Capacity: 4, CoresPerSlot: 1.5})
	if d.Weight != 2 || d.Target != 2 || d.LoweringLimited || d.Next != nil {
		t.Fatalf("decision = %+v", d)
	}
}

func TestRunCoresRequiresAUsableMeasurement(t *testing.T) {
	ok := Run{Exited: true, ElapsedMs: 5000, TotalCPUMs: 7500, SourceKnown: true}
	if cores, usable := ok.Cores(); !usable || cores != 1.5 {
		t.Fatalf("cores=%v usable=%v", cores, usable)
	}
	for name, run := range map[string]Run{
		"failed":    {Exited: true, ExitCode: 1, ElapsedMs: 5000, TotalCPUMs: 1, SourceKnown: true},
		"signaled":  {ElapsedMs: 5000, TotalCPUMs: 1, SourceKnown: true},
		"short":     {Exited: true, ElapsedMs: 4999, TotalCPUMs: 1, SourceKnown: true},
		"cancelled": {Exited: true, ElapsedMs: 5000, TotalCPUMs: 1, SourceKnown: true, Cancelled: true},
		"legacy":    {Exited: true, ElapsedMs: 5000, TotalCPUMs: 1},
	} {
		if _, usable := run.Cores(); usable {
			t.Errorf("%s run is usable", name)
		}
	}
}
