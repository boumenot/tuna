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
	kernel32             = windows.NewLazySystemDLL("kernel32.dll")
	globalMemoryStatus   = kernel32.NewProc("GlobalMemoryStatusEx")
	activeProcessorCount = kernel32.NewProc("GetActiveProcessorCount")

	pdh                 = windows.NewLazySystemDLL("pdh.dll")
	pdhOpenQuery        = pdh.NewProc("PdhOpenQueryW")
	pdhAddCounter       = pdh.NewProc("PdhAddEnglishCounterW")
	pdhCollectQueryData = pdh.NewProc("PdhCollectQueryData")
	pdhGetCounterValue  = pdh.NewProc("PdhGetFormattedCounterValue")
	pdhCloseQuery       = pdh.NewProc("PdhCloseQuery")
)

const (
	windowsLoadInterval = 5 * time.Second
	allProcessorGroups  = 0xffff
	busyTimeCounter     = `\Processor Information(_Total)\% Processor Time`
	queueLengthCounter  = `\System\Processor Queue Length`
	pdhFormatDouble     = 0x200
	pdhFormatNoScale    = 0x1000
	pdhFormatNoCap100   = 0x8000
	pdhValidData        = 0
	pdhNewData          = 1
)

type memoryStatus struct {
	Length, Load                                                       uint32
	TotalPhysical, AvailablePhysical, TotalPageFile, AvailablePageFile uint64
	TotalVirtual, AvailableVirtual, AvailableExtendedVirtual           uint64
}

type WindowsSampler struct {
	mu   sync.RWMutex
	load Sample
}

func DefaultSampler() Sampler { return &WindowsSampler{} }

type pdhCounter struct {
	query, counter uintptr
}

func openPDHCounter(path string) (pdhCounter, error) {
	var counter pdhCounter
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return counter, err
	}
	rc, _, _ := pdhOpenQuery.Call(0, 0, uintptr(unsafe.Pointer(&counter.query)))
	if uint32(rc) != 0 {
		return pdhCounter{}, fmt.Errorf("open PDH query: 0x%08x", uint32(rc))
	}
	rc, _, _ = pdhAddCounter.Call(counter.query, uintptr(unsafe.Pointer(name)), 0, uintptr(unsafe.Pointer(&counter.counter)))
	if uint32(rc) != 0 {
		closeErr := counter.close()
		if closeErr != nil {
			return pdhCounter{}, fmt.Errorf("add PDH counter %s: 0x%08x; %w", path, uint32(rc), closeErr)
		}
		return pdhCounter{}, fmt.Errorf("add PDH counter %s: 0x%08x", path, uint32(rc))
	}
	return counter, nil
}

func (c pdhCounter) close() error {
	rc, _, _ := pdhCloseQuery.Call(c.query)
	if uint32(rc) != 0 {
		return fmt.Errorf("close PDH query: 0x%08x", uint32(rc))
	}
	return nil
}

func (c pdhCounter) collect() error {
	rc, _, _ := pdhCollectQueryData.Call(c.query)
	if uint32(rc) != 0 {
		return fmt.Errorf("collect PDH query: 0x%08x", uint32(rc))
	}
	return nil
}

func (c pdhCounter) value() (float64, error) {
	var value struct {
		status uint32
		_      uint32
		number float64
	}
	rc, _, _ := pdhGetCounterValue.Call(c.counter, pdhFormatDouble|pdhFormatNoScale|pdhFormatNoCap100, 0, uintptr(unsafe.Pointer(&value)))
	if uint32(rc) != 0 || (value.status != pdhValidData && value.status != pdhNewData) {
		return 0, fmt.Errorf("read PDH counter: return 0x%08x, data status 0x%08x", uint32(rc), value.status)
	}
	return value.number, nil
}

func (s *WindowsSampler) run(ctx context.Context, observe func(), warnf func(string, ...any)) {
	if ctx.Err() != nil {
		return
	}
	closeCounter := func(c pdhCounter) {
		if c.query != 0 {
			if err := c.close(); err != nil {
				warnf("Windows resource sampler: %v", err)
			}
		}
	}
	// Separate queries so even a queue collection failure cannot hide CPU load.
	queue, _ := openPDHCounter(queueLengthCounter)
	defer closeCounter(queue)
	var cpu pdhCounter
	defer func() { closeCounter(cpu) }()
	var averages windowsLoadAverage
	failing := false
	publish := func(sample Sample, err error) {
		if err != nil && !failing {
			warnf("Windows CPU load: %v", err)
		}
		failing = err != nil
		s.mu.Lock()
		s.load = sample
		s.mu.Unlock()
		observe()
	}
	collect := func() (Sample, error) {
		if cpu.query == 0 {
			var err error
			cpu, err = openPDHCounter(busyTimeCounter)
			if err != nil {
				return Sample{}, err
			}
			// The first collection only establishes the CPU timer baseline.
			if err := cpu.collect(); err != nil {
				closeCounter(cpu)
				cpu = pdhCounter{}
				return Sample{}, err
			}
			return Sample{}, nil
		}
		if err := cpu.collect(); err != nil {
			return Sample{}, err
		}
		now := time.Now()
		busy, err := cpu.value()
		if err != nil {
			return Sample{}, err
		}
		// Processor Information's _Total spans all groups, unlike GetSystemTimes.
		count, _, err := activeProcessorCount.Call(allProcessorGroups)
		if uint32(count) == 0 {
			return Sample{}, fmt.Errorf("count active Windows processors: %w", err)
		}
		var waiting float64
		if queue.query != 0 && queue.collect() == nil {
			waiting, _ = queue.value()
		}
		sample, ok := averages.sample(now, busy/100, uint32(count), waiting)
		if !ok {
			return Sample{}, fmt.Errorf("invalid Windows CPU reading: busy=%v%%, processors=%d", busy, count)
		}
		return sample, nil
	}

	ticker := time.NewTicker(windowsLoadInterval)
	defer ticker.Stop()
	for ctx.Err() == nil {
		publish(collect())
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (s *WindowsSampler) Sample(ctx context.Context) (Sample, error) {
	if err := ctx.Err(); err != nil {
		return Sample{}, err
	}
	memory := memoryStatus{Length: uint32(unsafe.Sizeof(memoryStatus{}))}
	ok, _, err := globalMemoryStatus.Call(uintptr(unsafe.Pointer(&memory)))
	if ok == 0 {
		return Sample{}, fmt.Errorf("sample Windows memory: %w", err)
	}
	if memory.TotalPhysical == 0 || memory.AvailablePhysical > memory.TotalPhysical {
		return Sample{}, fmt.Errorf("invalid Windows memory counters")
	}
	s.mu.RLock()
	sample := s.load
	s.mu.RUnlock()
	sample.TotalMemoryBytes, sample.AvailableMemoryBytes = memory.TotalPhysical, memory.AvailablePhysical
	sample.LoadAverageUnavailable = sample.ProcessorCount == 0
	return sample, nil
}
