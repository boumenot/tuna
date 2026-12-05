package storage

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"
)

// BackupsKept is how many pre-migration backups are retained.
const BackupsKept = 3

const backupInfix = ".backup-v"

// backupBeforeMigration copies an existing database at schema version from
// to <path>.backup-v<from>-to-v<SchemaVersion>-<UTC time> before it is
// migrated. The broker's singleton lock serializes it with every other
// writer. It is taken once per upgrade: a backup from the same version pair
// is reused only while it still matches the database, as after a failed,
// rolled-back migration attempt. A database restored from that backup and
// used since then gets a fresh backup. Any failure refuses the migration.
func backupBeforeMigration(ctx context.Context, conn *sql.Conn, path string, from int, now time.Time) (string, error) {
	directory, base := filepath.Dir(path), filepath.Base(path)
	prefix := fmt.Sprintf("%s%s%d-to-v%d-", base, backupInfix, from, SchemaVersion)
	entries, err := os.ReadDir(directory)
	if err != nil {
		return "", fmt.Errorf("list backups: %w", err)
	}
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, base+backupInfix) && strings.HasSuffix(name, ".tmp") {
			if err := os.Remove(filepath.Join(directory, name)); err != nil && !errors.Is(err, os.ErrNotExist) {
				return "", fmt.Errorf("remove incomplete backup: %w", err)
			}
			continue
		}
		if strings.HasPrefix(name, prefix) && !strings.HasSuffix(name, ".tmp") {
			candidate := filepath.Join(directory, name)
			if sameState(ctx, conn, candidate) {
				return candidate, nil
			}
		}
	}
	var pages, pageSize int64
	if err := conn.QueryRowContext(ctx, "SELECT page_count, page_size FROM pragma_page_count, pragma_page_size").Scan(&pages, &pageSize); err != nil {
		return "", fmt.Errorf("measure database: %w", err)
	}
	// The copy needs at most the database's size; the migration that
	// follows may need about as much again.
	needed := uint64(2 * pages * pageSize)
	free, err := freeBytes(directory)
	if err != nil {
		return "", fmt.Errorf("check free space: %w", err)
	}
	if free < needed {
		return "", fmt.Errorf("insufficient free space for a pre-migration backup: %d bytes free, %d needed", free, needed)
	}
	final := filepath.Join(directory, prefix+now.UTC().Format("20060102T150405Z"))
	temporary := final + ".tmp"
	// VACUUM INTO accepts an existing empty file, which keeps owner-only
	// permissions from creation.
	file, err := os.OpenFile(temporary, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return "", fmt.Errorf("create backup: %w", err)
	}
	if err := file.Close(); err != nil {
		return "", errors.Join(fmt.Errorf("create backup: %w", err), os.Remove(temporary))
	}
	if err := writeBackup(ctx, conn, temporary); err != nil {
		return "", errors.Join(fmt.Errorf("write backup: %w", err), os.Remove(temporary))
	}
	if err := os.Rename(temporary, final); err != nil {
		return "", errors.Join(fmt.Errorf("publish backup: %w", err), os.Remove(temporary))
	}
	if err := syncDirectory(directory); err != nil {
		return "", fmt.Errorf("publish backup: %w", err)
	}
	pruneBackups(directory, base)
	return final, nil
}

// sameState reports whether backup records the same broker state as the
// database: every committed change advances the event or queue sequence.
// Any doubt means no.
func sameState(ctx context.Context, conn *sql.Conn, backup string) bool {
	if _, err := conn.ExecContext(ctx, "ATTACH DATABASE ? AS backup", backup); err != nil {
		return false
	}
	defer conn.ExecContext(context.WithoutCancel(ctx), "DETACH DATABASE backup")
	var same bool
	err := conn.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM main.broker_state m, backup.broker_state b
		WHERE m.id = 1 AND b.id = 1 AND m.last_event_seq = b.last_event_seq AND m.next_queue_seq = b.next_queue_seq)`).Scan(&same)
	return err == nil && same
}

func writeBackup(ctx context.Context, conn *sql.Conn, temporary string) error {
	if _, err := conn.ExecContext(ctx, "VACUUM INTO ?", temporary); err != nil {
		return err
	}
	file, err := os.OpenFile(temporary, os.O_RDWR, 0)
	if err != nil {
		return err
	}
	return errors.Join(file.Sync(), file.Close())
}

func syncDirectory(directory string) error {
	if runtime.GOOS == "windows" {
		// Windows cannot open a directory for flushing; renames are journaled.
		return nil
	}
	file, err := os.Open(directory)
	if err != nil {
		return err
	}
	return errors.Join(file.Sync(), file.Close())
}

// pruneBackups keeps the newest BackupsKept backups, ordered by their UTC
// timestamp suffix. Removing an old backup is best effort.
func pruneBackups(directory, base string) {
	entries, err := os.ReadDir(directory)
	if err != nil {
		return
	}
	var names []string
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, base+backupInfix) && !strings.HasSuffix(name, ".tmp") {
			names = append(names, name)
		}
	}
	stamp := func(name string) string { return name[strings.LastIndex(name, "-")+1:] }
	slices.SortFunc(names, func(a, b string) int { return strings.Compare(stamp(b), stamp(a)) })
	for _, name := range names[min(len(names), BackupsKept):] {
		_ = os.Remove(filepath.Join(directory, name))
	}
}
