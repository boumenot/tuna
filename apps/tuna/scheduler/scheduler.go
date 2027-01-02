package scheduler

import (
	"context"
	"errors"
	"fmt"
	"log"
	"math"
	"runtime"
	"slices"
	"sync"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"github.com/boumenot/tuna/apps/tuna/storage"
	"google.golang.org/protobuf/proto"
)

var (
	ErrNotReady   = errors.New("broker is not ready for new admissions")
	ErrStopped    = errors.New("scheduler stopped")
	ErrNotWaiting = errors.New("job is not a registered waiting job")
	// ErrStreamClosed aborts a no-wait call whose stream was known closed
	// before the decision; it is not an admission refusal.
	ErrStreamClosed = errors.New("stream closed before the admission decision")
)

const sampleTimeout = 5 * time.Second

// candidateID names the no-wait candidate during its decision; it cannot
// collide with a UUID job ID.
const candidateID = "\x00no-wait-candidate"

// Clock returns monotonic time since an arbitrary origin within one broker
// run. Broker downtime is never measured by it.
type Clock func() time.Duration

func MonotonicClock() Clock {
	start := time.Now()
	return func() time.Duration { return time.Since(start) }
}

type Options struct {
	Config         Config
	ServiceVersion string
	PID            int64
	Clock          Clock
	Sampler        Sampler
	// Publish, when set, receives every committed event batch in commit
	// order, under the scheduler mutex. It must not block or call back into
	// the scheduler.
	Publish func([]*pb.BrokerEvent)
	// Processes verifies that tracked processes have exited before a
	// release. Without it no process is ever verified, so capacity held by
	// a launched command stays held (fail closed).
	Processes ProcessProbe
	// Terminator force-stops the processes of jobs the broker has taken
	// over. Without it Terminate signals nothing and takeover capacity stays
	// held until exit is verified some other way.
	Terminator  ProcessTerminator
	Containment procid.JobContainment
	// Warnf receives process-observation failures without changing lifecycle
	// RPC results or native outcomes. It runs outside the scheduler lock, must
	// be safe for concurrent calls, and defaults to the standard logger.
	Warnf func(string, ...any)
	// Infof, when set, receives job lifecycle notes that committed events do
	// not carry, such as why a queued runner's stream ended. It runs under
	// the scheduler lock and must not call back into the scheduler.
	Infof func(string, ...any)
}

// Registration is one accepted job stream. Only the latest registration of
// a job is current; a superseded registration's disconnect is ignored.
type Registration struct {
	JobID string
	// Seq is the last committed event sequence reflected by the snapshot
	// returned with this registration. A stream subscribed to live events
	// before registering skips events at or below it.
	Seq   int64
	token uint64
}

type disconnected struct {
	base  time.Duration // elapsed grace carried from durable checkpoints
	since time.Duration // clock reading when counting resumed
	// kind and at describe the disconnect for the removal detail; they are
	// not durable, so a restart reports the restart instead.
	kind DisconnectKind
	at   time.Time
}

// DisconnectKind is why a queued job has no registered runner stream. The
// broker sends heartbeats but does not expect them from the runner, so a
// silent runner is never detected; a runner that dies closes its connection.
type DisconnectKind int

const (
	// DisconnectClosed: the runner's stream ended (the runner cancelled it,
	// exited or its connection closed).
	DisconnectClosed DisconnectKind = iota
	// DisconnectSendFailed: the broker could not deliver an event or
	// heartbeat on the stream.
	DisconnectSendFailed
	// DisconnectFellBehind: the broker ended a stream that fell behind its
	// events; a live runner reconnects at once.
	DisconnectFellBehind
	DisconnectNeverConnected
	DisconnectBrokerRestarted
	// DisconnectBeforeRestart: the runner was already disconnected when the
	// broker restarted; the original cause is not retained.
	DisconnectBeforeRestart
)

func (k DisconnectKind) String() string {
	switch k {
	case DisconnectClosed:
		return "connection closed"
	case DisconnectSendFailed:
		return "send failed"
	case DisconnectFellBehind:
		return "stream fell behind"
	case DisconnectNeverConnected:
		return "never connected"
	case DisconnectBrokerRestarted:
		return "broker restarted"
	case DisconnectBeforeRestart:
		return "disconnected before broker restart"
	}
	return "unknown"
}

func (g disconnected) removalDetail(grace time.Duration) string {
	at := g.at.UTC().Format(time.RFC3339)
	var what string
	switch g.kind {
	case DisconnectClosed:
		what = "runner connection closed at " + at
	case DisconnectSendFailed:
		what = "broker could not send to the runner at " + at
	case DisconnectFellBehind:
		what = "runner stream fell behind and was ended at " + at
	case DisconnectNeverConnected:
		what = "runner never connected after submission at " + at
	case DisconnectBrokerRestarted:
		what = "runner did not reconnect after the broker restarted at " + at
	case DisconnectBeforeRestart:
		what = "runner was already disconnected when the broker restarted at " + at
	default:
		what = "runner disconnected at " + at
	}
	return what + "; removed after " + grace.String() + " grace"
}

