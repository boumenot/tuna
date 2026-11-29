//go:build windows

package scheduler

import (
	"context"
	"errors"
	"syscall"

	"github.com/boumenot/tuna/apps/tuna/storage"
)

type terminationState struct{}

func (s *Scheduler) Terminate(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.usable(false); err != nil || !s.ready || s.terminator == nil {
		return err
	}
	var failures []error
	err := s.store.View(ctx, func(r *storage.Reader) error {
		jobs, err := r.ActiveJobs()
		if err != nil {
			return err
		}
		for _, job := range jobs {
			if job.BrokerTermination == nil {
				continue
			}
			res, err := r.Reservation(job.JobId)
			if errors.Is(err, storage.ErrNotFound) {
				continue
			}
			if err != nil {
				return err
			}
			if res.ReleasedAt != nil {
				continue
			}
			if s.containment == nil {
				failures = append(failures, errors.New("Windows containment registry is unavailable"))
				continue
			}
			if err := s.containment.Terminate(ctx, job, res.ContainmentRef); err != nil {
				failures = append(failures, err)
				continue
			}
			processes, err := r.Processes(job.JobId)
			if err != nil {
				return err
			}
			for _, p := range processes {
				if p.Role == "runner" || p.ExitedVerifiedAt != nil {
					continue
				}
				err := s.terminator.Signal(ctx, p.Identity, syscall.SIGKILL)
				if err != nil && !errors.Is(err, ErrSignalMismatch) {
					failures = append(failures, err)
				}
			}
		}
		return nil
	})
	return errors.Join(err, errors.Join(failures...))
}
