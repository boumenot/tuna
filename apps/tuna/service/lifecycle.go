package service

import (
	"fmt"
	"strings"
	"sync"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// lifecycleLog writes one service-log line per committed job transition:
// submission, grant, start, cancellation request, runner reconnection and
// finish (including removal at grace expiry). It sees committed events only,
// in commit order, and tracks active jobs alone.
type lifecycleLog struct {
	mu   sync.Mutex
	logf func(string, ...any)
	jobs map[string]jobView
}

type jobView struct {
	state     pb.JobState
	connected bool
	cancel    bool
}

const maxLoggedCommand = 160

func newLifecycleLog(logf func(string, ...any)) *lifecycleLog {
	return &lifecycleLog{logf: logf, jobs: map[string]jobView{}}
}

func (l *lifecycleLog) observe(events []*pb.BrokerEvent) {
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, e := range events {
		if id := e.GetJobDeleted(); id != "" {
			delete(l.jobs, id)
		}
		if j := e.GetJobChanged(); j != nil {
			l.job(j, e.GetAt())
		}
	}
}

// job logs j's transitions. A job not yet tracked is new when its queue
// time is this commit's time; otherwise (after a broker restart) it is
// tracked from its current state without logging that state as a change.
func (l *lifecycleLog) job(j *pb.Job, at *timestamppb.Timestamp) {
	id := j.GetJobId()
	now := jobView{state: j.GetState(), connected: j.GetRunnerConnected(), cancel: j.CancelRequestedAt != nil}
	before, known := l.jobs[id]
	if now.state == pb.JobState_JOB_STATE_FINISHED {
		delete(l.jobs, id)
	} else {
		l.jobs[id] = now
	}
	if !known {
		if j.GetQueuedAt() == nil || at == nil || !proto.Equal(j.GetQueuedAt(), at) {
			return
		}
		l.logf("job %s submitted: %s", id, describeSubmission(j))
		before = jobView{state: pb.JobState_JOB_STATE_QUEUED}
	}
	if now.cancel && !before.cancel {
		reason := ""
		if r := j.GetCancelReason(); r != "" {
			reason = ": " + r
		}
		l.logf("job %s cancel requested%s", id, reason)
	}
	if now.state == pb.JobState_JOB_STATE_QUEUED && now.connected && !before.connected {
		l.logf("job %s runner connected", id)
	}
	if now.state == before.state {
		return
	}
	switch now.state {
	case pb.JobState_JOB_STATE_RESERVED:
		g := j.GetGrant()
		extra := ""
		if g.GetForced() {
			extra += ", forced"
		}
		if j.GetAdmittedByBackfill() {
			extra += ", backfill"
		}
		l.logf("job %s granted: weight %d%s", id, g.GetWeight(), extra)
	case pb.JobState_JOB_STATE_RUNNING:
		l.logf("job %s started: pid %d", id, j.GetProcess().GetPid())
	case pb.JobState_JOB_STATE_FINISHING:
		l.logf("job %s finishing", id)
	case pb.JobState_JOB_STATE_FINISHED:
		l.logf("job %s finished: %s", id, describeOutcome(j.GetOutcome()))
	}
}

func describeSubmission(j *pb.Job) string {
	parts := []string{fmt.Sprintf("weight %d", j.GetWeight()), fmt.Sprintf("attempt %d", j.GetAttempt())}
	if a := j.GetAttribution(); a != nil {
		if a.GetRepository() != "" {
			parts = append(parts, "repository "+a.GetRepository())
		}
		if a.GetAgentSession() != "" {
			parts = append(parts, "session "+a.GetAgentSession())
		}
	}
	command := j.GetCommand()
	if len(command) > maxLoggedCommand {
		command = command[:maxLoggedCommand] + "…"
	}
	parts = append(parts, fmt.Sprintf("command %q", command))
	return strings.Join(parts, ", ")
}

func describeOutcome(o *pb.Outcome) string {
	if o == nil {
		return "no outcome"
	}
	s := strings.ToLower(strings.TrimPrefix(o.GetKind().String(), "OUTCOME_KIND_"))
	if o.ExitCode != nil {
		s += fmt.Sprintf(" %d", o.GetExitCode())
	}
	if o.SignalName != nil {
		s += " " + o.GetSignalName()
	}
	if o.GetDetail() != "" {
		s += " (" + o.GetDetail() + ")"
	}
	return s
}
