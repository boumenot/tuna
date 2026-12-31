//go:build !windows

package runner

import (
	"os"
	"os/exec"
	"strconv"
	"syscall"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"golang.org/x/sys/unix"
)

func (r *runner) killChild(p *os.Process) error { return r.signalChild(p, syscall.SIGKILL) }

func commandIdentity(cmd *exec.Cmd) (*pb.ProcessIdentity, error) { return procid.Of(cmd.Process.Pid) }

func resumeCommand(_ *exec.Cmd, err error) error { return err }
func waitCommand(cmd *exec.Cmd) error            { return cmd.Wait() }
func forwardSignal(sig syscall.Signal) bool      { return sig != syscall.SIGINT }

func exitStatus(state *os.ProcessState) (int, *pb.Outcome) {
	if ws, ok := state.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		sig := ws.Signal()
		return 128 + int(sig), &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_SIGNALED,
			SignalNumber: ptr(int32(sig)), SignalName: ptr(signalName(sig))}
	}
	code := state.ExitCode()
	return code, &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: ptr(int64(code))}
}

func signalName(sig syscall.Signal) string {
	if name := unix.SignalName(sig); name != "" {
		return name
	}
	return "SIG" + strconv.Itoa(int(sig))
}

// totalCPU is the root's wait accounting, which includes every descendant
// the process tree waited for.
func totalCPU(_ *exec.Cmd, rootCPUMs *int64, _ func(string, ...any)) (*int64, pb.CpuTotalSource) {
	if rootCPUMs == nil {
		return nil, pb.CpuTotalSource_CPU_TOTAL_SOURCE_UNSPECIFIED
	}
	return rootCPUMs, pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT
}
