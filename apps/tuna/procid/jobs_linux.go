//go:build linux

package procid

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"golang.org/x/sys/unix"
)

// ContainmentMetadata carries the runner's job cgroup as "<id>:<path>", the
// cgroup id and the path relative to the cgroup2 mount, or Uncontained.
const ContainmentMetadata = "tuna-linux-job-cgroup"

// Uncontained is the metadata value of a job that runs without a cgroup.
const Uncontained = "uncontained"

// JobCgroupPrefix names the job leaf of a job: JobCgroupPrefix + job id.
const JobCgroupPrefix = "job-"

// cgroupfs is the cgroup2 mount, isCgroup2 its filesystem check and
// procCgroup the process membership source, replaced in tests.
var (
	procCgroup = CgroupOf
	cgroupfs   = "/sys/fs/cgroup"
	isCgroup2  = func(fd int) error {
		var st unix.Statfs_t
		if err := unix.Fstatfs(fd, &st); err != nil {
			return err
		}
		if st.Type != unix.CGROUP2_SUPER_MAGIC {
			return errors.New("not a cgroup2 filesystem")
		}
		return nil
	}
)

// FormatCgroupRef encodes a job cgroup for metadata and the durable record.
func FormatCgroupRef(id uint64, rel string) string { return strconv.FormatUint(id, 10) + ":" + rel }

// ParseCgroupRef decodes FormatCgroupRef, rejecting any path that is not a
// clean descendant of the cgroup2 mount.
func ParseCgroupRef(ref string) (uint64, string, error) {
	digits, rel, ok := strings.Cut(ref, ":")
	id, err := strconv.ParseUint(digits, 10, 64)
	if !ok || err != nil || id == 0 || rel == "" || path.IsAbs(rel) || path.Clean(rel) != rel ||
		rel == ".." || strings.HasPrefix(rel, "../") || strings.ContainsAny(rel, "\x00\n") {
		return 0, "", fmt.Errorf("malformed job cgroup reference %q", ref)
	}
	return id, rel, nil
}

// CgroupID is the 64-bit cgroup id of an open cgroup2 directory: its inode.
func CgroupID(fd int) (uint64, error) {
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return 0, err
	}
	return st.Ino, nil
}

// CgroupOf returns a process's cgroup2 path relative to the mount.
func CgroupOf(pid int) (string, error) {
	data, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/cgroup")
	if err != nil {
		return "", err
	}
	for _, line := range bytes.Split(data, []byte("\n")) {
		if rest, ok := bytes.CutPrefix(line, []byte("0::/")); ok {
			return string(rest), nil
		}
	}
	return "", fmt.Errorf("process %d is not in a cgroup2 hierarchy", pid)
}

// within reports whether cgroup rel is base or one of its descendants.
func within(rel, base string) bool {
	return base == "" || rel == base || strings.HasPrefix(rel, base+"/")
}

// errGone reports that the recorded cgroup no longer exists.
var errGone = errors.New("job cgroup no longer exists")

// openCgroup opens ref's directory and verifies that it is the recorded
// cgroup, owned by this user. A missing directory or another id at the path
// is errGone: cgroup ids are never reused within a boot, and the recorded
// cgroup cannot be recreated.
func openCgroup(ref string) (int, string, error) {
	id, rel, err := ParseCgroupRef(ref)
	if err != nil {
		return -1, "", err
	}
	fd, err := unix.Open(filepath.Join(cgroupfs, rel), unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if errors.Is(err, syscall.ENOENT) {
		return -1, rel, errGone
	}
	if err != nil {
		return -1, rel, fmt.Errorf("open job cgroup %q: %w", rel, err)
	}
	if err := verifyCgroup(fd, id); err != nil {
		_ = unix.Close(fd)
		return -1, rel, err
	}
	return fd, rel, nil
}

func verifyCgroup(fd int, id uint64) error {
	if err := isCgroup2(fd); err != nil {
		return err
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		return err
	}
	if st.Ino != id {
		return errGone
	}
	if st.Uid != uint32(os.Getuid()) {
		return errors.New("job cgroup is not owned by this user")
	}
	return nil
}

type cgroupRegistry struct{}

// NewJobRegistry returns the Linux job cgroup registry. It keeps no state:
// every operation reopens the durable reference and checks its id.
func NewJobRegistry() JobContainment { return cgroupRegistry{} }

// Adopt verifies a runner's job cgroup: a "job-<id>" leaf in the live
// runner's own subtree that does not contain the runner and, when the root
// is live, contains it.
func (cgroupRegistry) Adopt(ctx context.Context, id string, runner *pb.RunnerIncarnation, root *pb.ProcessIdentity, value string) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	if runner == nil || runner.Process == nil {
		return "", errors.New("a runner incarnation is required")
	}
	if value == Uncontained {
		return "", nil
	}
	if err := currentBootMatches(runner.Process); err != nil {
		return "", err
	}
	fd, rel, err := openCgroup(value)
	if errors.Is(err, errGone) && root != nil && path.Base(rel) == JobCgroupPrefix+id {
		// A cgroup that no longer exists is empty; the scheduler still
		// rejects a reference that differs from the recorded one.
		if exited, exitErr := Exited(root); exitErr == nil && exited {
			return value, nil
		}
	}
	if errors.Is(err, errGone) {
		return "", fmt.Errorf("job cgroup %q is not the reported cgroup", rel)
	}
	if err != nil {
		return "", err
	}
	defer unix.Close(fd)
	if path.Base(rel) != JobCgroupPrefix+id {
		return "", fmt.Errorf("job cgroup %q is not the leaf of job %s", rel, id)
	}
	runnerCgroup, err := liveCgroup(runner.Process)
	if err != nil {
		return "", fmt.Errorf("runner cgroup: %w", err)
	}
	parent := path.Dir(rel)
	if parent == "." {
		parent = ""
	}
	if runnerCgroup == "" || within(runnerCgroup, rel) || !within(runnerCgroup, parent) {
		return "", fmt.Errorf("job cgroup %q is not a leaf beside runner cgroup %q", rel, runnerCgroup)
	}
	if root != nil {
		rootCgroup, err := liveCgroup(root)
		if err != nil && !errors.Is(err, errExited) {
			return "", fmt.Errorf("root cgroup: %w", err)
		}
		if err == nil && !within(rootCgroup, rel) {
			return "", fmt.Errorf("job root is in cgroup %q, not %q", rootCgroup, rel)
		}
	}
	return value, nil
}

