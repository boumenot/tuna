//go:build linux

package jobmetrics

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"testing"

	"github.com/boumenot/tuna/apps/tuna/procid"
)

func entrySequence(tables ...[]procid.Entry) func() ([]procid.Entry, error) {
	n := 0
	return func() ([]procid.Entry, error) {
		if n >= len(tables) {
			return nil, errors.New("unexpected table read")
		}
		n++
		return tables[n-1], nil
	}
}

func TestLinuxSnapshotChecksIdentityAroundUsage(t *testing.T) {
	before := []procid.Entry{{PID: 100, StartTimeUnixNs: 10, ParentPID: 1}, {PID: 101, StartTimeUnixNs: 20, ParentPID: 100},
		{PID: 102, StartTimeUnixNs: 30, ParentPID: 100}, {PID: 103, StartTimeUnixNs: 40, ParentPID: 100}}
	after := []procid.Entry{before[0], {PID: 101, StartTimeUnixNs: 21, ParentPID: 100}, before[2], before[3]}
	source := LinuxSource{
		table: entrySequence(before, after),
		usage: func(pid, start int64) (int64, int64, error) {
			switch pid {
			case 102:
				return 0, 0, procid.ErrMismatch
			case 103:
				return 0, 0, os.ErrPermission
			}
			return pid * 1000, pid * 4096, nil
		},
	}
	snapshot, err := source.Snapshot(context.Background())
	if err != nil || len(snapshot.Processes) != 4 {
		t.Fatalf("snapshot = %+v, %v", snapshot, err)
	}
	root := snapshot.Processes[0]
	if root.CPUTimeNs == nil || *root.CPUTimeNs != 100_000 || root.RSSBytes == nil || *root.RSSBytes != 100*4096 || root.Problem != "" {
		t.Fatalf("root = %+v", root)
	}
	for i, unstable := range []bool{false, true, true, false} {
		if p := snapshot.Processes[i]; p.Unstable != unstable || (i > 0 && p.CPUTimeNs != nil) {
			t.Errorf("process %d = %+v", p.Identity.PID, p)
		}
	}
	if snapshot.IncompletenessReason == "" || snapshot.IdentityFailure != "" {
		t.Fatalf("snapshot gaps = %+v", snapshot)
	}
}

func TestLinuxSnapshotSamplesLiveChild(t *testing.T) {
	cmd := exec.Command("/bin/sleep", "30")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cmd.Process.Kill(); _ = cmd.Wait() }()
	root, err := procid.Of(cmd.Process.Pid)
	if err != nil {
		t.Fatal(err)
	}
	snapshot, err := DefaultSource().Snapshot(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, p := range snapshot.Processes {
		if p.Identity.PID == root.Pid {
			if p.Identity.StartTimeUnixNs != root.StartTime.AsTime().UnixNano() || p.RSSBytes == nil || *p.RSSBytes <= 0 || p.Unstable {
				t.Fatalf("child = %+v", p)
			}
			return
		}
	}
	t.Fatalf("child %d missing from %d processes", root.Pid, len(snapshot.Processes))
}
