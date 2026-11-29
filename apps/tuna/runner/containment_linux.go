//go:build linux

package runner

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/boumenot/tuna/apps/tuna/procid"
	"golang.org/x/sys/unix"
	"google.golang.org/grpc/metadata"
)

// jobLeaf is the cgroup a job's root starts in: a "job-<id>" leaf beside
// the runner's own "runner" leaf in its delegated scope. A nil fd marks an
// uncontained job, which sends procid.Uncontained.
type jobLeaf struct {
	fd  int // verified directory fd, or -1 when uncontained
	rel string
	ref string
}

// runnerScope is the runner's delegated transient scope, acquired once.
type runnerScope struct {
	rel string // the scope's path relative to the cgroup2 mount
}

var (
	scopeOnce sync.Once
	scope     *runnerScope
	scopeErr  error

	// acquireScope, subreaping and the cgroup2 mount are replaced in tests.
	acquireScope = delegateScope
	becomeReaper = true
	cgroupRoot   = "/sys/fs/cgroup"

	linuxCommands sync.Map // *exec.Cmd -> *jobLeaf while the command is reported.
)

const scopeTimeout = 10 * time.Second

// prepareLeaf returns the job's leaf, acquiring the runner's scope on first
// use. Without delegation the job runs uncontained with a warning; a
// failure inside an acquired scope is a launch failure.
func (r *runner) prepareLeaf(jobID string) (*jobLeaf, error) {
	scopeOnce.Do(func() {
		scope, scopeErr = acquireScope(r.inc.GetIncarnationId())
		if scopeErr != nil {
			r.logf("warning: no delegated cgroup is available (%v); jobs run uncontained and descendants that leave the process tree may survive cancellation", scopeErr)
		}
		if !becomeReaper {
			return
		}
		if err := unix.Prctl(unix.PR_SET_CHILD_SUBREAPER, 1, 0, 0, 0); err != nil {
			r.logf("warning: could not become a child subreaper: %v", err)
		} else {
			go r.reapOrphans()
		}
	})
	if scope == nil {
		return &jobLeaf{fd: -1}, nil
	}
	rel := path.Join(scope.rel, procid.JobCgroupPrefix+jobID)
	dir := filepath.Join(cgroupRoot, rel)
	if err := unix.Mkdir(dir, 0o755); err != nil {
		return nil, fmt.Errorf("create job cgroup: %w", err)
	}
	fd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		_ = unix.Rmdir(dir)
		return nil, fmt.Errorf("open job cgroup: %w", err)
	}
	id, err := procid.CgroupID(fd)
	if err != nil {
		_ = unix.Close(fd)
		_ = unix.Rmdir(dir)
		return nil, fmt.Errorf("job cgroup id: %w", err)
	}
	return &jobLeaf{fd: fd, rel: rel, ref: procid.FormatCgroupRef(id, rel)}, nil
}

func (l *jobLeaf) value() string {
	if l.fd < 0 {
		return procid.Uncontained
	}
	return l.ref
}

// leafContext attaches the job's containment to a request.
func leafContext(ctx context.Context, l *jobLeaf) context.Context {
	if l == nil {
		return ctx
	}
	return metadata.AppendToOutgoingContext(ctx, procid.ContainmentMetadata, l.value())
}

// placeCommand starts the root inside the job leaf atomically
// (CLONE_INTO_CGROUP); a failed placement fails the start.
func placeCommand(cmd *exec.Cmd, l *jobLeaf) error {
	if l == nil {
		return errors.New("job containment is missing")
	}
	if l.fd >= 0 {
		if cmd.SysProcAttr == nil {
			cmd.SysProcAttr = &syscall.SysProcAttr{}
		}
		cmd.SysProcAttr.UseCgroupFD = true
		cmd.SysProcAttr.CgroupFD = l.fd
	}
	linuxCommands.Store(cmd, l)
	return nil
}

// close removes the empty leaf. A populated leaf is left for the broker,
// which kills it at takeover and removes it at release.
func (l *jobLeaf) close() error {
	if l == nil || l.fd < 0 {
		return nil
	}
	err := unix.Close(l.fd)
	l.fd = -1
	if rmErr := unix.Rmdir(filepath.Join(cgroupRoot, l.rel)); rmErr != nil &&
		!errors.Is(rmErr, syscall.EBUSY) && !errors.Is(rmErr, syscall.ENOENT) {
		err = errors.Join(err, fmt.Errorf("remove job cgroup: %w", rmErr))
	}
	return err
}

func startCommand(cmd *exec.Cmd) error { return cmd.Start() }

func closeCommand(cmd *exec.Cmd) error {
	linuxCommands.Delete(cmd)
	return nil
}

