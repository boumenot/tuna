// Package supervisor keeps one broker running for hosts whose per-user
// service manager does not restart it. On Windows a Task Scheduler logon task
// runs `tuna supervise`, which restarts `tuna service` like launchd KeepAlive.
package supervisor

import (
	"context"
	"errors"
	"io/fs"
	"os"
	"time"
)

const (
	// Throttle is the minimum interval between broker starts, matching the
	// launchd agent's ThrottleInterval.
	Throttle = 30 * time.Second
	// MaxLogBytes is the size at which the log moves to LOG.1 before a start.
	MaxLogBytes = 8 << 20
)

// Options configures one supervisor.
type Options struct {
	// Log is the absolute path receiving broker output and supervisor events.
	Log string
	// ServiceArgs are validated `tuna service` options.
	ServiceArgs []string
}

// Loop runs start until ctx ends. start launches the broker and waits for its
// exit code. Every exit, including success, schedules a restart no sooner than
// throttle after the previous start; the broker never picks another port.
func Loop(ctx context.Context, start func() (int, error), throttle time.Duration,
	now func() time.Time, sleep func(context.Context, time.Duration) bool, logf func(string, ...any)) {
	for ctx.Err() == nil {
		started := now()
		code, err := start()
		if err != nil {
			logf("cannot start broker: %v", err)
		} else {
			logf("broker exited with code %d", code)
		}
		delay := max(throttle-now().Sub(started), 0)
		logf("restarting broker in %s", delay.Round(time.Second))
		if !sleep(ctx, delay) {
			return
		}
	}
}

// Sleep waits for d or until ctx ends, reporting whether the full delay passed.
func Sleep(ctx context.Context, d time.Duration) bool {
	timer := time.NewTimer(d)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-timer.C:
		return true
	}
}

// RotateLog replaces LOG.1 with path once path exceeds limit bytes. Call it
// only while no process holds the log open.
func RotateLog(path string, limit int64) error {
	info, err := os.Stat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	if info.Size() <= limit {
		return nil
	}
	if err := os.Remove(path + ".1"); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return os.Rename(path, path+".1")
}
