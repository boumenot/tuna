//go:build linux

package procid

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

type fakeCgroups struct {
	t       *testing.T
	members map[int]string
}

// newFakeCgroups maps the cgroup2 mount to a temporary tree and process
// membership to a table, keeping real process identities.
func newFakeCgroups(t *testing.T) *fakeCgroups {
	f := &fakeCgroups{t: t, members: map[int]string{}}
	saved := []any{cgroupfs, isCgroup2, procCgroup}
	cgroupfs = t.TempDir()
	isCgroup2 = func(int) error { return nil }
	procCgroup = func(pid int) (string, error) {
		if c, ok := f.members[pid]; ok {
			return c, nil
		}
		return "", os.ErrNotExist
	}
	t.Cleanup(func() {
		cgroupfs, isCgroup2, procCgroup = saved[0].(string), saved[1].(func(int) error), saved[2].(func(int) (string, error))
	})
	return f
}

// leaf creates a cgroup directory with the given events and returns its ref.
func (f *fakeCgroups) leaf(rel, events string) string {
	dir := filepath.Join(cgroupfs, rel)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		f.t.Fatal(err)
	}
	for name, data := range map[string]string{"cgroup.events": events, "cgroup.kill": ""} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(data), 0o600); err != nil {
			f.t.Fatal(err)
		}
	}
	var st syscall.Stat_t
	if err := syscall.Stat(dir, &st); err != nil {
		f.t.Fatal(err)
	}
	return FormatCgroupRef(st.Ino, rel)
}

