//go:build linux

package procid

import (
	"bytes"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/user"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"golang.org/x/sys/unix"
)

// clockTicks is x86-64 USER_HZ, the unit of /proc/<pid>/stat start times.
const (
	clockTicks = 100
	tickNanos  = int64(time.Second) / clockTicks
	// certifyBatch bounds the pidfds a certified table read holds at once.
	certifyBatch = 256
)

// linuxOS is the kernel surface used for identities, replaced in tests.
type linuxOS interface {
	pidfdOpen(pid int) (int, error)
	pidfdSignal(fd int, sig syscall.Signal) error
	pidfdReadable(fd int) (bool, error)
	closeFD(fd int) error
	readFile(path string) ([]byte, error)
	boottime() (int64, error)
	sleep(time.Duration)
	listPIDs() ([]int, error)
	anchor() (int64, error)
}

var system linuxOS = &kernel{}

func bootIdentity() (string, error) {
	raw, err := system.readFile("/proc/sys/kernel/random/boot_id")
	if err != nil {
		return "", err
	}
	id := string(bytes.TrimSpace(raw))
	if !validBootID(id) {
		return "", fmt.Errorf("malformed boot ID %q", id)
	}
	return id, nil
}

// stat is the part of /proc/<pid>/stat and status used for identity.
type stat struct {
	ticks      int64
	ppid       int64
	zombie     bool
	ruid, euid uint32
}

// bound is an open pidfd plus the /proc observation read after opening it.
type bound struct {
	pid   int
	fd    int
	stat  stat
	start int64
	state State
}

func (b *bound) close() {
	if b.fd >= 0 {
		_ = system.closeFD(b.fd)
		b.fd = -1
	}
}

func notFound(err error) bool {
	return errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ESRCH)
}

// bind opens a pidfd before reading /proc, so the observation describes the
// pidfd's process: ESRCH is absence, as is EINVAL (a positive PID that is
// not a thread-group leader, so no process holds it: a process keeps its PID
// as its group ID for life), and an unreadable /proc entry is exit only if
// the pidfd is readable. Anything else fails closed.
func bind(pid int, uids bool) (bound, error) {
	if pid <= 0 {
		return bound{fd: -1}, fmt.Errorf("invalid pid %d", pid)
	}
	anchor, err := system.anchor()
	if err != nil {
		return bound{fd: -1}, fmt.Errorf("process start anchor: %w", err)
	}
	fd, err := system.pidfdOpen(pid)
	if errors.Is(err, syscall.ESRCH) || errors.Is(err, syscall.EINVAL) {
		return bound{fd: -1, state: Absent}, nil
	}
	if err != nil {
		return bound{fd: -1}, fmt.Errorf("pidfd_open %d: %w", pid, err)
	}
	b := bound{pid: pid, fd: fd}
	s, err := readStat(pid, uids)
	if notFound(err) {
		readable, pollErr := system.pidfdReadable(fd)
		if pollErr == nil && readable {
			b.close()
			return bound{fd: -1, state: Absent}, nil
		}
		err = errors.Join(fmt.Errorf("/proc/%d is hidden while the process may be live", pid), err, pollErr)
	}
	if err != nil {
		b.close()
		return bound{fd: -1}, err
	}
	b.stat, b.start, b.state = s, anchor+s.ticks*tickNanos, Live
	if s.zombie {
		b.state = Zombie
	}
	return b, nil
}

func readStat(pid int, uids bool) (stat, error) {
	data, err := system.readFile("/proc/" + strconv.Itoa(pid) + "/stat")
	if err != nil {
		return stat{}, err
	}
	s, err := parseStat(data)
	if err != nil || !uids {
		return s, err
	}
	status, err := system.readFile("/proc/" + strconv.Itoa(pid) + "/status")
	if err != nil {
		return stat{}, err
	}
	s.ruid, s.euid, err = parseUIDs(status)
	return s, err
}

// parseStat reads fields after the last ')' so a command name containing
// spaces or parentheses cannot shift them.
func parseStat(data []byte) (stat, error) {
	fields, err := statFields(data)
	if err != nil {
		return stat{}, err
	}
	ppid, err1 := strconv.ParseInt(string(fields[1]), 10, 64)
	ticks, err2 := strconv.ParseInt(string(fields[19]), 10, 64)
	if err1 != nil || err2 != nil || ppid < 0 || ticks < 0 || ticks > (1<<62)/tickNanos {
		return stat{}, errors.New("malformed /proc stat fields")
	}
	return stat{ticks: ticks, ppid: ppid, zombie: fields[0][0] == 'Z' || fields[0][0] == 'X'}, nil
}

