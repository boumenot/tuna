package storage

import (
	"errors"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/proto"
)

const (
	minuteNs = int64(time.Minute)
	hourNs   = int64(time.Hour)
)

// analyticsBase is an hour boundary after the fixture database was created.
func analyticsBase() int64 {
	return (time.Now().UnixNano()/hourNs + 24) * hourNs
}

type seededJob struct {
	started, finished, granted, released int64 // 0 means NULL
	weight                               int64
	exitCode                             int64
	repository                           string
	summary                              *[3]*int64 // elapsed_ms, cpu_time_ms, peak rss
}

// seed runs a job through real transitions, then rewrites its times.
func (f *fixture) seed(job seededJob) string {
	f.t.Helper()
	req := f.request()
	if job.weight > 0 {
		req.Weight = uint32(job.weight)
	}
	if job.repository != "" {
		req.Attribution = &pb.Attribution{Repository: proto.String(job.repository)}
	}
	j := f.submit(req, contract.AdmissionNoWait, &Admission{}).Job
	if job.finished != 0 {
		f.finish(j, req, job.exitCode)
	} else {
		f.write(func(tx *Tx) error { _, err := tx.Claim(j.JobId, j.Grant.GrantId, req.Runner); return err })
	}
	nullable := func(v int64) any {
		if v == 0 {
			return nil
		}
		return v
	}
	f.write(func(tx *Tx) error {
		if err := tx.exec(`UPDATE jobs SET queued_at_ns=?1, admitted_at_ns=?1, started_at_ns=?2,
				finished_at_ns=?3 WHERE id=?4`, job.granted, job.started, nullable(job.finished), j.JobId); err != nil {
			return err
		}
		if err := tx.exec(`UPDATE reservations SET granted_at_ns=?1, claimed_at_ns=?1,
				fenced_at_ns=coalesce(?2, fenced_at_ns), released_at_ns=?2 WHERE job_id=?3`,
			job.granted, nullable(job.released), j.JobId); err != nil {
			return err
		}
		if err := tx.exec("DELETE FROM job_resource_summaries WHERE job_id=?", j.JobId); err != nil {
			return err
		}
		if s := job.summary; s != nil {
			return tx.exec(`INSERT INTO job_resource_summaries(job_id, elapsed_ms, cpu_time_ms,
					peak_combined_rss_bytes, measurement_completeness, updated_at_ns)
				VALUES (?, ?, ?, ?, 'partial', 1)`, j.JobId, s[0], s[1], s[2])
		}
		return nil
	})
	return j.JobId
}

func (f *fixture) analytics(q AnalyticsQuery) *pb.GetJobAnalyticsResponse {
	f.t.Helper()
	var response *pb.GetJobAnalyticsResponse
	if err := f.store.View(f.ctx, func(r *Reader) error {
		var err error
		response, err = r.JobAnalytics(q)
		return err
	}); err != nil {
		f.t.Fatal(err)
	}
	return response
}

func i64(v int64) *int64 { return &v }

func TestJobAnalyticsEmptyHistory(t *testing.T) {
	f := setup(t)
	base := analyticsBase()
	got := f.analytics(AnalyticsQuery{FromNs: base, ToNs: base + 3*hourNs, BucketNs: hourNs, NowNs: base + 3*hourNs, IncludeHost: true})
	if len(got.Buckets) != 3 || got.MachineId == "" || got.HostCpuCoverageFrom != nil {
		t.Fatalf("response = %v", got)
	}
	for _, b := range got.Buckets {
		if b.Started != 0 || b.ActivePeak != 0 || b.OccupiedUnitsAvg != 0 || b.HostCpuAvgPercent != nil ||
			b.HostMemoryUsedAvgBytes != nil || b.HostCpuSamples != 0 {
			t.Fatalf("empty bucket = %v", b)
		}
	}
	all := got.Summary.All
	if all.Finished != 0 || all.CpuTimeAvg != nil || all.ElapsedP50 != nil || all.PeakRssAvgBytes != nil || len(got.Summary.ByOutcome) != 0 {
		t.Fatalf("empty summary = %v", got.Summary)
	}
	if created := got.HistoryCoverageFrom.AsTime(); created.After(time.Now()) || created.Before(time.Now().Add(-time.Minute)) {
		t.Fatalf("coverage = %v, want database creation", created)
	}
}

