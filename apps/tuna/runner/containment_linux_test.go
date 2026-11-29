//go:build linux

package runner

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
)

const linuxHelperMode = "TUNA_TEST_LINUX_CONTAINMENT"

// Outside a helper process, tests must neither move the test binary into a
// scope nor reap other tests' children as a subreaper.
func init() {
	if os.Getenv(linuxHelperMode) == "" {
		acquireScope = func(string) (*runnerScope, error) { return nil, errors.New("disabled in tests") }
		becomeReaper = false
	}
}

// runLinuxHelper runs one containment scenario in a fresh test process,
// because acquiring a scope moves the process and makes it a subreaper.
func runLinuxHelper(t *testing.T, mode string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestLinuxContainmentHelper$", "-test.v")
	cmd.Env = append(os.Environ(), linuxHelperMode+"="+mode)
	out, err := cmd.CombinedOutput()
	if bytes.Contains(out, []byte("HELPER-SKIP")) {
		t.Skipf("%s", out)
	}
	if err != nil || !bytes.Contains(out, []byte("HELPER-OK")) {
		t.Fatalf("helper %s: %v\n%s", mode, err, out)
	}
}

func TestLinuxContainedCancellationKillsOrphans(t *testing.T) { runLinuxHelper(t, "orphans") }
func TestLinuxBrokerUnitKillsForkStorm(t *testing.T)          { runLinuxHelper(t, "cross-unit") }
func TestLinuxUncontainedFallback(t *testing.T)               { runLinuxHelper(t, "uncontained") }

func TestLinuxContainmentHelper(t *testing.T) {
	mode := os.Getenv(linuxHelperMode)
	if mode == "" {
		t.Skip("helper process only")
	}
	r := &runner{logf: t.Logf, inc: &pb.RunnerIncarnation{IncarnationId: newUUID()}}
	if mode == "uncontained" {
		acquireScope = func(string) (*runnerScope, error) { return nil, errors.New("no delegation in this test") }
	}
	jobID := newUUID()
	leaf, err := r.prepareLeaf(jobID)
	if err != nil {
		t.Fatal(err)
	}
	if mode == "uncontained" {
		cmd := exec.Command("/bin/true")
		if leaf.value() != procid.Uncontained || placeCommand(cmd, leaf) != nil || cmd.SysProcAttr != nil {
			t.Fatalf("uncontained leaf %+v placed %+v", leaf, cmd.SysProcAttr)
		}
		if err := cmd.Run(); err != nil {
			t.Fatal(err)
		}
		fmt.Println("HELPER-OK")
		return
	}
	if scope == nil {
		fmt.Printf("HELPER-SKIP no delegated scope: %v\n", scopeErr)
		return
	}
	self, err := procid.CgroupOf(os.Getpid())
	if err != nil || self != scope.rel+"/runner" {
		t.Fatalf("runner cgroup %q, %v; want %s/runner", self, err, scope.rel)
	}
	if leaf.value() != leaf.ref || !strings.HasSuffix(leaf.rel, "/"+procid.JobCgroupPrefix+jobID) {
		t.Fatalf("leaf %+v", leaf)
	}
	script := `setsid sh -c 'sleep 300 & exec sleep 300' & (sleep 300 &); exec sleep 300`
	want := 4
	if mode == "cross-unit" {
		script = `while :; do sleep 300 & done`
		want = 200
	}
	cmd := exec.Command("/bin/sh", "-c", script)
	if err := placeCommand(cmd, leaf); err != nil {
		t.Fatal(err)
	}
	r.mu.Lock()
	err = startCommand(cmd)
	if err == nil {
		r.child, r.childSignalable = cmd.Process, true
	}
	r.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	defer closeCommand(cmd)
	if got, err := procid.CgroupOf(cmd.Process.Pid); err != nil || got != leaf.rel {
		t.Fatalf("root cgroup %q, %v; want %s", got, err, leaf.rel)
	}
	dir := filepath.Join(cgroupRoot, leaf.rel)
	waitFor(t, func() bool { return len(members(t, dir)) >= want })
	if mode == "orphans" {
		if err := r.stopTree(cmd.Process, nil); err != nil && !errors.Is(err, os.ErrProcessDone) {
			t.Fatal(err)
		}
	} else {
		// The broker runs as a separate user service: kill the leaf from
		// another unit through the durable reference alone.
		out, err := exec.Command("systemd-run", "--user", "--wait", "--quiet", "--collect", "-p", "Type=exec",
			"-E", linuxHelperMode+"=kill", "-E", "TUNA_TEST_REF="+leaf.ref,
			os.Args[0], "-test.run=^TestLinuxKillHelper$").CombinedOutput()
		if err != nil {
			t.Fatalf("kill from another unit: %v\n%s", err, out)
		}
	}
	_ = cmd.Wait()
	r.setChild(nil)
	waitFor(t, func() bool {
		empty, err := procid.NewJobRegistry().Empty(context.Background(), nil, leaf.ref)
		return err == nil && empty
	})
	if mode == "orphans" {
		waitFor(t, func() bool { return len(zombieChildren(os.Getpid())) == 0 })
	}
	if err := leaf.close(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(dir); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("job leaf remains: %v", err)
	}
	fmt.Println("HELPER-OK")
}

// TestLinuxKillHelper is the broker side of the cross-unit kill.
func TestLinuxKillHelper(t *testing.T) {
	if os.Getenv(linuxHelperMode) != "kill" {
		t.Skip("helper process only")
	}
	if err := procid.NewJobRegistry().Terminate(context.Background(), nil, os.Getenv("TUNA_TEST_REF")); err != nil {
		t.Fatal(err)
	}
}

func members(t *testing.T, dir string) []string {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, "cgroup.procs"))
	if err != nil {
		t.Fatal(err)
	}
	return strings.Fields(string(data))
}

func waitFor(t *testing.T, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatal("condition not reached")
		}
		time.Sleep(50 * time.Millisecond)
	}
}