// Scheduler is the single serialized scheduling authority for one broker
// run. Every operation holds its mutex across the storage transaction, so
// admission, controls, stream registration/disconnection and grace expiry
// are totally ordered. Returned events are committed and publishable; they
// are returned even when a later step of the same call fails.
type Scheduler struct {
	mu                sync.Mutex
	discoveryMu       sync.Mutex
	store             *storage.Store
	cfg               Config
	version           string
	run               int64
	clock             Clock
	sampler           Sampler
	ready             bool
	stopped           bool
	lastAdmission     time.Duration
	streams           map[string]*Registration
	tokens            uint64
	grace             map[string]disconnected
	launch            map[string]time.Duration
	cancellation      map[string]cancelClock
	lastSample        *Sample
	lastPublishedLoad bool
	lastResourceBlock *pb.ResourceBlock
	lastResourceEvent time.Duration
	publish           func([]*pb.BrokerEvent)
	processes         ProcessProbe
	warnf             func(string, ...any)
	infof             func(string, ...any)
	probeFailures     map[string]map[probeIdentity]string
	discovery         map[string]discoveryState
	terminator        ProcessTerminator
	containment       procid.JobContainment
	termination       map[string]*terminationState
	lastSeq           int64
}

// Start records a new broker run with its initial capacity. Every
// queued runner's stream from the previous run is gone: connected entries
// become disconnected with a fresh grace period, and unregistered entries
// resume from their durable checkpoint without charging downtime. Grace
// counts from here because existing jobs may reconnect during recovery.
// Normal admission waits for MarkReady.
func Start(ctx context.Context, store *storage.Store, o Options) (*Scheduler, []*pb.BrokerEvent, error) {
	if err := o.Config.validate(); err != nil {
		return nil, nil, err
	}
	if store == nil || o.Sampler == nil {
		return nil, nil, errors.New("storage and resource sampler are required")
	}
	if o.Clock == nil {
		o.Clock = MonotonicClock()
	}
	if o.Warnf == nil {
		o.Warnf = func(format string, args ...any) { log.Printf("tuna scheduler: "+format, args...) }
	}
	s := &Scheduler{store: store, cfg: o.Config, version: o.ServiceVersion, clock: o.Clock,
		sampler: o.Sampler, streams: map[string]*Registration{}, grace: map[string]disconnected{},
		launch: map[string]time.Duration{}, cancellation: map[string]cancelClock{}, publish: o.Publish, processes: o.Processes,
		warnf: o.Warnf, infof: o.Infof, probeFailures: map[string]map[probeIdentity]string{}, discovery: map[string]discoveryState{},
		terminator: o.Terminator, containment: o.Containment, termination: map[string]*terminationState{}}
	now, wall := s.clock(), time.Now()
	s.lastAdmission = now
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(false)
		clear(s.grace)
		var err error
		if s.run, err = tx.StartService(o.ServiceVersion, o.PID); err != nil {
			return err
		}
		queue, err := tx.Queue()
		if err != nil {
			return err
		}
		for _, j := range queue.Jobs {
			g, err := tx.QueueGrace(j.JobId)
			if err != nil {
				return err
			}
			if g.Connected {
				s.grace[j.JobId] = disconnected{since: now, kind: DisconnectBrokerRestarted, at: wall}
				err = tx.SetQueueConnection(j.JobId, g.Runner, false, s.run)
			} else {
				s.grace[j.JobId] = disconnected{base: time.Duration(g.ElapsedUS) * time.Microsecond, since: now,
					kind: DisconnectBeforeRestart, at: wall}
				err = tx.CheckpointGrace(j.JobId, g.ElapsedUS, s.run)
			}
			if err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return nil, nil, err
	}
	for _, id := range s.graceIDs() {
		s.info("job %s runner disconnected (%s); waiting %s for it to reconnect", id, s.grace[id].kind, s.cfg.Grace)
	}
	return s, events, nil
}

// MarkReady is called once recovery trusts complete durable accounting. It
// commits the ready marker and current status/queue snapshots, then runs
// normal admission.
func (s *Scheduler) MarkReady(ctx context.Context) ([]*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.stopped {
		return nil, ErrStopped
	}
	var recovered []*pb.Job
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(true)
		if !s.ready {
			var err error
			if recovered, err = tx.ActiveJobs(); err != nil {
				return err
			}
		}
		return tx.ReadyService(s.run)
	})
	if err != nil {
		return nil, err
	}
	s.ready = true
	now := s.clock()
	for _, job := range recovered {
		if needsLaunchInvestigation(job) {
			s.launch[job.JobId] = now
		}
		s.updateCancelClock(job, now)
	}
	more, err := s.admitLocked(ctx)
	return append(events, more...), err
}

