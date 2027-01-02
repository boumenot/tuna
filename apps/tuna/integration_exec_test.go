package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
)

var submittedJob = regexp.MustCompile(`submitted job ([0-9a-f-]{36})`)

func TestServiceAdmissionSettings(t *testing.T) {
	t.Setenv("TUNA_TEST_LOCK_DIR", filepath.Join(t.TempDir(), "singleton"))
	port := freePort(t)
	dir := filepath.Join(t.TempDir(), "state")
	for _, tt := range []struct {
		name      string
		args      []string
		capacity  uint32
		backfill  uint32
		loadLimit uint32
	}{
		{name: "explicit strict FIFO and CPU limit", args: []string{"--capacity", "4", "--backfill-limit", "0", "--load-limit", "160"}, capacity: 4, backfill: 0, loadLimit: 160},
		{name: "restarted with different settings", args: []string{"--capacity", "2", "--backfill-limit", "3"}, capacity: 2, backfill: 3, loadLimit: 100},
		{name: "default backfill", args: []string{"--capacity", "3"}, capacity: 3, backfill: 1, loadLimit: 100},
	} {
		t.Run(tt.name, func(t *testing.T) {
			broker := startService(t, port, dir, tt.args...)
			code, _, body := restCall(t, port, http.MethodGet, "/status", nil)
			if code != http.StatusOK {
				t.Fatalf("status = %d: %s", code, body)
			}
			var status struct {
				Capacity         uint32 `json:"capacity"`
				BackfillLimit    uint32 `json:"backfillLimit"`
				LoadLimitPercent uint32 `json:"loadLimitPercent"`
			}
			if err := json.Unmarshal([]byte(body), &status); err != nil {
				t.Fatal(err)
			}
			if status.Capacity != tt.capacity || status.BackfillLimit != tt.backfill || status.LoadLimitPercent != tt.loadLimit {
				t.Fatalf("status = %+v, want capacity %d, backfill %d, and load limit %d", status, tt.capacity, tt.backfill, tt.loadLimit)
			}
			broker.stop(t)
		})
	}
}

type runnerProcess struct {
	fencedTestProcess
	stderr *syncBuffer
	done   chan error
	exited bool
}

func startRunner(t *testing.T, args ...string) *runnerProcess {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 90*time.Second)
	t.Cleanup(cancel)
	p := &runnerProcess{stderr: &syncBuffer{}, done: make(chan error, 1)}
	p.cmd = tunaCommand(ctx, args...)
	if runtime.GOOS == "windows" {
		p.shutdown = func() error {
			match := submittedJob.FindStringSubmatch(p.stderr.String())
			if match == nil {
				return errors.New("cannot cancel test runner without its submitted job ID")
			}
			for i, arg := range args {
				if arg == "--port" && i+1 < len(args) {
					ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
					defer cancel()
					output, err := tunaCommand(ctx, "cancel", "--port", args[i+1], "--job", match[1], "--reason", "test cleanup").CombinedOutput()
					if err != nil {
						return fmt.Errorf("cancel test runner: %w: %s", err, output)
					}
					return nil
				}
			}
			return errors.New("test runner port is not set")
		}
	}
	p.cmd.Cancel = func() error { return p.signal(syscall.SIGTERM) }
	p.cmd.Stderr = p.stderr
	if err := p.cmd.Start(); err != nil {
		t.Fatal(err)
	}
	p.signalable = true
	go func() { p.done <- p.wait() }()
	t.Cleanup(func() { p.stop(t) })
	return p
}

func (p *runnerProcess) stop(t *testing.T) {
	t.Helper()
	if p.exited {
		return
	}
	if err := p.signal(syscall.SIGTERM); err != nil && !errors.Is(err, os.ErrProcessDone) {
		t.Errorf("stop runner: %v", err)
	}
	select {
	case <-p.done:
		p.exited = true
	case <-time.After(10 * time.Second):
		t.Errorf("runner did not stop; stderr=%s", p.stderr.String())
	}
}

