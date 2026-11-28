//go:build windows

package jobmetrics

import (
	"context"
	"os"
	"testing"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"google.golang.org/protobuf/proto"
)

func TestWindowsSnapshotRecordsIdentityBoundCPUAndMemory(t *testing.T) {
	snapshot, err := DefaultSource().Snapshot(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, process := range snapshot.Processes {
		if process.Identity.PID != int64(os.Getpid()) {
			continue
		}
		if process.Unstable || process.CPUTimeNs == nil || *process.CPUTimeNs < 0 || process.RSSBytes == nil || *process.RSSBytes <= 0 {
			t.Fatalf("self metrics unavailable: %+v", process)
		}
		self, err := procid.Self()
		if err != nil {
			t.Fatal(err)
		}
		stale := proto.Clone(self).(*pb.ProcessIdentity)
		stale.StartTime.Nanos += 100
		if _, _, err := windowsProcessMetrics(stale); err == nil {
			t.Fatal("metrics accepted a recycled PID identity")
		}
		aggregate := New(process.Identity, nil, false)
		aggregate.Observe(0, snapshot)
		if summary := aggregate.Summary(); summary.CpuTime == nil || summary.GetPeakCombinedRssBytes() <= 0 {
			t.Fatalf("native metrics were not aggregated: %v", summary)
		}
		return
	}
	t.Fatal("self process missing from Windows snapshot")
}
