package storage

import (
	"context"
	"database/sql"
	_ "embed"
	"path/filepath"
	"testing"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

//go:embed testdata/schema_v1.sql
var schemaV1 string

//go:embed testdata/schema_v2.sql
var schemaV2 string

//go:embed testdata/schema_v3.sql
var schemaV3 string

//go:embed testdata/schema_v4.sql
var schemaV4 string

//go:embed testdata/schema_v5.sql
var schemaV5 string

//go:embed testdata/schema_v6.sql
var schemaV6 string

//go:embed testdata/schema_v7.sql
var schemaV7 string

//go:embed testdata/schema_v8.sql
var schemaV8 string

//go:embed testdata/schema_v9.sql
var schemaV9 string

// v1Database creates a database exactly as the version-1 broker did and
// applies setup to it.
func v1Database(t *testing.T, setup string) string {
	t.Helper()
	return oldDatabase(t, schemaV1, setup)
}

// oldDatabase creates a database from an earlier schema.sql and applies
// setup to it.
func oldDatabase(t *testing.T, schema, setup string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "state.db")
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec(schema); err != nil {
		t.Fatal(err)
	}
	if setup != "" {
		if _, err := db.Exec(setup); err != nil {
			t.Fatal(err)
		}
	}
	return path
}

func TestMigrateV1PreservesQueueMode(t *testing.T) {
	for _, c := range []struct {
		name   string
		setup  string
		mode   pb.QueueMode
		paused any
	}{
		{name: "paused", setup: "UPDATE broker_state SET paused=1, paused_at_ns=123, next_queue_seq=7, last_event_seq=5, event_floor_seq=5",
			mode: pb.QueueMode_QUEUE_MODE_PAUSED, paused: int64(123)},
		{name: "enabled", setup: "UPDATE broker_state SET next_queue_seq=7, last_event_seq=5, event_floor_seq=5",
			mode: pb.QueueMode_QUEUE_MODE_ENABLED},
	} {
		t.Run(c.name, func(t *testing.T) {
			path := v1Database(t, c.setup)
			for range 2 { // the second open finds a current database
				store, err := Open(context.Background(), path)
				if err != nil {
					t.Fatal(err)
				}
				err = store.View(context.Background(), func(r *Reader) error {
					s, err := r.Status()
					if err != nil {
						return err
					}
					var pausedAt any
					var next, last, version, migrations int64
					if err := r.scan("SELECT paused_at_ns, next_queue_seq, last_event_seq FROM broker_state", nil, &pausedAt, &next, &last); err != nil {
						return err
					}
					if err := r.scan("PRAGMA user_version", nil, &version); err != nil {
						return err
					}
					if err := r.scan("SELECT count(*) FROM schema_migrations", nil, &migrations); err != nil {
						return err
					}
					if s.QueueMode != c.mode || s.Paused != (c.mode == pb.QueueMode_QUEUE_MODE_PAUSED) || pausedAt != c.paused ||
						next != 7 || last != 5 || version != SchemaVersion || migrations != SchemaVersion {
						t.Fatalf("migrated mode=%v paused_at=%v next=%d last=%d version=%d migrations=%d",
							s.QueueMode, pausedAt, next, last, version, migrations)
					}
					return nil
				})
				if err != nil {
					t.Fatal(err)
				}
				if err := store.Close(); err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}

func TestMigrateRejectsDriftedV1Unchanged(t *testing.T) {
	path := v1Database(t, "UPDATE broker_state SET paused=1, paused_at_ns=9; DROP TRIGGER deleted_keys_no_delete")
	if store, err := Open(context.Background(), path); err == nil {
		store.Close()
		t.Fatal("migrated a drifted database")
	}
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	var version, paused, migrations int64
	if err := db.QueryRow("PRAGMA user_version").Scan(&version); err != nil {
		t.Fatal(err)
	}
	if err := db.QueryRow("SELECT paused FROM broker_state").Scan(&paused); err != nil {
		t.Fatal(err)
	}
	if err := db.QueryRow("SELECT count(*) FROM schema_migrations").Scan(&migrations); err != nil {
		t.Fatal(err)
	}
	if version != 1 || paused != 1 || migrations != 1 {
		t.Fatalf("drifted database changed: version=%d paused=%d migrations=%d", version, paused, migrations)
	}
}

func TestMigrateV2AddsClientOSVersion(t *testing.T) {
	path := oldDatabase(t, schemaV2, "UPDATE broker_state SET next_queue_seq=7")
	store, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}

	defer store.Close()
	err = store.View(context.Background(), func(r *Reader) error {
		var version, migrations, next, columns int64
		if err := r.scan("PRAGMA user_version", nil, &version); err != nil {
			return err
		}
		if err := r.scan("SELECT count(*) FROM schema_migrations", nil, &migrations); err != nil {
			return err
		}
		if err := r.scan("SELECT next_queue_seq FROM broker_state", nil, &next); err != nil {
			return err
		}
		if err := r.scan("SELECT count(*) FROM pragma_table_info('jobs') WHERE name = 'client_os_version'", nil, &columns); err != nil {
			return err
		}
		if version != SchemaVersion || migrations != SchemaVersion || next != 7 || columns != 1 {
			t.Fatalf("migrated version=%d migrations=%d next=%d columns=%d", version, migrations, next, columns)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestMigrateV3PreservesQueuedJobs(t *testing.T) {
	const first = "11111111-1111-4111-8111-111111111111"
	const second = "22222222-2222-4222-8222-222222222222"
	path := oldDatabase(t, schemaV3, `
		INSERT INTO service_runs(id,service_version,pid,started_at_ns) VALUES(1,'old',1,1);
		INSERT INTO jobs(id,idempotency_key,request_sha256,command,weight,state,queued_at_ns,service_version)
		VALUES('`+first+`','`+first+`',zeroblob(32),'first',1,'queued',1,'old'),
		      ('`+second+`','`+second+`',zeroblob(32),'second',1,'queued',2,'old');
		INSERT INTO queue_entries(job_id,queue_seq,runner_incarnation_id,runner_pid,runner_start_time_ns,grace_started_at_ns,grace_service_run_id)
		VALUES('`+first+`',1,'`+first+`',1,1,1,1),('`+second+`',2,'`+second+`',1,1,1,1);`)
	store, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	err = store.View(context.Background(), func(r *Reader) error {
		queue, err := r.Queue()
		if err != nil {
			return err
		}
		if len(queue.Jobs) != 2 || queue.Jobs[0].JobId != first || queue.Jobs[1].JobId != second ||
			queue.Jobs[0].Priority != 1337 || queue.Jobs[1].Priority != 1337 {
			t.Fatalf("migrated queue: %v", queue)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestMigrateV5AddsEmptyContainment(t *testing.T) {
	path := oldDatabase(t, schemaV5, "")
	store, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	store, err = Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
}

func TestMigrateV7PreservesUnknownBootIdentities(t *testing.T) {
	const queued = "11111111-1111-4111-8111-111111111111"
	const running = "22222222-2222-4222-8222-222222222222"
	path := oldDatabase(t, schemaV7, `
		INSERT INTO service_runs(id,service_version,pid,started_at_ns) VALUES(1,'old',1,1);
		INSERT INTO jobs(id,idempotency_key,request_sha256,command,weight,state,queued_at_ns,service_version)
		VALUES('`+queued+`','`+queued+`',zeroblob(32),'queued',1,'queued',1,'old');
		INSERT INTO jobs(id,idempotency_key,request_sha256,command,weight,state,queued_at_ns,admitted_at_ns,started_at_ns,service_version)
		VALUES('`+running+`','`+running+`',zeroblob(32),'running',1,'running',1,2,103,'old');
		INSERT INTO queue_entries(job_id,queue_seq,runner_incarnation_id,runner_pid,runner_start_time_ns,grace_service_run_id)
		VALUES('`+queued+`',1,'`+queued+`',11,101,1);
		INSERT INTO reservations(job_id,grant_id,weight,granted_at_ns,service_run_id,runner_incarnation_id,runner_pid,runner_start_time_ns)
		VALUES('`+running+`','`+running+`',1,2,1,'`+running+`',12,102);
		INSERT INTO job_processes(job_id,pid,start_time_ns,role,first_seen_at_ns)
		VALUES('`+running+`',13,103,'command',3);`)
	for range 2 {
		store, err := Open(context.Background(), path)
		if err != nil {
			t.Fatal(err)
		}
		err = store.View(context.Background(), func(r *Reader) error {
			for _, c := range []struct {
				query string
				pid   int64
				start int64
			}{
				{"SELECT runner_pid, runner_start_time_ns, runner_boot_id FROM queue_entries", 11, 101},
				{"SELECT runner_pid, runner_start_time_ns, runner_boot_id FROM reservations", 12, 102},
				{"SELECT pid, start_time_ns, boot_id FROM job_processes", 13, 103},
			} {
				var pid, start int64
				var boot string
				if err := r.scan(c.query, nil, &pid, &start, &boot); err != nil {
					return err
				}
				if pid != c.pid || start != c.start || boot != "" {
					t.Errorf("migrated identity: pid=%d start=%d boot=%q", pid, start, boot)
				}
			}
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
		if err := store.Close(); err != nil {
			t.Fatal(err)
		}
	}
}

func TestMigrateV8AddsWorkloadAnalytics(t *testing.T) {
	path := oldDatabase(t, schemaV8, `
		UPDATE broker_state SET queue_mode='paused', paused_at_ns=5, next_queue_seq=7,
			machine_id='33333333-3333-4333-8333-333333333333';`)
	for range 2 {
		store, err := Open(context.Background(), path)
		if err != nil {
			t.Fatal(err)
		}
		err = store.View(context.Background(), func(r *Reader) error {
			var mode, machine string
			var paused, next, last, floor int64
			var watermark sql.NullInt64
			if err := r.scan(`SELECT queue_mode, paused_at_ns, next_queue_seq, last_event_seq, event_floor_seq,
				machine_id, history_deleted_through_ns FROM broker_state`, nil,
				&mode, &paused, &next, &last, &floor, &machine, &watermark); err != nil {
				return err
			}
			if mode != "paused" || paused != 5 || next != 7 || last != 0 || floor != 0 ||
				machine != "33333333-3333-4333-8333-333333333333" || watermark.Valid {
				t.Errorf("migrated broker_state: %s %d %d %d %d %s %v", mode, paused, next, last, floor, machine, watermark)
			}
			var samples int64
			return r.scan("SELECT count(*) FROM host_samples", nil, &samples)
		})
		if err != nil {
			t.Fatal(err)
		}
		if err := store.Close(); err != nil {
			t.Fatal(err)
		}
	}
}

func TestMigrateV9AddsCapturedOutput(t *testing.T) {
	path := oldDatabase(t, schemaV9, "UPDATE broker_state SET next_queue_seq=7")
	for range 2 {
		store, err := Open(context.Background(), path)
		if err != nil {
			t.Fatal(err)
		}
		err = store.View(context.Background(), func(r *Reader) error {
			var next, outputs, frames int64
			if err := r.scan("SELECT next_queue_seq FROM broker_state", nil, &next); err != nil {
				return err
			}
			if next != 7 {
				t.Errorf("next_queue_seq = %d", next)
			}
			return r.scan("SELECT (SELECT count(*) FROM job_output), (SELECT count(*) FROM job_output_frames)", nil, &outputs, &frames)
		})
		if err != nil {
			t.Fatal(err)
		}
		if err := store.Close(); err != nil {
			t.Fatal(err)
		}
	}
}

func TestMigrateV4PreservesFinishedJobs(t *testing.T) {
	const id = "11111111-1111-4111-8111-111111111111"
	path := oldDatabase(t, schemaV4, `
		INSERT INTO jobs(id,idempotency_key,request_sha256,command,weight,state,queued_at_ns,finished_at_ns,outcome_kind,service_version)
		VALUES('`+id+`','`+id+`',zeroblob(32),'finished',1,'finished',1,2,'cancelled_before_start','old');`)
	store, err := Open(context.Background(), path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	err = store.View(context.Background(), func(r *Reader) error {
		page, err := r.ListJobs(&pb.ListJobsRequest{
			States: []pb.JobState{pb.JobState_JOB_STATE_FINISHED}, OrderByFinishedAt: true,
		})
		if err != nil {
			return err
		}
		if len(page.Jobs) != 1 || page.Jobs[0].JobId != id {
			t.Fatalf("migrated history: %v", page.Jobs)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}