func (p *runnerProcess) jobID(t *testing.T) string {
	t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	for time.Now().Before(deadline) {
		if m := submittedJob.FindStringSubmatch(p.stderr.String()); m != nil {
			return m[1]
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("runner did not submit; stderr=%s", p.stderr.String())
	return ""
}

func (p *runnerProcess) exitCode(t *testing.T) int {
	t.Helper()
	select {
	case err := <-p.done:
		p.exited = true
		var exit *exec.ExitError
		if errors.As(err, &exit) {
			return exit.ExitCode()
		}
		if err != nil {
			t.Fatal(err)
		}
		return 0
	case <-time.After(30 * time.Second):
		t.Fatalf("runner did not exit; stderr=%s", p.stderr.String())
		return -1
	}
}

func waitJobState(t *testing.T, port, id, state string) {
	t.Helper()
	want := regexp.MustCompile(`"state":\s*"` + state + `"`)
	deadline := time.Now().Add(20 * time.Second)
	var out, errOut string
	for time.Now().Before(deadline) {
		var code int
		code, out, errOut = tuna(t, "job", "--port", port, "--job", id, "--json")
		if code == 0 && want.MatchString(out) {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("job %s never reached %s: %q %q", id, state, out, errOut)
}

// TestExecutableRunnerWithControls drives #13's runner with #14's controls
// through one real broker process.
func TestExecutableRunnerWithControls(t *testing.T) {
	t.Setenv("TUNA_TEST_LOCK_DIR", filepath.Join(t.TempDir(), "singleton"))
	port := freePort(t)
	startService(t, port, filepath.Join(t.TempDir(), "state"))
	ps := fmt.Sprint(port)

	if code, out, errOut := tuna(t, "pause", "--port", ps); code != 0 {
		t.Fatalf("pause = %d %q %q", code, out, errOut)
	}
	marker := filepath.Join(t.TempDir(), "ran")
	if code, _, errOut := tuna(t, append([]string{"--port", ps, "--no-wait", "--"}, testWork("touch", marker)...)...); code != 75 {
		t.Fatalf("no-wait while paused = %d %q; want 75", code, errOut)
	}
	if _, err := os.Stat(marker); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("refused command ran: %v", err)
	}
	if code, out, errOut := tuna(t, "resume", "--port", ps); code != 0 {
		t.Fatalf("resume = %d %q %q", code, out, errOut)
	}

	a := startRunner(t, append([]string{"--port", ps, "--worklog", "13", "--"}, testWork("sleep")...)...)
	aID := a.jobID(t)
	waitJobState(t, ps, aID, "JOB_STATE_RUNNING")

	b := startRunner(t, append([]string{"--port", ps, "--retries", "2", "--"}, testWork("exit", "3")...)...)
	bID := b.jobID(t)
	waitJobState(t, ps, bID, "JOB_STATE_QUEUED")
	if code, out, errOut := tuna(t, "queue", "--port", ps, "--json"); code != 0 || !strings.Contains(out, bID) {
		t.Fatalf("queue = %d %q %q; want %s", code, out, errOut, bID)
	}
	if code, out, errOut := tuna(t, "force-start", "--port", ps, "--job", bID); code != 0 {
		t.Fatalf("force-start = %d %q %q", code, out, errOut)
	}
	if code := b.exitCode(t); code != 3 {
		t.Fatalf("force-started runner = %d; stderr=%s", code, b.stderr.String())
	}
	if n := len(submittedJob.FindAllString(b.stderr.String(), -1)); n != 1 {
		t.Fatalf("force-started job was retried: %d submissions; stderr=%s", n, b.stderr.String())
	}

	if status, _, body := restCall(t, port, http.MethodPost, "/jobs/"+aID+"/cancel", nil); status != 200 {
		t.Fatalf("REST cancel = %d %s", status, body)
	}
	if code := a.exitCode(t); code != 137 {
		t.Fatalf("cancelled runner = %d; stderr=%s", code, a.stderr.String())
	}
	waitJobState(t, ps, aID, "JOB_STATE_FINISHED")
	waitJobState(t, ps, bID, "JOB_STATE_FINISHED")
	if status, _, body := restCall(t, port, http.MethodGet, "/jobs/"+aID, nil); status != 200 || !strings.Contains(body, "JOB_STATE_FINISHED") {
		t.Fatalf("REST job = %d %s", status, body)
	}
}

func TestExecutablePriorityQueueDoesNotPreempt(t *testing.T) {
	t.Setenv("TUNA_TEST_LOCK_DIR", filepath.Join(t.TempDir(), "singleton"))
	port := freePort(t)
	startService(t, port, filepath.Join(t.TempDir(), "state"), "--capacity", "2")
	ps := fmt.Sprint(port)
	running := startRunner(t, append([]string{"--port", ps, "--"}, testWork("sleep")...)...)
	runningID := running.jobID(t)
	waitJobState(t, ps, runningID, "JOB_STATE_RUNNING")
	older := startRunner(t, append([]string{"--port", ps, "--"}, testWork("sleep")...)...)
	olderID := older.jobID(t)
	waitJobState(t, ps, olderID, "JOB_STATE_QUEUED")
	urgent := startRunner(t, append([]string{"--port", ps, "--priority", "-5", "--"}, testWork("sleep")...)...)
	urgentID := urgent.jobID(t)
	waitJobState(t, ps, urgentID, "JOB_STATE_QUEUED")
	waitJobState(t, ps, runningID, "JOB_STATE_RUNNING")

	code, out, errOut := tuna(t, "queue", "--port", ps, "--json")
	var queue pb.Queue
	if code != 0 || protojson.Unmarshal([]byte(out), &queue) != nil || len(queue.Jobs) != 2 ||
		queue.Jobs[0].JobId != urgentID || queue.Jobs[0].Priority != -5 ||
		queue.Jobs[1].JobId != olderID || queue.Jobs[1].Priority != 1337 {
		t.Fatalf("priority queue = %d %q %q", code, out, errOut)
	}
	code, out, errOut = tuna(t, "queue", "--port", ps)
	if code != 0 || !strings.Contains(out, "priority=-5") ||
		strings.Index(out, urgentID) >= strings.Index(out, olderID) {
		t.Fatalf("human queue = %d %q %q", code, out, errOut)
	}
	if code, out, errOut = tuna(t, "cancel", "--port", ps, "--job", runningID); code != 0 {
		t.Fatalf("cancel running = %d %q %q", code, out, errOut)
	}
	waitJobState(t, ps, urgentID, "JOB_STATE_RUNNING")
	waitJobState(t, ps, olderID, "JOB_STATE_QUEUED")
	for _, id := range []string{olderID, urgentID} {
		if code, out, errOut = tuna(t, "cancel", "--port", ps, "--job", id); code != 0 {
			t.Fatalf("cancel %s = %d %q %q", id, code, out, errOut)
		}
	}
	for _, tt := range []struct {
		process *runnerProcess
		want    int
	}{{running, 137}, {older, 130}, {urgent, 137}} {
		if code := tt.process.exitCode(t); code != tt.want {
			t.Fatalf("cancelled runner exit = %d, want %d; stderr=%s", code, tt.want, tt.process.stderr.String())
		}
	}
}

func TestBrokerRestartPreservesLiveRunnerAndReservation(t *testing.T) {
	t.Setenv("TUNA_TEST_LOCK_DIR", filepath.Join(t.TempDir(), "singleton"))
	port, dir := freePort(t), filepath.Join(t.TempDir(), "state")
	service := startService(t, port, dir)
	ps := fmt.Sprint(port)
	marker := filepath.Join(t.TempDir(), "launches")
	r := startRunner(t, append([]string{"--port", ps, "--"}, testWork("mark-sleep", marker)...)...)
	id := r.jobID(t)
	waitJobState(t, ps, id, "JOB_STATE_RUNNING")

	readJob := func() *pb.Job {
		t.Helper()
		status, _, body := restCall(t, port, http.MethodGet, "/jobs/"+id, nil)
		if status != 200 {
			t.Fatalf("read job = %d %s", status, body)
		}
		var job pb.Job
		if err := protojson.Unmarshal([]byte(body), &job); err != nil {
			t.Fatal(err)
		}
		return &job
	}
	before := readJob()
	if before.Process == nil || before.Grant == nil {
		t.Fatalf("live job has no process or grant: %v", before)
	}
	service.stop(t)
	startService(t, port, dir)
	t.Cleanup(func() { r.stop(t) })
	after := readJob()
	if !proto.Equal(after.Process, before.Process) || !proto.Equal(after.Grant.Runner, before.Grant.Runner) {
		t.Fatalf("restart changed live identities: before=%v after=%v", before, after)
	}
	status, _, body := restCall(t, port, http.MethodGet, "/status", nil)
	var brokerStatus pb.BrokerStatus
	if status != 200 {
		t.Fatalf("status after restart = %d %s", status, body)
	}
	if err := protojson.Unmarshal([]byte(body), &brokerStatus); err != nil {
		t.Fatal(err)
	}
	if brokerStatus.Occupied != 2 || brokerStatus.UnreconciledReservations != 1 {
		t.Fatalf("recovered accounting = %v", &brokerStatus)
	}
	if status, _, body = restCall(t, port, http.MethodPost, "/jobs/"+id+"/cancel", nil); status != 200 {
		t.Fatalf("cancel after restart = %d %s", status, body)
	}
	if code := r.exitCode(t); code != 137 {
		t.Fatalf("cancelled runner = %d; stderr=%s", code, r.stderr.String())
	}
	waitJobState(t, ps, id, "JOB_STATE_FINISHED")
	if contents, err := os.ReadFile(marker); err != nil || string(contents) != "x" {
		t.Fatalf("restart launched command more than once: %q, %v", contents, err)
	}
}

// TestMaintenanceSwapKeepsQueuedRunner drives #89's pause-and-swap upgrade
// against real broker and runner processes: maintenance blocks forced
// admission, becomes quiescent when the running job ends, survives a broker
// restart, and a queued runner reconnects and runs after maintenance ends.
func TestMaintenanceSwapKeepsQueuedRunner(t *testing.T) {
	t.Setenv("TUNA_TEST_LOCK_DIR", filepath.Join(t.TempDir(), "singleton"))
	port, dir := freePort(t), filepath.Join(t.TempDir(), "state")
	service := startService(t, port, dir, "--capacity", "2")
	ps := fmt.Sprint(port)
	running := startRunner(t, append([]string{"--port", ps, "--"}, testWork("sleep")...)...)
	runningID := running.jobID(t)
	waitJobState(t, ps, runningID, "JOB_STATE_RUNNING")
	queued := startRunner(t, append([]string{"--port", ps, "--"}, testWork("sleep")...)...)
	queuedID := queued.jobID(t)
	waitJobState(t, ps, queuedID, "JOB_STATE_QUEUED")

	status := func() *pb.BrokerStatus {
		t.Helper()
		code, out, errOut := tuna(t, "maintenance", "status", "--port", ps, "--json")
		var s pb.BrokerStatus
		if code != 0 || protojson.Unmarshal([]byte(out), &s) != nil {
			t.Fatalf("maintenance status = %d %q %q", code, out, errOut)
		}
		return &s
	}
	if code, out, errOut := tuna(t, "maintenance", "begin", "--port", ps); code != 0 {
		t.Fatalf("maintenance begin = %d %q %q", code, out, errOut)
	}
	if s := status(); s.QueueMode != pb.QueueMode_QUEUE_MODE_MAINTENANCE || s.MaintenanceQuiescent {
		t.Fatalf("maintenance with a running job = %v", s)
	}
	if code, out, errOut := tuna(t, "force-start", "--port", ps, "--job", queuedID); code == 0 ||
		!strings.Contains(errOut, "maintenance") {
		t.Fatalf("force-start in maintenance = %d %q %q", code, out, errOut)
	}
	if code, out, errOut := tuna(t, "resume", "--port", ps); code == 0 {
		t.Fatalf("resume in maintenance = %d %q %q", code, out, errOut)
	}
	if code, out, errOut := tuna(t, "cancel", "--port", ps, "--job", runningID); code != 0 {
		t.Fatalf("cancel running = %d %q %q", code, out, errOut)
	}
	if code := running.exitCode(t); code != 137 {
		t.Fatalf("cancelled runner = %d; stderr=%s", code, running.stderr.String())
	}
	if code, out, errOut := tuna(t, "maintenance", "begin", "--wait", "--timeout", "20s", "--port", ps); code != 0 {
		t.Fatalf("maintenance begin --wait = %d %q %q", code, out, errOut)
	}
	if s := status(); !s.MaintenanceQuiescent {
		t.Fatalf("maintenance never became quiescent: %v", s)
	}

	service.stop(t)
	startService(t, port, dir, "--capacity", "2")
	if s := status(); s.QueueMode != pb.QueueMode_QUEUE_MODE_MAINTENANCE || !s.MaintenanceQuiescent {
		t.Fatalf("maintenance after restart = %v", s)
	}
	waitJobState(t, ps, queuedID, "JOB_STATE_QUEUED")
	if code, out, errOut := tuna(t, "maintenance", "end", "--port", ps); code != 0 {
		t.Fatalf("maintenance end = %d %q %q", code, out, errOut)
	}
	waitJobState(t, ps, queuedID, "JOB_STATE_RUNNING")
	if s := status(); s.QueueMode != pb.QueueMode_QUEUE_MODE_ENABLED {
		t.Fatalf("maintenance end did not restore the enabled queue: %v", s)
	}
	if code, out, errOut := tuna(t, "cancel", "--port", ps, "--job", queuedID); code != 0 {
		t.Fatalf("cancel resumed job = %d %q %q", code, out, errOut)
	}
	if code := queued.exitCode(t); code != 137 {
		t.Fatalf("resumed runner = %d; stderr=%s", code, queued.stderr.String())
	}
	if !strings.Contains(queued.stderr.String(), "maintenance") {
		t.Fatalf("queued runner did not report maintenance; stderr=%s", queued.stderr.String())
	}
}

func TestMaintenanceDrainDeadlineRestoresAdmission(t *testing.T) {
	t.Setenv("TUNA_TEST_LOCK_DIR", filepath.Join(t.TempDir(), "singleton"))
	port, dir := freePort(t), filepath.Join(t.TempDir(), "state")
	startService(t, port, dir, "--capacity", "2")
	ps := fmt.Sprint(port)
	status := func(t *testing.T) *pb.BrokerStatus {
		t.Helper()
		code, out, errOut := tuna(t, "maintenance", "status", "--port", ps, "--json")
		var s pb.BrokerStatus
		if code != 0 || protojson.Unmarshal([]byte(out), &s) != nil {
			t.Fatalf("maintenance status = %d %q %q", code, out, errOut)
		}
		return &s
	}
	running := startRunner(t, append([]string{"--port", ps, "--"}, testWork("sleep")...)...)
	runningID := running.jobID(t)
	waitJobState(t, ps, runningID, "JOB_STATE_RUNNING")

	if code, out, errOut := tuna(t, "maintenance", "begin", "--port", ps); code != 0 {
		t.Fatalf("maintenance begin = %d %q %q", code, out, errOut)
	}
	late := startRunner(t, append([]string{"--port", ps, "--worklog", "boumenot/grobid-rs#31", "--"}, testWork("sleep")...)...)
	lateID := late.jobID(t)

	if !t.Run("runner submitted during an unbounded drain stays queued and hears the notice", func(t *testing.T) {
		waitJobState(t, ps, lateID, "JOB_STATE_QUEUED")
		noticed := time.Now().Add(20 * time.Second)
		for !strings.Contains(late.stderr.String(), "broker is in maintenance; job "+lateID+" stays queued") {
			if time.Now().After(noticed) {
				t.Fatalf("late runner never heard the maintenance notice; stderr=%s", late.stderr.String())
			}
			time.Sleep(20 * time.Millisecond)
		}
		if s := status(t); s.MaintenanceDrainDeadline != nil || !slices.Equal(s.MaintenanceBlockingJobIds, []string{runningID}) {
			t.Fatalf("unbounded drain status = %v", s)
		}
		if code, out, errOut := tuna(t, "maintenance", "end", "--port", ps); code != 0 {
			t.Fatalf("maintenance end = %d %q %q", code, out, errOut)
		}
	}) {
		return
	}
	if !t.Run("waiting retry keeps an explicit deadline and reports the restore naming the holder", func(t *testing.T) {
		if code, out, errOut := tuna(t, "maintenance", "begin", "--deadline", "3s", "--port", ps); code != 0 {
			t.Fatalf("maintenance begin --deadline 3s = %d %q %q", code, out, errOut)
		}
		if s := status(t); s.MaintenanceDrainDeadline == nil || !slices.Equal(s.MaintenanceBlockingJobIds, []string{runningID}) {
			t.Fatalf("bounded drain status = %v", s)
		}
		code, out, errOut := tuna(t, "maintenance", "begin", "--wait", "--port", ps)
		if code != 75 || !strings.Contains(errOut, runningID) || !strings.Contains(errOut, "Nothing was changed") {
			t.Fatalf("maintenance begin --wait after the deadline = %d %q %q", code, out, errOut)
		}
		if s := status(t); s.QueueMode != pb.QueueMode_QUEUE_MODE_ENABLED || s.MaintenanceDrainDeadline != nil || len(s.MaintenanceBlockingJobIds) != 0 {
			t.Fatalf("status after the drain deadline = %v", s)
		}
	}) {
		return
	}
	if !t.Run("queued runner starts once the holder ends", func(t *testing.T) {
		if code, out, errOut := tuna(t, "cancel", "--port", ps, "--job", runningID); code != 0 {
			t.Fatalf("cancel running = %d %q %q", code, out, errOut)
		}
		if code := running.exitCode(t); code != 137 {
			t.Fatalf("running runner = %d; stderr=%s", code, running.stderr.String())
		}
		waitJobState(t, ps, lateID, "JOB_STATE_RUNNING")
	}) {
		return
	}
	t.Run("status names the bounded drain's holder until it is released", func(t *testing.T) {
		if code, out, errOut := tuna(t, "maintenance", "begin", "--deadline", "10m", "--port", ps); code != 0 {
			t.Fatalf("maintenance begin --deadline 10m = %d %q %q", code, out, errOut)
		}
		waitStatusLine(t, ps, regexp.MustCompile(`(?m)^Maintenance: draining, waiting on 1 job \(grobid-rs#31, [0-9]+[smh][^)]*\); gives up at ([A-Z][a-z]{2} [0-9]{1,2} )?[0-9]{2}:[0-9]{2}$`))
		if code, out, errOut := tuna(t, "cancel", "--port", ps, "--job", lateID); code != 0 {
			t.Fatalf("cancel late job = %d %q %q", code, out, errOut)
		}
		if code := late.exitCode(t); code != 137 {
			t.Fatalf("late runner = %d; stderr=%s", code, late.stderr.String())
		}
		waitStatusLine(t, ps, regexp.MustCompile(`(?m)^Maintenance: drained, ready to upgrade$`))
	})
}

func waitStatusLine(t *testing.T, port string, want *regexp.Regexp) {
	t.Helper()
	deadline := time.Now().Add(20 * time.Second)
	var code int
	var out, errOut string
	for time.Now().Before(deadline) {
		if code, out, errOut = tuna(t, "status", "--port", port); code == 0 && want.MatchString(out) {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("tuna status never matched %s: %d %q %q", want, code, out, errOut)
}
