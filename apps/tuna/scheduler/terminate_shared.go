package scheduler

import (
	"context"
	"syscall"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"github.com/boumenot/tuna/apps/tuna/storage"
)

// A successful Signal is not exit evidence; release still requires the probe.
type ProcessTerminator interface {
	Signal(context.Context, *pb.ProcessIdentity, syscall.Signal) error
}

var ErrSignalMismatch = procid.ErrMismatch

func probeKey(p storage.Process) probeIdentity {
	return probeIdentity{role: p.Role, pid: p.Identity.GetPid(), start: startNanos(p.Identity), boot: p.Identity.GetBootId()}
}
