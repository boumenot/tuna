//go:build !windows

package scheduler

func DefaultSampler() Sampler { return DarwinSampler{} }
