package storage

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// SchemaVersion is the version schema.sql creates and every opened database
// is migrated to.
const SchemaVersion = 10

// A migration upgrades a database from version-1 to version inside the
// caller's transaction. expected holds the current schema's object
// definitions, so rebuilt objects match schema.sql exactly.
type migration struct {
	version     int
	description string
	apply       func(ctx context.Context, conn *sql.Conn, expected map[string]string) error
}

// migrations must list every version after 1 in order; schema.sql records
// the same versions and descriptions for a new database.
var migrations = []migration{
	{version: 2, description: "explicit queue mode", apply: migrateQueueMode},
	{version: 3, description: "client OS version", apply: migrateClientOSVersion},
	{version: 4, description: "queue priority", apply: migrateQueuePriority},
	{version: 5, description: "finished job ordering", apply: migrateFinishedOrder},
	{version: 6, description: "durable job containment", apply: migrateContainmentRef},
	{version: 7, description: "maintenance mode and machine id", apply: migrateMaintenance},
	{version: 8, description: "process boot identity", apply: migrateProcessBoot},
	{version: 9, description: "workload analytics", apply: migrateWorkloadAnalytics},
	{version: 10, description: "captured output", apply: migrateCapturedOutput},
}

// newMachineID is a SQL expression for a random lowercase UUIDv4, matching
// the bootstrap insert in schema.sql.
const newMachineID = `lower(hex(randomblob(4))) || '-' || lower(hex(randomblob(2))) || '-4'
  || substr(lower(hex(randomblob(2))), 2) || '-'
  || substr('89ab', 1 + (random() & 3), 1) || substr(lower(hex(randomblob(2))), 2)
  || '-' || lower(hex(randomblob(6)))`

// migrate upgrades an older database in one immediate transaction and
// commits only if the result matches the current schema exactly, so a
// drifted or partial database is left unchanged.
func migrate(ctx context.Context, conn *sql.Conn, expected map[string]string) (err error) {
	if _, err := conn.ExecContext(ctx, "BEGIN IMMEDIATE"); err != nil {
		return err
	}
	committed := false
	defer func() {
		if !committed {
			_, rollbackErr := conn.ExecContext(context.Background(), "ROLLBACK")
			err = errors.Join(err, rollbackErr)
		}
	}()
	// Another opener may have migrated the database while we waited.
	var version int
	if err := conn.QueryRowContext(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return err
	}
	if version < 1 || version > SchemaVersion {
		return fmt.Errorf("unsupported schema version %d", version)
	}
	for _, m := range migrations {
		if m.version <= version {
			continue
		}
		if m.version != version+1 {
			return fmt.Errorf("no migration from schema version %d", version)
		}
		if err := m.apply(ctx, conn, expected); err != nil {
			return fmt.Errorf("migrate to schema version %d: %w", m.version, err)
		}
		if _, err := conn.ExecContext(ctx, "INSERT INTO schema_migrations (version, applied_at_ns, description) VALUES (?,?,?)",
			m.version, time.Now().UTC().UnixNano(), m.description); err != nil {
			return err
		}
		if _, err := conn.ExecContext(ctx, fmt.Sprintf("PRAGMA user_version = %d", m.version)); err != nil {
			return err
		}
		version = m.version
	}
	if err := validateSchema(ctx, conn, expected); err != nil {
		return err
	}
	if _, err := conn.ExecContext(ctx, "COMMIT"); err != nil {
		return err
	}
	committed = true
	return nil
}

// rebuildTable replaces table with its current definition from expected,
// copying rows with selectOld (evaluated against the old table, renamed to
// <table>_old). Only for tables that no foreign key, trigger or view
// references: renaming would rewrite those references.
func rebuildTable(ctx context.Context, conn *sql.Conn, expected map[string]string, table, columns, selectOld string) error {
	definition, ok := expected[table]
	if !ok {
		return fmt.Errorf("schema has no table %s", table)
	}
	old := table + "_old"
	for _, statement := range []string{
		fmt.Sprintf("ALTER TABLE %s RENAME TO %s", table, old),
		definition,
		fmt.Sprintf("INSERT INTO %s (%s) SELECT %s FROM %s", table, columns, selectOld, old),
		fmt.Sprintf("DROP TABLE %s", old),
	} {
		if _, err := conn.ExecContext(ctx, statement); err != nil {
			return err
		}
	}
	return nil
}

// migrateQueueMode replaces the paused boolean with queue_mode, preserving a
// committed pause and its timestamp. It rebuilds broker_state with the
// current definition, so it also assigns the schema-v7 machine ID.
func migrateQueueMode(ctx context.Context, conn *sql.Conn, expected map[string]string) error {
	return rebuildTable(ctx, conn, expected, "broker_state",
		"id, queue_mode, paused_at_ns, next_queue_seq, last_event_seq, event_floor_seq, machine_id",
		"id, CASE paused WHEN 1 THEN 'paused' ELSE 'enabled' END, paused_at_ns, next_queue_seq, last_event_seq, event_floor_seq, "+newMachineID)
}