// Stop checkpoints grace so downtime is not charged, then records a clean
// shutdown. Reservations and queue entries are preserved.
func (s *Scheduler) Stop(ctx context.Context) error {
	s.discoveryMu.Lock()
	defer s.discoveryMu.Unlock()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.stopped {
		return nil
	}
	now := s.clock()
	_, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(false)
		for _, id := range s.graceIDs() {
			j, err := tx.Job(id)
			if errors.Is(err, storage.ErrNotFound) {
				continue
			}
			if err != nil {
				return err
			}
			if j.State == pb.JobState_JOB_STATE_QUEUED && !j.RunnerConnected {
				if err := tx.CheckpointGrace(id, s.elapsed(id, now).Microseconds(), s.run); err != nil {
					return err
				}
			}
		}
		return tx.StopService(s.run)
	})
	if err == nil {
		s.stopped = true
		s.ready = false
	}
	return err
}

func (s *Scheduler) ServiceRunID() int64 { return s.run }

func (s *Scheduler) Config() Config {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.cfg
}

// Ready reports whether normal admission is open (MarkReady committed and
// the scheduler is not stopped).
func (s *Scheduler) Ready() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.ready && !s.stopped && s.store.Failure() == nil
}

// write is the only path to a storage write: it detaches the commit from
// caller cancellation and publishes the committed events exactly once, in
// commit order. Callers hold the mutex (Start runs before any other use).
func (s *Scheduler) write(ctx context.Context, mutate func(*storage.Tx) error) ([]*pb.BrokerEvent, error) {
	events, err := s.store.Write(durable(ctx), mutate)
	if err == nil && len(events) > 0 {
		s.lastSeq = events[len(events)-1].EventSeq
	}
	if err == nil {
		for _, event := range events {
			if status := event.GetStatusChanged(); status != nil {
				s.lastResourceBlock = status.GetHeadResourceBlock()
				s.lastResourceEvent = s.clock()
				s.lastPublishedLoad = status.LoadAverage_1M != nil
			}
			if job := event.GetJobChanged(); job != nil && job.State == pb.JobState_JOB_STATE_FINISHED {
				delete(s.probeFailures, job.JobId)
				delete(s.discovery, job.JobId)
			}
		}
	}
	if err == nil && s.ready {
		now := s.clock()
		for _, event := range events {
			job := event.GetJobChanged()
			if job == nil {
				continue
			}
			if needsLaunchInvestigation(job) {
				if _, exists := s.launch[job.JobId]; !exists {
					s.launch[job.JobId] = now
				}
			} else {
				delete(s.launch, job.JobId)
			}
			s.updateCancelClock(job, now)
		}
	}
	if err == nil && s.publish != nil {
		s.publish(events)
	}
	return events, err
}

// EventSeq returns the last committed event sequence of this broker run.
func (s *Scheduler) EventSeq() int64 {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.lastSeq
}

func (s *Scheduler) usable(needReady bool) error {
	if s.stopped {
		return ErrStopped
	}
	if failure := s.store.Failure(); failure != nil {
		return errors.Join(storage.ErrUnavailable, failure)
	}
	if needReady && !s.ready {
		return ErrNotReady
	}
	return nil
}

// Submit queues an ordinary submission unregistered, with grace running
// from its commit. A duplicate returns the existing job without resetting
// grace; a key with a committed no-wait refusal returns ErrAdmissionBusy.
func (s *Scheduler) Submit(ctx context.Context, req *pb.SubmitJobRequest) (storage.SubmissionResult, []*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var result storage.SubmissionResult
	if err := s.usable(true); err != nil {
		return result, nil, err
	}
	now := s.clock()
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(true)
		fresh, err := s.fresh(tx, req)
		if err != nil {
			return err
		}
		options := storage.Submission{Mode: contract.AdmissionQueued, ServiceVersion: s.version, ServiceRunID: s.run}
		if options.Weight, err = s.resolveWeight(tx, req, fresh); err != nil {
			return err
		}
		result, err = tx.Submit(req, options)
		if err != nil || result.Busy {
			return err
		}
		return s.projectJob(&tx.Reader, result.Job)
	})
	if err != nil {
		return storage.SubmissionResult{}, nil, err
	}
	if result.Busy {
		return result, events, storage.ErrAdmissionBusy
	}
	if result.Created {
		s.grace[result.Job.JobId] = disconnected{since: now, kind: DisconnectNeverConnected, at: time.Now()}
	}
	return result, events, nil
}

// fresh reports whether the key is new, checking existing records first.
func (s *Scheduler) fresh(tx *storage.Tx, req *pb.SubmitJobRequest) (bool, error) {
	_, err := tx.Submission(req.GetIdempotencyKey())
	switch {
	case errors.Is(err, storage.ErrNotFound):
		return true, nil
	case err == nil, errors.Is(err, storage.ErrKeyDeleted), errors.Is(err, storage.ErrAdmissionBusy):
		// tx.Submit returns the durable result for existing keys.
		return false, nil
	default:
		return false, err
	}
}

