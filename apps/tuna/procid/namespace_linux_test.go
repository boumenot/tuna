//go:build linux

package procid

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"golang.org/x/sys/unix"
	"google.golang.org/protobuf/types/known/timestamppb"
)

// These tests exercise the real kernel in private user, PID, mount and time
// namespaces created by util-linux unshare, so they never change the host's
// clock, mounts or Tuna state. Helper processes re-run this test binary.
const (
	nsHelperMode = "TUNA_TEST_PROCID_NS"
	nsAnchorDir  = "TUNA_TEST_PROCID_ANCHOR_DIR"
	nsTargetPID  = "TUNA_TEST_PROCID_TARGET"
	clockStepEnv = "TUNA_TEST_CLOCK_STEP"
)

func init() {
	if dir := os.Getenv(nsAnchorDir); dir != "" {
		anchorDir = func() (string, error) { return dir, nil }
	}
}

// useAnchorDir points this process's real kernel at a private anchor
// directory with an empty cache.
func useAnchorDir(t *testing.T, dir string) {
	savedSystem, savedDir := system, anchorDir
	system = &kernel{}
	anchorDir = func() (string, error) { return dir, nil }
	t.Cleanup(func() { system, anchorDir = savedSystem, savedDir })
}

// fixedAnchor is the real kernel with a fixed anchor, for helpers whose
// account (root mapped into a user namespace) has no writable home.
type fixedAnchor struct{ kernel }

func (*fixedAnchor) anchor() (int64, error) { return fakeAnchor, nil }

// helperCmd runs mode in a fresh test process, under unshare when args are
// given.
func helperCmd(mode string, unshare []string, env ...string) *exec.Cmd {
	argv := []string{os.Args[0], "-test.run=^TestLinuxNamespaceHelper$", "-test.v"}
	if len(unshare) > 0 {
		argv = append(append(append([]string{"unshare"}, unshare...), "--"), argv...)
	}
	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Env = append(append(os.Environ(), nsHelperMode+"="+mode), env...)
	return cmd
}

