package cli

import (
	"cmp"
	"context"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/boumenot/tuna/apps/tuna/attribution"
	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/durationpb"
)

const DefaultDrainDeadline = 10 * time.Minute

const drainReportSlack = 5 * time.Minute

const maintenancePollInterval = 250 * time.Millisecond

func beginMaintenance(ctx context.Context, client pb.ControlServiceClient, drain time.Duration, wait bool) (result *pb.BrokerStatus, exitCode int, err error) {
	req := &pb.BeginMaintenanceRequest{}
	var before *pb.BrokerStatus
	if drain > 0 {
		req.DrainDeadline = durationpb.New(drain)
		if before, err = client.GetStatus(ctx, &pb.GetStatusRequest{}); err != nil {
			return nil, 70, describeError(err)
		}
	}
	st, err := client.BeginMaintenance(ctx, req)
	if err != nil {
		if wait && status.Code(err) == codes.DeadlineExceeded {
			return nil, 70, fmt.Errorf("maintenance outcome is unknown: %w", describeError(err))
		}
		return nil, 70, describeError(err)
	}
	if ignoredDrainDeadline(before, st) {
		return nil, 70, fmt.Errorf("maintenance is on without a drain deadline: either the broker predates --deadline or another client began maintenance first. " +
			"Run `tuna maintenance end` if this command began it, or pass --deadline 0 for an unbounded drain")
	}
	last := st
	for wait && !st.MaintenanceQuiescent {
		switch {
		case maintenanceUnknown(st):
		case st.QueueMode != pb.QueueMode_QUEUE_MODE_MAINTENANCE:
			if deadline := last.GetMaintenanceDrainDeadline(); deadline != nil && !time.Now().Before(deadline.AsTime()) {
				return nil, 75, drainRestoredError(last, readableJobs(ctx, client, last.MaintenanceBlockingJobIds), time.Now())
			}
			return nil, 70, fmt.Errorf("maintenance ended while waiting")
		default:
			last = st
		}
		select {
		case <-ctx.Done():
			if maintenanceUnknown(st) {
				return nil, 75, fmt.Errorf("maintenance began, but its state could not be confirmed before the timeout because broker storage is unavailable%s", restoresAt(last))
			}
			return nil, 75, fmt.Errorf("maintenance began, but %d reservations were still unreleased at the timeout%s",
				st.UnreleasedReservations, restoresAt(st))
		case <-time.After(maintenancePollInterval):
		}
		st, err = client.GetStatus(ctx, &pb.GetStatusRequest{})
		if err != nil {
			deadline, hasDeadline := ctx.Deadline()
			if ctx.Err() != nil || (status.Code(err) == codes.DeadlineExceeded && hasDeadline && time.Until(deadline) <= 0) {
				return nil, 75, fmt.Errorf("maintenance began, but quiescence was not confirmed before the timeout%s: %w", restoresAt(last), err)
			}
			return nil, 70, describeError(err)
		}
	}
	return st, 0, nil
}

// ignoredDrainDeadline reports that the call requested a drain deadline and
// found maintenance on, yet none is armed while reservations remain: the
// broker predates drain deadlines or another client began maintenance
// between the two reads. A quiescent drain hides its deadline, so it proves
// nothing, and a maintenance seen before the call keeps its own deadline.
func ignoredDrainDeadline(before, after *pb.BrokerStatus) bool {
	return before != nil && before.QueueMode != pb.QueueMode_QUEUE_MODE_MAINTENANCE &&
		after.QueueMode == pb.QueueMode_QUEUE_MODE_MAINTENANCE && !after.MaintenanceQuiescent &&
		after.MaintenanceDrainDeadline == nil
}

func maintenanceUnknown(st *pb.BrokerStatus) bool {
	return st.StorageUnavailable || st.QueueMode == pb.QueueMode_QUEUE_MODE_UNSPECIFIED
}

func restoresAt(st *pb.BrokerStatus) string {
	if st.GetMaintenanceDrainDeadline() == nil {
		return ""
	}
	return "; the broker restores the previous mode at " + clockTime(st.MaintenanceDrainDeadline.AsTime(), time.Now()) + " unless they are released first"
}

