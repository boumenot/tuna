package hostmetrics

import "os"

type platformSource struct{}

func (platformSource) CPU() (CPUCounters, error) {
	stat, err := os.ReadFile("/proc/stat")
	if err != nil {
		return CPUCounters{}, err
	}
	return ParseProcStat(string(stat))
}

func (platformSource) Memory() (Memory, error) {
	meminfo, err := os.ReadFile("/proc/meminfo")
	if err != nil {
		return Memory{}, err
	}
	return ParseMeminfo(string(meminfo))
}
