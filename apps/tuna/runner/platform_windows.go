//go:build windows

package runner

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"sync"
	"syscall"
	"time"
	"unsafe"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"golang.org/x/sys/windows"
	"google.golang.org/grpc/metadata"
)

type windowsCommand struct {
	job, process, thread windows.Handle
	streams              []io.Closer
	outputs              chan error
	outputCount          int
	mu                   sync.Mutex
}

var windowsCommands sync.Map // *os.Process -> *windowsCommand; handles live until closeCommand.

func (r *runner) killChild(p *os.Process) error { return r.stopTree(p, nil) }

func forwardSignal(syscall.Signal) bool { return false }

// signalName names a console event by its Go signal: Ctrl+C is SIGINT and
// a console close, logoff or shutdown is SIGTERM.
func signalName(sig syscall.Signal) string {
	switch sig {
	case syscall.SIGINT:
		return "SIGINT"
	case syscall.SIGTERM:
		return "SIGTERM"
	}
	return "SIG" + strconv.Itoa(int(sig))
}

func commandIdentity(cmd *exec.Cmd) (*pb.ProcessIdentity, error) {
	value, ok := windowsCommands.Load(cmd.Process)
	if !ok {
		return nil, errors.New("Windows command containment is missing")
	}
	state := value.(*windowsCommand)
	start, err := procid.ProcessCreation(state.process)
	if err != nil {
		return nil, resumeCommand(cmd, err)
	}
	boot, err := procid.CurrentBootID()
	if err != nil {
		return nil, resumeCommand(cmd, err)
	}
	return &pb.ProcessIdentity{Pid: int64(cmd.Process.Pid), StartTime: contract.Timestamp(start), BootId: boot}, nil
}

func startCommand(cmd *exec.Cmd) (err error) {
	if cmd.Err != nil {
		return cmd.Err
	}
	if cmd.Process != nil {
		return errors.New("command already started")
	}
	state := &windowsCommand{outputs: make(chan error, 2)}
	var childHandles []windows.Handle
	var childFiles []*os.File
	var copies []func()
	defer func() {
		for _, h := range childHandles {
			windows.CloseHandle(h)
		}
		for _, f := range childFiles {
			f.Close()
		}
		if err != nil {
			for _, stream := range state.streams {
				stream.Close()
			}
			if state.thread != 0 {
				windows.CloseHandle(state.thread)
			}
			if state.process != 0 {
				_ = windows.TerminateProcess(state.process, procid.TerminationExitCode)
				_, _ = windows.WaitForSingleObject(state.process, windows.INFINITE)
				windows.CloseHandle(state.process)
			}
			if state.job != 0 {
				windows.CloseHandle(state.job)
			}
		}
	}()
	for index, stream := range []any{cmd.Stdin, cmd.Stdout, cmd.Stderr} {
		var file *os.File
		if f, ok := stream.(*os.File); ok {
			file = f
		} else {
			read, write, pipeErr := os.Pipe()
			if pipeErr != nil {
				return pipeErr
			}
			if index == 0 {
				file = read
				state.streams = append(state.streams, write)
				copies = append(copies, func() {
					if input, ok := stream.(io.Reader); ok {
						_, _ = io.Copy(write, input)
					}
					_ = write.Close()
				})
			} else {
				file = write
				state.streams = append(state.streams, read)
				state.outputCount++
				copies = append(copies, func() {
					output, ok := stream.(io.Writer)
					if !ok {
						output = io.Discard
					}
					_, copyErr := io.Copy(output, read)
					_ = read.Close()
					state.outputs <- copyErr
				})
			}
			childFiles = append(childFiles, file)
		}
		var handle windows.Handle
		if err := windows.DuplicateHandle(windows.CurrentProcess(), windows.Handle(file.Fd()),
			windows.CurrentProcess(), &handle, 0, true, windows.DUPLICATE_SAME_ACCESS); err != nil {
			return err
		}
		childHandles = append(childHandles, handle)
	}
	state.job, err = procid.CreateContainedJob()
	if err != nil {
		return err
	}
	attributes, err := windows.NewProcThreadAttributeList(2)
	if err != nil {
		return err
	}
	defer attributes.Delete()
	if err := attributes.Update(windows.PROC_THREAD_ATTRIBUTE_HANDLE_LIST, unsafe.Pointer(&childHandles[0]),
		uintptr(len(childHandles))*unsafe.Sizeof(childHandles[0])); err != nil {
		return err
	}
	// JOB_LIST atomically assigns containment during CreateProcess. x/sys
	// does not expose this Windows 10 attribute yet.
	const procThreadAttributeJobList = 0x0002000d
	if err := attributes.Update(procThreadAttributeJobList, unsafe.Pointer(&state.job), unsafe.Sizeof(state.job)); err != nil {
		return err
	}
	startup := windows.StartupInfoEx{}
	startup.Cb = uint32(unsafe.Sizeof(startup))
	startup.Flags = windows.STARTF_USESTDHANDLES
	startup.StdInput, startup.StdOutput, startup.StdErr = childHandles[0], childHandles[1], childHandles[2]
	startup.ProcThreadAttributeList = attributes.List()
	app, err := windows.UTF16PtrFromString(cmd.Path)
	if err != nil {
		return err
	}
	command, err := windows.UTF16PtrFromString(windows.ComposeCommandLine(cmd.Args))
	if err != nil {
		return err
	}
	var env []uint16
	for _, value := range cmd.Environ() {
		entry, conversion := windows.UTF16FromString(value)
		if conversion != nil {
			return conversion
		}
		env = append(env, entry...)
	}
	env = append(env, 0)
	if len(env) == 1 {
		env = append(env, 0)
	}
	var cwd *uint16
	if cmd.Dir != "" {
		cwd, err = windows.UTF16PtrFromString(cmd.Dir)
		if err != nil {
			return err
		}
	}
	var info windows.ProcessInformation
	if err := windows.CreateProcess(app, command, nil, nil, true,
		windows.CREATE_SUSPENDED|windows.CREATE_UNICODE_ENVIRONMENT|windows.EXTENDED_STARTUPINFO_PRESENT,
		&env[0], cwd, &startup.StartupInfo, &info); err != nil {
		return err
	}
	state.process, state.thread = info.Process, info.Thread
	cmd.Process, err = os.FindProcess(int(info.ProcessId))
	if err != nil {
		return err
	}
	windowsCommands.Store(cmd.Process, state)
	for _, copyStream := range copies {
		go copyStream()
	}
	return nil
}

