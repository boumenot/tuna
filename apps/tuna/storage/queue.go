package storage

import (
	"errors"
	"fmt"
	"math"
	"slices"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

func (tx *Tx) StartService(version string, pid int64) (int64, error) {
	if version == "" || pid <= 0 {
		return 0, errors.New("service version and positive PID are required")
	}
	var id int64
	err := tx.scan("INSERT INTO service_runs(service_version,pid,started_at_ns) VALUES (?,?,?) RETURNING id",
		[]any{version, pid, tx.at}, &id)
	return id, err
}

// ReadyService is called only after the broker trusts its recovered accounting.
// It commits the ready marker and restart snapshots together.
func (tx *Tx) ReadyService(id int64) error {
	var ready, stopped *int64
	if err := tx.scan("SELECT ready_at_ns,stopped_at_ns FROM service_runs WHERE id=?", []any{id}, &ready, &stopped); err != nil {
		return err
	}
	if stopped != nil {
		return ErrTransition
	}
	if ready != nil {
		return nil
	}
	if err := tx.exec("UPDATE service_runs SET ready_at_ns=? WHERE id=?", tx.at, id); err != nil {
		return err
	}
	if err := tx.statusChanged(); err != nil {
		return err
	}
	return tx.queueChanged()
}

func (tx *Tx) StopService(id int64) error {
	var stopped *int64
	if err := tx.scan("SELECT stopped_at_ns FROM service_runs WHERE id=?", []any{id}, &stopped); err != nil {
		return err
	}
	if stopped != nil {
		return nil
	}
	return tx.exec("UPDATE service_runs SET stopped_at_ns=?,clean_shutdown=1 WHERE id=? AND stopped_at_ns IS NULL", tx.at, id)
}

// SetQueueMode durably sets the admission mode. Setting the current mode is
// a no-op; a change commits status and queue snapshots, whose projected
// queue state and head reason depend on it. Maintenance is entered and left
// only through BeginMaintenance and EndMaintenance; while it is active this
// fails with ErrMaintenance.
func (tx *Tx) SetQueueMode(mode pb.QueueMode) error {
	var value string
	var at any
	switch mode {
	case pb.QueueMode_QUEUE_MODE_ENABLED:
		value = "enabled"
	case pb.QueueMode_QUEUE_MODE_PAUSED:
		value, at = "paused", tx.at
	default:
		return fmt.Errorf("invalid queue mode %v", mode)
	}
	s, err := tx.Status()
	if err != nil {
		return err
	}
	if s.QueueMode == pb.QueueMode_QUEUE_MODE_MAINTENANCE {
		return ErrMaintenance
	}
	if s.QueueMode == mode {
		return nil
	}
	if err := tx.exec("UPDATE broker_state SET queue_mode=?,paused_at_ns=? WHERE id=1", value, at); err != nil {
		return err
	}
	return tx.QueueAndStatusChanged()
}

// BeginMaintenance durably enters maintenance, remembering the current mode
// (and a pause's time) for EndMaintenance. A positive drain arms a drain
// deadline that far after this transaction; see ExpireMaintenanceDrain. It
// is a no-op in maintenance: a retry never arms, moves or removes the
// deadline of a maintenance it did not enter.
func (tx *Tx) BeginMaintenance(drain time.Duration) error {
	var deadline any
	if drain > 0 {
		deadline = tx.at + min(drain.Nanoseconds(), math.MaxInt64-tx.at)
	}
	return tx.changeMaintenance(true, `UPDATE broker_state
		SET mode_before_maintenance=queue_mode,queue_mode='maintenance',maintenance_at_ns=?,maintenance_drain_deadline_ns=?
		WHERE id=1`, tx.at, deadline)
}

// EndMaintenance restores the mode from before maintenance. It is a no-op
// outside maintenance.
func (tx *Tx) EndMaintenance() error {
	return tx.changeMaintenance(false, endMaintenance)
}

const endMaintenance = `UPDATE broker_state
	SET queue_mode=mode_before_maintenance,mode_before_maintenance=NULL,maintenance_at_ns=NULL,maintenance_drain_deadline_ns=NULL
	WHERE id=1`

// ExpireMaintenanceDrain settles an armed drain deadline at wall-clock time
// now (Unix nanoseconds). Once no reservation is unreleased the deadline is
// disarmed and maintenance stays: a quiescent broker is never reopened.
// Otherwise, once now reaches the deadline, it restores the previous mode
// exactly as EndMaintenance does and returns the jobs that still held
// reservations, earliest first. Everything else is a no-op, so a retry is
// harmless.
func (tx *Tx) ExpireMaintenanceDrain(now int64) ([]string, error) {
	var mode string
	var deadline *int64
	if err := tx.scan("SELECT queue_mode,maintenance_drain_deadline_ns FROM broker_state WHERE id=1", nil, &mode, &deadline); err != nil {
		return nil, err
	}
	if mode != "maintenance" || deadline == nil {
		return nil, nil
	}
	holders, err := tx.maintenanceHolders()
	if err != nil {
		return nil, err
	}
	if len(holders) == 0 {
		return nil, tx.exec("UPDATE broker_state SET maintenance_drain_deadline_ns=NULL WHERE id=1")
	}
	if now < *deadline {
		return nil, nil
	}
	if err := tx.exec(endMaintenance); err != nil {
		return nil, err
	}
	return holders, tx.QueueAndStatusChanged()
}

func (tx *Tx) changeMaintenance(begin bool, statement string, args ...any) error {
	s, err := tx.Status()
	if err != nil {
		return err
	}
	if (s.QueueMode == pb.QueueMode_QUEUE_MODE_MAINTENANCE) == begin {
		return nil
	}
	if err := tx.exec(statement, args...); err != nil {
		return err
	}
	return tx.QueueAndStatusChanged()
}

// SetQueueConnection must be invoked only for the current stream registration;
// stream supersession is owned by the broker, not the database.
func (tx *Tx) SetQueueConnection(id string, runner *pb.RunnerIncarnation, connected bool, run int64) error {
	if !validRunner(runner) {
		return ErrIdentity
	}
	j, err := tx.Job(id)
	if err != nil {
		return err
	}
	if j.State != pb.JobState_JOB_STATE_QUEUED {
		return ErrTransition
	}
	var incarnation, boot string
	var pid, start int64
	if err := tx.scan("SELECT runner_incarnation_id,runner_pid,runner_start_time_ns,runner_boot_id FROM queue_entries WHERE job_id=?",
		[]any{id}, &incarnation, &pid, &start, &boot); err != nil {
		return err
	}
	runnerStart, err := processStart(runner.Process)
	if err != nil || incarnation != runner.IncarnationId || pid != runner.Process.Pid || start != runnerStart || boot != runner.Process.BootId {
		return ErrIdentity
	}
	if j.RunnerConnected == connected {
		return nil
	}
	if connected {
		err = tx.exec(`UPDATE queue_entries SET runner_connected=1,grace_elapsed_us=0,
			grace_started_at_ns=NULL,grace_service_run_id=NULL WHERE job_id=?`, id)
	} else {
		err = tx.exec(`UPDATE queue_entries SET runner_connected=0,grace_elapsed_us=0,
			grace_started_at_ns=?,grace_service_run_id=? WHERE job_id=?`, tx.at, run, id)
	}
	if err != nil {
		return err
	}
	if err := tx.jobChanged(id); err != nil {
		return err
	}
	return tx.queueChanged()
}

// CheckpointGrace persists monotonic elapsed time. A new service run changes
// the informational epoch without charging broker downtime.
func (tx *Tx) CheckpointGrace(id string, elapsedUS, run int64) error {
	if elapsedUS < 0 || run <= 0 {
		return errors.New("invalid grace checkpoint")
	}
	var connected bool
	var previous int64
	if err := tx.scan("SELECT runner_connected,grace_elapsed_us FROM queue_entries WHERE job_id=?", []any{id}, &connected, &previous); err != nil {
		return err
	}
	if connected || elapsedUS < previous {
		return ErrTransition
	}

	return tx.exec("UPDATE queue_entries SET grace_elapsed_us=?,grace_started_at_ns=?,grace_service_run_id=? WHERE job_id=?",
		elapsedUS, tx.at, run, id)
}

// RemoveDisconnected rechecks connection state after the broker evaluates the
// grace deadline; a reconnect committed first prevents removal. detail, which
// describes the disconnect, is stored as the outcome detail.
func (tx *Tx) RemoveDisconnected(id, detail string) error {
	j, err := tx.Job(id)
	if err != nil {
		return err
	}
	if j.State != pb.JobState_JOB_STATE_QUEUED || j.RunnerConnected {
		return ErrTransition
	}
	if err := tx.exec("DELETE FROM queue_entries WHERE job_id=?", id); err != nil {
		return err
	}
	if err := tx.exec("UPDATE jobs SET state='finished',finished_at_ns=?,outcome_kind='removed_disconnected',outcome_detail=? WHERE id=?",
		tx.at, optionalText(detail), id); err != nil {
		return err
	}
	if err := tx.jobChanged(id); err != nil {
		return err
	}
	return tx.queueChanged()
}

func optionalText(s string) any {
	if s == "" {
		return nil
	}
	return s
}

// MoveBefore uses an empty before ID for the back. The moved job's priority
// is clamped to its new neighbours so that the requested order is preserved.
// Negative temporary sequences avoid SQLite's per-row UNIQUE collisions.
func (tx *Tx) MoveBefore(id, before string) error {
	ids, err := tx.ids("SELECT q.job_id FROM queue_entries q JOIN jobs j ON j.id=q.job_id ORDER BY j.priority, q.queue_seq")
	if err != nil {
		return err
	}
	from := slices.Index(ids, id)
	if from < 0 {
		return ErrTransition
	}
	if id == before {
		return nil
	}
	ids = slices.Delete(ids, from, from+1)
	to := len(ids)
	if before != "" {
		to = slices.Index(ids, before)
		if to < 0 {
			return ErrTransition
		}
	}
	ids = slices.Insert(ids, to, id)
	job, err := tx.Job(id)
	if err != nil {
		return err
	}
	priority := job.Priority
	if to > 0 {
		previous, err := tx.Job(ids[to-1])
		if err != nil {
			return err
		}
		priority = max(priority, previous.Priority)
	}
	if to+1 < len(ids) {
		next, err := tx.Job(ids[to+1])
		if err != nil {
			return err
		}
		priority = min(priority, next.Priority)
	}
	if priority != job.Priority {
		if err := tx.exec("UPDATE jobs SET priority=? WHERE id=?", priority, id); err != nil {
			return err
		}
	}
	var minimum int64
	if err := tx.scan("SELECT min(queue_seq) FROM queue_entries", nil, &minimum); err != nil {
		return err
	}
	base := min(minimum, 0)
	if base < math.MinInt64+int64(len(ids)) {
		return errors.New("queue sequence space exhausted")
	}
	for i, id := range ids {
		if err := tx.exec("UPDATE queue_entries SET queue_seq=? WHERE job_id=?", base-int64(i+1), id); err != nil {
			return err
		}
	}
	for i, id := range ids {
		if err := tx.exec("UPDATE queue_entries SET queue_seq=? WHERE job_id=?", int64(i+1), id); err != nil {
			return err
		}
	}
	if err := tx.exec("UPDATE broker_state SET next_queue_seq=? WHERE id=1", len(ids)+1); err != nil {
		return err
	}
	if priority != job.Priority {
		if err := tx.jobChanged(id); err != nil {
			return err
		}
	}
	return tx.queueChanged()
}

// SetPriority changes queue admission priority without changing queue_seq.
func (tx *Tx) SetPriority(id string, priority int32) error {
	job, err := tx.Job(id)
	if err != nil {
		return err
	}
	if job.State != pb.JobState_JOB_STATE_QUEUED {
		return ErrTransition
	}
	if job.Priority == priority {
		return nil
	}
	if err := tx.exec("UPDATE jobs SET priority=? WHERE id=?", priority, id); err != nil {
		return err
	}
	if err := tx.jobChanged(id); err != nil {
		return err
	}
	return tx.queueChanged()
}

type Admission struct {
	Forced       bool
	BackfillHead string
	// Capacity clamps the reserved weight to the broker's current capacity;
	// 0 reserves the requested weight unchanged.
	Capacity        uint32
	FreeMemoryBytes *int64
}

func (tx *Tx) Reserve(id string, run int64, admission Admission) error {
	j, err := tx.Job(id)
	if err != nil {
		return err
	}
	if j.State != pb.JobState_JOB_STATE_QUEUED || !j.RunnerConnected {
		return ErrTransition
	}
	runner := &pb.RunnerIncarnation{Process: &pb.ProcessIdentity{}}
	var start int64
	if err := tx.scan("SELECT runner_incarnation_id,runner_pid,runner_start_time_ns,runner_boot_id FROM queue_entries WHERE job_id=?",
		[]any{id}, &runner.IncarnationId, &runner.Process.Pid, &start, &runner.Process.BootId); err != nil {
		return err
	}
	runner.Process.StartTime = contract.Timestamp(start)
	if err := tx.reserve(id, runner, run, admission); err != nil {
		return err
	}
	if err := tx.exec("DELETE FROM queue_entries WHERE job_id=?", id); err != nil {
		return err
	}
	if err := tx.jobChanged(id); err != nil {
		return err
	}
	if err := tx.queueChanged(); err != nil {
		return err
	}
	return tx.statusChanged()
}

func (tx *Tx) reserve(id string, runner *pb.RunnerIncarnation, run int64, admission Admission) error {
	if admission.Forced && admission.BackfillHead != "" || admission.FreeMemoryBytes != nil && *admission.FreeMemoryBytes < 0 {
		return errors.New("invalid admission")
	}
	// Maintenance is a full admission barrier, including forced starts.
	var mode string
	if err := tx.scan("SELECT queue_mode FROM broker_state WHERE id=1", nil, &mode); err != nil {
		return err
	}
	if mode == "maintenance" {
		return ErrMaintenance
	}
	grant, err := newID()
	if err != nil {
		return err
	}
	start, err := processStart(runner.Process)
	if err != nil {
		return err
	}
	if admission.BackfillHead != "" {
		head, err := tx.Job(admission.BackfillHead)
		if err != nil {
			return err
		}
		if head.State != pb.JobState_JOB_STATE_QUEUED || head.JobId == id {
			return ErrTransition
		}
		if err := tx.exec("UPDATE jobs SET backfill_bypass_count=backfill_bypass_count+1 WHERE id=?", head.JobId); err != nil {
			return err
		}
		if err := tx.jobChanged(head.JobId); err != nil {
			return err
		}
	}
	if err := tx.exec(`UPDATE jobs SET state='reserved',admitted_at_ns=?,forced=?,
		admitted_by_backfill=?,free_memory_at_admission_bytes=? WHERE id=?`,
		tx.at, admission.Forced, admission.BackfillHead != "", admission.FreeMemoryBytes, id); err != nil {
		return err
	}
	limit := int64(math.MaxInt64)
	if admission.Capacity > 0 {
		limit = int64(admission.Capacity)
	}
	return tx.exec(`INSERT INTO reservations(job_id,grant_id,weight,forced,granted_at_ns,
		service_run_id,runner_incarnation_id,runner_pid,runner_start_time_ns,runner_boot_id)
		SELECT id,?,min(weight,?),forced,?,?,?,?,?,? FROM jobs WHERE id=?`,
		grant, limit, tx.at, run, runner.IncarnationId, runner.Process.Pid, start, runner.Process.BootId, id)
}
