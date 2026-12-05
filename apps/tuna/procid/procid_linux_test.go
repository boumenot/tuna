//go:build linux

package procid

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/types/known/timestamppb"
)

const fakeAnchor = int64(1_700_000_000) * int64(time.Second)
const fakeBootID = "11111111-1111-4111-8111-111111111111"

// fakeProc is one incarnation in the fake kernel.
type fakeProc struct {
	ticks  int64
	ppid   int64
	zombie bool
	reaped bool
	thread bool
	uid    uint32
}

// fakeOS is a deterministic kernel: a PID maps to its current incarnation,
// and onSleep can replace it while a caller waits for the next tick.
type fakeOS struct {
	mu        sync.Mutex
	now       int64
	procs     map[int]*fakeProc
	fds       map[int]*fakeProc
	next      int
	signals   []syscall.Signal
	hideProc  error
	anchorErr error
	bootErr   error
	pidfdErr  error
	onSleep   func(*fakeOS)
}

func newFakeOS(t *testing.T) *fakeOS {
	f := &fakeOS{procs: map[int]*fakeProc{}, fds: map[int]*fakeProc{}, next: 100}
	saved := system
	system = f
	t.Cleanup(func() { system = saved })
	return f
}

func (f *fakeOS) pidfdOpen(pid int) (int, error) {
	if f.pidfdErr != nil {
		return -1, f.pidfdErr
	}
	p, ok := f.procs[pid]
	if !ok || p.reaped {
		return -1, syscall.ESRCH
	}
	if p.thread {
		return -1, syscall.EINVAL
	}
	f.next++
	f.fds[f.next] = p
	return f.next, nil
}

func (f *fakeOS) pidfdSignal(fd int, sig syscall.Signal) error {
	p := f.fds[fd]
	if p == nil {
		return syscall.EBADF
	}
	if p.reaped {
		return syscall.ESRCH
	}
	if sig != 0 {
		if p.zombie {
			return syscall.ESRCH
		}
		f.signals = append(f.signals, sig)
	}
	return nil
}

func (f *fakeOS) pidfdReadable(fd int) (bool, error) {
	p := f.fds[fd]
	return p != nil && (p.zombie || p.reaped), nil
}

func (f *fakeOS) closeFD(fd int) error { delete(f.fds, fd); return nil }

func (f *fakeOS) readFile(path string) ([]byte, error) {
	if path == "/proc/sys/kernel/random/boot_id" {
		return []byte(fakeBootID + "\n"), f.bootErr
	}
	var pid int
	var file string
	if _, err := fmt.Sscanf(strings.ReplaceAll(path, "/", " "), " proc %d %s", &pid, &file); err != nil {
		return nil, err
	}
	if f.hideProc != nil {
		return nil, f.hideProc
	}
	p, ok := f.procs[pid]
	if !ok || p.reaped {
		return nil, fs.ErrNotExist
	}
	if file == "status" {
		return fmt.Appendf(nil, "Name:\tx\nUid:\t%d\t%d\t%d\t%d\n", p.uid, p.uid, p.uid, p.uid), nil
	}
	state := "S"
	if p.zombie {
		state = "Z"
	}
	fields := make([]string, 20)
	for i := range fields {
		fields[i] = "0"
	}
	fields[0], fields[1], fields[19] = state, fmt.Sprint(p.ppid), fmt.Sprint(p.ticks)
	return fmt.Appendf(nil, "%d (a) b)) %s 0 0\n", pid, strings.Join(fields, " ")), nil
}

func (f *fakeOS) boottime() (int64, error) { return f.now, nil }

func (f *fakeOS) sleep(d time.Duration) {
	f.now += int64(d)
	if f.onSleep != nil {
		hook := f.onSleep
		f.onSleep = nil
		hook(f)
	}
}

func (f *fakeOS) listPIDs() ([]int, error) {
	var pids []int
	for pid, p := range f.procs {
		if !p.reaped {
			pids = append(pids, pid)
		}
	}
	return pids, nil
}

func (f *fakeOS) anchor() (int64, error) { return fakeAnchor, f.anchorErr }

func (f *fakeOS) spawn(pid int, ppid int64) *fakeProc {
	p := &fakeProc{ticks: f.now / tickNanos, ppid: ppid, uid: uint32(os.Getuid())}
	f.procs[pid] = p
	return p
}

