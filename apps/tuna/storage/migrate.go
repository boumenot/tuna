package storage

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"time"

	"github.com/boumenot/tuna/apps/tuna/weights"
)

// SchemaVersion is the version schema.sql creates and every opened database
// is migrated to.
const SchemaVersion = 3

// A migration upgrades a database from version-1 to version inside the
// caller's transaction. expected holds the current schema's object
// definitions, so rebuilt objects match schema.sql exactly.
type migration struct {
	version     int
	description string
	apply       func(ctx context.Context, conn *sql.Conn, expected map[string]string) error
}

// migrations must list every released version after 1 in order; schema.sql
// records the same versions and descriptions for a new database.
var migrations = []migration{
	{version: 2, description: "automatic job weights", apply: migrateAutomaticWeights},
	{version: 3, description: "bounded maintenance drain", apply: migrateMaintenanceDrainDeadline},
}

func migrateMaintenanceDrainDeadline(ctx context.Context, conn *sql.Conn, _ map[string]string) error {
	_, err := conn.ExecContext(ctx, "ALTER TABLE broker_state ADD COLUMN maintenance_drain_deadline_ns INTEGER CHECK (maintenance_drain_deadline_ns IS NULL OR queue_mode = 'maintenance')")
	return err
}

// migrateAutomaticWeights adds #205's columns and tables and backfills every
// existing job's match key. Existing summaries keep no total CPU source, so
// legacy runs never become weight observations.
func migrateAutomaticWeights(ctx context.Context, conn *sql.Conn, expected map[string]string) error {
	for _, statement := range []string{
		"ALTER TABLE jobs ADD COLUMN match_key TEXT CHECK (match_key IS NULL OR length(match_key) > 0)",
		"ALTER TABLE jobs ADD COLUMN weight_mode TEXT NOT NULL DEFAULT 'explicit' CHECK (weight_mode IN ('explicit', 'auto'))",
		"ALTER TABLE job_resource_summaries ADD COLUMN total_cpu_time_ms INTEGER CHECK (total_cpu_time_ms >= 0)",
		"ALTER TABLE job_resource_summaries ADD COLUMN total_cpu_source TEXT CHECK (total_cpu_source IN ('root_wait', 'job_object'))",
		expected["jobs_match_key"],
		expected["job_weight_decisions"],
		expected["weight_observations"],
		expected["weight_observations_key"],
		expected["weight_estimates"],
	} {
		if statement == "" {
			return errors.New("current schema is missing an automatic-weight object")
		}
		if _, err := conn.ExecContext(ctx, statement); err != nil {
			return err
		}
	}
	rows, err := conn.QueryContext(ctx, "SELECT id, repository, worklog, command FROM jobs")
	if err != nil {
		return err
	}
	keys := make(map[string]string)
	for rows.Next() {
		var id, command string
		var repository, worklog *string
		if err := rows.Scan(&id, &repository, &worklog, &command); err != nil {
			return errors.Join(err, rows.Close())
		}
		keys[id] = weights.MatchKey(repository, worklog, command)
	}
	if err := errors.Join(rows.Err(), rows.Close()); err != nil {
		return err
	}
	for id, key := range keys {
		if _, err := conn.ExecContext(ctx, "UPDATE jobs SET match_key=? WHERE id=?", key, id); err != nil {
			return err
		}
	}
	return nil
}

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
