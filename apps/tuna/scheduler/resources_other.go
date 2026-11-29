//go:build !windows && !linux

package scheduler

func DefaultSampler() Sampler { return DarwinSampler{} }
