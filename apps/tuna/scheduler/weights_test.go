package scheduler

import (
	"errors"
	"testing"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/storage"
	"google.golang.org/protobuf/proto"
)

func autoRequest(t *testing.T, key string) *pb.SubmitJobRequest {
	req := request(t, 0)
	req.WeightMode, req.MatchKey = pb.WeightMode_WEIGHT_MODE_AUTO, proto.String(key)
	return req
}

// finishRun runs one explicit job with the key to release and reports the
// given total CPU over elapsedMs.
func (h *harness) finishRun(probe *fakeProbe, pid int64, key string, code int64, elapsedMs, totalMs int64, source pb.CpuTotalSource) {
	h.t.Helper()
	h.finishRunThen(probe, pid, key, code, elapsedMs, totalMs, source, nil)
}

// finishRunThen calls finishing, if set, while the finished job's processes
// are still alive.
func (h *harness) finishRunThen(probe *fakeProbe, pid int64, key string, code int64, elapsedMs, totalMs int64,
	source pb.CpuTotalSource, finishing func(launched, *pb.ResourceSummary)) {
	h.t.Helper()
	req := request(h.t, 1)
	req.MatchKey = proto.String(key)
	result, _, err := h.s.Submit(h.ctx, req)
	if err != nil {
		h.t.Fatal(err)
	}
	h.watch(req, result.Job.JobId)
	j := h.expectState(result.Job.JobId, pb.JobState_JOB_STATE_RESERVED)
	l := launched{req: req, id: j.JobId, grant: j.Grant.GrantId}
	h.start1(&l, pid)
	summary := &pb.ResourceSummary{Elapsed: contract.MillisecondDuration(elapsedMs),
		Completeness: pb.MeasurementCompleteness_MEASUREMENT_COMPLETENESS_COMPLETE}
	if source != pb.CpuTotalSource_CPU_TOTAL_SOURCE_UNSPECIFIED {
		summary.TotalCpuTime, summary.TotalCpuSource = contract.MillisecondDuration(totalMs), source
	}
	if _, _, err := h.s.ReportFinishedWithResources(h.ctx, l.id, l.grant, req.Runner, l.proc, exited(code), summary); err != nil {
		h.t.Fatal(err)
	}
	if finishing != nil {
		finishing(l, summary)
	}
	probe.exit(pid)
	if _, err := h.s.Reconcile(h.ctx); err != nil {
		h.t.Fatal(err)
	}
	h.expectState(l.id, pb.JobState_JOB_STATE_FINISHED)
}

func (h *harness) submitAuto(req *pb.SubmitJobRequest) *pb.Job {
	h.t.Helper()
	result, _, err := h.s.Submit(h.ctx, req)
	if err != nil {
		h.t.Fatal(err)
	}
	return result.Job
}

func TestAutoWeightUsesOnlyUsableRunsAndRetryKeepsDecision(t *testing.T) {
	probe := &fakeProbe{}
	h, _ := launchHarness(t, 8, probe)
	cps := h.s.coresPerSlot()
	threeSlots := int64(3 * cps * 60000)

	first := h.submitAuto(autoRequest(t, "k"))
	d := first.WeightDecision
	if first.Weight != 2 || first.GetMatchKey() != "k" || d.GetBasis() != pb.WeightDecision_BASIS_DEFAULT ||
		d.GetRuns() != 0 || d.GetRunsNeeded() != 5 || d.P90Cores != nil {
		t.Fatalf("unseen key: weight %d decision %v", first.Weight, d)
	}
	h.cancel(first.JobId)

	pid := int64(100)
	for i := 0; i < 4; i++ {
		pid++
		h.finishRun(probe, pid, "k", 0, 60000, threeSlots, pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT)
	}
	// Failed, short and unsourced runs are never observations.
	pid++
	h.finishRun(probe, pid, "k", 1, 60000, threeSlots, pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT)
	pid++
	h.finishRun(probe, pid, "k", 0, 4999, threeSlots, pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT)
	pid++
	h.finishRun(probe, pid, "k", 0, 60000, 0, pb.CpuTotalSource_CPU_TOTAL_SOURCE_UNSPECIFIED)
	if j := h.submitAuto(autoRequest(t, "k")); j.Weight != 2 || j.WeightDecision.GetRuns() != 4 {
		t.Fatalf("four usable runs: weight %d decision %v", j.Weight, j.WeightDecision)
	} else {
		h.cancel(j.JobId)
	}

	pid++
	h.finishRun(probe, pid, "k", 0, 60000, threeSlots, pb.CpuTotalSource_CPU_TOTAL_SOURCE_JOB_OBJECT)
	req := autoRequest(t, "k")
	j := h.submitAuto(req)
	d = j.WeightDecision
	if j.Weight != 3 || d.GetBasis() != pb.WeightDecision_BASIS_HISTORY || d.GetRuns() != 5 ||
		d.GetTargetWeight() != 3 || d.GetPreviousWeight() != 2 || d.GetLoweringLimited() || d.GetCoresPerSlot() != cps {
		t.Fatalf("five usable runs: weight %d decision %v", j.Weight, d)
	}
	h.cancel(j.JobId)

	for i := 0; i < 5; i++ {
		pid++
		h.finishRun(probe, pid, "k", 0, 60000, int64(5*cps*60000), pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT)
	}
	// A retry returns the stored decision, not one from the newer runs.
	again := h.submitAuto(req)
	if again.JobId != j.JobId || again.Weight != 3 || !proto.Equal(again.WeightDecision, d) {
		t.Fatalf("retry recalculated: weight %d decision %v", again.Weight, again.WeightDecision)
	}
	if fresh := h.submitAuto(autoRequest(t, "k")); fresh.Weight != 5 || fresh.WeightDecision.GetPreviousWeight() != 3 {
		t.Fatalf("raised weight %d decision %v", fresh.Weight, fresh.WeightDecision)
	}
}

