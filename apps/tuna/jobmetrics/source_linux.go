//go:build linux

package jobmetrics

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/boumenot/tuna/apps/tuna/procid"
)

// LinuxSource samples certified process identities and reads each
// process's CPU time and RSS from /proc, keyed by its start time.
type LinuxSource struct {
	table func() ([]procid.Entry, error)
	usage func(pid, start int64) (cpuNs, rssBytes int64, err error)
}

func DefaultSource() Source { return LinuxSource{} }

func (s LinuxSource) Snapshot(ctx context.Context) (Snapshot, error) {
	if err := ctx.Err(); err != nil {
		return Snapshot{}, err
	}
	table, usage := s.table, s.usage
	if table == nil {
		table = procid.Table
	}
	if usage == nil {
		usage = procid.Usage
	}
	before, err := table()
	if err != nil {
		return Snapshot{}, fmt.Errorf("enumerate processes: %w", err)
	}
	if len(before) == 0 {
		return Snapshot{}, errors.New("enumerate processes: empty process table")
	}
	type reading struct {
		cpu, rss int64
		err      error
	}
	readings := make([]reading, len(before))
	for i, e := range before {
		readings[i].cpu, readings[i].rss, readings[i].err = usage(e.PID, e.StartTimeUnixNs)
	}
	after, afterErr := table()
	if afterErr == nil && len(after) == 0 {
		afterErr = errors.New("empty process table")
	}
	later := make(map[int64]procid.Entry, len(after))
	duplicates := make(map[int64]bool)
	for _, e := range after {
		if _, ok := later[e.PID]; ok {
			duplicates[e.PID] = true
		}
		later[e.PID] = e
	}
	var result Snapshot
	if afterErr != nil {
		result.IdentityFailure = afterErr.Error()
		result.IncompletenessReason = "process identity verification: " + afterErr.Error()
	}
	var gaps []string
	for i, e := range before {
		observation := Process{Identity: Identity{PID: e.PID, StartTimeUnixNs: e.StartTimeUnixNs, BootID: e.BootID}, ParentPID: e.ParentPID}
		current, found := later[e.PID]
		r := readings[i]
		switch {
		case afterErr != nil:
			observation.Problem = "process identity could not be verified"
			observation.Unstable = true
		case !found || duplicates[e.PID] || current.StartTimeUnixNs != e.StartTimeUnixNs || current.BootID != e.BootID || current.ParentPID != e.ParentPID:
			observation.Problem = "process identity or parent changed during sampling"
			observation.Unstable = true
		case e.Zombie || current.Zombie:
			observation.Problem = "process exited during sampling"
			observation.Unstable = true
		case errors.Is(r.err, procid.ErrMismatch):
			observation.Problem = "process identity changed during sampling"
			observation.Unstable = true
		case r.err != nil:
			observation.Problem = "process metrics could not be read: " + r.err.Error()
			if len(gaps) == 0 {
				gaps = append(gaps, "process metrics: "+r.err.Error())
			}
		default:
			cpu, rss := r.cpu, r.rss
			observation.CPUTimeNs, observation.RSSBytes = &cpu, &rss
		}
		result.Processes = append(result.Processes, observation)
	}
	if len(gaps) > 0 && result.IncompletenessReason == "" {
		result.IncompletenessReason = strings.Join(gaps, "; ")
	}
	return result, nil
}
