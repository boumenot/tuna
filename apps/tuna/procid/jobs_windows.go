//go:build windows

package procid

import (
	"context"
	"errors"
	"fmt"
	"math"
	"strconv"
	"sync"
	"time"
	"unsafe"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"golang.org/x/sys/windows"
	"google.golang.org/protobuf/proto"
)

var isProcessInJob = windows.NewLazySystemDLL("kernel32.dll").NewProc("IsProcessInJob")

func ProcessInJob(process, job windows.Handle) (bool, error) {
	var member int32
	ok, _, err := isProcessInJob.Call(uintptr(process), uintptr(job), uintptr(unsafe.Pointer(&member)))
	if ok == 0 {
		return false, fmt.Errorf("query job membership: %w", err)
	}
	return member != 0, nil
}

type jobAccounting struct {
	UserTime, KernelTime, PeriodUserTime, PeriodKernelTime           int64
	PageFaults, TotalProcesses, ActiveProcesses, TerminatedProcesses uint32
}

func JobActiveProcesses(job windows.Handle) (uint32, error) {
	var accounting jobAccounting
	err := windows.QueryInformationJobObject(job, windows.JobObjectBasicAccountingInformation,
		uintptr(unsafe.Pointer(&accounting)), uint32(unsafe.Sizeof(accounting)), nil)
	return accounting.ActiveProcesses, err
}

// JobCPUTime is the user and kernel CPU time of every process that has run
// in the job, including those that already exited.
func JobCPUTime(job windows.Handle) (time.Duration, error) {
	var accounting jobAccounting
	err := windows.QueryInformationJobObject(job, windows.JobObjectBasicAccountingInformation,
		uintptr(unsafe.Pointer(&accounting)), uint32(unsafe.Sizeof(accounting)), nil)
	if err != nil {
		return 0, err
	}
	if accounting.UserTime < 0 || accounting.KernelTime < 0 || accounting.UserTime > math.MaxInt64/100-accounting.KernelTime {
		return 0, fmt.Errorf("job CPU accounting is out of range")
	}
	return time.Duration(accounting.UserTime+accounting.KernelTime) * 100, nil
}

func CreateContainedJob() (windows.Handle, error) {
	h, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return 0, err
	}
	var limits windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	limits.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	_, err = windows.SetInformationJobObject(h, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&limits)), uint32(unsafe.Sizeof(limits)))
	if err != nil {
		windows.CloseHandle(h)
		return 0, err
	}
	return h, nil
}

type heldJob struct {
	handle windows.Handle
	source uint64
	runner *pb.RunnerIncarnation
	root   *pb.ProcessIdentity
}

type jobRegistry struct {
	mu   sync.Mutex
	jobs map[string]heldJob
}

func openLiveRunner(runner *pb.RunnerIncarnation) (windows.Handle, error) {
	h, err := OpenIdentity(runner.Process, windows.PROCESS_DUP_HANDLE)
	if err != nil {
		return 0, err
	}
	result, err := windows.WaitForSingleObject(h, 0)
	if err != nil || result != uint32(windows.WAIT_TIMEOUT) {
		windows.CloseHandle(h)
		return 0, errors.Join(errors.New("runner incarnation is not live"), err)
	}
	return h, nil
}

// ContainmentMetadata carries the runner-local job object handle value.
const ContainmentMetadata = "tuna-windows-job-handle"

func NewJobRegistry() JobContainment { return &jobRegistry{jobs: make(map[string]heldJob)} }

// Adopt duplicates the runner's job handle once the root is known. Before
// the root exists there is nothing to verify membership against, and a
// held handle is not durable, so the reference is always empty.
func (r *jobRegistry) Adopt(ctx context.Context, id string, runner *pb.RunnerIncarnation, root *pb.ProcessIdentity, value string) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if root == nil {
		return "", nil
	}
	source, err := strconv.ParseUint(value, 10, 64)
	if err != nil || source == 0 || uint64(uintptr(source)) != source || runner == nil {
		return "", fmt.Errorf("a valid Windows job handle and runner identity are required, got %q", value)
	}
	return "", r.adopt(id, runner, root, source)
}