// resolveWeight decides a fresh automatic submission's weight from history
// committed before this transaction. An existing key keeps its stored
// decision, so a retry never recalculates against newer runs.
func (s *Scheduler) resolveWeight(tx *storage.Tx, req *pb.SubmitJobRequest, fresh bool) (*storage.WeightResolution, error) {
	if !fresh || req.GetWeightMode() != pb.WeightMode_WEIGHT_MODE_AUTO {
		return nil, nil
	}
	w, err := tx.ResolveWeight(storage.MatchKey(req), s.cfg.Capacity, s.coresPerSlot())
	return &w, err
}

// coresPerSlot is the logical CPUs one weight unit represents at the
// current capacity.
func (s *Scheduler) coresPerSlot() float64 {
	return float64(runtime.NumCPU()) / float64(max(s.cfg.Capacity, 1))
}

func submittedWeight(req *pb.SubmitJobRequest, options storage.Submission) uint32 {
	if options.Weight != nil {
		return options.Weight.Decision.Weight
	}
	return req.GetWeight()
}

// TrySubmitAndWatch registers the calling stream and makes exactly one
// normal-admission decision, as if the candidate were queued after its
// priority peers. It reserves the candidate only when it is the next normal choice;
// otherwise it commits a key-only refusal and returns ErrAdmissionBusy.
// Any other error, including a failed commit, is not a busy result.
// ctx must be the stream's context: a stream known closed before the
// decision aborts without a reservation or refusal.
func (s *Scheduler) TrySubmitAndWatch(ctx context.Context, req *pb.SubmitJobRequest) (*Registration, *pb.Job, []*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(true); err != nil {
		return nil, nil, nil, err
	}
	if ctx.Err() != nil {
		return nil, nil, nil, ErrStreamClosed
	}
	var result storage.SubmissionResult
	p := &probe{s: s, ctx: durable(ctx)}
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(true)
		fresh, err := s.fresh(tx, req)
		if err != nil {
			return err
		}
		options := storage.Submission{Mode: contract.AdmissionNoWait, ServiceVersion: s.version, ServiceRunID: s.run}
		if options.Weight, err = s.resolveWeight(tx, req, fresh); err != nil {
			return err
		}
		if fresh {
			state, err := s.state(&tx.Reader, true, p.sharing)
			if err != nil {
				return err
			}
			priority := contract.SubmitPriority(req)
			position := len(state.Queue)
			if i := slices.IndexFunc(state.Queue, func(entry Entry) bool { return entry.Priority > priority }); i >= 0 {
				position = i
			}
			state.Queue = slices.Insert(state.Queue, position, Entry{JobID: candidateID, Weight: submittedWeight(req, options), Priority: priority, Connected: true})
			d := Decide(state)
			if ctx.Err() != nil {
				return ErrStreamClosed
			}
			if d.Admit == candidateID {
				options.Admission = &storage.Admission{BackfillHead: d.BackfillHead, Capacity: s.cfg.Capacity, FreeMemoryBytes: p.freeMemory()}
			}
		}
		if result, err = tx.Submit(req, options); err != nil || result.Busy {
			return err
		}
		if result.Created {
			s.lastAdmission = s.clock()
		} else if result.Job.State != pb.JobState_JOB_STATE_FINISHED &&
			(result.Job.Grant == nil || !sameRunner(result.Job.Grant.Runner, req.GetRunner())) {
			// Same-key recovery never grants another incarnation an allowance.
			return storage.ErrIdentity
		}
		return s.projectJob(&tx.Reader, result.Job)
	})
	if err != nil {
		return nil, nil, nil, err
	}
	if result.Busy {
		return nil, nil, events, storage.ErrAdmissionBusy
	}
	if result.Job.State == pb.JobState_JOB_STATE_FINISHED {
		return nil, result.Job, events, nil
	}
	reg := s.register(result.Job.JobId)
	reg.Seq = s.lastSeq
	return reg, result.Job, events, nil
}

// durable detaches storage writes and samples from caller cancellation. A
// cancelled write would otherwise roll back a decision the caller may still
// need, and a closing stream must not refuse sharing for other jobs.
// Callers that must observe cancellation check it explicitly.
func durable(ctx context.Context) context.Context { return context.WithoutCancel(ctx) }

func (s *Scheduler) register(id string) *Registration {
	s.tokens++
	r := &Registration{JobID: id, token: s.tokens}
	s.streams[id] = r
	return r
}

// Current reports whether r is the job's latest accepted registration.
func (s *Scheduler) Current(r *Registration) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return r != nil && s.streams[r.JobID] == r
}

func sameRunner(a, b *pb.RunnerIncarnation) bool {
	if a == nil || b == nil || a.Process == nil || b.Process == nil {
		return false
	}
	aStart, aErr := contract.UnixNano(a.Process.StartTime)
	bStart, bErr := contract.UnixNano(b.Process.StartTime)
	return aErr == nil && bErr == nil && aStart > 0 && aStart == bStart &&
		a.IncarnationId == b.IncarnationId && a.Process.Pid == b.Process.Pid && a.Process.BootId == b.Process.BootId
}

