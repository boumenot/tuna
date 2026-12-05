//go:build !windows

package scheduler

import (
	"context"
	"errors"
	"fmt"
	"syscall"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/storage"
)

// MaxFreezeRounds bounds how many takeover passes wait for discovery to
// settle, stopping newly found processes, before the broker kills the
// tracked processes anyway.
const MaxFreezeRounds = 10

type terminationState struct {
	stopped  map[probeIdentity]bool
	freezeAt uint64 // discovery generation when the last process was stopped
	rounds   int    // takeover passes before killing
	killing  bool
	logged   map[string]bool
}

type terminationTarget struct {
	job       *pb.Job
	ref       string
	processes []storage.Process
}

type signalResult struct {
	jobID    string
	identity probeIdentity
	sig      syscall.Signal
	err      error
}

// Terminate force-stops the tracked processes of jobs the broker has taken
// over. It first stops every known process so a parent cannot start new
// children, waits for a discovery pass that finds no new process (or for
// MaxFreezeRounds passes), and then kills them all. It writes nothing: the
// reservation is released only by Reconcile after every tracked process is
// verified exited. The runner process is never signalled.
func (s *Scheduler) Terminate(ctx context.Context) error {
	s.mu.Lock()
	if err := s.usable(false); err != nil || !s.ready || s.terminator == nil {
		s.mu.Unlock()
		return err
	}
	var targets []terminationTarget
	err := s.store.View(ctx, func(r *storage.Reader) error {
		jobs, err := r.ActiveJobs()
		if err != nil {
			return err
		}
		for _, j := range jobs {
			if j.BrokerTermination == nil {
				continue
			}
			res, err := r.Reservation(j.JobId)
			if errors.Is(err, storage.ErrNotFound) {
				continue
			}
			if err != nil {
				return err
			}
			if res.ReleasedAt != nil {
				continue
			}
			processes, err := r.Processes(j.JobId)
			if err != nil {
				return err
			}
			target := terminationTarget{job: j, ref: res.ContainmentRef}
			for _, p := range processes {
				if p.Role != "runner" && p.ExitedVerifiedAt == nil {
					target.processes = append(target.processes, p)
				}
			}
			targets = append(targets, target)
		}
		return nil
	})
	if err != nil {
		s.mu.Unlock()
		return fmt.Errorf("read takeover targets: %w", err)
	}
	active := make(map[string]bool, len(targets))
	type plan struct {
		jobID     string
		sig       syscall.Signal
		processes []storage.Process
	}
	var plans []plan
	var contained []terminationTarget
	for _, target := range targets {
		id := target.job.JobId
		active[id] = true
		state, ok := s.termination[id]
		if !ok {
			state = &terminationState{stopped: map[probeIdentity]bool{}, logged: map[string]bool{}}
			s.termination[id] = state
		}
		if s.containment != nil && target.ref != "" {
			// Killing the job's containment is atomic with respect to forks,
			// so no freeze is needed; tracked processes that left it are
			// still killed by identity below.
			contained = append(contained, target)
			state.killing = true
		}
		var fresh []storage.Process
		for _, p := range target.processes {
			if !state.stopped[probeKey(p)] {
				fresh = append(fresh, p)
			}
		}
		discovery := s.discovery[id]
		settled := discovery.ready && !discovery.inFlight && discovery.generation > state.freezeAt
		if !state.killing {
			state.rounds++
			switch {
			case len(fresh) > 0 && state.rounds < MaxFreezeRounds:
				state.freezeAt = discovery.generation
				plans = append(plans, plan{jobID: id, sig: syscall.SIGSTOP, processes: fresh})
				continue
			case len(fresh) == 0 && !settled && state.rounds < MaxFreezeRounds:
				continue
			}
			state.killing = true
		}
		if len(target.processes) > 0 {
			plans = append(plans, plan{jobID: id, sig: syscall.SIGKILL, processes: target.processes})
		}
	}
	for id := range s.termination {
		if !active[id] {
			delete(s.termination, id)
		}
	}
	terminator, containment := s.terminator, s.containment
	s.mu.Unlock()

	containmentErrs := make(map[string]error, len(contained))
	for _, target := range contained {
		containmentErrs[target.job.JobId] = containment.Terminate(ctx, target.job, target.ref)
	}
	var results []signalResult
	for _, plan := range plans {
		for _, p := range plan.processes {
			err := terminator.Signal(ctx, p.Identity, plan.sig)
			results = append(results, signalResult{jobID: plan.jobID, identity: probeKey(p), sig: plan.sig, err: err})
		}
	}

	s.mu.Lock()
	var messages []string
	for id, err := range containmentErrs {
		state, ok := s.termination[id]
		if !ok {
			continue
		}
		key, message := "containment/killed", fmt.Sprintf("job %s: takeover killed the job's containment", id)
		if err != nil {
			key, message = "containment/failed/"+err.Error(), fmt.Sprintf("job %s: takeover could not kill the job's containment: %v", id, err)
		}
		if !state.logged[key] {
			state.logged[key] = true
			messages = append(messages, message+"; reservation remains held until exit is verified")
		}
	}
	for _, r := range results {
		state, ok := s.termination[r.jobID]
		if !ok {
			continue
		}
		if r.sig == syscall.SIGSTOP && (r.err == nil || errors.Is(r.err, ErrSignalMismatch)) {
			state.stopped[r.identity] = true
		}
		outcome := "sent"
		if errors.Is(r.err, ErrSignalMismatch) {
			outcome = "skipped"
		} else if r.err != nil {
			outcome = "failed"
		}
		key := fmt.Sprintf("%d/%d/%s/%d/%s", r.identity.pid, r.identity.start, r.identity.boot, r.sig, outcome)
		if state.logged[key] {
			continue
		}
		state.logged[key] = true
		message := fmt.Sprintf("job %s: takeover %s %s to %s process (PID %d, start %d)",
			r.jobID, outcome, signalName(r.sig), r.identity.role, r.identity.pid, r.identity.start)
		if r.err != nil {
			message += fmt.Sprintf(": %v", r.err)
		}
		messages = append(messages, message+"; reservation remains held until exit is verified")
	}
	s.mu.Unlock()
	for _, message := range messages {
		s.warnf("%s", message)
	}
	return nil
}

func signalName(sig syscall.Signal) string {
	switch sig {
	case syscall.SIGSTOP:
		return "SIGSTOP"
	case syscall.SIGKILL:
		return "SIGKILL"
	}
	return sig.String()
}