func liveChild(t *testing.T) *pb.ProcessIdentity {
	t.Helper()
	cmd := exec.Command("/bin/sleep", "30")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
	id, err := Of(cmd.Process.Pid)
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func TestCgroupAdoptVerifiesLeaf(t *testing.T) {
	f := newFakeCgroups(t)
	ctx, r := context.Background(), NewJobRegistry()
	self, err := Self()
	if err != nil {
		t.Fatal(err)
	}
	runner := &pb.RunnerIncarnation{IncarnationId: "r", Process: self}
	root := liveChild(t)
	f.members[int(self.Pid)] = "user.slice/tuna-runner-1.scope/runner"
	f.members[int(root.Pid)] = "user.slice/tuna-runner-1.scope/job-a"
	ref := f.leaf("user.slice/tuna-runner-1.scope/job-a", "populated 1\n")

	if got, err := r.Adopt(ctx, "a", runner, nil, ref); err != nil || got != ref {
		t.Fatalf("claim adoption = %q, %v", got, err)
	}
	if got, err := r.Adopt(ctx, "a", runner, root, ref); err != nil || got != ref {
		t.Fatalf("start adoption = %q, %v", got, err)
	}
	if got, err := r.Adopt(ctx, "a", runner, root, Uncontained); err != nil || got != "" {
		t.Fatalf("uncontained adoption = %q, %v", got, err)
	}
	id, rel, _ := ParseCgroupRef(ref)
	nested := f.leaf("user.slice/tuna-runner-1.scope/runner/job-b", "populated 0\n")
	other := f.leaf("user.slice/other.scope/job-a", "populated 0\n")
	for name, tc := range map[string]struct{ job, ref string }{
		"wrong id":           {"a", FormatCgroupRef(id+1, rel)},
		"wrong job":          {"b", ref},
		"outside runner":     {"a", other},
		"escaping path":      {"a", FormatCgroupRef(id, "../job-a")},
		"absolute path":      {"a", FormatCgroupRef(id, "/"+rel)},
		"malformed":          {"a", "job-a"},
		"runner inside leaf": {"b", nested},
	} {
		if name == "runner inside leaf" {
			f.members[int(self.Pid)] = "user.slice/tuna-runner-1.scope/runner/job-b/x"
		}
		if got, err := r.Adopt(ctx, tc.job, runner, nil, tc.ref); err == nil {
			t.Errorf("%s: adopted %q", name, got)
		}
	}
	// The nested tier creates the leaf under the runner's own cgroup.
	f.members[int(self.Pid)] = "user.slice/tuna-runner-1.scope/runner"
	if _, err := r.Adopt(ctx, "b", runner, nil, nested); err != nil {
		t.Fatalf("nested leaf rejected: %v", err)
	}
	f.members[int(root.Pid)] = "user.slice/other.scope/job-a"
	if _, err := r.Adopt(ctx, "a", runner, root, ref); err == nil {
		t.Fatal("root outside the job cgroup adopted")
	}
}

func TestCgroupAdoptRejectsInconclusiveRootRecheck(t *testing.T) {
	cgroups := newFakeCgroups(t)
	kernel := newFakeOS(t)
	kernel.now = 10 * tickNanos
	kernel.spawn(42, 1)
	kernel.spawn(43, 42)
	runnerID, err := Of(42)
	if err != nil {
		t.Fatal(err)
	}
	root, err := Of(43)
	if err != nil {
		t.Fatal(err)
	}
	cgroups.members[42], cgroups.members[43] = "s/runner", "s/job-a"
	ref := cgroups.leaf("s/job-a", "populated 1\n")
	readCgroup := procCgroup
	procCgroup = func(pid int) (string, error) {
		member, err := readCgroup(pid)
		if pid == 43 {
			kernel.bootErr = syscall.EACCES
		}
		return member, err
	}
	runner := &pb.RunnerIncarnation{IncarnationId: "r", Process: runnerID}
	if got, err := NewJobRegistry().Adopt(context.Background(), "a", runner, root, ref); got != "" || !errors.Is(err, syscall.EACCES) {
		t.Fatalf("adopt after root recheck was denied: ref=%q err=%v", got, err)
	}
}

func TestCgroupReleaseAndTermination(t *testing.T) {
	f := newFakeCgroups(t)
	ctx, r := context.Background(), NewJobRegistry()
	self, err := Self()
	if err != nil {
		t.Fatal(err)
	}
	job := &pb.Job{JobId: "a", Grant: &pb.Grant{Runner: &pb.RunnerIncarnation{Process: self}}}
	busy := f.leaf("s/job-a", "frozen 0\npopulated 1\n")
	idle := f.leaf("s/job-b", "populated 0\nfrozen 0\n")
	if empty, err := r.Empty(ctx, job, busy); err != nil || empty {
		t.Fatalf("populated cgroup empty=%v err=%v", empty, err)
	}
	if empty, err := r.Empty(ctx, job, idle); err != nil || !empty {
		t.Fatalf("unpopulated cgroup empty=%v err=%v", empty, err)
	}
	if empty, err := r.Empty(ctx, nil, ""); err != nil || !empty {
		t.Fatalf("uncontained job empty=%v err=%v", empty, err)
	}
	if err := r.Terminate(ctx, job, busy); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(filepath.Join(cgroupfs, "s/job-a/cgroup.kill")); string(data) != "1" {
		t.Fatalf("cgroup.kill = %q", data)
	}
	id, rel, _ := ParseCgroupRef(busy)
	replaced := FormatCgroupRef(id+1, rel)
	if empty, err := r.Empty(ctx, job, replaced); err != nil || !empty {
		t.Fatalf("replaced cgroup empty=%v err=%v", empty, err)
	}
	if err := r.Terminate(ctx, job, replaced); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cgroupfs, "s/job-a/cgroup.events"), []byte("frozen 0\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Empty(ctx, job, busy); err == nil {
		t.Fatal("cgroup.events without populated accepted")
	}
	if err := os.RemoveAll(filepath.Join(cgroupfs, "s")); err != nil {
		t.Fatal(err)
	}
	if empty, err := r.Empty(ctx, job, busy); err != nil || !empty {
		t.Fatalf("removed cgroup empty=%v err=%v", empty, err)
	}
	if err := r.Forget(job, busy); err != nil {
		t.Fatal(err)
	}
}

