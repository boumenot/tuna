package storage

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

var machineIDPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$`)

func backups(t *testing.T, path string) []string {
	t.Helper()
	matches, err := filepath.Glob(path + ".backup-*")
	if err != nil {
		t.Fatal(err)
	}
	return matches
}

func status(t *testing.T, store *Store) *pb.BrokerStatus {
	t.Helper()
	var s *pb.BrokerStatus
	if err := store.View(context.Background(), func(r *Reader) error { var err error; s, err = r.Status(); return err }); err != nil {
		t.Fatal(err)
	}
	return s
}

func TestNewDatabaseStartsAtReleaseBaseline(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.db")
	store, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	var version, migrations, first, last, jobs int
	err = store.db.QueryRow(`SELECT
		(SELECT user_version FROM pragma_user_version),
		count(*), min(version), max(version), (SELECT count(*) FROM jobs)
		FROM schema_migrations`).Scan(&version, &migrations, &first, &last, &jobs)
	if err != nil || version != 3 || migrations != 3 || first != 1 || last != 3 || jobs != 0 {
		t.Fatalf("fresh version=%d migrations=%d range=%d-%d jobs=%d: %v", version, migrations, first, last, jobs, err)
	}
	if found := backups(t, path); len(found) != 0 {
		t.Fatalf("backups: %v", found)
	}
	if s := status(t, store); !machineIDPattern.MatchString(s.MachineId) {
		t.Fatalf("machine ID %q", s.MachineId)
	}
}

func TestMigrationFromReleaseBaselineKeysJobsWithoutObservations(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.db")
	baseline, err := os.ReadFile(filepath.Join("testdata", "schema_v1.sql"))
	if err != nil {
		t.Fatal(err)
	}
	old, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	_, err = old.Exec(string(baseline))
	if err == nil {
		_, err = old.Exec(`INSERT INTO jobs (id,idempotency_key,request_sha256,command,weight,state,queued_at_ns,
			service_version,repository,worklog) VALUES ('00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',zeroblob(32),'env A=1 go test ./... -run X',3,
			'queued',1,'test','boumenot/tuna','boumenot/tuna#205')`)
	}
	if err == nil {
		_, err = old.Exec(`INSERT INTO queue_entries (job_id,queue_seq,runner_connected,runner_incarnation_id,runner_pid,runner_start_time_ns)
			VALUES ('00000000-0000-4000-8000-000000000001',1,1,'00000000-0000-4000-8000-000000000003',1,1)`)
	}
	if err == nil {
		_, err = old.Exec(`INSERT INTO job_resource_summaries (job_id,elapsed_ms,cpu_time_ms,sample_count,
			measurement_completeness,updated_at_ns) VALUES ('00000000-0000-4000-8000-000000000001',60000,120000,3,'complete',1)`)
	}
	if err = errors.Join(err, old.Close()); err != nil {
		t.Fatal(err)
	}
	store, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	var version, observations int
	var key string
	err = store.db.QueryRow(`SELECT (SELECT user_version FROM pragma_user_version),
		(SELECT match_key FROM jobs WHERE id='00000000-0000-4000-8000-000000000001'), (SELECT count(*) FROM weight_observations)`).Scan(&version, &key, &observations)
	if err != nil || version != 3 || key != "boumenot/tuna#205: go test -run X" || observations != 0 {
		t.Fatalf("version=%d key=%q observations=%d: %v", version, key, observations, err)
	}
	if found := backups(t, path); len(found) != 1 || !strings.Contains(found[0], "backup-v1-to-v3") {
		t.Fatalf("backups: %v", found)
	}
}

func TestBackupReuseCleanupAndRetention(t *testing.T) {
	f := setup(t)
	f.write(func(tx *Tx) error { return tx.SetQueueMode(pb.QueueMode_QUEUE_MODE_PAUSED) })
	path := f.path
	conn, err := f.store.db.Conn(f.ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	stale := fmt.Sprintf("%s.backup-v6-to-v%d-20200101T000000Z.tmp", path, SchemaVersion)
	if err := os.WriteFile(stale, []byte("partial"), 0600); err != nil {
		t.Fatal(err)
	}
	base := time.Date(2026, 12, 5, 0, 0, 0, 0, time.UTC)
	var created []string
	for from := 2; from <= 6; from++ {
		name, err := backupBeforeMigration(context.Background(), conn, path, from, base.Add(time.Duration(from)*time.Hour))
		if err != nil {
			t.Fatal(err)
		}
		created = append(created, name)
	}
	again, err := backupBeforeMigration(context.Background(), conn, path, 6, base.Add(24*time.Hour))
	if err != nil || again != created[4] {
		t.Fatalf("retry after a failed migration: %s %v, want %s", again, err, created[4])
	}
	// A database used after being restored from that backup gets a new one.
	if _, err := conn.ExecContext(context.Background(), "UPDATE broker_state SET last_event_seq = last_event_seq + 1"); err != nil {
		t.Fatal(err)
	}
	fresh, err := backupBeforeMigration(context.Background(), conn, path, 6, base.Add(48*time.Hour))
	if err != nil || fresh == created[4] {
		t.Fatalf("backup after the database changed: %s %v", fresh, err)
	}
	created = append(created, fresh)
	if _, err := os.Stat(stale); !os.IsNotExist(err) {
		t.Fatalf("incomplete backup kept: %v", err)
	}
	found := backups(t, path)
	if len(found) != BackupsKept || found[0] != created[3] || found[2] != created[5] {
		t.Fatalf("kept %v, created %v", found, created)
	}
	if runtime.GOOS != "windows" {
		info, err := os.Stat(fresh)
		if err != nil {
			t.Fatal(err)
		}
		if info.Mode().Perm() != 0600 {
			t.Fatalf("backup permissions %v", info.Mode().Perm())
		}
	}
	copyDB, err := sql.Open("sqlite", fresh)
	if err != nil {
		t.Fatal(err)
	}
	defer copyDB.Close()
	var version int
	var mode string
	err = copyDB.QueryRow("SELECT (SELECT user_version FROM pragma_user_version), queue_mode FROM broker_state").Scan(&version, &mode)
	if err != nil || version != SchemaVersion || mode != "paused" {
		t.Fatalf("backup version=%d mode=%s: %v", version, mode, err)
	}
}

func TestBackupFailureIsReported(t *testing.T) {
	f := setup(t)
	// An incomplete backup that cannot be removed blocks a new backup.
	blocker := fmt.Sprintf("%s.backup-v6-to-v%d-x.tmp", f.path, SchemaVersion)
	if err := os.MkdirAll(filepath.Join(blocker, "child"), 0700); err != nil {
		t.Fatal(err)
	}
	conn, err := f.store.db.Conn(f.ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if path, err := backupBeforeMigration(f.ctx, conn, f.path, 6, time.Now()); path != "" ||
		err == nil || !strings.Contains(err.Error(), "remove incomplete backup") {
		t.Fatalf("backup path=%q error=%v", path, err)
	}
}

func TestMaintenanceRestoresPriorModeAndBlocksModeChanges(t *testing.T) {
	for _, prior := range []pb.QueueMode{pb.QueueMode_QUEUE_MODE_ENABLED, pb.QueueMode_QUEUE_MODE_PAUSED} {
		t.Run(prior.String(), func(t *testing.T) {
			f := setup(t)
			f.write(func(tx *Tx) error { return tx.SetQueueMode(prior) })
			pausedAt := status(t, f.store).PausedAt
			if events := f.write(func(tx *Tx) error { return tx.BeginMaintenance(0) }); len(events) != 2 {
				t.Fatalf("begin events: %v", events)
			}
			if events := f.write(func(tx *Tx) error { return tx.BeginMaintenance(0) }); len(events) != 0 {
				t.Fatalf("repeated begin events: %v", events)
			}
			for _, mode := range []pb.QueueMode{pb.QueueMode_QUEUE_MODE_ENABLED, pb.QueueMode_QUEUE_MODE_PAUSED} {
				f.expect(ErrMaintenance, func(tx *Tx) error { return tx.SetQueueMode(mode) })
			}
			// A restart keeps maintenance.
			if err := f.store.Close(); err != nil {
				t.Fatal(err)
			}
			var err error
			if f.store, err = Open(f.ctx, f.path); err != nil {
				t.Fatal(err)
			}
			s := status(t, f.store)
			if s.QueueMode != pb.QueueMode_QUEUE_MODE_MAINTENANCE || s.ModeBeforeMaintenance != prior ||
				s.MaintenanceAt == nil || !s.Paused || !s.MaintenanceQuiescent || (pausedAt == nil) != (s.PausedAt == nil) {
				t.Fatalf("maintenance status: %v", s)
			}
			f.write(func(tx *Tx) error { return tx.EndMaintenance() })
			if events := f.write(func(tx *Tx) error { return tx.EndMaintenance() }); len(events) != 0 {
				t.Fatalf("repeated end events: %v", events)
			}
			s = status(t, f.store)
			if s.QueueMode != prior || s.MaintenanceAt != nil || s.ModeBeforeMaintenance != pb.QueueMode_QUEUE_MODE_UNSPECIFIED ||
				s.MaintenanceQuiescent || (pausedAt == nil) != (s.PausedAt == nil) ||
				(pausedAt != nil && !pausedAt.AsTime().Equal(s.PausedAt.AsTime())) {
				t.Fatalf("restored status: %v (paused at %v)", s, pausedAt)
			}
		})
	}
}

func TestMaintenanceQuiescentOnlyWithoutUnreleasedReservations(t *testing.T) {
	f := setup(t)
	req := f.request()
	f.write(func(tx *Tx) error { return tx.ReadyService(f.run) })
	j := f.submit(req, contract.AdmissionNoWait, &Admission{}).Job
	f.write(func(tx *Tx) error { return tx.BeginMaintenance(0) })
	if s := status(t, f.store); s.MaintenanceQuiescent || s.UnreleasedReservations != 1 {
		t.Fatalf("held reservation: %v", s)
	}
	f.finish(f.job(j.JobId), req, 0)
	if s := status(t, f.store); !s.MaintenanceQuiescent || s.UnreleasedReservations != 0 {
		t.Fatalf("released: %v", s)
	}
}

func (f *fixture) admittedHolder() (*pb.Job, *pb.SubmitJobRequest) {
	f.t.Helper()
	req := f.request()
	return f.submit(req, contract.AdmissionNoWait, &Admission{}).Job, req
}

func (f *fixture) expire(now int64) ([]string, []*pb.BrokerEvent) {
	f.t.Helper()
	var holders []string
	events := f.write(func(tx *Tx) error { var err error; holders, err = tx.ExpireMaintenanceDrain(now); return err })
	return holders, events
}

func (f *fixture) durableDeadline() *int64 {
	f.t.Helper()
	var deadline *int64
	if err := f.store.db.QueryRow("SELECT maintenance_drain_deadline_ns FROM broker_state WHERE id=1").Scan(&deadline); err != nil {
		f.t.Fatal(err)
	}
	return deadline
}

func TestMaintenanceDrainDeadlineRestoresPreviousModeWhileHeld(t *testing.T) {
	f := setup(t)
	f.write(func(tx *Tx) error { return tx.ReadyService(f.run) })
	first, _ := f.admittedHolder()
	second, _ := f.admittedHolder()
	f.write(func(tx *Tx) error { return tx.BeginMaintenance(time.Hour) })
	s := status(t, f.store)
	if s.MaintenanceDrainDeadline == nil || !s.MaintenanceDrainDeadline.AsTime().Equal(s.MaintenanceAt.AsTime().Add(time.Hour)) {
		t.Fatalf("armed deadline: %v", s)
	}
	if got := s.MaintenanceBlockingJobIds; !slices.Equal(got, []string{first.JobId, second.JobId}) {
		t.Fatalf("blocking jobs %v, want %s then %s", got, first.JobId, second.JobId)
	}
	deadline := s.MaintenanceDrainDeadline.AsTime().UnixNano()
	for _, drain := range []time.Duration{0, time.Minute} {
		if events := f.write(func(tx *Tx) error { return tx.BeginMaintenance(drain) }); len(events) != 0 {
			t.Fatalf("retry with drain %v: events %v", drain, events)
		}
		if got := status(t, f.store).MaintenanceDrainDeadline.AsTime().UnixNano(); got != deadline {
			t.Fatalf("retry with drain %v moved the armed deadline to %d from %d; want it kept", drain, got, deadline)
		}
	}
	if holders, events := f.expire(deadline - 1); holders != nil || len(events) != 0 {
		t.Fatalf("before the deadline: holders=%v events=%v", holders, events)
	}
	if s := status(t, f.store); s.QueueMode != pb.QueueMode_QUEUE_MODE_MAINTENANCE {
		t.Fatalf("mode before the deadline: %v", s.QueueMode)
	}
	holders, events := f.expire(deadline)
	if !slices.Equal(holders, []string{first.JobId, second.JobId}) || len(events) != 2 ||
		events[0].GetStatusChanged() == nil || events[1].GetQueueChanged() == nil {
		t.Fatalf("expiry: holders=%v events=%v", holders, events)
	}
	s = status(t, f.store)
	if s.QueueMode != pb.QueueMode_QUEUE_MODE_ENABLED || s.MaintenanceAt != nil || s.MaintenanceDrainDeadline != nil ||
		len(s.MaintenanceBlockingJobIds) != 0 || s.ModeBeforeMaintenance != pb.QueueMode_QUEUE_MODE_UNSPECIFIED {
		t.Fatalf("restored status: %v", s)
	}
	if holders, events := f.expire(deadline + 1); holders != nil || len(events) != 0 {
		t.Fatalf("repeated expiry: holders=%v events=%v", holders, events)
	}
}

func TestMaintenanceDrainDeadlineSaturatesHugeDrains(t *testing.T) {
	f := setup(t)
	f.write(func(tx *Tx) error { return tx.ReadyService(f.run) })
	f.admittedHolder()
	f.write(func(tx *Tx) error { return tx.BeginMaintenance(time.Duration(math.MaxInt64)) })
	if got := status(t, f.store).MaintenanceDrainDeadline.AsTime().UnixNano(); got != math.MaxInt64 {
		t.Fatalf("armed deadline %d, want %d", got, int64(math.MaxInt64))
	}
	if holders, events := f.expire(math.MaxInt64 - 1); holders != nil || len(events) != 0 {
		t.Fatalf("before the saturated deadline: holders=%v events=%v", holders, events)
	}
}

func TestMaintenanceDrainRestoresPausedMode(t *testing.T) {
	f := setup(t)
	f.write(func(tx *Tx) error { return tx.ReadyService(f.run) })
	f.admittedHolder()
	f.write(func(tx *Tx) error { return tx.SetQueueMode(pb.QueueMode_QUEUE_MODE_PAUSED) })
	pausedAt := status(t, f.store).PausedAt
	f.write(func(tx *Tx) error { return tx.BeginMaintenance(time.Nanosecond) })
	if holders, _ := f.expire(math.MaxInt64); len(holders) != 1 {
		t.Fatalf("holders: %v", holders)
	}
	if s := status(t, f.store); s.QueueMode != pb.QueueMode_QUEUE_MODE_PAUSED || !s.PausedAt.AsTime().Equal(pausedAt.AsTime()) {
		t.Fatalf("restored status: %v (paused at %v)", s, pausedAt)
	}
}

func TestMaintenanceDrainNeverArmsMaintenanceItDidNotEnter(t *testing.T) {
	f := setup(t)
	f.write(func(tx *Tx) error { return tx.ReadyService(f.run) })
	f.admittedHolder()
	f.write(func(tx *Tx) error { return tx.BeginMaintenance(0) })
	f.write(func(tx *Tx) error { return tx.BeginMaintenance(time.Nanosecond) })
	if s := status(t, f.store); s.MaintenanceDrainDeadline != nil || len(s.MaintenanceBlockingJobIds) != 1 {
		t.Fatalf("unarmed status: %v", s)
	}
	if holders, events := f.expire(math.MaxInt64); holders != nil || len(events) != 0 {
		t.Fatalf("unarmed expiry: holders=%v events=%v", holders, events)
	}
	if s := status(t, f.store); s.QueueMode != pb.QueueMode_QUEUE_MODE_MAINTENANCE {
		t.Fatalf("mode: %v", s.QueueMode)
	}
}

func TestQuiescentMaintenanceDrainDisarmsAndStays(t *testing.T) {
	f := setup(t)
	f.write(func(tx *Tx) error { return tx.ReadyService(f.run) })
	j, req := f.admittedHolder()
	f.write(func(tx *Tx) error { return tx.BeginMaintenance(time.Nanosecond) })
	f.finish(f.job(j.JobId), req, 0)
	if s := status(t, f.store); !s.MaintenanceQuiescent || s.MaintenanceDrainDeadline != nil || len(s.MaintenanceBlockingJobIds) != 0 {
		t.Fatalf("status must hide the deadline and blocking jobs as soon as the drain is quiescent: %v", s)
	}
	if f.durableDeadline() == nil {
		t.Fatal("deadline disarmed before the expiry tick")
	}
	if holders, events := f.expire(math.MaxInt64); holders != nil || len(events) != 0 {
		t.Fatalf("quiescent expiry: holders=%v events=%v", holders, events)
	}
	if s := status(t, f.store); s.QueueMode != pb.QueueMode_QUEUE_MODE_MAINTENANCE || !s.MaintenanceQuiescent {
		t.Fatalf("quiescent broker reopened: %v", s)
	}
	if d := f.durableDeadline(); d != nil {
		t.Fatalf("durable deadline %d after disarm", *d)
	}
}

func TestEndMaintenanceClearsDrainDeadline(t *testing.T) {
	f := setup(t)
	f.write(func(tx *Tx) error { return tx.ReadyService(f.run) })
	f.admittedHolder()
	f.write(func(tx *Tx) error { return tx.BeginMaintenance(time.Hour) })
	f.write(func(tx *Tx) error { return tx.EndMaintenance() })
	if d := f.durableDeadline(); d != nil {
		t.Fatalf("deadline %d after end", *d)
	}
	f.write(func(tx *Tx) error { return tx.BeginMaintenance(0) })
	if s := status(t, f.store); s.MaintenanceDrainDeadline != nil {
		t.Fatalf("stale deadline: %v", s)
	}
}

func TestDrainDeadlineRequiresMaintenance(t *testing.T) {
	f := setup(t)
	if _, err := f.store.db.Exec("UPDATE broker_state SET maintenance_drain_deadline_ns=1 WHERE id=1"); err == nil ||
		!strings.Contains(err.Error(), "CHECK") {
		t.Fatalf("deadline outside maintenance: %v", err)
	}
}

func TestMigrationFromSchemaV2KeepsMaintenanceWithoutDeadline(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.db")
	baseline, err := os.ReadFile(filepath.Join("testdata", "schema_v2.sql"))
	if err != nil {
		t.Fatal(err)
	}
	old, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	_, err = old.Exec(string(baseline))
	if err == nil {
		_, err = old.Exec(`UPDATE broker_state SET mode_before_maintenance='enabled',queue_mode='maintenance',maintenance_at_ns=5 WHERE id=1`)
	}
	if err = errors.Join(err, old.Close()); err != nil {
		t.Fatal(err)
	}
	store, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	var version int
	var deadline *int64
	if err := store.db.QueryRow(`SELECT (SELECT user_version FROM pragma_user_version), maintenance_drain_deadline_ns
		FROM broker_state WHERE id=1`).Scan(&version, &deadline); err != nil || version != 3 || deadline != nil {
		t.Fatalf("version=%d deadline=%v: %v", version, deadline, err)
	}
	if s := status(t, store); s.QueueMode != pb.QueueMode_QUEUE_MODE_MAINTENANCE || s.ModeBeforeMaintenance != pb.QueueMode_QUEUE_MODE_ENABLED {
		t.Fatalf("migrated status: %v", s)
	}
	if found := backups(t, path); len(found) != 1 || !strings.Contains(found[0], "backup-v2-to-v3") {
		t.Fatalf("backups: %v", found)
	}
}