// statFields returns the fields starting at field 3 (state).
func statFields(data []byte) ([][]byte, error) {
	end := bytes.LastIndexByte(data, ')')
	if end < 0 {
		return nil, errors.New("malformed /proc stat")
	}
	fields := bytes.Fields(data[end+1:])
	if len(fields) < 22 || len(fields[0]) != 1 {
		return nil, errors.New("malformed /proc stat")
	}
	return fields, nil
}

func parseUIDs(status []byte) (ruid, euid uint32, err error) {
	for _, line := range bytes.Split(status, []byte("\n")) {
		rest, ok := bytes.CutPrefix(line, []byte("Uid:"))
		if !ok {
			continue
		}
		f := bytes.Fields(rest)
		if len(f) < 2 {
			break
		}
		r, err1 := strconv.ParseUint(string(f[0]), 10, 32)
		e, err2 := strconv.ParseUint(string(f[1]), 10, 32)
		if err1 != nil || err2 != nil {
			break
		}
		return uint32(r), uint32(e), nil
	}
	return 0, 0, errors.New("malformed /proc status Uid line")
}

// waitPastTick returns once CLOCK_BOOTTIME is in a later tick than ticks.
func waitPastTick(ticks int64) error {
	for range 1000 {
		now, err := system.boottime()
		if err != nil {
			return fmt.Errorf("read CLOCK_BOOTTIME: %w", err)
		}
		if now/tickNanos > ticks {
			return nil
		}
		system.sleep(time.Duration((ticks+1)*tickNanos - now))
	}
	return errors.New("CLOCK_BOOTTIME did not advance past the start tick")
}

// stillHeld reports whether the pidfd's process is unreaped. EPERM proves the
// process exists even though this user may not signal it.
func stillHeld(fd int) (bool, error) {
	err := system.pidfdSignal(fd, 0)
	switch {
	case err == nil || errors.Is(err, syscall.EPERM):
		return true, nil
	case errors.Is(err, syscall.ESRCH):
		return false, nil
	}
	return false, err
}

func observe(pid int) (int64, State, error) {
	b, err := bind(pid, false)
	b.close()
	return b.start, b.state, err
}

// certify observes pid and returns a start key that only this incarnation
// can hold: the pidfd's process held the PID in a tick later than its start
// tick, so any later holder of the PID has a greater key. A process reaped
// before certification is reported absent, since its key must not be used.
func certify(pid int) (int64, State, error) {
	b, err := bind(pid, false)
	defer b.close()
	if err != nil || b.state == Absent {
		return 0, b.state, err
	}
	if err := waitPastTick(b.stat.ticks); err != nil {
		return 0, Absent, err
	}
	held, err := stillHeld(b.fd)
	if err != nil {
		return 0, Absent, fmt.Errorf("certify pid %d: %w", pid, err)
	}
	if !held {
		return 0, Absent, nil
	}
	return b.start, b.state, nil
}

// Signal sends sig only through a pidfd bound to the recorded incarnation,
// so there is no check-to-signal race.
func Signal(p *pb.ProcessIdentity, sig syscall.Signal) error {
	expected, err := expectedStart(p)
	if err != nil {
		return err
	}
	if err := currentBootMatches(p); err != nil {
		return err
	}
	boot, err := system.anchor()
	if err != nil {
		return fmt.Errorf("process start anchor: %w", err)
	}
	b, err := bind(int(p.Pid), true)
	defer b.close()
	if err != nil {
		return err
	}
	f := fingerprint{start: b.start, state: b.state, ruid: b.stat.ruid, euid: b.stat.euid}
	if err := f.check(expected, boot, uint32(os.Getuid()), uint32(os.Geteuid())); err != nil {
		return err
	}
	if err := system.pidfdSignal(b.fd, sig); err != nil {
		if errors.Is(err, syscall.ESRCH) {
			return fmt.Errorf("%w: the process was reaped before the signal", ErrMismatch)
		}
		return fmt.Errorf("signal PID %d: %w", p.Pid, err)
	}
	return nil
}

// table returns only certified entries; a process reaped or hidden during
// the read is omitted, which is never evidence that it exited.
func table() ([]Entry, error) {
	pids, err := system.listPIDs()
	if err != nil {
		return nil, err
	}
	entries := make([]Entry, 0, len(pids))
	for len(pids) > 0 {
		n := min(len(pids), certifyBatch)
		batch, err := certifyTable(pids[:n])
		if err != nil {
			return nil, err
		}
		entries = append(entries, batch...)
		pids = pids[n:]
	}
	return entries, nil
}

