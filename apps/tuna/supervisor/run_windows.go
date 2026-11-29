//go:build windows

package supervisor

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"syscall"
	"time"

	"github.com/boumenot/tuna/apps/tuna/procid"
	"golang.org/x/sys/windows"
)

var freeConsole = windows.NewLazySystemDLL("kernel32.dll").NewProc("FreeConsole")

// Run supervises `tuna service` from the current executable until the process
// is terminated. The supervisor joins a kill-on-close job before starting the
// broker, so stopping the scheduled task (which terminates the supervisor)
// also stops the broker; running jobs survive as after any broker crash.
func Run(o Options, stderr io.Writer) int {
	logf := func(format string, args ...any) {
		f, err := openLog(o.Log)
		if err != nil {
			return
		}
		defer f.Close()
		_, _ = fmt.Fprintf(f, "%s tuna supervise: %s\n", time.Now().Format(time.RFC3339), fmt.Sprintf(format, args...))
	}
	probe, err := openLog(o.Log)
	if err != nil {
		_, _ = fmt.Fprintf(stderr, "tuna supervise: open log: %v\n", err)
		return 70
	}
	_ = probe.Close()
	exe, err := os.Executable()
	if err != nil {
		logf("resolve executable: %v", err)
		return 70
	}
	job, err := procid.CreateContainedJob()
	if err == nil {
		err = windows.AssignProcessToJobObject(job, windows.CurrentProcess())
	}
	if err != nil {
		// Without containment a stopped task would orphan the broker.
		logf("join kill-on-close job: %v", err)
		return 70
	}
	// The job handle stays open for the life of this process.
	// A logon task gets a console window; detach so it closes immediately.
	_, _, _ = freeConsole.Call()
	logf("supervising %s service %q", exe, o.ServiceArgs)
	start := func() (int, error) {
		if err := RotateLog(o.Log, MaxLogBytes); err != nil {
			logf("rotate log: %v", err)
		}
		f, err := openLog(o.Log)
		if err != nil {
			return 0, err
		}
		defer f.Close()
		cmd := exec.Command(exe, append([]string{"service"}, o.ServiceArgs...)...)
		cmd.Stdout, cmd.Stderr = f, f
		cmd.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_NO_WINDOW}
		if err := cmd.Start(); err != nil {
			return 0, err
		}
		_ = cmd.Wait()
		return cmd.ProcessState.ExitCode(), nil
	}
	Loop(context.Background(), start, Throttle, time.Now, Sleep, logf)
	return 0
}

func openLog(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_WRONLY|os.O_APPEND|os.O_CREATE, 0600)
}
