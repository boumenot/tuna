//go:build windows

package procid

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"syscall"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"golang.org/x/sys/windows"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"
)

func TestWindowsIdentityHelper(t *testing.T) {
	if os.Getenv("TUNA_IDENTITY_HELPER") != "1" {
		return
	}
	fmt.Println("ready")
	_, _ = io.Copy(io.Discard, os.Stdin)
	os.Exit(0)
}

func startWindowsIdentityHelper(t *testing.T) (*exec.Cmd, *pb.ProcessIdentity) {
	t.Helper()
	cmd := exec.Command(os.Args[0], "-test.run=^TestWindowsIdentityHelper$")
	cmd.Env = append(os.Environ(), "TUNA_IDENTITY_HELPER=1")
	in, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = in.Close(); _ = cmd.Process.Kill(); _ = cmd.Wait() })
	if line, err := bufio.NewReader(out).ReadString('\n'); err != nil || line != "ready\n" {
		t.Fatalf("child handshake: %q %v", line, err)
	}
	id, err := Of(cmd.Process.Pid)
	if err != nil {
		t.Fatal(err)
	}
	return cmd, id
}

func TestWindowsIdentityAndBoundTermination(t *testing.T) {
	cmd, id := startWindowsIdentityHelper(t)
	if id.BootId == "" {
		t.Fatal("Windows process identity has no boot ID")
	}
	if exited, err := Exited(id); err != nil || exited {
		t.Fatalf("live child: exited=%v error=%v", exited, err)
	}
	unknown := proto.Clone(id).(*pb.ProcessIdentity)
	unknown.BootId = ""
	if err := Signal(unknown, syscall.SIGKILL); !errors.Is(err, ErrUnknownBoot) {
		t.Fatalf("unknown boot was not refused: %v", err)
	}
	foreign := proto.Clone(id).(*pb.ProcessIdentity)
	foreign.BootId += "-other"
	if err := Signal(foreign, syscall.SIGKILL); !errors.Is(err, ErrMismatch) {
		t.Fatalf("different boot was not refused: %v", err)
	}
	if exited, err := Exited(id); err != nil || exited {
		t.Fatalf("refused signals changed child: exited=%v error=%v", exited, err)
	}
	wrong := proto.Clone(id).(*pb.ProcessIdentity)
	wrong.StartTime = timestamppb.New(id.StartTime.AsTime().Add(-100 * time.Nanosecond))
	if err := Signal(wrong, syscall.SIGKILL); !errors.Is(err, ErrMismatch) {
		t.Fatalf("wrong incarnation was not refused: %v", err)
	}
	if err := Signal(id, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	if cmd.ProcessState.ExitCode() != 137 {
		t.Fatalf("native cancellation exit code: %d", cmd.ProcessState.ExitCode())
	}
	if exited, err := Exited(id); err != nil || !exited {
		t.Fatalf("terminated child: exited=%v error=%v", exited, err)
	}
}

func TestWindowsBootIdentityComponentsAndFailures(t *testing.T) {
	id := windows.GUID{Data1: 1}
	guid := func() (windows.GUID, error) { return id, nil }
	sequence := func() (uint32, error) { return 12, nil }
	first, err := windowsBootIdentity(guid, sequence)
	if err != nil || first == "" {
		t.Fatalf("boot identity = %q, %v", first, err)
	}
	second, err := windowsBootIdentity(guid, func() (uint32, error) { return 13, nil })
	if err != nil || second == first {
		t.Fatalf("different boot sequence = %q, %v", second, err)
	}
	denied := errors.New("access denied")
	for _, tc := range []struct {
		name     string
		guid     func() (windows.GUID, error)
		sequence func() (uint32, error)
	}{
		{"GUID denied", func() (windows.GUID, error) { return windows.GUID{}, denied }, sequence},
		{"counter denied", guid, func() (uint32, error) { return 0, denied }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := windowsBootIdentity(tc.guid, tc.sequence); !errors.Is(err, denied) {
				t.Fatalf("failure was hidden: %v", err)
			}
		})
	}
	if _, err := windowsBootIdentity(func() (windows.GUID, error) { return windows.GUID{}, nil }, sequence); err == nil {
		t.Fatal("empty installation GUID accepted")
	}
	if _, err := windowsBootIdentity(guid, func() (uint32, error) { return 0, nil }); err == nil {
		t.Fatal("zero boot sequence accepted")
	}
}