func TestCancelledOrConflictingFinishIsNotAnObservation(t *testing.T) {
	probe := &fakeProbe{}
	h, _ := launchHarness(t, 8, probe)
	cps := h.s.coresPerSlot()
	threeSlots := int64(3 * cps * 60000)
	pid := int64(100)
	for i := 0; i < 4; i++ {
		pid++
		h.finishRun(probe, pid, "k", 0, 60000, threeSlots, pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT)
	}
	// A cancel accepted after the root exited, while the job is finishing.
	pid++
	h.finishRunThen(probe, pid, "k", 0, 60000, threeSlots, pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT,
		func(l launched, summary *pb.ResourceSummary) {
			h.expectState(l.id, pb.JobState_JOB_STATE_FINISHING)
			h.cancel(l.id)
			// A finish retry with a different total conflicts; the same one replays.
			conflict := proto.Clone(summary).(*pb.ResourceSummary)
			conflict.TotalCpuTime = contract.MillisecondDuration(2 * threeSlots)
			if _, _, err := h.s.ReportFinishedWithResources(h.ctx, l.id, l.grant, l.req.Runner, l.proc, exited(0), conflict); !errors.Is(err, storage.ErrIdentity) {
				t.Fatalf("conflicting total: %v", err)
			}
			if _, _, err := h.s.ReportFinishedWithResources(h.ctx, l.id, l.grant, l.req.Runner, l.proc, exited(0), summary); err != nil {
				t.Fatalf("matching retry: %v", err)
			}
		})
	if j := h.submitAuto(autoRequest(t, "k")); j.Weight != 2 || j.WeightDecision.GetRuns() != 4 {
		t.Fatalf("cancelled run counted: weight %d decision %v", j.Weight, j.WeightDecision)
	}
}

func TestNoWaitDecidesWithResolvedWeightAndRefusalKeepsState(t *testing.T) {
	probe := &fakeProbe{}
	h, _ := launchHarness(t, 4, probe)
	cps := h.s.coresPerSlot()
	for pid := int64(1); pid <= 5; pid++ {
		h.finishRun(probe, pid, "big", 0, 60000, int64(3*cps*60000), pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT)
	}
	h.granted(2)
	if _, _, _, err := h.s.TrySubmitAndWatch(h.ctx, autoRequest(t, "big")); !errors.Is(err, storage.ErrAdmissionBusy) {
		t.Fatalf("weight 3 into 2 free slots: %v", err)
	}
	reg, j, _, err := h.s.TrySubmitAndWatch(h.ctx, autoRequest(t, "unseen"))
	if err != nil || reg == nil || !reserved(j) || j.Weight != 2 {
		t.Fatalf("default weight 2 into 2 free slots: %v %v", err, j)
	}
	// The refused submission stored no estimate for the key.
	if q := h.submitAuto(autoRequest(t, "big")); q.Weight != 3 || q.WeightDecision.GetPreviousWeight() != 2 {
		t.Fatalf("after refusal: weight %d decision %v", q.Weight, q.WeightDecision)
	}
}

func TestWeightReportSuggestsWithoutChangingState(t *testing.T) {
	probe := &fakeProbe{}
	h, _ := launchHarness(t, 4, probe)
	cps := h.s.coresPerSlot()
	for pid := int64(1); pid <= 5; pid++ {
		h.finishRun(probe, pid, "big", 0, 60000, int64(3*cps*60000), pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT)
	}
	h.finishRun(probe, 6, "small", 0, 60000, 1000, pb.CpuTotalSource_CPU_TOTAL_SOURCE_ROOT_WAIT)
	report, err := h.s.WeightReport(h.ctx)
	if err != nil {
		t.Fatal(err)
	}
	if report.Capacity != 4 || len(report.Keys) != 2 {
		t.Fatalf("report %v", report)
	}
	big, small := report.Keys[0], report.Keys[1]
	if big.MatchKey != "big" || big.Jobs != 5 || big.CurrentWeight != 1 || big.SuggestedWeight != 3 ||
		big.Suggestion.GetBasis() != pb.WeightDecision_BASIS_HISTORY {
		t.Fatalf("big %v", big)
	}
	if small.MatchKey != "small" || small.SuggestedWeight != 2 || small.Suggestion.GetRuns() != 1 {
		t.Fatalf("small %v", small)
	}
	again, err := h.s.WeightReport(h.ctx)
	if err != nil || !proto.Equal(again, report) {
		t.Fatalf("report changed: %v %v", again, err)
	}
	if j := h.submitAuto(autoRequest(t, "big")); j.WeightDecision.GetPreviousWeight() != 2 {
		t.Fatalf("report stored an estimate: %v", j.WeightDecision)
	}
}
