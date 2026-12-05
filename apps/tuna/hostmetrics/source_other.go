//go:build !darwin && !linux && !windows

package hostmetrics

type platformSource struct{}

func (platformSource) CPU() (CPUCounters, error) { return CPUCounters{}, ErrUnavailable }
func (platformSource) Memory() (Memory, error)   { return Memory{}, ErrUnavailable }
