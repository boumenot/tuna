// Package weights chooses automatic job weights from a job's own past runs.
// It is pure: storage supplies the observations and keeps the state.
package weights

import (
	"math"
	"sort"
)

const (
	// DefaultWeight is the fallback without enough usable history.
	DefaultWeight uint32 = 2
	// Window is how many of the newest usable runs are considered.
	Window = 20
	// MinRuns is the fewest usable runs that give an estimate.
	MinRuns = 5
	// Step is how many new usable runs each lowering step needs.
	Step = 5
	// MinElapsedMs excludes runs too short to give a meaningful rate.
	MinElapsedMs = 5000
)

// Run is one finished job's measurement.
type Run struct {
	Exited      bool
	ExitCode    int64
	Cancelled   bool
	ElapsedMs   int64
	TotalCPUMs  int64
	SourceKnown bool
}

// Cores returns the run's average cores and whether it is a usable
// observation: it exited 0 without cancellation, ran at least
// MinElapsedMs and recorded a total CPU source.
func (r Run) Cores() (float64, bool) {
	if !r.Exited || r.ExitCode != 0 || r.Cancelled || !r.SourceKnown ||
		r.ElapsedMs < MinElapsedMs || r.TotalCPUMs < 0 {
		return 0, false
	}
	return float64(r.TotalCPUMs) / float64(r.ElapsedMs), true
}

// Observation is a usable run in durable observation order.
type Observation struct {
	Seq   int64
	Cores float64
}

// State is a key's durable current weight and the observation sequence of
// its last step. A key without state starts at DefaultWeight and 0.
type State struct {
	Weight  uint32
	StepSeq int64
}

type Input struct {
	// Usable observations, newest first; only the first Window are used.
	Observations []Observation
	State        *State
	// Since counts usable observations newer than State.StepSeq.
	Since        int
	Capacity     uint32
	CoresPerSlot float64
}

type Basis int

const (
	BasisDefault Basis = iota + 1
	BasisHistory
)

type Decision struct {
	Basis       Basis
	Weight      uint32
	Runs        int
	MedianCores float64
	P90Cores    float64
	Target      uint32
	Previous    uint32
	// Capped reports that capacity limited the target.
	Capped bool
	// LoweringLimited reports that the slow-lowering rule kept the weight
	// above the target.
	LoweringLimited bool
	// Next is the key's new state, or nil when it is unchanged.
	Next *State
}

// Estimate applies the p90 rule: raise to the target at once, lower by one
// only after Step new usable runs since the last step.
func Estimate(in Input) Decision {
	observations := in.Observations
	if len(observations) > Window {
		observations = observations[:Window]
	}
	d := Decision{Basis: BasisDefault, Weight: DefaultWeight, Runs: len(observations), Previous: DefaultWeight}
	state := State{Weight: DefaultWeight}
	if in.State != nil {
		state = *in.State
	}
	d.Previous = state.Weight
	if len(observations) < MinRuns || in.Capacity == 0 || !(in.CoresPerSlot > 0) {
		d.Previous = DefaultWeight
		return d
	}
	values := make([]float64, len(observations))
	for i, o := range observations {
		values[i] = o.Cores
	}
	sort.Float64s(values)
	d.Basis = BasisHistory
	d.MedianCores = nearestRank(values, 0.5)
	d.P90Cores = nearestRank(values, 0.9)
	// Tolerate rounding so an exact multiple is not pushed up a slot.
	target := math.Ceil(d.P90Cores/in.CoresPerSlot - 1e-9)
	switch {
	case target < 1:
		target = 1
	case target > float64(in.Capacity):
		target, d.Capped = float64(in.Capacity), true
	}
	d.Target = uint32(target)
	newest := observations[0].Seq
	switch {
	case d.Target > state.Weight:
		d.Weight = d.Target
		d.Next = &State{Weight: d.Target, StepSeq: newest}
	case d.Target < state.Weight && in.Since >= Step:
		d.Weight = state.Weight - 1
		d.Next = &State{Weight: d.Weight, StepSeq: newest}
	default:
		d.Weight = state.Weight
	}
	d.LoweringLimited = d.Weight > d.Target
	return d
}

func nearestRank(sorted []float64, p float64) float64 {
	rank := int(math.Ceil(p * float64(len(sorted))))
	if rank < 1 {
		rank = 1
	}
	return sorted[rank-1]
}
