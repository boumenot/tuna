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
const SchemaVersion = 1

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
var migrations []migration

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
