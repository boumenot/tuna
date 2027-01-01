package broker

import (
	"context"
	"database/sql"
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/scheduler"
	"github.com/boumenot/tuna/apps/tuna/storage"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/timestamppb"
)

func TestControlReadinessPauseAndSnapshot(t *testing.T) {
	ctx := context.Background()
	store, err := storage.Open(ctx, filepath.Join(t.TempDir(), "broker.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	hub := NewHub()
	s, _, err := scheduler.Start(ctx, store, scheduler.Options{
		Config: scheduler.DefaultConfig(2), ServiceVersion: "test", PID: 123,
		Sampler: testSampler{}, Publish: hub.Publish,
	})
	if err != nil {
		t.Fatal(err)
	}
	c, err := NewControl(s, store, Options{ServiceVersion: "test", Hub: hub})
	if err != nil {
		t.Fatal(err)
	}
	h, err := c.GetHealth(ctx, &pb.GetHealthRequest{})
	if err != nil || h.Ready || !h.Live {
		t.Fatalf("health = %v, %v", h, err)
	}
	if _, err := s.MarkReady(ctx); err != nil {
		t.Fatal(err)
	}
	st, err := c.PauseQueue(ctx, &pb.PauseQueueRequest{})
	if err != nil || st.QueueMode != pb.QueueMode_QUEUE_MODE_PAUSED {
		t.Fatalf("pause = %v, %v", st, err)
	}
	st, err = c.ResumeQueue(ctx, &pb.ResumeQueueRequest{})
	if err != nil || st.QueueMode == pb.QueueMode_QUEUE_MODE_PAUSED {
		t.Fatalf("resume = %v, %v", st, err)
	}
	if err := store.Close(); err != nil {
		t.Fatal(err)
	}
	h, err = c.GetHealth(ctx, &pb.GetHealthRequest{})
	if err != nil || !h.Live || h.Ready || h.StorageDetail == nil {
		t.Fatalf("storage failure health = %v, %v", h, err)
	}
}

func TestControlRejectsInvalidTimestampBounds(t *testing.T) {
	c := &Control{}
	for _, request := range []*pb.ListJobsRequest{
		{QueuedAfter: &timestamppb.Timestamp{Seconds: 9223372036, Nanos: 854775808}},
		{QueuedBefore: &timestamppb.Timestamp{Seconds: 0, Nanos: -1}},
		{QueuedAfter: contract.Timestamp(2), QueuedBefore: contract.Timestamp(1)},
	} {
		if _, err := c.ListJobs(context.Background(), request); status.Code(err) != codes.InvalidArgument {
			t.Errorf("ListJobs(%v): %v", request, err)
		}
	}
	if _, err := c.DeleteHistory(context.Background(), &pb.DeleteHistoryRequest{
		FinishedBefore: &timestamppb.Timestamp{Seconds: -9223372037, Nanos: 145224191},
	}); status.Code(err) != codes.InvalidArgument {
		t.Errorf("DeleteHistory: %v", err)
	}
}

func TestCapacityControlPublishesIdleResizeAndDoesNotPersistOverride(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "broker.db")
	store, err := storage.Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	hub := NewHub()
	options := scheduler.Options{
		Config: scheduler.DefaultConfig(2), ServiceVersion: "test", PID: 123,
		Sampler: testSampler{}, Publish: hub.Publish,
	}
	options.Config.MaxCPULoadPercent = 130
	s, _, err := scheduler.Start(ctx, store, options)
	if err != nil {
		t.Fatal(err)
	}
	c, err := NewControl(s, store, Options{ServiceVersion: "test", Hub: hub})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.SetCapacity(ctx, &pb.SetCapacityRequest{}); status.Code(err) != codes.InvalidArgument {
		t.Fatalf("zero capacity: %v", err)
	}
	sub := hub.Subscribe(4)
	defer sub.Close()
	req := &pb.SetCapacityRequest{Capacity: 6}
	st, err := c.SetCapacity(ctx, req)
	if err != nil || st.GetCapacity() != 6 || !st.GetRecovering() {
		t.Fatalf("resize = %v, %v", st, err)
	}
	for _, check := range []func(*pb.BrokerEvent) bool{
		func(event *pb.BrokerEvent) bool { return event.GetStatusChanged().GetCapacity() == 6 },
		func(event *pb.BrokerEvent) bool { return event.GetQueueChanged() != nil },
	} {
		select {
		case event := <-sub.Events():
			if !check(event) {
				t.Fatalf("unexpected resize event: %v", event)
			}
		default:
			t.Fatal("missing resize event")
		}
	}
	if _, err := c.SetCapacity(ctx, req); err != nil {
		t.Fatal(err)
	}
	select {
	case event := <-sub.Events():
		t.Fatalf("duplicate resize event: %v", event)
	default:
	}
	load, err := c.SetLoadLimit(ctx, &pb.SetLoadLimitRequest{LoadLimitPercent: 160})
	if err != nil || load.GetLoadLimitPercent() != 160 || load.GetCapacity() != 6 {
		t.Fatalf("load limit = %v, %v", load, err)
	}
	select {
	case event := <-sub.Events():
		if got := event.GetStatusChanged().GetLoadLimitPercent(); got != 160 {
			t.Fatalf("status event load limit = %d, want 160", got)
		}
	default:
		t.Fatal("missing load-limit status event")
	}
	if err := s.Stop(ctx); err != nil {
		t.Fatal(err)
	}
	restarted, _, err := scheduler.Start(ctx, store, options)
	if err != nil {
		t.Fatal(err)
	}
	snapshot, err := restarted.Snapshot(ctx)
	if err != nil || snapshot.GetStatus().GetCapacity() != 2 || snapshot.GetStatus().GetLoadLimitPercent() != 130 {
		t.Fatalf("restart status = %v, %v", snapshot.GetStatus(), err)
	}
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec("CREATE TRIGGER fail_resize BEFORE INSERT ON events BEGIN SELECT RAISE(ABORT, 'injected'); END"); err != nil {
		t.Fatal(err)
	}
	if events, err := restarted.SetCapacity(ctx, 6); err == nil || len(events) != 0 {
		t.Fatalf("injected resize failure: events %v, error %v", events, err)
	}
	if got := restarted.Config().Capacity; got != 2 {
		t.Fatalf("capacity after failed resize = %d, want 2", got)
	}
}

func TestFinishedOrderRequiresOnlyFinishedState(t *testing.T) {
	c := &Control{}
	for _, states := range [][]pb.JobState{
		nil,
		{pb.JobState_JOB_STATE_RUNNING},
		{pb.JobState_JOB_STATE_FINISHED, pb.JobState_JOB_STATE_RUNNING},
	} {
		_, err := c.ListJobs(context.Background(), &pb.ListJobsRequest{States: states, OrderByFinishedAt: true})
		if status.Code(err) != codes.InvalidArgument {
			t.Errorf("states %v: %v", states, err)
		}
	}
}

func TestGetStatusReportsErrorWhenStorageFails(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "broker.db")
	store, err := storage.Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	s, _, err := scheduler.Start(ctx, store, scheduler.Options{
		Config: scheduler.DefaultConfig(3), ServiceVersion: "test", PID: 123, Sampler: testSampler{},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.MarkReady(ctx); err != nil {
		t.Fatal(err)
	}
	c, err := NewControl(s, store, Options{ServiceVersion: "test", Hub: NewHub()})
	if err != nil {
		t.Fatal(err)
	}
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec("CREATE TRIGGER fail_writes BEFORE UPDATE ON broker_state BEGIN SELECT RAISE(ABORT, 'injected'); END"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.PauseQueue(ctx, &pb.PauseQueueRequest{}); err == nil || store.Failure() == nil {
		t.Fatalf("injected write failure did not fail storage: %v", err)
	}
	st, err := c.GetStatus(ctx, &pb.GetStatusRequest{})
	if err != nil || st.QueueState != pb.QueueState_QUEUE_STATE_ERROR || !st.StorageUnavailable ||
		st.QueueMode != pb.QueueMode_QUEUE_MODE_UNSPECIFIED || st.Capacity != 3 ||
		st.HeadBlockedReason != pb.BlockedReason_BLOCKED_REASON_STORAGE_UNAVAILABLE {
		t.Fatalf("degraded status = %v, %v", st, err)
	}
}

func TestWatchEventsEndsWhenStorageFails(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	path := filepath.Join(t.TempDir(), "broker.db")
	store, err := storage.Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	s, _, err := scheduler.Start(ctx, store, scheduler.Options{
		Config: scheduler.DefaultConfig(2), ServiceVersion: "test", PID: 123, Sampler: testSampler{},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.MarkReady(ctx); err != nil {
		t.Fatal(err)
	}
	c, err := NewControl(s, store, Options{ServiceVersion: "test", Hub: NewHub(), HeartbeatInterval: 10 * time.Millisecond})
	if err != nil {
		t.Fatal(err)
	}
	snapshot := make(chan struct{})
	stream := &eventStream{ctx: ctx, send: func(event *pb.BrokerEvent) error {
		if event.GetSnapshot() != nil {
			close(snapshot)
		}
		return nil
	}}
	done := make(chan error, 1)
	go func() { done <- c.WatchEvents(&pb.WatchEventsRequest{}, stream) }()
	<-snapshot
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec("CREATE TRIGGER fail_writes BEFORE UPDATE ON broker_state BEGIN SELECT RAISE(ABORT, 'injected'); END"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.PauseQueue(ctx, &pb.PauseQueueRequest{}); err == nil || store.Failure() == nil {
		t.Fatalf("injected write failure did not fail storage: %v", err)
	}
	// A live watcher must learn of the failure; heartbeats alone would keep
	// clients showing stale live state.
	select {
	case err := <-done:
		if status.Code(err) != codes.Unavailable {
			t.Fatalf("watch ended with %v, want Unavailable", err)
		}
	case <-ctx.Done():
		t.Fatal("watch kept streaming after storage failed")
	}
}

type testSampler struct{}

func (testSampler) Sample(context.Context) (scheduler.Sample, error) {
	return scheduler.Sample{}, nil
}

func TestWeightReportAndDeleteHistoryMapStorageOutcomes(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "broker.db")
	store, err := storage.Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	s, _, err := scheduler.Start(ctx, store, scheduler.Options{
		Config: scheduler.DefaultConfig(3), ServiceVersion: "test", PID: 123, Sampler: testSampler{},
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.MarkReady(ctx); err != nil {
		t.Fatal(err)
	}
	hub := NewHub()
	c, err := NewControl(s, store, Options{ServiceVersion: "test", Hub: hub})
	if err != nil {
		t.Fatal(err)
	}
	r, err := NewRunner(s, hub, RunnerOptions{HeartbeatInterval: time.Hour})
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for i := 1; i <= 2; i++ {
		submitted, err := r.SubmitJob(ctx, &pb.SubmitJobRequest{
			IdempotencyKey: fmt.Sprintf("00000000-0000-4000-8000-%012d", i), Command: "job", Weight: 1,
			Runner: testRunner("1b4e28ba-2fa1-41d2-883f-0016d3cca427"),
		})
		if err != nil {
			t.Fatal(err)
		}
		ids = append(ids, submitted.Job.JobId)
	}
	if _, err := c.CancelJob(ctx, &pb.CancelJobRequest{JobId: ids[0]}); err != nil {
		t.Fatal(err)
	}

	report, err := c.GetWeightReport(ctx, &pb.GetWeightReportRequest{})
	if err != nil || report.Capacity != 3 || len(report.Keys) != 1 ||
		report.Keys[0].MatchKey != "(no repository): job" || report.Keys[0].Jobs != 2 {
		t.Fatalf("weight report = %v, %v", report, err)
	}

	_, err = c.DeleteHistory(ctx, nil)
	expectContractError(t, "nil delete request", err, codes.InvalidArgument, pb.ErrorReason_INVALID_ARGUMENT_FIELD)
	deleted, err := c.DeleteHistory(ctx, &pb.DeleteHistoryRequest{FinishedBefore: contract.Timestamp(time.Now().Add(time.Hour).UnixNano())})
	if err != nil || deleted.Deleted != 1 || deleted.Skipped != 1 {
		t.Fatalf("delete history = %v, %v; want the finished job deleted and the queued job skipped", deleted, err)
	}
	if _, err := c.GetJob(ctx, &pb.GetJobRequest{JobId: ids[0]}); status.Code(err) != codes.NotFound {
		t.Fatalf("deleted job lookup: %v", err)
	}

	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	if _, err := db.Exec("CREATE TRIGGER fail_writes BEFORE UPDATE ON broker_state BEGIN SELECT RAISE(ABORT, 'injected'); END"); err != nil {
		t.Fatal(err)
	}
	if _, err := c.PauseQueue(ctx, &pb.PauseQueueRequest{}); err == nil || store.Failure() == nil {
		t.Fatalf("injected write failure did not fail storage: %v", err)
	}
	_, err = c.GetWeightReport(ctx, &pb.GetWeightReportRequest{})
	expectContractError(t, "weight report after storage failure", err, codes.Unavailable, pb.ErrorReason_STORAGE_UNAVAILABLE)
	_, err = c.DeleteHistory(ctx, &pb.DeleteHistoryRequest{FinishedBefore: contract.Timestamp(1)})
	expectContractError(t, "delete history after storage failure", err, codes.Unavailable, pb.ErrorReason_STORAGE_UNAVAILABLE)
}