func key(ticks int64) int64 { return fakeAnchor + ticks*tickNanos }

func TestCertifyWaitsPastStartTick(t *testing.T) {
	f := newFakeOS(t)
	f.now = 5*tickNanos + 3
	f.spawn(42, 1)
	id, err := Of(42)
	if err != nil {
		t.Fatal(err)
	}
	if got := id.StartTime.AsTime().UnixNano(); got != key(5) {
		t.Fatalf("start key %d, want %d", got, key(5))
	}
	if f.now/tickNanos <= 5 {
		t.Fatalf("certified at tick %d, not after start tick 5", f.now/tickNanos)
	}
}

func TestSameTickReuseIsNeverCertified(t *testing.T) {
	f := newFakeOS(t)
	f.now = 7 * tickNanos
	f.spawn(42, 1)
	// The first incarnation is reaped and the PID reused in the same tick
	// while certification waits: the old pidfd must not certify the new key.
	f.onSleep = func(f *fakeOS) {
		f.procs[42].reaped = true
		f.procs[42] = &fakeProc{ticks: 7, ppid: 1, uid: uint32(os.Getuid())}
	}
	if _, err := Of(42); err == nil {
		t.Fatal("identity certified across a same-tick PID reuse")
	}
	f.now = 7 * tickNanos
	f.onSleep = func(f *fakeOS) {
		f.procs[42].reaped = true
		f.procs[42] = &fakeProc{ticks: 7, ppid: 1, uid: uint32(os.Getuid())}
	}
	entries, err := Table()
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 {
		t.Fatalf("table certified a reaped incarnation: %+v", entries)
	}
}

func TestBindFailsClosed(t *testing.T) {
	f := newFakeOS(t)
	f.now = 9 * tickNanos
	f.spawn(42, 1)
	for name, err := range map[string]error{"permission": fs.ErrPermission, "hidden": fs.ErrNotExist, "eacces": syscall.EACCES} {
		f.hideProc = err
		if _, state, got := Observe(42); got == nil {
			t.Errorf("%s: observe of a live process = state %d, nil error", name, state)
		}
	}
	f.hideProc = fs.ErrNotExist
	f.procs[42].zombie = true
	if _, state, err := Observe(42); err != nil || state != Absent {
		t.Fatalf("exited process with hidden /proc = %d, %v", state, err)
	}
	f.hideProc = nil
	f.anchorErr = errAnchor
	if _, _, err := Observe(42); !errors.Is(err, errAnchor) {
		t.Fatalf("missing anchor = %v", err)
	}
	if _, err := Table(); !errors.Is(err, errAnchor) {
		t.Fatalf("table without anchor = %v", err)
	}
}

func TestExitedAndSignalCompareStartKey(t *testing.T) {
	f := newFakeOS(t)
	f.now = 11 * tickNanos
	f.spawn(42, 1)
	id, err := Of(42)
	if err != nil {
		t.Fatal(err)
	}
	other := &pb.ProcessIdentity{Pid: 42, StartTime: timestamppb.New(time.Unix(0, key(10))), BootId: fakeBootID}
	if exited, err := Exited(other); err != nil || !exited {
		t.Fatalf("different key exited=%v err=%v", exited, err)
	}
	if err := Signal(other, syscall.SIGKILL); !errors.Is(err, ErrMismatch) || len(f.signals) != 0 {
		t.Fatalf("signal to other incarnation = %v, sent %v", err, f.signals)
	}
	f.procs[42].uid++
	if err := Signal(id, syscall.SIGKILL); !errors.Is(err, ErrMismatch) || len(f.signals) != 0 {
		t.Fatalf("signal to other user = %v, sent %v", err, f.signals)
	}
	f.procs[42].uid--
	if err := Signal(id, syscall.SIGKILL); err != nil || len(f.signals) != 1 {
		t.Fatalf("signal = %v, sent %v", err, f.signals)
	}
	f.procs[42].zombie = true
	if exited, err := Exited(id); err != nil || !exited {
		t.Fatalf("zombie exited=%v err=%v", exited, err)
	}
	f.procs[42].reaped = true
	if exited, err := Exited(id); err != nil || !exited {
		t.Fatalf("reaped exited=%v err=%v", exited, err)
	}
	// The number reused as another process's non-leader thread ID is not a
	// process: the recorded incarnation is gone, not unknown.
	f.procs[42] = &fakeProc{ticks: 11, ppid: 1, uid: uint32(os.Getuid()), thread: true}
	if exited, err := Exited(id); err != nil || !exited {
		t.Fatalf("thread reuse exited=%v err=%v", exited, err)
	}
	if err := Signal(id, syscall.SIGKILL); err == nil || len(f.signals) != 1 {
		t.Fatalf("signal to thread reuse = %v, sent %v", err, f.signals)
	}
}