func TestJobAnalyticsAlignsAndClipsBuckets(t *testing.T) {
	f := setup(t)
	base := analyticsBase()
	from, to := base+15*minuteNs, base+2*hourNs+30*minuteNs
	got := f.analytics(AnalyticsQuery{FromNs: from, ToNs: to, BucketNs: hourNs, NowNs: to})
	want := [][2]int64{{from, base + hourNs}, {base + hourNs, base + 2*hourNs}, {base + 2*hourNs, to}}
	if len(got.Buckets) != len(want) {
		t.Fatalf("buckets = %v", got.Buckets)
	}
	for i, b := range got.Buckets {
		if b.Start.AsTime().UnixNano() != want[i][0] || b.End.AsTime().UnixNano() != want[i][1] {
			t.Fatalf("bucket %d = %v..%v, want %v", i, b.Start.AsTime(), b.End.AsTime(), want[i])
		}
	}
	if AnalyticsBuckets(from, to, hourNs) != 3 || AnalyticsBuckets(base, base+hourNs, hourNs) != 1 {
		t.Fatal("bucket count mismatch")
	}
	var err error
	_ = f.store.View(f.ctx, func(r *Reader) error {
		_, err = r.JobAnalytics(AnalyticsQuery{FromNs: base, ToNs: base + (MaxAnalyticsBuckets+1)*minuteNs, BucketNs: minuteNs, NowNs: base + hourNs*100})
		return nil
	})
	if !errors.Is(err, ErrTooManyBuckets) {
		t.Fatalf("over-cap error = %v", err)
	}
}

func TestJobAnalyticsActivityOccupancyAndSummary(t *testing.T) {
	f := setup(t)
	base := analyticsBase()
	now := base + 2*hourNs
	// Spans from: started before the window, finishes in bucket 0.
	f.seed(seededJob{granted: base - 30*minuteNs, started: base - 30*minuteNs, finished: base + 30*minuteNs,
		released: base + 30*minuteNs, weight: 2, exitCode: 0, repository: "a",
		summary: &[3]*int64{i64(60 * 60_000), i64(1000), i64(100)}})
	// Starts as the first ends (half-open), fails in bucket 1.
	f.seed(seededJob{granted: base + 30*minuteNs, started: base + 30*minuteNs, finished: base + 90*minuteNs,
		released: base + 90*minuteNs, weight: 1, exitCode: 3, repository: "a",
		summary: &[3]*int64{i64(60 * 60_000), nil, i64(300)}})
	// Overlaps the second job; no resource summary.
	f.seed(seededJob{granted: base + 40*minuteNs, started: base + 40*minuteNs, finished: base + 70*minuteNs,
		released: base + 70*minuteNs, weight: 1, exitCode: 0, repository: "b"})
	// Still running: open until now.
	f.seed(seededJob{granted: base + 100*minuteNs, started: base + 100*minuteNs, weight: 4, repository: "a"})

	got := f.analytics(AnalyticsQuery{FromNs: base, ToNs: now, BucketNs: hourNs, NowNs: now})
	b0, b1 := got.Buckets[0], got.Buckets[1]
	if b0.Started != 2 || b0.Finished != 1 || b0.ActivePeak != 2 || b1.Started != 1 || b1.Finished != 2 || b1.ActivePeak != 2 {
		t.Fatalf("activity = %v / %v", b0, b1)
	}
	// Bucket 0: 2×30m + 1×30m + 1×20m = 110 weight-minutes over 60.
	// Bucket 1: 1×30m + 1×10m + 4×20m = 120 weight-minutes over 60.
	if !near(b0.OccupiedUnitsAvg, 110.0/60) || !near(b1.OccupiedUnitsAvg, 2) {
		t.Fatalf("occupancy = %v, %v", b0.OccupiedUnitsAvg, b1.OccupiedUnitsAvg)
	}

	all := got.Summary.All
	if all.Finished != 3 || all.WithResources != 2 || all.WithCpuTime != 1 || all.WithElapsed != 2 || all.WithPeakRss != 2 ||
		all.CpuTimeTotal.AsDuration() != time.Second || all.ElapsedP90.AsDuration() != time.Hour ||
		*all.PeakRssAvgBytes != 200 || *all.PeakRssMaxBytes != 300 {
		t.Fatalf("all = %v", all)
	}
	if len(got.Summary.ByOutcome) != 2 ||
		got.Summary.ByOutcome[0].Outcome != pb.AnalyticsOutcome_ANALYTICS_OUTCOME_SUCCEEDED || got.Summary.ByOutcome[0].Stats.Finished != 2 ||
		got.Summary.ByOutcome[1].Outcome != pb.AnalyticsOutcome_ANALYTICS_OUTCOME_FAILED || got.Summary.ByOutcome[1].Stats.CpuTimeAvg != nil {
		t.Fatalf("by outcome = %v", got.Summary.ByOutcome)
	}

	filtered := f.analytics(AnalyticsQuery{FromNs: base, ToNs: now, BucketNs: hourNs, NowNs: now, Repository: proto.String("b")})
	if filtered.Summary.All.Finished != 1 || filtered.Buckets[0].Started != 1 || filtered.Buckets[1].OccupiedUnitsAvg != 10.0/60 {
		t.Fatalf("filtered = %v", filtered)
	}
}

func near(a, b float64) bool { return a-b < 1e-9 && b-a < 1e-9 }

func TestNearestRank(t *testing.T) {
	values := []int64{10, 20, 30, 40, 50, 60, 70, 80, 90, 100}
	for _, tt := range []struct {
		p    float64
		want int64
	}{{50, 50}, {90, 90}, {91, 100}, {1, 10}, {100, 100}} {
		if got := NearestRank(values, tt.p); got != tt.want {
			t.Fatalf("p%v = %d, want %d", tt.p, got, tt.want)
		}
	}
	if NearestRank([]int64{7}, 50) != 7 {
		t.Fatal("single value")
	}
}