func certifyTable(pids []int) ([]Entry, error) {
	held := make([]bound, 0, len(pids))
	defer func() {
		for i := range held {
			held[i].close()
		}
	}()
	latest := int64(-1)
	for _, pid := range pids {
		b, err := bind(pid, false)
		if err != nil || b.state == Absent {
			b.close()
			if errors.Is(err, errAnchor) {
				return nil, err
			}
			continue
		}
		held = append(held, b)
		latest = max(latest, b.stat.ticks)
	}
	if len(held) == 0 {
		return nil, nil
	}
	if err := waitPastTick(latest); err != nil {
		return nil, err
	}
	entries := make([]Entry, 0, len(held))
	for _, b := range held {
		if ok, err := stillHeld(b.fd); err != nil || !ok {
			continue
		}
		entries = append(entries, Entry{PID: int64(b.pid), StartTimeUnixNs: b.start, ParentPID: b.stat.ppid, Zombie: b.state == Zombie})
	}
	return entries, nil
}

// errAnchor wraps anchor failures so a table read fails instead of
// silently omitting every process.
var errAnchor = errors.New("process start anchor is unavailable")

// kernel is the real Linux implementation of linuxOS.
type kernel struct {
	mu          sync.Mutex
	anchorValue int64
}

func (*kernel) pidfdOpen(pid int) (int, error) { return unix.PidfdOpen(pid, 0) }
func (*kernel) pidfdSignal(fd int, sig syscall.Signal) error {
	return unix.PidfdSendSignal(fd, sig, nil, 0)
}
func (*kernel) pidfdReadable(fd int) (bool, error) {
	fds := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}
	for {
		n, err := unix.Poll(fds, 0)
		if errors.Is(err, syscall.EINTR) {
			continue
		}
		return n == 1 && fds[0].Revents&unix.POLLIN != 0, err
	}
}
func (*kernel) closeFD(fd int) error                 { return unix.Close(fd) }
func (*kernel) readFile(path string) ([]byte, error) { return os.ReadFile(path) }
func (*kernel) boottime() (int64, error) {
	var ts unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_BOOTTIME, &ts); err != nil {
		return 0, err
	}
	return ts.Nano(), nil
}
func (*kernel) sleep(d time.Duration) { time.Sleep(d) }
func (*kernel) listPIDs() ([]int, error) {
	dir, err := os.ReadDir("/proc")
	if err != nil {
		return nil, err
	}
	pids := make([]int, 0, len(dir))
	for _, entry := range dir {
		if pid, err := strconv.Atoi(entry.Name()); err == nil && pid > 0 {
			pids = append(pids, pid)
		}
	}
	return pids, nil
}

// anchor returns this boot's shared start-key anchor, caching only success.
func (k *kernel) anchor() (int64, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.anchorValue > 0 {
		return k.anchorValue, nil
	}
	if err := sameProcNamespace(); err != nil {
		return 0, errors.Join(errAnchor, err)
	}
	dir, err := anchorDir()
	if err != nil {
		return 0, errors.Join(errAnchor, err)
	}
	id, err := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if err != nil {
		return 0, errors.Join(errAnchor, err)
	}
	bootID := string(bytes.TrimSpace(id))
	current, err := namespaces()
	if err != nil {
		return 0, errors.Join(errAnchor, err)
	}
	if err := checkNamespaces(dir, bootID, current); err != nil {
		return 0, errors.Join(errAnchor, err)
	}
	value, err := loadAnchor(dir, bootID, btime)
	if err != nil {
		return 0, errors.Join(errAnchor, err)
	}
	k.anchorValue = value
	return value, nil
}

// anchorDir resolves the account's anchor directory; tests replace it.
var anchorDir = func() (string, error) {
	account, err := user.LookupId(strconv.Itoa(os.Getuid()))
	if err != nil {
		return "", fmt.Errorf("look up account: %w", err)
	}
	if account.HomeDir == "" || !filepath.IsAbs(account.HomeDir) {
		return "", errors.New("account has no absolute home directory")
	}
	return AnchorDir(account.HomeDir), nil
}

// namespaces names this process's PID and time namespaces. PIDs are
// namespace-relative and start ticks are offset by the time namespace, so
// identities agree only between processes that share both.
func namespaces() (string, error) {
	pid, err := os.Readlink("/proc/self/ns/pid")
	if err != nil {
		return "", fmt.Errorf("read PID namespace: %w", err)
	}
	clock, err := os.Readlink("/proc/self/ns/time")
	if errors.Is(err, fs.ErrNotExist) {
		clock = "time:none"
	} else if err != nil {
		return "", fmt.Errorf("read time namespace: %w", err)
	}
	return pid + " " + clock, nil
}

// checkNamespaces publishes the first reader's namespaces for bootID, like
// the anchor, and rejects a process in any other PID or time namespace: its
// PIDs and start keys would name different processes to the broker.
func checkNamespaces(dir, bootID, current string) error {
	if !validBootID(bootID) {
		return fmt.Errorf("malformed boot id %q", bootID)
	}
	published, err := publishOnce(dir, bootID+".ns", func() (string, error) { return current + "\n", nil })
	if err != nil {
		return err
	}
	if got := strings.TrimSpace(published); got != current {
		return fmt.Errorf("this process runs in namespaces %q but this boot's Tuna processes use %q; runners, brokers and jobs must share one PID and time namespace", current, got)
	}
	return nil
}

