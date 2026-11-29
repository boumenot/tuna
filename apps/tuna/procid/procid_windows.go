//go:build windows

package procid

import (
	"errors"
	"fmt"
	"syscall"
	"time"
	"unsafe"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"golang.org/x/sys/windows"
)

const TerminationExitCode = 137

func ProcessCreation(h windows.Handle) (int64, error) {
	var creation, exit, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(h, &creation, &exit, &kernel, &user); err != nil {
		return 0, fmt.Errorf("read process creation time: %w", err)
	}
	start := creation.Nanoseconds()
	if start <= 0 {
		return 0, errors.New("process has an invalid creation time")
	}
	return start, nil
}

func sameUser(h windows.Handle) error {
	var token windows.Token
	if err := windows.OpenProcessToken(h, windows.TOKEN_QUERY, &token); err != nil {
		return fmt.Errorf("read process token: %w", err)
	}
	defer token.Close()
	target, err := token.GetTokenUser()
	if err != nil {
		return err
	}
	self, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return err
	}
	if !target.User.Sid.Equals(self.User.Sid) {
		return fmt.Errorf("%w: process belongs to a different user", ErrMismatch)
	}
	return nil
}

// OpenIdentity checks and uses the same handle, which pins the incarnation.
// The caller owns the returned handle.
func OpenIdentity(p *pb.ProcessIdentity, rights uint32) (windows.Handle, error) {
	expected, err := expectedStart(p)
	if err != nil {
		return 0, err
	}
	h, err := windows.OpenProcess(rights|windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.SYNCHRONIZE, false, uint32(p.Pid))
	if err != nil {
		if errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
			return 0, fmt.Errorf("%w: PID is absent", ErrMismatch)
		}
		return 0, fmt.Errorf("open PID %d: %w", p.Pid, err)
	}
	start, err := ProcessCreation(h)
	if err == nil && start != expected {
		err = fmt.Errorf("%w: process creation time differs", ErrMismatch)
	}
	if err == nil && expected < time.Now().Add(-windows.DurationSinceBoot()).UnixNano() {
		err = fmt.Errorf("%w: process creation time predates boot", ErrMismatch)
	}
	if err == nil {
		err = sameUser(h)
	}
	if err != nil {
		windows.CloseHandle(h)
		return 0, err
	}
	return h, nil
}

// certify needs no extra step: Windows creation times have 100ns resolution.
func certify(pid int) (int64, State, error) { return observe(pid) }

func observe(pid int) (int64, State, error) {
	if pid <= 0 {
		return 0, Absent, errors.New("invalid process ID")
	}
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.SYNCHRONIZE, false, uint32(pid))
	if err != nil {
		if errors.Is(err, windows.ERROR_INVALID_PARAMETER) {
			return 0, Absent, nil
		}
		return 0, Absent, fmt.Errorf("open PID %d: %w", pid, err)
	}
	defer windows.CloseHandle(h)
	start, err := ProcessCreation(h)
	if err != nil {
		return 0, Absent, err
	}
	exited, err := processExited(h)
	if err != nil {
		return 0, Absent, err
	}
	if exited {
		return start, Zombie, nil
	}
	return start, Live, nil
}

func processExited(h windows.Handle) (bool, error) {
	result, err := windows.WaitForSingleObject(h, 0)
	if err != nil {
		return false, err
	}
	switch result {
	case windows.WAIT_OBJECT_0:
		return true, nil
	case uint32(windows.WAIT_TIMEOUT):
		return false, nil
	default:
		return false, fmt.Errorf("unexpected process wait result %d", result)
	}
}

func terminateBoundProcess(h windows.Handle, terminate func(windows.Handle, uint32) error) error {
	exited, err := processExited(h)
	if err != nil {
		return fmt.Errorf("check process before termination: %w", err)
	}
	if exited {
		return fmt.Errorf("%w: process already exited", ErrMismatch)
	}
	if err := terminate(h, TerminationExitCode); err != nil {
		exited, waitErr := processExited(h)
		if waitErr != nil {
			return errors.Join(fmt.Errorf("terminate process: %w", err),
				fmt.Errorf("check process after termination: %w", waitErr))
		}
		if exited {
			return fmt.Errorf("%w: process exited before termination", ErrMismatch)
		}
		return fmt.Errorf("terminate process: %w", err)
	}
	return nil
}

func Signal(p *pb.ProcessIdentity, sig syscall.Signal) error {
	if sig != syscall.SIGKILL {
		return fmt.Errorf("Windows supports identity-bound forced termination, not signal %d", sig)
	}
	h, err := OpenIdentity(p, windows.PROCESS_TERMINATE)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(h)
	if err := terminateBoundProcess(h, windows.TerminateProcess); err != nil {
		return fmt.Errorf("signal PID %d: %w", p.Pid, err)
	}
	return nil
}

func table() ([]Entry, error) {
	snapshot, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return nil, err
	}
	defer windows.CloseHandle(snapshot)
	var entry windows.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	var entries []Entry
	for err = windows.Process32First(snapshot, &entry); err == nil; err = windows.Process32Next(snapshot, &entry) {
		start, state, observation := observe(int(entry.ProcessID))
		if observation == nil && state != Absent {
			entries = append(entries, Entry{PID: int64(entry.ProcessID), ParentPID: int64(entry.ParentProcessID), StartTimeUnixNs: start, Zombie: state == Zombie})
		}
	}
	if !errors.Is(err, windows.ERROR_NO_MORE_FILES) {
		return nil, fmt.Errorf("enumerate processes: %w", err)
	}
	return entries, nil
}