func TestWindowsSignalSkipsExitedJobMember(t *testing.T) {
	cmd, id := startWindowsIdentityHelper(t)
	process, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE|windows.SYNCHRONIZE, false, uint32(cmd.Process.Pid))
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(process)
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(job)
	if err := windows.AssignProcessToJobObject(job, process); err != nil {
		t.Fatal(err)
	}
	if err := windows.TerminateJobObject(job, TerminationExitCode); err != nil {
		t.Fatal(err)
	}
	if result, err := windows.WaitForSingleObject(process, 5000); err != nil || result != windows.WAIT_OBJECT_0 {
		t.Fatalf("wait for job member: result=%d err=%v", result, err)
	}
	if err := Signal(id, syscall.SIGKILL); !errors.Is(err, ErrMismatch) {
		t.Fatalf("signal already-exited job member: %v", err)
	}
}

func TestWindowsSignalPreservesTerminationAndWaitFailures(t *testing.T) {
	t.Run("access denied while live", func(t *testing.T) {
		_, id := startWindowsIdentityHelper(t)
		h, err := OpenIdentity(id, windows.PROCESS_TERMINATE)
		if err != nil {
			t.Fatal(err)
		}
		defer windows.CloseHandle(h)
		err = terminateBoundProcess(h, func(windows.Handle, uint32) error {
			return windows.ERROR_ACCESS_DENIED
		})
		if !errors.Is(err, windows.ERROR_ACCESS_DENIED) || errors.Is(err, ErrMismatch) {
			t.Fatalf("live process denial was hidden: %v", err)
		}
		if exited, err := Exited(id); err != nil || exited {
			t.Fatalf("denied process was not left live: exited=%v err=%v", exited, err)
		}
	})
	t.Run("exit between check and termination", func(t *testing.T) {
		_, id := startWindowsIdentityHelper(t)
		h, err := OpenIdentity(id, windows.PROCESS_TERMINATE|windows.PROCESS_SET_QUOTA)
		if err != nil {
			t.Fatal(err)
		}
		defer windows.CloseHandle(h)
		job, err := windows.CreateJobObject(nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		defer windows.CloseHandle(job)
		if err := windows.AssignProcessToJobObject(job, h); err != nil {
			t.Fatal(err)
		}
		err = terminateBoundProcess(h, func(h windows.Handle, exitCode uint32) error {
			if err := windows.TerminateJobObject(job, exitCode); err != nil {
				t.Fatal(err)
			}
			if result, err := windows.WaitForSingleObject(h, 5000); err != nil || result != windows.WAIT_OBJECT_0 {
				t.Fatalf("wait for job member: result=%d err=%v", result, err)
			}
			return windows.TerminateProcess(h, exitCode)
		})
		if !errors.Is(err, ErrMismatch) {
			t.Fatalf("exited process was not skipped: %v", err)
		}
	})
	t.Run("wait fails before termination", func(t *testing.T) {
		called := false
		err := terminateBoundProcess(0, func(windows.Handle, uint32) error {
			called = true
			return nil
		})
		if err == nil || errors.Is(err, ErrMismatch) || called {
			t.Fatalf("invalid handle was not rejected: called=%v err=%v", called, err)
		}
	})
	t.Run("wait fails after denial", func(t *testing.T) {
		_, id := startWindowsIdentityHelper(t)
		h, err := OpenIdentity(id, windows.PROCESS_TERMINATE)
		if err != nil {
			t.Fatal(err)
		}
		closed := false
		defer func() {
			if !closed {
				windows.CloseHandle(h)
			}
		}()
		err = terminateBoundProcess(h, func(h windows.Handle, _ uint32) error {
			if err := windows.CloseHandle(h); err != nil {
				t.Fatal(err)
			}
			closed = true
			return windows.ERROR_ACCESS_DENIED
		})
		if !errors.Is(err, windows.ERROR_ACCESS_DENIED) || !errors.Is(err, windows.ERROR_INVALID_HANDLE) || errors.Is(err, ErrMismatch) {
			t.Fatalf("denial or wait error was hidden: %v", err)
		}
	})
}