func commandContext(ctx context.Context, cmd *exec.Cmd) context.Context {
	if cmd == nil {
		return ctx
	}
	if l, ok := linuxCommands.Load(cmd); ok {
		return leafContext(ctx, l.(*jobLeaf))
	}
	return ctx
}

func leafOf(p *os.Process) *jobLeaf {
	var found *jobLeaf
	linuxCommands.Range(func(key, value any) bool {
		if key.(*exec.Cmd).Process == p {
			found = value.(*jobLeaf)
			return false
		}
		return true
	})
	return found
}

// stopContained kills a contained job: cgroup.kill covers every member,
// including ones forked during the kill, and the root is signalled through
// its pidfd. Uncontained jobs use the freeze rounds instead.
func (r *runner) stopContained(root *os.Process) (bool, error) {
	l := leafOf(root)
	if l == nil || l.fd < 0 {
		return false, nil
	}
	killErr := procid.KillCgroup(l.fd)
	err := r.killChild(root)
	if killErr != nil {
		if errors.Is(err, os.ErrProcessDone) {
			err = nil
		}
		return true, errors.Join(fmt.Errorf("kill job cgroup: %w", killErr), err)
	}
	return true, err
}

// reapOrphans reaps zombie orphans adopted as subreaper, each by its own
// PID; the unreaped root is left to its command's wait.
func (r *runner) reapOrphans() {
	self := os.Getpid()
	for range time.Tick(500 * time.Millisecond) {
		for _, pid := range zombieChildren(self) {
			r.mu.Lock()
			if r.child == nil || r.child.Pid != pid {
				var ws unix.WaitStatus
				_, _ = unix.Wait4(pid, &ws, unix.WNOHANG, nil)
			}
			r.mu.Unlock()
		}
	}
}

func zombieChildren(parent int) []int {
	entries, err := os.ReadDir("/proc")
	if err != nil {
		return nil
	}
	var pids []int
	for _, e := range entries {
		pid, err := strconv.Atoi(e.Name())
		if err != nil {
			continue
		}
		stat, err := os.ReadFile("/proc/" + e.Name() + "/stat")
		if err != nil {
			continue
		}
		i := bytes.LastIndexByte(stat, ')')
		if i < 0 {
			continue
		}
		fields := strings.Fields(string(stat[i+1:]))
		if len(fields) > 1 && fields[0] == "Z" && fields[1] == strconv.Itoa(parent) {
			pids = append(pids, pid)
		}
	}
	return pids
}

// delegateScope asks the user manager for a transient scope delegated to
// this process, as systemd-run --user --scope -p Delegate=yes does, then
// moves the runner into the scope's "runner" leaf so job leaves are its
// siblings and cgroup.kill never reaches the runner.
func delegateScope(incarnation string) (*runnerScope, error) {
	if _, err := procid.CgroupOf(os.Getpid()); err != nil {
		return nil, err
	}
	var st unix.Statfs_t
	if err := unix.Statfs(cgroupRoot, &st); err != nil || st.Type != unix.CGROUP2_SUPER_MAGIC {
		return nil, errors.Join(errors.New("no cgroup2 hierarchy"), err)
	}
	name := "tuna-runner-" + incarnation + ".scope"
	ctx, cancel := context.WithTimeout(context.Background(), scopeTimeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, "busctl", "--user", "call",
		"org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager",
		"StartTransientUnit", "ssa(sv)a(sa(sv))", name, "fail",
		"2", "PIDs", "au", "1", strconv.Itoa(os.Getpid()), "Delegate", "b", "true", "0").CombinedOutput()
	if err != nil {
		return nil, fmt.Errorf("start transient scope: %w: %s", err, bytes.TrimSpace(out))
	}
	var rel string
	for rel == "" || path.Base(rel) != name {
		if ctx.Err() != nil {
			return nil, fmt.Errorf("runner did not move into scope %s (cgroup %q)", name, rel)
		}
		time.Sleep(20 * time.Millisecond)
		rel, err = procid.CgroupOf(os.Getpid())
		if err != nil {
			return nil, err
		}
	}
	leaf := filepath.Join(cgroupRoot, rel, "runner")
	if err := unix.Mkdir(leaf, 0o755); err != nil {
		return nil, fmt.Errorf("create runner cgroup: %w", err)
	}
	if err := os.WriteFile(filepath.Join(leaf, "cgroup.procs"), []byte(strconv.Itoa(os.Getpid())), 0); err != nil {
		return nil, fmt.Errorf("enter runner cgroup: %w", err)
	}
	return &runnerScope{rel: rel}, nil
}