func TestDeleteJobRaisesHistoryCoverage(t *testing.T) {
	f := setup(t)
	base := analyticsBase()
	early := f.seed(seededJob{granted: base, started: base, finished: base + hourNs, released: base + hourNs})
	late := f.seed(seededJob{granted: base, started: base, finished: base + 2*hourNs, released: base + 2*hourNs})
	f.write(func(tx *Tx) error { return tx.DeleteJob(late) })
	f.write(func(tx *Tx) error { return tx.DeleteJob(early) })
	got := f.analytics(AnalyticsQuery{FromNs: base, ToNs: base + 3*hourNs, BucketNs: hourNs, NowNs: base + 3*hourNs})
	if at := got.HistoryCoverageFrom.AsTime().UnixNano(); at != base+2*hourNs+1 {
		t.Fatalf("coverage = %d, want %d", at, base+2*hourNs+1)
	}
}

func TestHostSamplesValidatePruneAndBucket(t *testing.T) {
	f := setup(t)
	base := analyticsBase()
	cpu := func(v float64) *float64 { return &v }
	for _, bad := range []HostSample{
		{AtNs: base, IntervalMs: 60000, LogicalCPUs: 8},
		{AtNs: base, IntervalMs: 0, LogicalCPUs: 8, CPUBusyPercent: cpu(1)},
		{AtNs: base, IntervalMs: 60000, LogicalCPUs: 8, CPUBusyPercent: cpu(101)},
		{AtNs: base, IntervalMs: 60000, LogicalCPUs: 8, MemoryTotalBytes: i64(10)},
		{AtNs: base, IntervalMs: 60000, LogicalCPUs: 8, MemoryTotalBytes: i64(10), MemoryAvailableBytes: i64(11)},
	} {
		if _, err := f.store.Write(f.ctx, func(tx *Tx) error { return tx.RecordHostSample(bad, 0) }); err == nil {
			t.Fatalf("accepted %+v", bad)
		}
	}
	// Rejections must not poison the store.
	record := func(s HostSample, prune int64) {
		f.write(func(tx *Tx) error { return tx.RecordHostSample(s, prune) })
	}
	record(HostSample{AtNs: base - 40*24*hourNs, IntervalMs: 60000, LogicalCPUs: 8, CPUBusyPercent: cpu(50)}, 0)
	record(HostSample{AtNs: base + minuteNs, IntervalMs: 60000, LogicalCPUs: 8,
		MemoryTotalBytes: i64(1000), MemoryAvailableBytes: i64(600)}, base-30*24*hourNs)
	record(HostSample{AtNs: base + 2*minuteNs, IntervalMs: 60000, LogicalCPUs: 8, CPUBusyPercent: cpu(20),
		MemoryTotalBytes: i64(1000), MemoryAvailableBytes: i64(200)}, base-30*24*hourNs)
	record(HostSample{AtNs: base + 4*minuteNs, IntervalMs: 120000, LogicalCPUs: 8, CPUBusyPercent: cpu(80)}, base-30*24*hourNs)
	f.write(func(tx *Tx) error {
		// Another machine's sample (e.g. a copied database) is ignored.
		return tx.exec(`INSERT INTO host_samples(machine_id, boot_id, at_ns, interval_ms, logical_cpus, cpu_busy_percent)
			VALUES ('00000000-0000-4000-8000-000000000000', '', ?, 60000, 8, 100)`, base+3*minuteNs)
	})

	got := f.analytics(AnalyticsQuery{FromNs: base, ToNs: base + hourNs, BucketNs: 30 * minuteNs, NowNs: base + hourNs, IncludeHost: true})
	if at := got.HostCpuCoverageFrom.AsTime().UnixNano(); at != base {
		t.Fatalf("host coverage = %d, want %d (old sample pruned)", at, base)
	}
	b := got.Buckets[0]
	if b.HostCpuSamples != 2 || !near(*b.HostCpuAvgPercent, 60) || *b.HostCpuPeakPercent != 80 ||
		b.HostMemorySamples != 2 || *b.HostMemoryUsedAvgBytes != 600 || *b.HostMemoryUsedPeakBytes != 800 ||
		*b.HostMemoryTotalBytes != 1000 {
		t.Fatalf("host bucket = %v", b)
	}
	if e := got.Buckets[1]; e.HostCpuAvgPercent != nil || e.HostMemoryUsedAvgBytes != nil || e.HostCpuSamples != 0 {
		t.Fatalf("empty host bucket = %v", e)
	}
	if without := f.analytics(AnalyticsQuery{FromNs: base, ToNs: base + hourNs, BucketNs: hourNs, NowNs: base + hourNs}); without.HostCpuCoverageFrom != nil || without.Buckets[0].HostCpuSamples != 0 {
		t.Fatalf("host data without include_host_cpu: %v", without)
	}
}
