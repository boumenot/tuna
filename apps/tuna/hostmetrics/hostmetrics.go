// Package hostmetrics samples whole-machine CPU busy share and memory for
// observational workload analytics. It is never used for admission.
package hostmetrics

import (
	"errors"
	"math"
	"runtime"
	"time"
)

const (
	// Interval is the nominal sampling period.
	Interval = time.Minute
	// Retention is how long stored samples are kept.
	Retention = 30 * 24 * time.Hour
	// MaxCPUInterval bounds a busy share's interval; longer gaps (sleep, a
	// stalled broker) leave the sample's CPU unset rather than averaging.
	MaxCPUInterval = 90 * time.Second
)

// ErrUnavailable reports that a metric has no implementation here.
var ErrUnavailable = errors.New("host metric unavailable on this platform")

// CPUCounters are cumulative whole-machine tick counters. Counters narrower
// than 64 bits wrap modulo 2^Bits; 64-bit counters that go backwards are
// treated as a reset.
type CPUCounters struct {
	Busy, Idle uint64
	Bits       uint
}

// Memory is a point-in-time physical memory reading.
type Memory struct {
	TotalBytes, AvailableBytes uint64
}

// Source reads raw platform counters. Each reading may fail independently.
type Source interface {
	CPU() (CPUCounters, error)
	Memory() (Memory, error)
}

// Default returns this platform's source.
func Default() Source { return platformSource{} }

// Sample is one stored host sample. Nil fields are unknown, never zero.
type Sample struct {
	At                   time.Time
	Interval             time.Duration
	LogicalCPUs          int
	CPUBusyPercent       *float64
	MemoryTotalBytes     *int64
	MemoryAvailableBytes *int64
}

// Sampler turns successive counter readings into busy shares. A boot change,
// unknown boot, counter regression, missing previous reading or long gap
// leaves the CPU share unset. It is not safe for concurrent use.
type Sampler struct {
	source   Source
	prev     *CPUCounters
	prevBoot string
	prevAt   time.Time
}

func NewSampler(source Source) *Sampler { return &Sampler{source: source} }

// Sample reads the source at now, which should carry a monotonic clock
// reading, for boot ("" when unknown). ok is false when neither metric is
// available and nothing should be stored.
func (s *Sampler) Sample(now time.Time, boot string) (sample Sample, ok bool) {
	sample = Sample{At: now, Interval: Interval, LogicalCPUs: max(runtime.NumCPU(), 1)}
	counters, cpuErr := s.source.CPU()
	if cpuErr == nil && s.prev != nil && boot != "" && boot == s.prevBoot {
		mono := now.Sub(s.prevAt)
		wall := now.Round(0).Sub(s.prevAt.Round(0))
		if mono > 0 && mono <= MaxCPUInterval && wall > 0 && wall <= MaxCPUInterval {
			if busy, valid := BusyPercent(*s.prev, counters); valid {
				sample.CPUBusyPercent = &busy
				sample.Interval = max(mono, time.Millisecond)
			}
		}
	}
	s.prev, s.prevBoot, s.prevAt = nil, boot, now
	if cpuErr == nil {
		s.prev = &counters
	}
	if memory, err := s.source.Memory(); err == nil && memory.TotalBytes > 0 &&
		memory.AvailableBytes <= memory.TotalBytes && memory.TotalBytes <= math.MaxInt64 {
		total, available := int64(memory.TotalBytes), int64(memory.AvailableBytes)
		sample.MemoryTotalBytes, sample.MemoryAvailableBytes = &total, &available
	}
	return sample, sample.CPUBusyPercent != nil || sample.MemoryTotalBytes != nil
}

// BusyPercent returns the busy share between two readings, or false when the
// counters regressed, did not advance or are inconsistent.
func BusyPercent(prev, cur CPUCounters) (float64, bool) {
	if prev.Bits != cur.Bits || cur.Bits == 0 || cur.Bits > 64 {
		return 0, false
	}
	busy, okBusy := counterDelta(prev.Busy, cur.Busy, cur.Bits)
	idle, okIdle := counterDelta(prev.Idle, cur.Idle, cur.Bits)
	total := busy + idle
	if !okBusy || !okIdle || total == 0 || total < busy {
		return 0, false
	}
	return 100 * float64(busy) / float64(total), true
}

func counterDelta(prev, cur uint64, bits uint) (uint64, bool) {
	if bits == 64 {
		return cur - prev, cur >= prev
	}
	mask := uint64(1)<<bits - 1
	if prev > mask || cur > mask {
		return 0, false
	}
	return (cur - prev) & mask, true
}