var errExited = errors.New("process exited")

// liveCgroup reads the cgroup of a live identified incarnation, checking
// the identity again afterwards so a reused PID is never attributed.
func liveCgroup(p *pb.ProcessIdentity) (string, error) {
	if exited, err := Exited(p); err != nil {
		return "", err
	} else if exited {
		return "", errExited
	}
	cgroup, err := procCgroup(int(p.Pid))
	if exited, exitErr := Exited(p); exitErr != nil {
		return "", exitErr
	} else if exited {
		return "", errExited
	}
	return cgroup, err
}

// cgroupCurrentBoot relates a durable cgroup reference to the current
// kernel boot. A cgroup cannot survive a different Linux kernel boot.
func cgroupCurrentBoot(job *pb.Job, ref string) (bool, error) {
	if _, _, err := ParseCgroupRef(ref); err != nil {
		return false, err
	}
	runner := job.GetGrant().GetRunner().GetProcess()
	if runner.GetBootId() == "" {
		return false, ErrUnknownBoot
	}
	if !validBootID(runner.BootId) {
		return false, errors.New("recorded Linux cgroup boot identity is invalid")
	}
	current, err := CurrentBootID()
	if err != nil {
		return false, err
	}
	return runner.BootId == current, nil
}

// Empty reports whether the recorded cgroup is unpopulated or gone. A job
// without a reference relies on its tracked identities alone.
func (cgroupRegistry) Empty(ctx context.Context, job *pb.Job, ref string) (bool, error) {
	if err := ctx.Err(); err != nil || ref == "" {
		return err == nil, err
	}
	sameBoot, err := cgroupCurrentBoot(job, ref)
	if err != nil {
		return false, err
	}
	if !sameBoot {
		return true, nil
	}
	fd, _, err := openCgroup(ref)
	if errors.Is(err, errGone) {
		return true, nil
	}
	if err != nil {
		return false, err
	}
	defer unix.Close(fd)
	events, err := readAt(fd, "cgroup.events")
	if err != nil {
		return false, err
	}
	for _, line := range bytes.Split(events, []byte("\n")) {
		switch string(bytes.TrimSpace(line)) {
		case "populated 0":
			return true, nil
		case "populated 1":
			return false, nil
		}
	}
	return false, errors.New("cgroup.events has no populated key")
}

// Terminate kills every member of the recorded cgroup and its descendants,
// including members forked during the kill.
func (cgroupRegistry) Terminate(ctx context.Context, job *pb.Job, ref string) error {
	if err := ctx.Err(); err != nil || ref == "" {
		return err
	}
	sameBoot, err := cgroupCurrentBoot(job, ref)
	if err != nil || !sameBoot {
		return err
	}
	fd, _, err := openCgroup(ref)
	if errors.Is(err, errGone) {
		return nil
	}
	if err != nil {
		return err
	}
	defer unix.Close(fd)
	return KillCgroup(fd)
}

// KillCgroup writes cgroup.kill through an open, verified cgroup directory.
func KillCgroup(fd int) error {
	kill, err := unix.Openat(fd, "cgroup.kill", unix.O_WRONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0)
	if err != nil {
		return fmt.Errorf("open cgroup.kill: %w", err)
	}
	defer unix.Close(kill)
	if _, err := unix.Write(kill, []byte("1")); err != nil {
		return fmt.Errorf("write cgroup.kill: %w", err)
	}
	return nil
}

// Forget removes the empty job leaf. A busy or missing leaf is left alone.
func (cgroupRegistry) Forget(job *pb.Job, ref string) error {
	if ref == "" {
		return nil
	}
	sameBoot, err := cgroupCurrentBoot(job, ref)
	if err != nil || !sameBoot {
		return err
	}
	fd, rel, err := openCgroup(ref)
	if errors.Is(err, errGone) {
		return nil
	}
	if err != nil {
		return err
	}
	_ = unix.Close(fd)
	err = unix.Rmdir(filepath.Join(cgroupfs, rel))
	if err == nil || errors.Is(err, syscall.EBUSY) || errors.Is(err, syscall.ENOENT) {
		return nil
	}
	return fmt.Errorf("remove job cgroup %q: %w", rel, err)
}

func (cgroupRegistry) Close() error { return nil }

func readAt(dir int, name string) ([]byte, error) {
	fd, err := unix.Openat(dir, name, unix.O_RDONLY|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0)
	if err != nil {
		return nil, fmt.Errorf("open %s: %w", name, err)
	}
	f := os.NewFile(uintptr(fd), name)
	defer f.Close()
	data, err := readAll(f)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", name, err)
	}
	return data, nil
}

func readAll(f fs.File) ([]byte, error) {
	var buf bytes.Buffer
	_, err := buf.ReadFrom(f)
	return buf.Bytes(), err
}