// migrateProcessBoot leaves all older identities unknown. Rebuilding the
// process table also lets identical PID/start pairs from different boots
// coexist without replacing one another.
func migrateProcessBoot(ctx context.Context, conn *sql.Conn, expected map[string]string) error {
	for _, table := range []string{"queue_entries", "reservations"} {
		if _, err := conn.ExecContext(ctx, "ALTER TABLE "+table+" ADD COLUMN runner_boot_id TEXT NOT NULL DEFAULT ''"); err != nil {
			return err
		}
	}
	if _, err := conn.ExecContext(ctx, "DROP INDEX job_processes_live"); err != nil {
		return err
	}
	columns := "job_id,pid,start_time_ns,role,first_seen_at_ns,last_seen_at_ns,exited_verified_at_ns"
	if err := rebuildTable(ctx, conn, expected, "job_processes", columns, columns); err != nil {
		return err
	}
	index, ok := expected["job_processes_live"]
	if !ok {
		return errors.New("schema has no job_processes_live index")
	}
	_, err := conn.ExecContext(ctx, index)
	return err
}

// migrateClientOSVersion adds the nullable client OS version; existing jobs
// keep it unknown. ADD COLUMN keeps the foreign keys and triggers that
// reference jobs, and schema.sql spells the column as SQLite rewrites it.
func migrateClientOSVersion(ctx context.Context, conn *sql.Conn, _ map[string]string) error {
	_, err := conn.ExecContext(ctx, "ALTER TABLE jobs ADD COLUMN client_os_version TEXT")
	return err
}

func migrateQueuePriority(ctx context.Context, conn *sql.Conn, _ map[string]string) error {
	_, err := conn.ExecContext(ctx, "ALTER TABLE jobs ADD COLUMN priority INTEGER NOT NULL DEFAULT 1337 CHECK (priority BETWEEN -2147483648 AND 2147483647)")
	return err
}

func migrateFinishedOrder(ctx context.Context, conn *sql.Conn, expected map[string]string) error {
	definition, ok := expected["jobs_finished"]
	if !ok {
		return errors.New("schema has no jobs_finished index")
	}
	if _, err := conn.ExecContext(ctx, "DROP INDEX jobs_finished"); err != nil {
		return err
	}
	_, err := conn.ExecContext(ctx, definition)
	return err
}

// migrateContainmentRef adds the nullable containment reference; existing
// reservations keep none, so their release rules are unchanged.
func migrateContainmentRef(ctx context.Context, conn *sql.Conn, _ map[string]string) error {
	_, err := conn.ExecContext(ctx, "ALTER TABLE reservations ADD COLUMN containment_ref TEXT CHECK (length(containment_ref) BETWEEN 1 AND 4096)")
	return err
}

// migrateMaintenance allows the maintenance queue mode and adds a durable
// machine ID, preserving the queue mode, pause time and sequences. A table
// already rebuilt to the current definition in this migration (from v1) is
// left unchanged.
func migrateMaintenance(ctx context.Context, conn *sql.Conn, expected map[string]string) error {
	var current string
	if err := conn.QueryRowContext(ctx, "SELECT sql FROM sqlite_schema WHERE type='table' AND name='broker_state'").Scan(&current); err != nil {
		return err
	}

	if current == expected["broker_state"] {
		return nil
	}
	return rebuildTable(ctx, conn, expected, "broker_state",
		"id, queue_mode, paused_at_ns, next_queue_seq, last_event_seq, event_floor_seq, machine_id",
		"id, queue_mode, paused_at_ns, next_queue_seq, last_event_seq, event_floor_seq, "+newMachineID)
}

// migrateWorkloadAnalytics adds the history-deletion watermark (set to the
// migration time when earlier deletions happened, since their finish times
// are not recoverable), the job start index and the empty host sample table. A
// broker_state already rebuilt to the current definition earlier in this
// migration is left unchanged.
func migrateWorkloadAnalytics(ctx context.Context, conn *sql.Conn, expected map[string]string) error {
	var current string
	if err := conn.QueryRowContext(ctx, "SELECT sql FROM sqlite_schema WHERE type='table' AND name='broker_state'").Scan(&current); err != nil {
		return err
	}
	if current != expected["broker_state"] {
		columns := "id, queue_mode, paused_at_ns, next_queue_seq, last_event_seq, event_floor_seq, maintenance_at_ns, mode_before_maintenance, machine_id"
		if err := rebuildTable(ctx, conn, expected, "broker_state", columns, columns); err != nil {
			return err
		}
	}
	for _, name := range []string{"jobs_started", "host_samples", "host_samples_at"} {
		definition, ok := expected[name]
		if !ok {
			return fmt.Errorf("schema has no %s", name)
		}
		if _, err := conn.ExecContext(ctx, definition); err != nil {
			return err
		}
	}
	// Earlier deletions recorded no finish times, so history is only known
	// complete from the migration onward.
	_, err := conn.ExecContext(ctx, `UPDATE broker_state SET history_deleted_through_ns = ?1
		WHERE history_deleted_through_ns IS NULL AND EXISTS (SELECT 1 FROM deleted_idempotency_keys)`,
		time.Now().UnixNano())
	return err
}

func migrateCapturedOutput(ctx context.Context, conn *sql.Conn, expected map[string]string) error {
	for _, name := range []string{"job_output", "job_output_frames"} {
		definition, ok := expected[name]
		if !ok {
			return fmt.Errorf("schema has no %s", name)
		}
		if _, err := conn.ExecContext(ctx, definition); err != nil {
			return err
		}
	}
	return nil
}
