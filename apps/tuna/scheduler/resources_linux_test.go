package scheduler

import (
	"context"
	"testing"
)

func TestLinuxSamplerReadsLiveHost(t *testing.T) {
	s, err := DefaultSampler().Sample(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if s.TotalMemoryBytes == 0 || s.AvailableMemoryBytes > s.TotalMemoryBytes || s.CPULoadPercent < 0 {
		t.Fatalf("sample = %+v", s)
	}
}