// Watch registers a job stream. For a queued job, the submitting
// incarnation's stream registers (or reconnects) the entry and resets grace;
// it supersedes any older stream. A terminal job returns its snapshot with
// no registration; an expired job is never revived. Existing jobs may watch
// before ready. A non-nil registration remains valid even if the following
// admission pass reports an error.
func (s *Scheduler) Watch(ctx context.Context, id string, runner *pb.RunnerIncarnation) (*Registration, *pb.Job, []*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, nil, nil, err
	}
	previous := s.streams[id]
	reg := s.register(id)
	restore := func() {
		if previous == nil {
			delete(s.streams, id)
		} else {
			s.streams[id] = previous
		}
	}
	var job *pb.Job
	queued := false
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		j, err := tx.Job(id)
		if err != nil {
			return err
		}
		switch j.State {
		case pb.JobState_JOB_STATE_QUEUED:
			queued = true
			if err := tx.SetQueueConnection(id, runner, true, s.run); err != nil {
				return err
			}
		case pb.JobState_JOB_STATE_FINISHED:
		default:
			if j.Grant == nil || !sameRunner(j.Grant.Runner, runner) {
				return storage.ErrIdentity
			}
		}
		job, err = tx.Job(id)
		if err != nil {
			return err
		}
		return s.projectJob(&tx.Reader, job)
	})
	if err != nil {
		restore()
		return nil, nil, nil, err
	}
	if job.State == pb.JobState_JOB_STATE_FINISHED {
		restore()
		return nil, job, events, nil
	}
	if queued {
		delete(s.grace, id)
	}
	reg.Seq = s.lastSeq
	more, err := s.admitLocked(ctx)
	return reg, job, append(events, more...), err
}

// Disconnect handles the end of a registered stream. A superseded stream is
// ignored. A queued job keeps its place and starts a fresh grace period;
// other jobs keep their reservations: disconnection never releases capacity.
// The stream's own context is usually already cancelled, so the durable
// update ignores cancellation. If it fails, Tick reconciles the job. kind
// and the disconnect time become the outcome detail if grace expires.
func (s *Scheduler) Disconnect(ctx context.Context, r *Registration, kind DisconnectKind) ([]*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if r == nil || s.streams[r.JobID] != r {
		return nil, nil
	}
	delete(s.streams, r.JobID)
	if s.stopped {
		return nil, nil
	}
	now := s.clock()
	disconnectedQueued := false
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		var err error
		disconnectedQueued, err = s.disconnectQueued(tx, r.JobID, now)
		return err
	})
	if err != nil {
		return nil, err
	}
	if disconnectedQueued {
		s.grace[r.JobID] = disconnected{since: now, kind: kind, at: time.Now()}
		s.info("job %s runner disconnected (%s); waiting %s for it to reconnect", r.JobID, kind, s.cfg.Grace)
	}
	return events, nil
}

// disconnectQueued durably marks a connected queued job disconnected with
// fresh grace. The caller records in-memory grace only after commit; the
// projection already reports the fresh period.
func (s *Scheduler) disconnectQueued(tx *storage.Tx, id string, now time.Duration) (bool, error) {
	j, err := tx.Job(id)
	if err != nil || j.State != pb.JobState_JOB_STATE_QUEUED || !j.RunnerConnected {
		return false, err
	}
	g, err := tx.QueueGrace(id)
	if err != nil {
		return false, err
	}
	previous, tracked := s.grace[id]
	s.grace[id] = disconnected{since: now}
	err = tx.SetQueueConnection(id, g.Runner, false, s.run)
	if tracked {
		s.grace[id] = previous
	} else {
		delete(s.grace, id)
	}
	return err == nil, err
}

func (s *Scheduler) info(format string, args ...any) {
	if s.infof != nil {
		s.infof(format, args...)
	}
}

func (s *Scheduler) graceIDs() []string {
	ids := make([]string, 0, len(s.grace))
	for id := range s.grace {
		ids = append(ids, id)
	}
	slices.Sort(ids)
	return ids
}

func (s *Scheduler) elapsed(id string, now time.Duration) time.Duration {
	g := s.grace[id]
	return g.base + max(now-g.since, 0)
}

// NextGraceDeadline returns the earliest clock reading at which a tracked
// disconnected queued job's grace expires.
func (s *Scheduler) NextGraceDeadline() (time.Duration, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var next time.Duration
	found := false
	for _, g := range s.grace {
		deadline := g.since + s.cfg.Grace - g.base
		if !found || deadline < next {
			next, found = deadline, true
		}
	}
	return next, found
}