func resumeCommand(cmd *exec.Cmd, reportError error) error {
	value, ok := windowsCommands.Load(cmd.Process)
	if !ok {
		return errors.New("Windows command containment is missing")
	}
	state := value.(*windowsCommand)
	state.mu.Lock()
	defer state.mu.Unlock()
	if reportError != nil {
		return errors.Join(reportError, windows.TerminateJobObject(state.job, procid.TerminationExitCode))
	}
	if state.thread == 0 {
		return nil
	}
	_, err := windows.ResumeThread(state.thread)
	if err != nil {
		return errors.Join(err, windows.TerminateJobObject(state.job, procid.TerminationExitCode))
	}
	err = windows.CloseHandle(state.thread)
	state.thread = 0
	return err
}

func commandContext(ctx context.Context, cmd *exec.Cmd) context.Context {
	if cmd == nil || cmd.Process == nil {
		return ctx
	}
	if value, ok := windowsCommands.Load(cmd.Process); ok {
		state := value.(*windowsCommand)
		return metadata.AppendToOutgoingContext(ctx, procid.ContainmentMetadata, strconv.FormatUint(uint64(state.job), 10))
	}
	return ctx
}

func closeCommand(cmd *exec.Cmd) error {
	value, ok := windowsCommands.LoadAndDelete(cmd.Process)
	if !ok {
		return nil
	}
	state := value.(*windowsCommand)
	state.mu.Lock()
	defer state.mu.Unlock()
	var failures []error
	for _, stream := range state.streams {
		_ = stream.Close()
	}
	for _, h := range []windows.Handle{state.thread, state.process, state.job} {
		if h != 0 {
			failures = append(failures, windows.CloseHandle(h))
		}
	}
	return errors.Join(failures...)
}

func waitCommand(cmd *exec.Cmd) error {
	state, err := cmd.Process.Wait()
	cmd.ProcessState = state
	value, ok := windowsCommands.Load(cmd.Process)
	if ok {
		native := value.(*windowsCommand)
		for i := 0; i < native.outputCount; i++ {
			err = errors.Join(err, <-native.outputs)
		}
	}
	if err == nil && !state.Success() {
		return &exec.ExitError{ProcessState: state}
	}
	return err
}

func observeRootExit(pid int) (time.Time, error) {
	h, err := windows.OpenProcess(windows.SYNCHRONIZE, false, uint32(pid))
	if err != nil {
		return time.Time{}, err
	}
	defer windows.CloseHandle(h)
	result, err := windows.WaitForSingleObject(h, windows.INFINITE)
	if err != nil || result != windows.WAIT_OBJECT_0 {
		return time.Time{}, errors.Join(fmt.Errorf("unexpected root wait result %d", result), err)
	}
	return time.Now(), nil
}

func (r *runner) stopTree(root *os.Process, _ *pb.ProcessIdentity) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.child != root || !r.childSignalable {
		return os.ErrProcessDone
	}
	value, ok := windowsCommands.Load(root)
	if !ok {
		return errors.New("command job handle is missing")
	}
	state := value.(*windowsCommand)
	if err := windows.TerminateJobObject(state.job, procid.TerminationExitCode); err != nil {
		return fmt.Errorf("terminate command job: %w", err)
	}
	if err := windows.TerminateProcess(state.process, procid.TerminationExitCode); err != nil {
		result, waitErr := windows.WaitForSingleObject(state.process, 5000)
		if waitErr != nil || result != windows.WAIT_OBJECT_0 {
			return errors.Join(fmt.Errorf("terminate root process: %w (wait result %d)", err, result), waitErr)
		}
	}
	return nil
}

func exitStatus(state *os.ProcessState) (int, *pb.Outcome) {
	code := uint32(state.ExitCode())
	return int(code), &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: ptr(int64(code))}
}

// totalCPU is the job object's accounting of every process in the job.
func totalCPU(cmd *exec.Cmd, _ *int64, logf func(string, ...any)) (*int64, pb.CpuTotalSource) {
	value, ok := windowsCommands.Load(cmd.Process)
	if !ok {
		return nil, pb.CpuTotalSource_CPU_TOTAL_SOURCE_UNSPECIFIED
	}
	state := value.(*windowsCommand)
	state.mu.Lock()
	defer state.mu.Unlock()
	if state.job == 0 {
		return nil, pb.CpuTotalSource_CPU_TOTAL_SOURCE_UNSPECIFIED
	}
	total, err := procid.JobCPUTime(state.job)
	if err != nil {
		logf("could not read the command job's CPU accounting: %v", err)
		return nil, pb.CpuTotalSource_CPU_TOTAL_SOURCE_UNSPECIFIED
	}
	return ptr(total.Milliseconds()), pb.CpuTotalSource_CPU_TOTAL_SOURCE_JOB_OBJECT
}
