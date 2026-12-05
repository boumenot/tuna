//go:build windows

package jobmetrics

import (
	"context"
	"errors"
	"fmt"
	"math"
	"unsafe"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"golang.org/x/sys/windows"
)

var processMemoryInfo = windows.NewLazySystemDLL("kernel32.dll").NewProc("K32GetProcessMemoryInfo")

type processMemoryCounters struct {
	Size, PageFaultCount                                   uint32
	PeakWorkingSet, WorkingSet, PeakPagedPool, PagedPool   uintptr
	PeakNonPagedPool, NonPagedPool, Pagefile, PeakPagefile uintptr
}

type WindowsSource struct{}

func DefaultSource() Source { return WindowsSource{} }

func windowsProcessMetrics(identity *pb.ProcessIdentity) (cpuNs, rssBytes int64, err error) {
	h, err := procid.OpenIdentity(identity, windows.PROCESS_VM_READ)
	if err != nil {
		return 0, 0, err
	}
	defer windows.CloseHandle(h)
	var creation, exit, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(h, &creation, &exit, &kernel, &user); err != nil {
		return 0, 0, err
	}
	ticks := (uint64(kernel.HighDateTime)<<32 | uint64(kernel.LowDateTime)) +
		(uint64(user.HighDateTime)<<32 | uint64(user.LowDateTime))
	if ticks > math.MaxInt64/100 {
		return 0, 0, errors.New("Windows CPU counter overflows nanoseconds")
	}
	memory := processMemoryCounters{Size: uint32(unsafe.Sizeof(processMemoryCounters{}))}
	ok, _, callErr := processMemoryInfo.Call(uintptr(h), uintptr(unsafe.Pointer(&memory)), uintptr(memory.Size))
	if ok == 0 {
		return 0, 0, fmt.Errorf("query Windows process memory: %w", callErr)
	}
	if uint64(memory.WorkingSet) > math.MaxInt64 {
		return 0, 0, errors.New("Windows working set overflows bytes")
	}
	result, err := windows.WaitForSingleObject(h, 0)
	if err != nil || result != uint32(windows.WAIT_TIMEOUT) {
		return 0, 0, errors.Join(errors.New("process exited while sampling Windows metrics"), err)
	}
	return int64(ticks * 100), int64(memory.WorkingSet), nil
}

func (WindowsSource) Snapshot(ctx context.Context) (Snapshot, error) {
	if err := ctx.Err(); err != nil {
		return Snapshot{}, err
	}
	before, err := procid.Table()
	if err != nil {
		return Snapshot{}, fmt.Errorf("enumerate Windows processes: %w", err)
	}
	result := Snapshot{}
	for _, row := range before {
		if err := ctx.Err(); err != nil {
			return Snapshot{}, err
		}
		process := Process{Identity: Identity{PID: row.PID, StartTimeUnixNs: row.StartTimeUnixNs, BootID: row.BootID}, ParentPID: row.ParentPID}
		if row.Zombie {
			process.Unstable, process.Problem = true, "process already exited"
		} else {
			identity := &pb.ProcessIdentity{Pid: row.PID, StartTime: contract.Timestamp(row.StartTimeUnixNs), BootId: row.BootID}
			cpu, rss, err := windowsProcessMetrics(identity)
			if err != nil {
				process.Problem = err.Error()
			} else {
				process.CPUTimeNs, process.RSSBytes = &cpu, &rss
			}
		}
		result.Processes = append(result.Processes, process)
	}
	after, err := procid.Table()
	if err != nil {
		result.IdentityFailure = err.Error()
	}
	later := make(map[int64]procid.Entry, len(after))
	for _, row := range after {
		later[row.PID] = row
	}
	for i := range result.Processes {
		p := &result.Processes[i]
		row, ok := later[p.Identity.PID]
		if err != nil || !ok || row.StartTimeUnixNs != p.Identity.StartTimeUnixNs ||
			row.BootID != p.Identity.BootID || row.ParentPID != p.ParentPID || row.Zombie {
			p.Unstable = true
			p.Problem = "process identity or parent changed during sampling"
			p.CPUTimeNs, p.RSSBytes = nil, nil
		}
	}
	return result, nil
}