func TestCgroupReferenceCannotActOnAnotherBoot(t *testing.T) {
	f := newFakeCgroups(t)
	ctx, registry := context.Background(), NewJobRegistry()
	self, err := Self()
	if err != nil {
		t.Fatal(err)
	}
	ref := f.leaf("s/job-a", "populated 1\n")
	job := &pb.Job{JobId: "a", Grant: &pb.Grant{Runner: &pb.RunnerIncarnation{Process: self}}}
	self.BootId = "22222222-2222-4222-8222-222222222222"
	if empty, err := registry.Empty(ctx, job, ref); err != nil || !empty {
		t.Fatalf("previous-boot cgroup: empty=%v err=%v", empty, err)
	}
	if err := registry.Terminate(ctx, job, ref); err != nil {
		t.Fatal(err)
	}
	if err := registry.Forget(job, ref); err != nil {
		t.Fatal(err)
	}
	if empty, err := registry.Empty(ctx, job, "malformed"); empty || err == nil {
		t.Fatalf("malformed previous-boot cgroup: empty=%v err=%v", empty, err)
	}
	killPath := filepath.Join(cgroupfs, "s/job-a/cgroup.kill")
	if data, err := os.ReadFile(killPath); err != nil || len(data) != 0 {
		t.Fatalf("previous boot changed replacement cgroup: %q, %v", data, err)
	}
	self.BootId = ""
	if empty, err := registry.Empty(ctx, job, ref); empty || !errors.Is(err, ErrUnknownBoot) {
		t.Fatalf("unknown boot: empty=%v err=%v", empty, err)
	}
	if err := registry.Terminate(ctx, job, ref); !errors.Is(err, ErrUnknownBoot) {
		t.Fatalf("unknown boot termination: %v", err)
	}
	if err := registry.Forget(job, ref); !errors.Is(err, ErrUnknownBoot) {
		t.Fatalf("unknown boot cleanup: %v", err)
	}
	if data, err := os.ReadFile(killPath); err != nil || len(data) != 0 {
		t.Fatalf("unknown boot changed cgroup: %q, %v", data, err)
	}
	fake := newFakeOS(t)
	fake.bootErr = syscall.EACCES
	self.BootId = fakeBootID
	if empty, err := registry.Empty(ctx, job, ref); empty || !errors.Is(err, syscall.EACCES) {
		t.Fatalf("boot read denied: empty=%v err=%v", empty, err)
	}
	if err := registry.Terminate(ctx, job, ref); !errors.Is(err, syscall.EACCES) {
		t.Fatalf("boot read denied during termination: %v", err)
	}
	if err := registry.Forget(job, ref); !errors.Is(err, syscall.EACCES) {
		t.Fatalf("boot read denied during cleanup: %v", err)
	}
}

func TestCgroupAdoptAcceptsRemovedLeafAfterRootExit(t *testing.T) {
	f := newFakeCgroups(t)
	self, err := Self()
	if err != nil {
		t.Fatal(err)
	}
	f.members[int(self.Pid)] = "s/runner"
	ref := f.leaf("s/job-a", "populated 0\n")
	if err := os.RemoveAll(filepath.Join(cgroupfs, "s")); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("/bin/true")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	root, err := Of(cmd.Process.Pid)
	if err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	runner := &pb.RunnerIncarnation{IncarnationId: "r", Process: self}
	if got, err := NewJobRegistry().Adopt(context.Background(), "a", runner, root, ref); err != nil || got != ref {
		t.Fatalf("finished adoption = %q, %v", got, err)
	}
	if _, err := NewJobRegistry().Adopt(context.Background(), "a", runner, nil, ref); err == nil {
		t.Fatal("missing cgroup adopted at claim")
	}
}

func TestCgroupOfSelf(t *testing.T) {
	data, err := os.ReadFile("/proc/self/cgroup")
	if err != nil || !strings.Contains(string(data), "0::/") {
		t.Skip("no cgroup2 membership")
	}
	if _, err := CgroupOf(os.Getpid()); err != nil {
		t.Fatal(err)
	}
	if _, err := CgroupOf(0); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("CgroupOf(0) = %v", err)
	}
}