func drainRestoredError(last *pb.BrokerStatus, jobs map[string]*pb.Job, now time.Time) error {
	var b strings.Builder
	fmt.Fprintf(&b, "maintenance drain deadline passed with %d reservations unreleased; the broker restored the previous mode (%s)",
		last.UnreleasedReservations, enumName(last.ModeBeforeMaintenance.String(), "QUEUE_MODE_"))
	if len(last.MaintenanceBlockingJobIds) > 0 {
		b.WriteString(". Held up by:")
	}
	for _, id := range last.MaintenanceBlockingJobIds {
		job := jobs[id]
		fmt.Fprintf(&b, "\n  %s %s", id, jobAttribution(job))
		if d := contract.RunningFor(job, now); d > 0 {
			fmt.Fprintf(&b, ", running %s", compactDuration(d))
		}
		if job.GetCommand() != "" {
			fmt.Fprintf(&b, ", command %q", job.GetCommand())
		}
	}
	b.WriteString("\nNothing was changed; retry `tuna maintenance begin --wait` after they finish, or pass a longer --deadline")
	return fmt.Errorf("%s", b.String())
}

func jobAttribution(job *pb.Job) string {
	a := job.GetAttribution()
	if link, ok := attribution.LinkWorklog(a); ok {
		return link.Label
	}
	if a.GetRepository() != "" {
		return a.GetRepository()
	}
	return "(unattributed)"
}

func readableJobs(ctx context.Context, client pb.ControlServiceClient, ids []string) map[string]*pb.Job {
	jobs := map[string]*pb.Job{}
	for _, id := range ids {
		if job, err := client.GetJob(ctx, &pb.GetJobRequest{JobId: id}); err == nil {
			jobs[id] = job
		}
	}
	return jobs
}

func maintenanceText(st *pb.BrokerStatus, jobs map[string]*pb.Job, now time.Time) string {
	if st.MaintenanceQuiescent {
		return "Maintenance: drained, ready to upgrade"
	}
	type holder struct {
		label   string
		running time.Duration
	}
	holders := make([]holder, 0, len(st.MaintenanceBlockingJobIds))
	for _, id := range st.MaintenanceBlockingJobIds {
		job := jobs[id]
		holders = append(holders, holder{attribution.JobLabel(job.GetAttribution(), id), contract.RunningFor(job, now)})
	}
	slices.SortStableFunc(holders, func(a, b holder) int { return cmp.Compare(b.running, a.running) })
	count := len(holders)
	if count == 0 {
		// A broker that does not name the blocking jobs still counts them.
		count = int(st.UnreleasedReservations)
	}
	text := fmt.Sprintf("Maintenance: draining, waiting on %d job", count)
	if count != 1 {
		text += "s"
	}
	if len(holders) > 0 {
		var named []string
		for _, h := range holders[:min(2, len(holders))] {
			if h.running > 0 {
				named = append(named, h.label+", "+compactDuration(h.running))
			} else {
				named = append(named, h.label)
			}
		}
		if more := len(holders) - len(named); more > 0 {
			named = append(named, fmt.Sprintf("+%d more", more))
		}
		text += " (" + strings.Join(named, "; ") + ")"
	}
	if deadline := st.GetMaintenanceDrainDeadline(); deadline != nil && deadline.CheckValid() == nil {
		text += "; gives up at " + clockTime(deadline.AsTime(), now)
	}
	return text
}

func clockTime(t, now time.Time) string {
	t = t.In(now.Location())
	if y, m, d := t.Date(); y == now.Year() && m == now.Month() && d == now.Day() {
		return t.Format("15:04")
	}
	return t.Format("Jan 2 15:04")
}

func compactDuration(d time.Duration) string {
	d = d.Truncate(time.Second)
	switch {
	case d >= time.Hour:
		h, m := d/time.Hour, d%time.Hour/time.Minute
		if m == 0 {
			return fmt.Sprintf("%dh", h)
		}
		return fmt.Sprintf("%dh %dm", h, m)
	case d >= time.Minute:
		return fmt.Sprintf("%dm", d/time.Minute)
	default:
		return fmt.Sprintf("%ds", d/time.Second)
	}
}
