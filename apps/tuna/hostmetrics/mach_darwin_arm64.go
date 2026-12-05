package hostmetrics

import (
	"fmt"
	"sync"
	"syscall"
	"unsafe"
)

// The broker builds with CGO_ENABLED=0, so host_statistics is called through
// the runtime's libSystem trampolines, as golang.org/x/sys/unix does.

//go:linkname syscall_syscall syscall.syscall
func syscall_syscall(fn, a1, a2, a3 uintptr) (r1, r2 uintptr, err syscall.Errno)

//go:linkname syscall_syscall6 syscall.syscall6
func syscall_syscall6(fn, a1, a2, a3, a4, a5, a6 uintptr) (r1, r2 uintptr, err syscall.Errno)

var libc_mach_host_self_trampoline_addr uintptr
var libc_host_statistics_trampoline_addr uintptr

//go:cgo_import_dynamic libc_mach_host_self mach_host_self "/usr/lib/libSystem.B.dylib"
//go:cgo_import_dynamic libc_host_statistics host_statistics "/usr/lib/libSystem.B.dylib"

const (
	hostCPULoadInfo      = 3 // HOST_CPU_LOAD_INFO
	hostCPULoadInfoCount = 4 // CPU_STATE_MAX natural_t ticks
	cpuStateIdle         = 2 // user, system, idle, nice
)

// mach_host_self returns a send right; keep one for the process lifetime.
var machHost = sync.OnceValue(func() uintptr {
	host, _, _ := syscall_syscall(libc_mach_host_self_trampoline_addr, 0, 0, 0)
	return host
})

// machCPU returns 32-bit natural_t tick counters summed over all processors.
func machCPU() (CPUCounters, error) {
	host := machHost()
	if host == 0 {
		return CPUCounters{}, fmt.Errorf("mach_host_self returned no port")
	}
	var ticks [hostCPULoadInfoCount]uint32
	count := uint32(hostCPULoadInfoCount)
	r, _, _ := syscall_syscall6(libc_host_statistics_trampoline_addr, host, hostCPULoadInfo,
		uintptr(unsafe.Pointer(&ticks[0])), uintptr(unsafe.Pointer(&count)), 0, 0)
	if r != 0 {
		return CPUCounters{}, fmt.Errorf("host_statistics: kern_return_t %d", r)
	}
	if count != hostCPULoadInfoCount {
		return CPUCounters{}, fmt.Errorf("host_statistics: unexpected count %d", count)
	}
	var busy uint64
	for i, tick := range ticks {
		if i != cpuStateIdle {
			busy += uint64(tick)
		}
	}
	return CPUCounters{Busy: busy & (1<<32 - 1), Idle: uint64(ticks[cpuStateIdle]), Bits: 32}, nil
}
