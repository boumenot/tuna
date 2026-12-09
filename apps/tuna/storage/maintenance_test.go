package storage

import (
	"context"
	"database/sql"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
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
	if err != nil || version != 1 || migrations != 1 || first != 1 || last != 1 || jobs != 0 {
		t.Fatalf("fresh version=%d migrations=%d range=%d-%d jobs=%d: %v", version, migrations, first, last, jobs, err)
	}
	if found := backups(t, path); len(found) != 0 {
		t.Fatalf("backups: %v", found)
	}
	if s := status(t, store); !machineIDPattern.MatchString(s.MachineId) {
		t.Fatalf("machine ID %q", s.MachineId)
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
			if events := f.write(func(tx *Tx) error { return tx.BeginMaintenance() }); len(events) != 2 {
				t.Fatalf("begin events: %v", events)
			}
			if events := f.write(func(tx *Tx) error { return tx.BeginMaintenance() }); len(events) != 0 {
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
	f.write(func(tx *Tx) error { return tx.BeginMaintenance() })
	if s := status(t, f.store); s.MaintenanceQuiescent || s.UnreleasedReservations != 1 {
		t.Fatalf("held reservation: %v", s)
	}
	f.finish(f.job(j.JobId), req, 0)
	if s := status(t, f.store); !s.MaintenanceQuiescent || s.UnreleasedReservations != 0 {
		t.Fatalf("released: %v", s)
	}
}