// Tick removes queued jobs whose grace expired, checkpoints the rest, and
// runs normal admission (settling and resource checks change over time).
// Expiry rechecks durable connection state in the same transaction, so a
// reconnect committed first prevents removal.
func (s *Scheduler) Tick(ctx context.Context) ([]*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, err
	}
	now := s.clock()
	var drop, started []string
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		drop, started = drop[:0], started[:0]
		for _, id := range s.graceIDs() {
			j, err := tx.Job(id)
			if errors.Is(err, storage.ErrNotFound) {
				drop = append(drop, id)
				continue
			}
			if err != nil {
				return err
			}
			if j.State != pb.JobState_JOB_STATE_QUEUED || j.RunnerConnected {
				drop = append(drop, id)
				continue
			}
			elapsed := s.elapsed(id, now)
			if elapsed >= s.cfg.Grace {
				if err := tx.RemoveDisconnected(id, s.grace[id].removalDetail(s.cfg.Grace)); err != nil {
					return err
				}
				drop = append(drop, id)
			} else if err := tx.CheckpointGrace(id, elapsed.Microseconds(), s.run); err != nil {
				return err
			}
		}
		queue, err := tx.Queue()
		if err != nil {
			return err
		}
		for _, j := range queue.Jobs {
			if !j.RunnerConnected || s.streams[j.JobId] != nil {
				continue
			}
			if _, err := s.disconnectQueued(tx, j.JobId, now); err != nil {
				return err
			}
			started = append(started, j.JobId)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	for _, id := range drop {
		delete(s.grace, id)
	}
	for _, id := range started {
		s.grace[id] = disconnected{since: now, kind: DisconnectClosed, at: time.Now()}
		s.info("job %s runner disconnected (%s); waiting %s for it to reconnect", id, DisconnectClosed, s.cfg.Grace)
	}
	more, err := s.admitLocked(ctx)
	return append(events, more...), err
}

// Schedule runs normal admission, for example after a reservation is released.
func (s *Scheduler) Schedule(ctx context.Context) ([]*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, err
	}
	return s.admitLocked(ctx)
}

// ForceStart reserves a registered queued job out of order, bypassing pause,
// capacity and sharing checks. It never bypasses readiness or maintenance
// (storage refuses the reservation atomically with ErrMaintenance), counts
// its effective weight as occupied and is not a backfill bypass.
func (s *Scheduler) ForceStart(ctx context.Context, id string) (*pb.Job, []*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(true); err != nil {
		return nil, nil, err
	}
	var job *pb.Job
	p := &probe{s: s, ctx: durable(ctx)}
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(true)
		j, err := tx.Job(id)
		if err != nil {
			return err
		}
		if j.State != pb.JobState_JOB_STATE_QUEUED {
			return fmt.Errorf("%w: job is %s", ErrNotWaiting, j.State)
		}
		if !j.RunnerConnected || s.streams[id] == nil {
			return fmt.Errorf("%w: runner is not registered", ErrNotWaiting)
		}
		status, err := tx.Status()
		if err != nil {
			return err
		}
		if min(j.Weight, s.cfg.Capacity) > math.MaxUint32-status.Occupied {
			return fmt.Errorf("%w: reservation would exceed the maximum representable occupancy", ErrNotWaiting)
		}
		s.lastAdmission = s.clock()
		if err := tx.Reserve(id, s.run, storage.Admission{Forced: true, Capacity: s.cfg.Capacity, FreeMemoryBytes: p.freeMemory()}); err != nil {
			return err
		}
		job, err = tx.Job(id)
		if err != nil {
			return err
		}
		return s.projectJob(&tx.Reader, job)
	})
	if err != nil {
		return nil, nil, err
	}
	return job, events, nil
}

// SetCapacity overrides the admission limit until restart without changing
// the queue mode or held reservations.
func (s *Scheduler) SetCapacity(ctx context.Context, capacity uint32) ([]*pb.BrokerEvent, error) {
	if capacity == 0 {
		return nil, errors.New("capacity must be positive")
	}
	return s.setAdmissionLimits(ctx, capacity, 0)
}

// SetLoadLimit overrides the CPU sharing threshold until restart.
func (s *Scheduler) SetLoadLimit(ctx context.Context, percent uint32) ([]*pb.BrokerEvent, error) {
	if percent == 0 {
		return nil, errors.New("load limit must be positive")
	}
	return s.setAdmissionLimits(ctx, 0, percent)
}

func (s *Scheduler) setAdmissionLimits(ctx context.Context, capacity, loadLimit uint32) ([]*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, err
	}
	previous := s.cfg
	if capacity != 0 {
		s.cfg.Capacity = capacity
	}
	if loadLimit != 0 {
		s.cfg.MaxCPULoadPercent = loadLimit
	}
	if s.cfg == previous {
		return nil, nil
	}
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		return tx.QueueAndStatusChanged()
	})
	if err != nil {
		s.cfg = previous
		return events, err
	}
	if s.cfg.Capacity <= previous.Capacity && s.cfg.MaxCPULoadPercent <= previous.MaxCPULoadPercent {
		return events, nil
	}
	more, err := s.admitLocked(ctx)
	return append(events, more...), err
}

