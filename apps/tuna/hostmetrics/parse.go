package hostmetrics

import (
	"errors"
	"fmt"
	"math"
	"strconv"
	"strings"
)

// ParseProcStat reads the aggregate "cpu" line of Linux /proc/stat. Busy is
// user, nice, system, irq, softirq and steal (guest time is already in user);
// idle is idle plus iowait.
func ParseProcStat(stat string) (CPUCounters, error) {
	for _, line := range strings.Split(stat, "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 || fields[0] != "cpu" {
			continue
		}
		if len(fields) < 5 {
			return CPUCounters{}, errors.New("invalid /proc/stat cpu line")
		}
		var ticks [8]uint64
		for i := range ticks {
			if i+1 >= len(fields) {
				break
			}
			value, err := strconv.ParseUint(fields[i+1], 10, 64)
			if err != nil {
				return CPUCounters{}, errors.New("invalid /proc/stat cpu line")
			}
			ticks[i] = value
		}
		busy := ticks[0] + ticks[1] + ticks[2] + ticks[5] + ticks[6] + ticks[7]
		return CPUCounters{Busy: busy, Idle: ticks[3] + ticks[4], Bits: 64}, nil
	}
	return CPUCounters{}, errors.New("missing /proc/stat cpu line")
}

// ParseMeminfo reads MemTotal and MemAvailable from Linux /proc/meminfo.
// MemAvailable includes reclaimable caches; without it memory is unknown.
func ParseMeminfo(meminfo string) (Memory, error) {
	var memory Memory
	var haveTotal, haveAvailable bool
	for _, line := range strings.Split(meminfo, "\n") {
		name, value, ok := strings.Cut(line, ":")
		if !ok || (name != "MemTotal" && name != "MemAvailable") {
			continue
		}
		fields := strings.Fields(value)
		if len(fields) != 2 || fields[1] != "kB" {
			return Memory{}, fmt.Errorf("invalid %s", name)
		}
		kib, err := strconv.ParseUint(fields[0], 10, 64)
		if err != nil || kib > math.MaxUint64/1024 {
			return Memory{}, fmt.Errorf("invalid %s", name)
		}
		if name == "MemTotal" {
			memory.TotalBytes, haveTotal = kib*1024, true
		} else {
			memory.AvailableBytes, haveAvailable = kib*1024, true
		}
	}
	if !haveTotal || !haveAvailable || memory.TotalBytes == 0 || memory.AvailableBytes > memory.TotalBytes {
		return Memory{}, errors.New("invalid /proc/meminfo")
	}
	return memory, nil
}
