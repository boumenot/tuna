// Package scheduler implements the normal-admission policy and queue
// controls on top of transactional storage. It decides and commits
// reservations; it does not launch, signal or release processes.
package scheduler

import (
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

// Entry is one waiting job in durable queue order.
type Entry struct {
	JobID       string
	Weight      uint32 // requested; admission uses EffectiveWeight
	Priority    int32
	Connected   bool // registered by the current stream of its runner
	BypassCount uint32
}

// Sharing is the result of the live sharing checks (settling, free memory
// and CPU load) for admitting work alongside an occupied reservation.
type Sharing struct {
	Allowed bool
	Block   *pb.ResourceBlock
}

// State is everything one normal-admission decision may depend on.
type State struct {
	Capacity      uint32
	BackfillLimit uint32
	Ready         bool
	Paused        bool // queue mode is PAUSED
	Maintenance   bool // queue mode is MAINTENANCE: nothing is admitted
	// Occupied includes forced and unreconciled reservations and may exceed
	// Capacity.
	Occupied uint32
	Queue    []Entry
	// Sharing is evaluated lazily, at most once, and only when the candidate
	// would not run alone.
	Sharing func() Sharing
}

// Decision is the single next normal admission, if any, and the reason the
// head is not being admitted.
type Decision struct {
	Admit        string
	BackfillHead string // set when Admit bypasses a capacity-blocked head
	Head         string // the first queued job
	HeadBlocked  pb.BlockedReason
	Sharing      *Sharing // evaluated sharing result, when consulted
}

func (d Decision) resourceBlock() *pb.ResourceBlock {
	if d.HeadBlocked == pb.BlockedReason_BLOCKED_REASON_RESOURCE_CHECK && d.Sharing != nil {
		return d.Sharing.Block
	}
	return nil
}

// Decide applies weighted priority order with bounded capacity-only backfill
// to effective weights. The first queued job is the head; a disconnected
// head blocks; a disconnected follower is skipped and keeps its place.
func Decide(s State) Decision {
	var d Decision
	if len(s.Queue) == 0 {
		return d
	}
	h := s.Queue[0]
	d.Head = h.JobID
	switch {
	case !s.Ready:
		d.HeadBlocked = pb.BlockedReason_BLOCKED_REASON_RECOVERING
		return d
	case s.Maintenance:
		d.HeadBlocked = pb.BlockedReason_BLOCKED_REASON_MAINTENANCE
		return d
	case s.Paused:
		d.HeadBlocked = pb.BlockedReason_BLOCKED_REASON_PAUSED
		return d
	case !h.Connected:
		d.HeadBlocked = pb.BlockedReason_BLOCKED_REASON_RUNNER_DISCONNECTED
		return d
	}
	var free uint32
	if s.Occupied < s.Capacity {
		free = s.Capacity - s.Occupied
	}
	sharingAllowed := func() bool {
		// A job running alone is exempt from the sharing checks.
		if s.Occupied == 0 {
			return true
		}
		if d.Sharing == nil {
			result := Sharing{Block: &pb.ResourceBlock{Check: pb.ResourceBlock_SAMPLE_UNAVAILABLE}}
			if s.Sharing != nil {
				result = s.Sharing()
			}
			d.Sharing = &result
		}
		return d.Sharing.Allowed
	}
	if EffectiveWeight(h.Weight, s.Capacity) <= free {
		if sharingAllowed() {
			d.Admit = h.JobID
			return d
		}
		d.HeadBlocked = pb.BlockedReason_BLOCKED_REASON_RESOURCE_CHECK
		return d
	}
	d.HeadBlocked = pb.BlockedReason_BLOCKED_REASON_INSUFFICIENT_SLOTS
	if h.BypassCount >= s.BackfillLimit {
		return d
	}
	for _, e := range s.Queue[1:] {
		if !e.Connected || EffectiveWeight(e.Weight, s.Capacity) > free {
			continue
		}
		// Sharing checks are not weight-specific: if the earliest eligible
		// follower fails them, every later follower would too.
		if sharingAllowed() {
			d.Admit = e.JobID
			d.BackfillHead = h.JobID
		}
		return d
	}
	return d
}

// QueueState derives the operational queue state from s and its decision d,
// with the contract's precedence after ERROR, which the broker reports only
// when durable state cannot be read: RECOVERING, MAINTENANCE, PAUSED,
// BLOCKED, RUNNING, IDLE. A blocked head is not BLOCKED while backfill admits a follower.
func QueueState(s State, d Decision) pb.QueueState {
	switch {
	case !s.Ready:
		return pb.QueueState_QUEUE_STATE_RECOVERING
	case s.Maintenance:
		return pb.QueueState_QUEUE_STATE_MAINTENANCE
	case s.Paused:
		return pb.QueueState_QUEUE_STATE_PAUSED
	case len(s.Queue) > 0 && d.Admit == "":
		return pb.QueueState_QUEUE_STATE_BLOCKED
	case s.Occupied > 0 || d.Admit != "":
		return pb.QueueState_QUEUE_STATE_RUNNING
	}
	return pb.QueueState_QUEUE_STATE_IDLE
}

// EffectiveWeight is the number of slots a job with the requested weight
// occupies: its weight, clamped to the current capacity. A job above
// capacity therefore needs, and holds, every slot.
func EffectiveWeight(weight, capacity uint32) uint32 { return min(weight, capacity) }