// SetQueueMode persistently pauses or resumes normal admission. Running and
// already reserved work is unaffected; force-start remains available.
// It is refused with storage.ErrMaintenance during maintenance.
func (s *Scheduler) SetQueueMode(ctx context.Context, mode pb.QueueMode) ([]*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, err
	}
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		return tx.SetQueueMode(mode)
	})
	if err != nil || mode == pb.QueueMode_QUEUE_MODE_PAUSED {
		return events, err
	}
	more, err := s.admitLocked(ctx)
	return append(events, more...), err
}

// BeginMaintenance durably enters maintenance mode, a full admission
// barrier that remembers the previous mode. Already reserved and running
// work is unaffected. A positive drain arms a deadline after which
// ExpireMaintenanceDrain restores the previous mode unless the broker is
// quiescent. It is idempotent: a retry keeps the existing deadline. It
// returns the status read in the same transaction, so an expiry cannot
// come between the transition and the status.
func (s *Scheduler) BeginMaintenance(ctx context.Context, drain time.Duration) (*pb.BrokerStatus, []*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, nil, err
	}
	var st *pb.BrokerStatus
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		if err := tx.BeginMaintenance(drain); err != nil {
			return err
		}
		var err error
		if st, err = tx.Status(); err != nil {
			return err
		}
		return s.projectStatus(&tx.Reader, st, s.ready)
	})
	if err != nil {
		return nil, events, err
	}
	return st, events, nil
}

// ExpireMaintenanceDrain settles an armed maintenance drain deadline at
// wall-clock time now: it disarms a quiescent drain, or restores the
// previous mode once the deadline passed and resumes admission. It returns
// the jobs that held the drain when it expired, earliest reservation first.
func (s *Scheduler) ExpireMaintenanceDrain(ctx context.Context, now time.Time) ([]*pb.Job, []*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, nil, err
	}
	var holders []*pb.Job
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		holders = holders[:0]
		ids, err := tx.ExpireMaintenanceDrain(now.UnixNano())
		for _, id := range ids {
			if err != nil {
				break
			}
			var job *pb.Job
			if job, err = tx.Job(id); err == nil {
				holders = append(holders, job)
			}
		}
		return err
	})
	if err != nil || len(holders) == 0 {
		return nil, events, err
	}
	more, err := s.admitLocked(ctx)
	return holders, append(events, more...), err
}

// EndMaintenance restores the mode from before maintenance and resumes
// normal admission unless that mode was paused. It is idempotent.
func (s *Scheduler) EndMaintenance(ctx context.Context) ([]*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, err
	}
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		return tx.EndMaintenance()
	})
	if err != nil {
		return events, err
	}
	more, err := s.admitLocked(ctx)
	return append(events, more...), err
}

// MoveBefore reorders a waiting job before another; an empty before moves
// it to the back. Reorder never transfers or resets bypass counts.
func (s *Scheduler) MoveBefore(ctx context.Context, id, before string) ([]*pb.BrokerEvent, error) {
	return s.move(ctx, id, func(*storage.Tx) (string, error) { return before, nil })
}

func (s *Scheduler) MoveToFront(ctx context.Context, id string) ([]*pb.BrokerEvent, error) {
	return s.move(ctx, id, func(tx *storage.Tx) (string, error) {
		queue, err := tx.Queue()
		if err != nil || len(queue.Jobs) == 0 {
			return "", errors.Join(err, ErrNotWaiting)
		}
		return queue.Jobs[0].JobId, nil
	})
}

// SetPriority changes a waiting job's admission order and schedules again.
func (s *Scheduler) SetPriority(ctx context.Context, id string, priority int32) ([]*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, err
	}
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		if err := tx.SetPriority(id, priority); errors.Is(err, storage.ErrTransition) {
			return fmt.Errorf("%w: %w", ErrNotWaiting, err)
		} else {
			return err
		}
	})
	if err != nil {
		return nil, err
	}
	more, err := s.admitLocked(ctx)
	return append(events, more...), err
}

