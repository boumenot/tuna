//go:build windows

package runner

import (
	"os"
	"testing"

	"github.com/boumenot/tuna/apps/tuna/procid"
	"golang.org/x/sys/windows"
)

func TestWindowsIdentityFailureTerminatesSuspendedRoot(t *testing.T) {
	cmd := newCommand(Options{Command: []string{os.Args[0], "-test.run=^TestWindowsCommandHelper$"},
		Stdin: os.Stdin, Stdout: os.Stdout, Stderr: os.Stderr}, append(os.Environ(), "TUNA_WINDOWS_HELPER=leaf"))
	if err := startCommand(cmd); err != nil {
		t.Fatal(err)
	}
	defer closeCommand(cmd)
	identity, err := commandIdentity(cmd)
	if err != nil {
		t.Fatal(err)
	}
	bound, err := procid.OpenIdentity(identity, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(bound)
	value, _ := windowsCommands.Load(cmd.Process)
	state := value.(*windowsCommand)
	if err := windows.CloseHandle(state.process); err != nil {
		t.Fatal(err)
	}
	state.process = 0
	if _, err := commandIdentity(cmd); err == nil {
		t.Fatal("invalid retained identity handle was accepted")
	}
	done, err := windows.WaitForSingleObject(bound, 1000)
	if err != nil || done != windows.WAIT_OBJECT_0 {
		t.Fatalf("identity failure left root suspended: wait=%d err=%v", done, err)
	}
	_ = waitCommand(cmd)
	if cmd.ProcessState.ExitCode() != 137 {
		t.Fatalf("failure cleanup exit: %v", cmd.ProcessState)
	}
}
