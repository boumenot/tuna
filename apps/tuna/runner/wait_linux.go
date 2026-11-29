//go:build linux

package runner

import (
	"errors"
	"fmt"
	"time"

	"golang.org/x/sys/unix"
)

// observeRootExit waits for the unreaped child to exit without reaping it,
// so the zombie keeps its PID until os/exec collects the outcome. The child
// cannot be reaped by anyone else, so its PID cannot be reused while the
// pidfd is opened.
func observeRootExit(pid int) (time.Time, error) {
	fd, err := unix.PidfdOpen(pid, 0)
	if err != nil {
		return time.Time{}, fmt.Errorf("open root pidfd: %w", err)
	}
	defer unix.Close(fd)
	for {
		var info unix.Siginfo
		err := unix.Waitid(unix.P_PIDFD, fd, &info, unix.WEXITED|unix.WNOWAIT, nil)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return time.Time{}, fmt.Errorf("wait for root exit: %w", err)
		}
		return time.Now(), nil
	}
}