func (s *Scheduler) move(ctx context.Context, id string, target func(*storage.Tx) (string, error)) ([]*pb.BrokerEvent, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, err
	}
	events, err := s.write(ctx, func(tx *storage.Tx) error {
		tx.ProjectEvent = s.project(s.ready)
		if _, err := tx.Job(id); err != nil {
			return err
		}
		before, err := target(tx)
		if err != nil {
			return err
		}
		if err := tx.MoveBefore(id, before); errors.Is(err, storage.ErrTransition) {
			return fmt.Errorf("%w: %w", ErrNotWaiting, err)
		} else if err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	more, err := s.admitLocked(ctx)
	return append(events, more...), err
}

// admitLocked commits normal admissions one transaction at a time until
// the policy admits nothing. Each decision is made inside the transaction
// that commits it.
func (s *Scheduler) admitLocked(ctx context.Context) ([]*pb.BrokerEvent, error) {
	var all []*pb.BrokerEvent
	for s.ready && !s.stopped {
		admitted := false
		p := &probe{s: s, ctx: durable(ctx)}
		events, err := s.write(ctx, func(tx *storage.Tx) error {
			tx.ProjectEvent = s.project(true)
			admitted = false
			state, err := s.state(&tx.Reader, true, p.sharing)
			if err != nil {
				return err
			}
			d := Decide(state)
			if d.Admit == "" {
				block := d.resourceBlock()
				if block != nil && !proto.Equal(block, s.lastResourceBlock) &&
					(block.GetCheck() != s.lastResourceBlock.GetCheck() || s.clock()-s.lastResourceEvent >= 5*time.Second) {
					return tx.RefreshStatus()
				}
				return nil
			}
			admitted = true
			s.lastAdmission = s.clock()
			return tx.Reserve(d.Admit, s.run, storage.Admission{BackfillHead: d.BackfillHead, Capacity: s.cfg.Capacity, FreeMemoryBytes: p.freeMemory()})
		})
		all = append(all, events...)
		if err != nil || !admitted {
			return all, err
		}
	}
	return all, nil
}

func (s *Scheduler) state(r *storage.Reader, ready bool, sharing func() Sharing) (State, error) {
	status, err := r.Status()
	if err != nil {
		return State{}, err
	}
	queue, err := r.Queue()
	if err != nil {
		return State{}, err
	}
	return s.stateOf(status, queue, ready, sharing), nil
}

func (s *Scheduler) stateOf(status *pb.BrokerStatus, queue *pb.Queue, ready bool, sharing func() Sharing) State {
	state := State{Capacity: s.cfg.Capacity, BackfillLimit: s.cfg.BackfillLimit, Ready: ready,
		Paused:      status.QueueMode == pb.QueueMode_QUEUE_MODE_PAUSED,
		Maintenance: status.QueueMode == pb.QueueMode_QUEUE_MODE_MAINTENANCE,
		Occupied:    status.Occupied, Sharing: sharing}
	for _, j := range queue.Jobs {
		state.Queue = append(state.Queue, Entry{JobID: j.JobId, Weight: j.Weight, Priority: j.Priority,
			Connected: j.RunnerConnected && s.streams[j.JobId] != nil, BypassCount: j.BackfillBypassCount})
	}
	return state
}

// RunResourceSampling runs the optional background sampler for the broker's
// lifetime. Admission still reads memory on demand.
func (s *Scheduler) RunResourceSampling(ctx context.Context) {
	sampler, ok := s.sampler.(interface {
		run(context.Context, func(), func(string, ...any))
	})
	if ok {
		sampler.run(ctx, func() {
			if err := s.refreshResourceSample(ctx); err != nil {
				s.warnf("publish resource sample availability: %v", err)
			}
		}, s.warnf)
	}
}

func (s *Scheduler) refreshResourceSample(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if ctx.Err() != nil || s.stopped {
		return nil
	}
	sample := (&probe{s: s, ctx: ctx}).read()
	hasLoad := sample != nil && !sample.LoadAverageUnavailable
	if s.lastPublishedLoad != hasLoad {
		_, err := s.write(ctx, func(tx *storage.Tx) error {
			tx.ProjectEvent = s.project(s.ready)
			return tx.RefreshStatus()
		})
		return err
	}
	return nil
}

// probe samples live resources at most once per decision, and only when a
// sharing check or admission record needs it.
type probe struct {
	s       *Scheduler
	ctx     context.Context
	sampled bool
	sample  *Sample
}

func (p *probe) read() *Sample {
	if !p.sampled {
		p.sampled = true
		ctx, cancel := context.WithTimeout(p.ctx, sampleTimeout)
		defer cancel()
		p.s.lastSample = nil
		if sample, err := p.s.sampler.Sample(ctx); err == nil && sample.TotalMemoryBytes > 0 {
			p.sample = &sample
			p.s.lastSample = &sample
		}
	}
	return p.sample
}

func (p *probe) sharing() Sharing {
	since := p.s.clock() - p.s.lastAdmission
	var sample *Sample
	if since >= p.s.cfg.Settle {
		sample = p.read()
	}
	return p.s.cfg.sharing(sample, since)
}

func (p *probe) freeMemory() *int64 {
	sample := p.read()
	if sample == nil {
		return nil
	}
	free := int64(min(sample.AvailableMemoryBytes, 1<<62))
	return &free
}

// WeightReport is the read-only automatic-weight report at the current
// capacity.
func (s *Scheduler) WeightReport(ctx context.Context) (*pb.WeightReport, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil {
		return nil, err
	}
	var report *pb.WeightReport
	err := s.store.View(ctx, func(r *storage.Reader) error {
		var err error
		report, err = r.WeightReport(s.cfg.Capacity, s.coresPerSlot())
		return err
	})
	return report, err
}
