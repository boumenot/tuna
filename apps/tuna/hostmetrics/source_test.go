//go:build darwin || linux || windows

package hostmetrics

import (
	"runtime"
	"testing"
	"time"
)

func TestDefaultSourceReadsThisMachine(t *testing.T) {
	src := Default()
	memory, err := src.Memory()
	if err != nil || memory.TotalBytes == 0 || memory.AvailableBytes > memory.TotalBytes {
		t.Fatalf("memory %+v %v", memory, err)
	}
	if runtime.GOOS == "darwin" && runtime.GOARCH != "arm64" {
		return
	}
	first, err := src.CPU()
	if err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		time.Sleep(50 * time.Millisecond)
		second, err := src.CPU()
		if err != nil {
			t.Fatal(err)
		}
		if busy, ok := BusyPercent(first, second); ok {
			if busy < 0 || busy > 100 {
				t.Fatalf("busy %v", busy)
			}
			return
		}
	}
	t.Fatal("CPU counters did not advance")
}
