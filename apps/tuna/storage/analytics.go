package storage

import (
	"database/sql"
	"errors"
	"math"
	"slices"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/types/known/durationpb"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// MaxAnalyticsBuckets bounds a GetJobAnalytics response.
const MaxAnalyticsBuckets = 2000

// ErrTooManyBuckets reports that a request needs a coarser bucket.
var ErrTooManyBuckets = errors.New("too many analytics buckets")

// AnalyticsQuery is a validated analytics request; times are wall-clock Unix
// nanoseconds with FromNs < ToNs <= NowNs.
type AnalyticsQuery struct {
	FromNs, ToNs, BucketNs, NowNs int64
	Repository, ClientName        *string
	IncludeHost                   bool
}

// AnalyticsBuckets returns the number of UTC-epoch-aligned buckets covering
// [from, to).
func AnalyticsBuckets(fromNs, toNs, bucketNs int64) int64 {
	first := floorDiv(fromNs, bucketNs) * bucketNs
	return (toNs - first + bucketNs - 1) / bucketNs
}

func timeFromNs(ns int64) time.Time         { return time.Unix(0, ns).UTC() }
func durationFromNs(ns int64) time.Duration { return time.Duration(ns) }

func floorDiv(a, b int64) int64 {
	q := a / b
	if a%b != 0 && (a < 0) != (b < 0) {
		q--
	}
	return q
}

type analyticsBucket struct {
	start, end          int64
	bucket              *pb.GetJobAnalyticsResponse_Bucket
	occupiedWeightNs    float64
	cpuWeighted         float64
	cpuWeightMs         int64
	cpuPeak             float64
	memUsedSum          float64
	memUsedPeak, memMax int64
}

// JobAnalytics aggregates retained job history and host samples. Jobs are
// filtered by repository and client name; host samples are machine-wide and
// limited to this database's machine.
func (r *Reader) JobAnalytics(q AnalyticsQuery) (*pb.GetJobAnalyticsResponse, error) {
	if q.BucketNs <= 0 || q.FromNs >= q.ToNs || q.ToNs > q.NowNs {
		return nil, errors.New("invalid analytics bounds")
	}
	if AnalyticsBuckets(q.FromNs, q.ToNs, q.BucketNs) > MaxAnalyticsBuckets {
		return nil, ErrTooManyBuckets
	}
	response := &pb.GetJobAnalyticsResponse{
		From:   timestamppb.New(timeFromNs(q.FromNs)),
		To:     timestamppb.New(timeFromNs(q.ToNs)),
		Bucket: durationpb.New(durationFromNs(q.BucketNs)),
	}
	var buckets []*analyticsBucket
	for edge := floorDiv(q.FromNs, q.BucketNs) * q.BucketNs; edge < q.ToNs; edge += q.BucketNs {
		b := &analyticsBucket{start: max(edge, q.FromNs), end: min(edge+q.BucketNs, q.ToNs)}
		b.bucket = &pb.GetJobAnalyticsResponse_Bucket{
			Start: timestamppb.New(timeFromNs(b.start)),
			End:   timestamppb.New(timeFromNs(b.end)),
		}
		buckets = append(buckets, b)
		response.Buckets = append(response.Buckets, b.bucket)
	}
	find := func(at int64) *analyticsBucket {
		if at < q.FromNs || at >= q.ToNs {
			return nil
		}
		i := int(floorDiv(at, q.BucketNs) - floorDiv(q.FromNs, q.BucketNs))
		return buckets[i]
	}

	var deletedThrough sql.NullInt64
	var created int64
	if err := r.scan(`SELECT machine_id, history_deleted_through_ns,
			(SELECT min(applied_at_ns) FROM schema_migrations) FROM broker_state WHERE id = 1`, nil,
		&response.MachineId, &deletedThrough, &created); err != nil {
		return nil, err
	}
	coverage := created
	if deletedThrough.Valid && deletedThrough.Int64 >= coverage {
		coverage = deletedThrough.Int64 + 1
	}
	response.HistoryCoverageFrom = timestamppb.New(timeFromNs(coverage))

	filter := ` AND (?3 IS NULL OR j.repository = ?3) AND (?4 IS NULL OR j.client_name = ?4)`
	args := []any{q.FromNs, q.ToNs, q.Repository, q.ClientName}
	if err := r.jobActivity(q, buckets, find, filter, args); err != nil {
		return nil, err
	}
	if err := r.reservationOccupancy(q, buckets, filter, args, func(at int64) int {
		return int(floorDiv(max(at, q.FromNs), q.BucketNs) - floorDiv(q.FromNs, q.BucketNs))
	}); err != nil {
		return nil, err
	}
	summary, err := r.finishedSummary(filter, args)
	if err != nil {
		return nil, err
	}
	response.Summary = summary
	if q.IncludeHost {
		if err := r.hostBuckets(q, response, buckets, find); err != nil {
			return nil, err
		}
	}
	for _, b := range buckets {
		b.bucket.OccupiedUnitsAvg = b.occupiedWeightNs / float64(b.end-b.start)
	}
	return response, nil
}

type sweepEvent struct {
	at    int64
	delta int
}

// jobActivity counts starts and finishes and the peak number of started,
// unfinished jobs per bucket. Execution intervals are [started, finished)
// with running jobs open until now; forced jobs count like any other.
func (r *Reader) jobActivity(q AnalyticsQuery, buckets []*analyticsBucket,
	find func(int64) *analyticsBucket, filter string, args []any) error {
	rows, err := r.q.QueryContext(r.ctx, `SELECT j.started_at_ns, j.finished_at_ns FROM jobs j
		WHERE ((j.started_at_ns >= ?1 AND j.started_at_ns < ?2)
			OR j.finished_at_ns >= ?1 OR j.state <> 'finished')`+filter, args...)
	if err != nil {
		r.err = errors.Join(r.err, err)
		return err
	}
	defer rows.Close()
	var events []sweepEvent
	for rows.Next() {
		var started, finished sql.NullInt64
		if err := rows.Scan(&started, &finished); err != nil {
			r.err = errors.Join(r.err, err)
			return err
		}
		if started.Valid {
			if b := find(started.Int64); b != nil {
				b.bucket.Started++
			}
		}
		if finished.Valid {
			if b := find(finished.Int64); b != nil {
				b.bucket.Finished++
			}
		}
		if !started.Valid {
			continue
		}
		end := q.NowNs
		if finished.Valid {
			end = finished.Int64
		}
		if end > started.Int64 && started.Int64 < q.ToNs && end > q.FromNs {
			events = append(events, sweepEvent{started.Int64, 1}, sweepEvent{end, -1})
		}
	}
	if err := rows.Err(); err != nil {
		r.err = errors.Join(r.err, err)
		return err
	}
	// Half-open intervals: an end at t precedes a start at t.
	slices.SortFunc(events, func(a, b sweepEvent) int {
		if a.at != b.at {
			if a.at < b.at {
				return -1
			}
			return 1
		}
		return a.delta - b.delta
	})
	active, next := 0, 0
	for _, b := range buckets {
		for next < len(events) && events[next].at <= b.start {
			active += events[next].delta
			next++
		}
		peak := active
		for next < len(events) && events[next].at < b.end {
			active += events[next].delta
			peak = max(peak, active)
			next++
		}
		b.bucket.ActivePeak = uint32(peak)
	}
	return nil
}

// reservationOccupancy accumulates weight-time from grant to release, with
// held reservations (including forced ones) open until now.
func (r *Reader) reservationOccupancy(q AnalyticsQuery, buckets []*analyticsBucket, filter string, args []any,
	index func(int64) int) error {
	rows, err := r.q.QueryContext(r.ctx, `SELECT v.granted_at_ns, v.released_at_ns, v.weight
		FROM reservations v JOIN jobs j ON j.id = v.job_id
		WHERE v.granted_at_ns < ?2 AND (v.released_at_ns IS NULL OR v.released_at_ns > ?1)`+filter, args...)
	if err != nil {
		r.err = errors.Join(r.err, err)
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var granted, weight int64
		var released sql.NullInt64
		if err := rows.Scan(&granted, &released, &weight); err != nil {
			r.err = errors.Join(r.err, err)
			return err
		}
		end := q.NowNs
		if released.Valid {
			end = released.Int64
		}
		for _, b := range buckets[index(granted):] {
			if b.start >= end {
				break
			}
			if overlap := min(end, b.end) - max(granted, b.start); overlap > 0 {
				b.occupiedWeightNs += float64(weight) * float64(overlap)
			}
		}
	}
	if err := rows.Err(); err != nil {
		r.err = errors.Join(r.err, err)
		return err
	}
	return nil
}

type finishedJob struct {
	elapsedMs, cpuMs, rss sql.NullInt64
	resources             bool
}

func analyticsOutcome(kind string, exitCode sql.NullInt64) pb.AnalyticsOutcome {
	switch kind {
	case "exited":
		if exitCode.Valid && exitCode.Int64 == 0 {
			return pb.AnalyticsOutcome_ANALYTICS_OUTCOME_SUCCEEDED
		}
		return pb.AnalyticsOutcome_ANALYTICS_OUTCOME_FAILED
	case "signaled":
		return pb.AnalyticsOutcome_ANALYTICS_OUTCOME_SIGNALED
	case "cancelled_before_start":
		return pb.AnalyticsOutcome_ANALYTICS_OUTCOME_CANCELLED_BEFORE_START
	case "removed_disconnected":
		return pb.AnalyticsOutcome_ANALYTICS_OUTCOME_REMOVED_DISCONNECTED
	case "launch_failed":
		return pb.AnalyticsOutcome_ANALYTICS_OUTCOME_LAUNCH_FAILED
	}
	return pb.AnalyticsOutcome_ANALYTICS_OUTCOME_UNKNOWN
}

// finishedSummary summarizes jobs finished in [from, to), overall and by
// outcome.
func (r *Reader) finishedSummary(filter string, args []any) (*pb.GetJobAnalyticsResponse_Summary, error) {
	rows, err := r.q.QueryContext(r.ctx, `SELECT j.outcome_kind, j.exit_code,
			s.job_id IS NOT NULL AND (s.elapsed_ms IS NOT NULL OR s.cpu_time_ms IS NOT NULL
				OR s.peak_cpu_percent IS NOT NULL OR s.peak_combined_rss_bytes IS NOT NULL),
			s.elapsed_ms, s.cpu_time_ms, s.peak_combined_rss_bytes
		FROM jobs j LEFT JOIN job_resource_summaries s ON s.job_id = j.id
		WHERE j.state = 'finished' AND j.finished_at_ns >= ?1 AND j.finished_at_ns < ?2`+filter, args...)
	if err != nil {
		r.err = errors.Join(r.err, err)
		return nil, err
	}
	defer rows.Close()
	var all []finishedJob
	byOutcome := map[pb.AnalyticsOutcome][]finishedJob{}
	for rows.Next() {
		var kind string
		var exitCode sql.NullInt64
		var job finishedJob
		if err := rows.Scan(&kind, &exitCode, &job.resources, &job.elapsedMs, &job.cpuMs, &job.rss); err != nil {
			r.err = errors.Join(r.err, err)
			return nil, err
		}
		all = append(all, job)
		outcome := analyticsOutcome(kind, exitCode)
		byOutcome[outcome] = append(byOutcome[outcome], job)
	}
	if err := rows.Err(); err != nil {
		r.err = errors.Join(r.err, err)
		return nil, err
	}
	summary := &pb.GetJobAnalyticsResponse_Summary{All: jobStats(all)}
	for outcome := pb.AnalyticsOutcome_ANALYTICS_OUTCOME_SUCCEEDED; outcome <= pb.AnalyticsOutcome_ANALYTICS_OUTCOME_UNKNOWN; outcome++ {
		if jobs := byOutcome[outcome]; len(jobs) > 0 {
			summary.ByOutcome = append(summary.ByOutcome,
				&pb.GetJobAnalyticsResponse_OutcomeStats{Outcome: outcome, Stats: jobStats(jobs)})
		}
	}
	return summary, nil
}

// NearestRank returns the p-th percentile (0 < p <= 100) of ascending values.
func NearestRank(sorted []int64, p float64) int64 {
	rank := int(math.Ceil(p / 100 * float64(len(sorted))))
	return sorted[min(max(rank, 1), len(sorted))-1]
}

func msDuration(ms float64) *durationpb.Duration {
	return durationpb.New(durationFromNs(int64(math.Round(ms * 1e6))))
}

func jobStats(jobs []finishedJob) *pb.GetJobAnalyticsResponse_Stats {
	stats := &pb.GetJobAnalyticsResponse_Stats{Finished: uint32(len(jobs))}
	var cpuTotal, rssTotal float64
	var elapsed []int64
	var rssMax int64
	for _, job := range jobs {
		if job.resources {
			stats.WithResources++
		}
		if job.cpuMs.Valid {
			stats.WithCpuTime++
			cpuTotal += float64(job.cpuMs.Int64)
		}
		if job.elapsedMs.Valid {
			elapsed = append(elapsed, job.elapsedMs.Int64)
		}
		if job.rss.Valid {
			stats.WithPeakRss++
			rssTotal += float64(job.rss.Int64)
			rssMax = max(rssMax, job.rss.Int64)
		}
	}
	if stats.WithCpuTime > 0 {
		stats.CpuTimeTotal = msDuration(cpuTotal)
		stats.CpuTimeAvg = msDuration(cpuTotal / float64(stats.WithCpuTime))
	}
	if len(elapsed) > 0 {
		slices.Sort(elapsed)
		stats.WithElapsed = uint32(len(elapsed))
		var sum float64
		for _, ms := range elapsed {
			sum += float64(ms)
		}
		stats.ElapsedAvg = msDuration(sum / float64(len(elapsed)))
		stats.ElapsedP50 = msDuration(float64(NearestRank(elapsed, 50)))
		stats.ElapsedP90 = msDuration(float64(NearestRank(elapsed, 90)))
	}
	if stats.WithPeakRss > 0 {
		avg := int64(math.Round(rssTotal / float64(stats.WithPeakRss)))
		stats.PeakRssAvgBytes, stats.PeakRssMaxBytes = &avg, &rssMax
	}
	return stats
}

// hostBuckets aggregates this machine's host samples by the bucket holding
// each sample's interval end.
func (r *Reader) hostBuckets(q AnalyticsQuery, response *pb.GetJobAnalyticsResponse,
	buckets []*analyticsBucket, find func(int64) *analyticsBucket) error {
	var earliest sql.NullInt64
	if err := r.scan(`SELECT min(at_ns - interval_ms * 1000000) FROM host_samples WHERE machine_id = ?1`,
		[]any{response.MachineId}, &earliest); err != nil {
		return err
	}
	if earliest.Valid {
		response.HostCpuCoverageFrom = timestamppb.New(timeFromNs(earliest.Int64))
	}
	rows, err := r.q.QueryContext(r.ctx, `SELECT at_ns, interval_ms, cpu_busy_percent,
			memory_total_bytes, memory_available_bytes
		FROM host_samples WHERE machine_id = ?1 AND at_ns >= ?2 AND at_ns < ?3`,
		response.MachineId, q.FromNs, q.ToNs)
	if err != nil {
		r.err = errors.Join(r.err, err)
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var at, intervalMs int64
		var cpu sql.NullFloat64
		var total, available sql.NullInt64
		if err := rows.Scan(&at, &intervalMs, &cpu, &total, &available); err != nil {
			r.err = errors.Join(r.err, err)
			return err
		}
		b := find(at)
		if b == nil {
			continue
		}
		if cpu.Valid {
			b.bucket.HostCpuSamples++
			b.cpuWeighted += cpu.Float64 * float64(intervalMs)
			b.cpuWeightMs += intervalMs
			b.cpuPeak = max(b.cpuPeak, cpu.Float64)
		}
		if total.Valid && available.Valid {
			used := total.Int64 - available.Int64
			b.bucket.HostMemorySamples++
			b.memUsedSum += float64(used)
			b.memUsedPeak = max(b.memUsedPeak, used)
			b.memMax = max(b.memMax, total.Int64)
		}
	}
	if err := rows.Err(); err != nil {
		r.err = errors.Join(r.err, err)
		return err
	}
	for _, b := range buckets {
		if b.bucket.HostCpuSamples > 0 {
			avg, peak := b.cpuWeighted/float64(b.cpuWeightMs), b.cpuPeak
			b.bucket.HostCpuAvgPercent, b.bucket.HostCpuPeakPercent = &avg, &peak
		}
		if n := b.bucket.HostMemorySamples; n > 0 {
			avg, peak, total := int64(math.Round(b.memUsedSum/float64(n))), b.memUsedPeak, b.memMax
			b.bucket.HostMemoryUsedAvgBytes, b.bucket.HostMemoryUsedPeakBytes = &avg, &peak
			b.bucket.HostMemoryTotalBytes = &total
		}
	}
	return nil
}
