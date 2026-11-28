//go:build windows

package scheduler

import (
	"context"
	"fmt"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	globalMemoryStatus = windows.NewLazySystemDLL("kernel32.dll").NewProc("GlobalMemoryStatusEx")
	systemTimes        = windows.NewLazySystemDLL("kernel32.dll").NewProc("GetSystemTimes")
)

type memoryStatus struct {
	Length, Load                                                       uint32
	TotalPhysical, AvailablePhysical, TotalPageFile, AvailablePageFile uint64
	TotalVirtual, AvailableVirtual, AvailableExtendedVirtual           uint64
}

type WindowsSampler struct {
	mu          sync.Mutex
	idle, total uint64
}

func DefaultSampler() Sampler { return &WindowsSampler{} }

func filetimeTicks(t windows.Filetime) uint64 {
	return uint64(t.HighDateTime)<<32 | uint64(t.LowDateTime)
}

func cpuTimes() (idle, total uint64, err error) {
	var i, k, u windows.Filetime
	ok, _, callErr := systemTimes.Call(uintptr(unsafe.Pointer(&i)), uintptr(unsafe.Pointer(&k)), uintptr(unsafe.Pointer(&u)))
	if ok == 0 {
		return 0, 0, fmt.Errorf("sample Windows CPU times: %w", callErr)
	}
	return filetimeTicks(i), filetimeTicks(k) + filetimeTicks(u), nil
}

func (s *WindowsSampler) Sample(ctx context.Context) (Sample, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return Sample{}, err
	}
	if s.total == 0 {
		idle, total, err := cpuTimes()
		if err != nil {
			return Sample{}, err
		}
		timer := time.NewTimer(100 * time.Millisecond)
		defer timer.Stop()
		select {
		case <-ctx.Done():
			return Sample{}, ctx.Err()
		case <-timer.C:
		}
		s.idle, s.total = idle, total
	}
	idle, total, err := cpuTimes()
	if err != nil {
		return Sample{}, err
	}
	if total <= s.total || idle < s.idle || idle-s.idle > total-s.total {
		return Sample{}, fmt.Errorf("Windows CPU counters did not advance consistently")
	}
	utilization := 100 * (1 - float64(idle-s.idle)/float64(total-s.total))
	s.idle, s.total = idle, total
	memory := memoryStatus{Length: uint32(unsafe.Sizeof(memoryStatus{}))}
	ok, _, err := globalMemoryStatus.Call(uintptr(unsafe.Pointer(&memory)))
	if ok == 0 {
		return Sample{}, fmt.Errorf("sample Windows memory: %w", err)
	}
	if memory.TotalPhysical == 0 || memory.AvailablePhysical > memory.TotalPhysical {
		return Sample{}, fmt.Errorf("invalid Windows memory counters")
	}
	return Sample{TotalMemoryBytes: memory.TotalPhysical, AvailableMemoryBytes: memory.AvailablePhysical,
		CPULoadPercent: utilization, LoadAverageUnavailable: true}, nil
}