// runHelper requires HELPER-OK; an unavailable namespace is a skip, which
// the CI coverage gate rejects rather than treating as verified.
func runHelper(t *testing.T, mode string, unshare []string, env ...string) string {
	t.Helper()
	if len(unshare) > 0 {
		if _, err := exec.LookPath("unshare"); err != nil {
			t.Skipf("util-linux unshare is unavailable: %v", err)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	base := helperCmd(mode, unshare, env...)
	cmd := exec.CommandContext(ctx, base.Path, base.Args[1:]...)
	cmd.Env = base.Env
	out, err := cmd.CombinedOutput()
	if err != nil && len(unshare) > 0 && !bytes.Contains(out, []byte("=== RUN")) {
		t.Skipf("namespaces are unavailable to this user: %v\n%s", err, out)
	}
	if err != nil || !bytes.Contains(out, []byte("HELPER-OK")) {
		t.Fatalf("helper %s: %v\n%s", mode, err, out)
	}
	return string(out)
}

// checkTicksFollowBoottime starts a child and requires its /proc start
// ticks to be CLOCK_BOOTTIME floored to the tick, read around the fork.
func checkTicksFollowBoottime(t *testing.T) {
	t.Helper()
	var k kernel
	before, err := k.boottime()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("sleep", "30")
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cmd.Process.Kill(); _ = cmd.Wait() }()
	after, err := k.boottime()
	if err != nil {
		t.Fatal(err)
	}
	data, err := os.ReadFile("/proc/" + strconv.Itoa(cmd.Process.Pid) + "/stat")
	if err != nil {
		t.Fatal(err)
	}
	s, err := parseStat(data)
	if err != nil {
		t.Fatal(err)
	}
	if s.ticks < before/tickNanos || s.ticks > after/tickNanos {
		t.Fatalf("start ticks %d outside CLOCK_BOOTTIME ticks [%d, %d]", s.ticks, before/tickNanos, after/tickNanos)
	}
}

// TestLinuxStartTicksFollowBoottime checks the start-key source on this
// kernel, and again in a time namespace whose CLOCK_BOOTTIME runs a day
// ahead of CLOCK_MONOTONIC, the divergence a suspend produces. It is not a
// real suspend.
func TestLinuxStartTicksFollowBoottime(t *testing.T) {
	checkTicksFollowBoottime(t)
	runHelper(t, "ticks", []string{"--user", "--map-current-user", "--time", "--boottime", "86400", "--fork"})
}

// TestLinuxHidepidFailsClosed mounts a private hidepid=invisible /proc and
// requires a hidden live process to be unverifiable, never exited.
func TestLinuxHidepidFailsClosed(t *testing.T) {
	runHelper(t, "hidepid", []string{"--user", "--map-root-user", "--pid", "--fork", "--mount", "--propagation", "private"})
}

// TestLinuxForeignNamespacesFailClosed requires processes in another PID or
// time namespace than this boot's published one to have no identity, so a
// runner there can neither record nor verify processes.
func TestLinuxForeignNamespacesFailClosed(t *testing.T) {
	dir := t.TempDir()
	useAnchorDir(t, dir)
	if _, err := Self(); err != nil {
		t.Fatalf("host identity: %v", err)
	}
	env := nsAnchorDir + "=" + dir
	for name, unshare := range map[string][]string{
		"inherited /proc": {"--user", "--map-current-user", "--pid", "--fork"},
		"own /proc":       {"--user", "--map-current-user", "--pid", "--fork", "--mount-proc"},
		"time namespace":  {"--user", "--map-current-user", "--time", "--boottime", "86400", "--fork"},
	} {
		t.Run(strings.ReplaceAll(name, " ", "_"), func(t *testing.T) {
			out := runHelper(t, "foreign", unshare, env)
			if !strings.Contains(out, "HELPER-REFUSED") {
				t.Fatalf("helper was not refused:\n%s", out)
			}
		})
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 2 {
		t.Fatalf("foreign helpers changed the published anchor state: %v", entries)
	}
}

// TestLinuxAnchorAcrossClockStep steps the realtime clock an hour forward
// with sudo and requires a later process to derive the same start key while
// /proc/stat btime moves. It runs only where TUNA_TEST_CLOCK_STEP=1 marks a
// disposable machine; it must never run on a shared host.
func TestLinuxAnchorAcrossClockStep(t *testing.T) {
	if os.Getenv(clockStepEnv) != "1" {
		t.Skipf("set %s=1 on a disposable machine with passwordless sudo", clockStepEnv)
	}
	dir := t.TempDir()
	child := exec.Command("sleep", "120")
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = child.Process.Kill(); _ = child.Wait() }()
	pid := strconv.Itoa(child.Process.Pid)
	env := []string{nsAnchorDir + "=" + dir, nsTargetPID + "=" + pid}
	identity := func() int64 {
		t.Helper()
		out := runHelper(t, "identity", nil, env...)
		_, value, ok := strings.Cut(out, "HELPER-START ")
		if !ok {
			t.Fatalf("no start key:\n%s", out)
		}
		start, err := strconv.ParseInt(strings.Fields(value)[0], 10, 64)
		if err != nil {
			t.Fatal(err)
		}
		return start
	}
	first := identity()
	before, err := btime()
	if err != nil {
		t.Fatal(err)
	}
	const step = time.Hour
	setClock := func(d time.Duration) {
		t.Helper()
		at := time.Now().Add(d).Unix()
		if out, err := exec.Command("sudo", "-n", "date", "-u", "-s", "@"+strconv.FormatInt(at, 10)).CombinedOutput(); err != nil {
			t.Fatalf("step clock: %v\n%s", err, out)
		}
	}
	setClock(step)
	defer setClock(-step)
	after, err := btime()
	if err != nil {
		t.Fatal(err)
	}
	if moved := time.Duration(after - before); moved < step-time.Minute {
		t.Fatalf("btime moved %v after a %v step; the step did not take effect", moved, step)
	}
	if second := identity(); second != first {
		t.Fatalf("start key changed across the clock step: %d then %d", first, second)
	}
	data, err := os.ReadFile("/proc/" + pid + "/stat")
	if err != nil {
		t.Fatal(err)
	}
	s, err := parseStat(data)
	if err != nil {
		t.Fatal(err)
	}
	if naive := after + s.ticks*tickNanos; naive == first {
		t.Fatal("btime per read still matched; the test did not exercise the anchor")
	}
	out := runHelper(t, "live", nil, append(env, "TUNA_TEST_PROCID_START="+strconv.FormatInt(first, 10))...)
	t.Logf("%s", out)
}

func TestLinuxSelfStableAfterBackwardClockStep(t *testing.T) {
	dir := t.TempDir()
	bootID, err := os.ReadFile("/proc/sys/kernel/random/boot_id")
	if err != nil {
		t.Fatal(err)
	}
	boot, err := btime()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := loadAnchor(dir, strings.TrimSpace(string(bootID)), func() (int64, error) {
		return boot + int64(time.Minute), nil
	}); err != nil {
		t.Fatal(err)
	}
	useAnchorDir(t, dir)
	id, err := Self()
	if err != nil {
		t.Fatal(err)
	}
	if !id.StartTime.AsTime().After(time.Now()) {
		t.Fatal("the isolated anchor did not simulate a backward clock step")
	}
	t.Setenv(nsAnchorDir, dir)
	cmd := exec.Command(os.Args[0], "-test.run=^TestSelfIsLiveAndStable$", "-test.v")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("self identity with a future start key: %v\n%s", err, out)
	}
}

