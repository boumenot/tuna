package hostmetrics

import (
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"
)

var (
	kernel32           = windows.NewLazySystemDLL("kernel32.dll")
	globalMemoryStatus = kernel32.NewProc("GlobalMemoryStatusEx")
	systemTimes        = kernel32.NewProc("GetSystemTimes")
)

type memoryStatus struct {
	Length, Load                                                       uint32
	TotalPhysical, AvailablePhysical, TotalPageFile, AvailablePageFile uint64
	TotalVirtual, AvailableVirtual, AvailableExtendedVirtual           uint64
}

type platformSource struct{}

func filetimeTicks(t windows.Filetime) uint64 {
	return uint64(t.HighDateTime)<<32 | uint64(t.LowDateTime)
}

// CPU uses GetSystemTimes; kernel time includes idle time.
func (platformSource) CPU() (CPUCounters, error) {
	var idle, kernel, user windows.Filetime
	ok, _, err := systemTimes.Call(uintptr(unsafe.Pointer(&idle)), uintptr(unsafe.Pointer(&kernel)), uintptr(unsafe.Pointer(&user)))
	if ok == 0 {
		return CPUCounters{}, fmt.Errorf("GetSystemTimes: %w", err)
	}
	i, total := filetimeTicks(idle), filetimeTicks(kernel)+filetimeTicks(user)
	if i > total {
		return CPUCounters{}, fmt.Errorf("GetSystemTimes: idle exceeds total")
	}
	return CPUCounters{Busy: total - i, Idle: i, Bits: 64}, nil
}

func (platformSource) Memory() (Memory, error) {
	status := memoryStatus{Length: uint32(unsafe.Sizeof(memoryStatus{}))}
	ok, _, err := globalMemoryStatus.Call(uintptr(unsafe.Pointer(&status)))
	if ok == 0 {
		return Memory{}, fmt.Errorf("GlobalMemoryStatusEx: %w", err)
	}
	return Memory{TotalBytes: status.TotalPhysical, AvailableBytes: status.AvailablePhysical}, nil
}
