//go:build darwin && !arm64

package hostmetrics

func machCPU() (CPUCounters, error) { return CPUCounters{}, ErrUnavailable }