func (r *jobRegistry) adopt(id string, runner *pb.RunnerIncarnation, root *pb.ProcessIdentity, source uint64) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if held, ok := r.jobs[id]; ok {
		if held.source != source || !proto.Equal(held.runner, runner) || !proto.Equal(held.root, root) {
			return errors.New("Windows job handle does not match the recorded containment")
		}
		// Still verify the source incarnation even when the duplicate is cached.
		h, err := openLiveRunner(runner)
		if err != nil {
			return err
		}
		return windows.CloseHandle(h)
	}
	owner, err := openLiveRunner(runner)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(owner)
	process, err := OpenIdentity(root, 0)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(process)
	var duplicate windows.Handle
	if err := windows.DuplicateHandle(owner, windows.Handle(source), windows.CurrentProcess(), &duplicate, 0, false, windows.DUPLICATE_SAME_ACCESS); err != nil {
		return fmt.Errorf("duplicate runner job handle: %w", err)
	}
	valid := false
	defer func() {
		if !valid {
			windows.CloseHandle(duplicate)
		}
	}()
	if _, err := JobActiveProcesses(duplicate); err != nil {
		return fmt.Errorf("duplicated handle is not a queryable job: %w", err)
	}
	var limits windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	if err := windows.QueryInformationJobObject(duplicate, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&limits)), uint32(unsafe.Sizeof(limits)), nil); err != nil {
		return err
	}
	flags := limits.BasicLimitInformation.LimitFlags
	if flags&windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE == 0 ||
		flags&(windows.JOB_OBJECT_LIMIT_BREAKAWAY_OK|windows.JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK) != 0 {
		return errors.New("duplicated job does not enforce kill-on-close without breakaway")
	}
	member, err := ProcessInJob(process, duplicate)
	if err != nil || !member {
		return errors.Join(errors.New("root is not a member of the duplicated job"), err)
	}
	member, err = ProcessInJob(owner, duplicate)
	if err != nil || member {
		return errors.Join(errors.New("runner must not be in its command job"), err)
	}
	r.jobs[id] = heldJob{duplicate, source, proto.Clone(runner).(*pb.RunnerIncarnation), proto.Clone(root).(*pb.ProcessIdentity)}
	valid = true
	return nil
}

func (r *jobRegistry) Empty(ctx context.Context, job *pb.Job, _ string) (bool, error) {
	if err := ctx.Err(); err != nil {
		return false, err
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if held, ok := r.jobs[job.JobId]; ok {
		count, err := JobActiveProcesses(held.handle)
		return count == 0 && err == nil, err
	}
	if job.Process == nil {
		return true, nil
	}
	if job.Grant == nil || job.Grant.Runner == nil {
		return false, errors.New("job runner identity is missing")
	}
	dead, err := Exited(job.Grant.Runner.Process)
	if err != nil || !dead {
		return false, errors.Join(errors.New("live or unverifiable runner has not supplied a job handle"), err)
	}
	return true, nil
}

func (r *jobRegistry) Terminate(ctx context.Context, job *pb.Job, ref string) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	r.mu.Lock()
	held, ok := r.jobs[job.JobId]
	if ok {
		err := windows.TerminateJobObject(held.handle, TerminationExitCode)
		r.mu.Unlock()
		return err
	}
	r.mu.Unlock()
	_, err := r.Empty(ctx, job, ref)
	return err
}

func (r *jobRegistry) Forget(job *pb.Job, _ string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	id := job.GetJobId()
	held, ok := r.jobs[id]
	if !ok {
		return nil
	}
	if err := windows.CloseHandle(held.handle); err != nil {
		return err
	}
	delete(r.jobs, id)
	return nil
}

func (r *jobRegistry) Close() error {
	r.mu.Lock()
	defer r.mu.Unlock()
	var failures []error
	for id, held := range r.jobs {
		if err := windows.CloseHandle(held.handle); err != nil {
			failures = append(failures, err)
		} else {
			delete(r.jobs, id)
		}
	}
	return errors.Join(failures...)
}
