//go:build !windows && !linux

package procid

import (
	"errors"
	"fmt"
	"os"
	"syscall"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

func Signal(p *pb.ProcessIdentity, sig syscall.Signal) error {
	expected, err := expectedStart(p)
	if err != nil {
		return err
	}
	if err := currentBootMatches(p); err != nil {
		return err
	}
	boot, err := bootTime()
	if err != nil {
		return fmt.Errorf("read boot time: %w", err)
	}
	pid := int(p.Pid)
	before, err := inspect(pid)
	if err != nil {
		return err
	}
	if err := before.check(expected, boot, uint32(os.Getuid()), uint32(os.Geteuid())); err != nil {
		return err
	}
	if err := kill(pid, sig); err != nil {
		if errors.Is(err, syscall.ESRCH) {
			return fmt.Errorf("%w: the PID disappeared before the signal", ErrMismatch)
		}
		return fmt.Errorf("signal PID %d: %w", pid, err)
	}
	if after, err := inspect(pid); err == nil && after.state != Absent && after.start != expected {
		return fmt.Errorf("%w: PID %d now has a different start time", ErrRedirected, pid)
	}
	return nil
}
