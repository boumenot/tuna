package hostmetrics

import (
	"fmt"

	"golang.org/x/sys/unix"
)

type platformSource struct{}

func (platformSource) CPU() (CPUCounters, error) { return machCPU() }

// Memory uses hw.memsize and kern.memorystatus_level, the kernel's
// free-memory percentage accounting for compressed memory (the same signal
// admission uses).
func (platformSource) Memory() (Memory, error) {
	total, err := unix.SysctlUint64("hw.memsize")
	if err != nil {
		return Memory{}, fmt.Errorf("hw.memsize: %w", err)
	}
	level, err := unix.SysctlUint32("kern.memorystatus_level")
	if err != nil || level > 100 {
		return Memory{}, fmt.Errorf("kern.memorystatus_level: %v", err)
	}
	return Memory{TotalBytes: total, AvailableBytes: total / 100 * uint64(level)}, nil
}