func TestLinuxNamespaceHelper(t *testing.T) {
	mode := os.Getenv(nsHelperMode)
	if mode == "" {
		t.Skip("helper process only")
	}
	switch mode {
	case "ticks":
		var k kernel
		boot, err := k.boottime()
		if err != nil {
			t.Fatal(err)
		}
		var mono unix.Timespec
		if err := unix.ClockGettime(unix.CLOCK_MONOTONIC, &mono); err != nil {
			t.Fatal(err)
		}
		if gap := time.Duration(boot - mono.Nano()); gap < 23*time.Hour {
			t.Fatalf("CLOCK_BOOTTIME is only %v ahead of CLOCK_MONOTONIC; the time namespace offset is missing", gap)
		}
		checkTicksFollowBoottime(t)
	case "hidepid":
		hidepidScenario(t)
	case "nondumpable":
		if err := unix.Prctl(unix.PR_SET_DUMPABLE, 0, 0, 0, 0); err != nil {
			t.Fatal(err)
		}
		fmt.Println("READY")
		_, _ = bufio.NewReader(os.Stdin).ReadString('\n')
		return
	case "observe-hidden", "observe-exited":
		observeScenario(t, mode)
	case "foreign":
		_, err := Self()
		if !errors.Is(err, errAnchor) {
			t.Fatalf("identity in a foreign namespace = %v, want %v", err, errAnchor)
		}
		fmt.Printf("HELPER-REFUSED %v\n", err)
	case "identity":
		pid, _ := strconv.Atoi(os.Getenv(nsTargetPID))
		id, err := Of(pid)
		if err != nil {
			t.Fatal(err)
		}
		fmt.Printf("HELPER-START %d\n", id.StartTime.AsTime().UnixNano())
	case "live":
		pid, _ := strconv.ParseInt(os.Getenv(nsTargetPID), 10, 64)
		start, _ := strconv.ParseInt(os.Getenv("TUNA_TEST_PROCID_START"), 10, 64)
		boot, err := CurrentBootID()
		if err != nil {
			t.Fatal(err)
		}
		exited, err := Exited(&pb.ProcessIdentity{Pid: pid, StartTime: timestamppb.New(time.Unix(0, start)), BootId: boot})
		if err != nil || exited {
			t.Fatalf("recorded identity after the clock step: exited=%v err=%v", exited, err)
		}
	default:
		t.Fatalf("unknown helper mode %q", mode)
	}
	fmt.Println("HELPER-OK")
}