// AnchorDir is where per-boot start-key anchors live under the account
// home: the Linux account default data directory, independent of HOME,
// XDG variables and a configured data directory.
func AnchorDir(home string) string {
	return filepath.Join(home, ".local", "state", "tuna", "linux-boot")
}

// sameProcNamespace rejects a /proc mounted for another PID namespace.
func sameProcNamespace() error {
	self, err := os.Readlink("/proc/self")
	if err != nil {
		return err
	}
	if self != strconv.Itoa(os.Getpid()) {
		return fmt.Errorf("/proc belongs to another PID namespace (self is %q)", self)
	}
	return nil
}

func btime() (int64, error) {
	data, err := os.ReadFile("/proc/stat")
	if err != nil {
		return 0, err
	}
	return parseBtime(data)
}

func parseBtime(data []byte) (int64, error) {
	for _, line := range bytes.Split(data, []byte("\n")) {
		if rest, ok := bytes.CutPrefix(line, []byte("btime ")); ok {
			seconds, err := strconv.ParseInt(string(bytes.TrimSpace(rest)), 10, 64)
			if err != nil || seconds <= 0 || seconds > (1<<62)/int64(time.Second) {
				break
			}
			return seconds * int64(time.Second), nil
		}
	}
	return 0, errors.New("malformed /proc/stat btime")
}

// loadAnchor publishes the first reader's btime for bootID with link(2),
// which fails if another process won, and returns the published value.
func loadAnchor(dir, bootID string, read func() (int64, error)) (int64, error) {
	if !validBootID(bootID) {
		return 0, fmt.Errorf("malformed boot id %q", bootID)
	}
	path := filepath.Join(dir, bootID)
	data, err := publishOnce(dir, bootID, func() (string, error) {
		value, err := read()
		if err != nil {
			return "", fmt.Errorf("read boot time: %w", err)
		}
		return strconv.FormatInt(value, 10) + "\n", nil
	})
	if err != nil {
		return 0, err
	}
	return parseAnchor(path, data)
}

// publishOnce returns the content of dir/name, first publishing content()
// with link(2), which fails if another process won.
func publishOnce(dir, name string, content func() (string, error)) (string, error) {
	path := filepath.Join(dir, name)
	if data, err := os.ReadFile(path); !errors.Is(err, fs.ErrNotExist) {
		return string(data), err
	}
	value, err := content()
	if err != nil {
		return "", err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	tmp, err := os.CreateTemp(dir, "."+name+".*")
	if err != nil {
		return "", err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.WriteString(value)
	if syncErr := tmp.Sync(); err == nil {
		err = syncErr
	}
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return "", err
	}
	if err := os.Link(tmp.Name(), path); err != nil && !errors.Is(err, fs.ErrExist) {
		return "", err
	}
	data, err := os.ReadFile(path)
	return string(data), err
}

func parseAnchor(path, data string) (int64, error) {
	value, err := strconv.ParseInt(strings.TrimSpace(data), 10, 64)
	if err != nil || value <= 0 || value > 1<<62 {
		return 0, fmt.Errorf("malformed start anchor %q", path)
	}
	return value, nil
}

// Usage reads a process's CPU time and resident set from /proc, returning
// ErrMismatch unless the entry still has the recorded start key.
func Usage(pid int64, startUnixNs int64) (cpuNs, rssBytes int64, err error) {
	anchor, err := system.anchor()
	if err != nil {
		return 0, 0, fmt.Errorf("process start anchor: %w", err)
	}
	data, err := system.readFile("/proc/" + strconv.FormatInt(pid, 10) + "/stat")
	if err != nil {
		return 0, 0, err
	}
	s, err := parseStat(data)
	if err != nil {
		return 0, 0, err
	}
	if anchor+s.ticks*tickNanos != startUnixNs {
		return 0, 0, ErrMismatch
	}
	fields, _ := statFields(data)
	utime, err1 := strconv.ParseInt(string(fields[11]), 10, 64)
	stime, err2 := strconv.ParseInt(string(fields[12]), 10, 64)
	rss, err3 := strconv.ParseInt(string(fields[21]), 10, 64)
	page := int64(os.Getpagesize())
	if err1 != nil || err2 != nil || err3 != nil || utime < 0 || stime < 0 || rss < 0 ||
		utime > (1<<62)/tickNanos || stime > (1<<62)/tickNanos || rss > (1<<62)/page {
		return 0, 0, errors.New("malformed /proc stat usage fields")
	}
	return (utime + stime) * tickNanos, rss * page, nil
}