func TestBootAndPidfdFailuresFailClosed(t *testing.T) {
	f := newFakeOS(t)
	f.now = 12 * tickNanos
	f.spawn(42, 1)
	id, err := Of(42)
	if err != nil {
		t.Fatal(err)
	}
	f.pidfdErr = syscall.ENOSYS
	if err := Signal(id, syscall.SIGKILL); !errors.Is(err, syscall.ENOSYS) || len(f.signals) != 0 {
		t.Fatalf("pidfd unavailable: err=%v signals=%v", err, f.signals)
	}
	if exited, err := Exited(id); exited || !errors.Is(err, syscall.ENOSYS) {
		t.Fatalf("pidfd unavailable: exited=%v err=%v", exited, err)
	}
	f.pidfdErr = nil
	f.bootErr = syscall.EACCES
	if _, err := Of(42); !errors.Is(err, syscall.EACCES) {
		t.Fatalf("identity with inaccessible boot: %v", err)
	}
	if _, err := Table(); !errors.Is(err, syscall.EACCES) {
		t.Fatalf("table with inaccessible boot: %v", err)
	}
	if err := Signal(id, syscall.SIGKILL); !errors.Is(err, syscall.EACCES) || len(f.signals) != 0 {
		t.Fatalf("signal with inaccessible boot: err=%v signals=%v", err, f.signals)
	}
	if exited, err := Exited(id); exited || !errors.Is(err, syscall.EACCES) {
		t.Fatalf("exit with inaccessible boot: exited=%v err=%v", exited, err)
	}
}

func TestParseStatHandlesHostileNames(t *testing.T) {
	s, err := parseStat([]byte("7 (x) R 3 (y)) S 4 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 55 0 0\n"))
	if err != nil || s.ppid != 4 || s.ticks != 55 || s.zombie {
		t.Fatalf("parseStat = %+v, %v", s, err)
	}
	if _, err := parseStat([]byte("7 (x) R 3")); err == nil {
		t.Fatal("short stat accepted")
	}
}

func TestAnchorIsPublishedOnce(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "linux-boot")
	const boot = "0123abcd-0123-4567-89ab-0123456789ab"
	first, err := loadAnchor(dir, boot, func() (int64, error) { return 5 * int64(time.Second), nil })
	if err != nil || first != 5*int64(time.Second) {
		t.Fatalf("first anchor = %d, %v", first, err)
	}
	// A later reader after a wall-clock step keeps the published anchor.
	second, err := loadAnchor(dir, boot, func() (int64, error) { return 9 * int64(time.Second), nil })
	if err != nil || second != first {
		t.Fatalf("second anchor = %d, %v", second, err)
	}
	if err := os.WriteFile(filepath.Join(dir, boot), []byte("junk\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := loadAnchor(dir, boot, nil); err == nil {
		t.Fatal("malformed anchor accepted")
	}
	if _, err := loadAnchor(dir, "../escape", nil); err == nil {
		t.Fatal("malformed boot id accepted")
	}
	if got := AnchorDir("/home/u"); got != "/home/u/.local/state/tuna/linux-boot" {
		t.Fatalf("AnchorDir = %q", got)
	}
	if v, err := parseBtime([]byte("cpu 1 2\nbtime 1700000000\n")); err != nil || v != fakeAnchor {
		t.Fatalf("parseBtime = %d, %v", v, err)
	}
	if err := checkNamespaces(dir, boot, "pid:[1] time:[2]"); err != nil {
		t.Fatalf("first namespaces: %v", err)
	}
	if err := checkNamespaces(dir, boot, "pid:[1] time:[2]"); err != nil {
		t.Fatalf("same namespaces: %v", err)
	}
	if err := checkNamespaces(dir, boot, "pid:[3] time:[2]"); err == nil {
		t.Fatal("foreign PID namespace accepted")
	}
}