// hidepidScenario runs as root in private user, PID and mount namespaces.
// A same-user non-dumpable process is hidden from an observer without
// capabilities by hidepid=invisible, as a setuid descendant would be.
func hidepidScenario(t *testing.T) {
	if err := unix.Mount("proc", "/proc", "proc", unix.MS_NOSUID|unix.MS_NODEV|unix.MS_NOEXEC, "hidepid=invisible"); err != nil {
		t.Fatalf("mount private hidepid /proc: %v", err)
	}
	target := helperCmd("nondumpable", nil)
	stdin, err := target.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	stdout, err := target.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := target.Start(); err != nil {
		t.Fatal(err)
	}
	pid := target.Process.Pid
	defer func() { _ = target.Process.Kill(); _ = target.Wait() }()
	lines := bufio.NewScanner(stdout)
	for lines.Scan() && lines.Text() != "READY" {
	}
	if lines.Text() != "READY" {
		t.Fatalf("target did not become ready: %v", lines.Err())
	}
	observe := func(mode string) {
		t.Helper()
		argv := []string{"setpriv", "--inh-caps=-all", "--ambient-caps=-all", "--bounding-set=-all",
			"--securebits=+noroot,+noroot_locked,+no_setuid_fixup,+no_setuid_fixup_locked", "--"}
		cmd := helperCmd(mode, nil, nsTargetPID+"="+strconv.Itoa(pid))
		cmd = exec.Command(argv[0], append(argv[1:], cmd.Args...)...)
		cmd.Env = append(os.Environ(), nsHelperMode+"="+mode, nsTargetPID+"="+strconv.Itoa(pid))
		out, err := cmd.CombinedOutput()
		if err != nil || !bytes.Contains(out, []byte("HELPER-OK")) {
			t.Fatalf("observer %s: %v\n%s", mode, err, out)
		}
		fmt.Printf("%s", out)
	}
	observe("observe-hidden")
	// Let the target exit, but leave it unreaped while it is observed.
	_ = stdin.Close()
	var info unix.Siginfo
	if err := unix.Waitid(unix.P_PID, pid, &info, unix.WEXITED|unix.WNOWAIT, nil); err != nil {
		t.Fatal(err)
	}
	observe("observe-exited")
}

// observeScenario runs without capabilities against the hidepid /proc.
func observeScenario(t *testing.T, mode string) {
	system = &fixedAnchor{}
	pid, _ := strconv.Atoi(os.Getenv(nsTargetPID))
	var caps unix.CapUserHeader
	caps.Version = unix.LINUX_CAPABILITY_VERSION_3
	var data [2]unix.CapUserData
	if err := unix.Capget(&caps, &data[0]); err != nil || data[0].Effective != 0 || data[1].Effective != 0 {
		t.Fatalf("observer still has capabilities %+v: %v", data, err)
	}
	boot, err := CurrentBootID()
	if err != nil {
		t.Fatal(err)
	}
	identity := &pb.ProcessIdentity{Pid: int64(pid), StartTime: timestamppb.New(time.Unix(0, fakeAnchor+1)), BootId: boot}
	if mode == "observe-exited" {
		_, state, err := Observe(pid)
		exited, exitErr := Exited(identity)
		if err != nil || state == Live || exitErr != nil || !exited {
			t.Fatalf("exited hidden process: state %d err %v; exited %v err %v", state, err, exited, exitErr)
		}
		fmt.Printf("exited target observed as state %d\n", state)
		return
	}
	if _, err := os.ReadFile("/proc/" + strconv.Itoa(pid) + "/stat"); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("target is not hidden by hidepid=invisible: %v", err)
	}
	if _, state, err := Observe(pid); err == nil {
		t.Fatalf("hidden live process observed as state %d without error", state)
	}
	if exited, err := Exited(identity); err == nil || exited {
		t.Fatalf("hidden live process exited=%v err=%v", exited, err)
	}
	if err := Signal(identity, 0); err == nil {
		t.Fatal("signal through a hidden /proc entry was allowed")
	}
	entries, err := Table()
	if err != nil {
		t.Fatalf("table under hidepid: %v", err)
	}
	if slices.ContainsFunc(entries, func(e Entry) bool { return e.PID == int64(pid) }) {
		t.Fatalf("table listed the hidden process: %+v", entries)
	}
	fmt.Printf("hidden target refused; table lists %d visible processes\n", len(entries))
}
