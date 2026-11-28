//go:build windows

package supervisor

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

const (
	brokerEnv     = "SUPERVISOR_TEST_FAKE_BROKER"
	supervisorEnv = "SUPERVISOR_TEST_RUN_LOG"
)

// TestMain lets the test binary act as the supervised `tuna service` and as
// the supervisor process itself.
func TestMain(m *testing.M) {
	if os.Getenv(brokerEnv) == "1" && len(os.Args) > 1 && os.Args[1] == "service" {
		fmt.Printf("ready on 127.0.0.1:1 pid=%d args=%q\n", os.Getpid(), os.Args[2:])
		time.Sleep(time.Minute)
		os.Exit(3)
	}
	if log := os.Getenv(supervisorEnv); log != "" {
		os.Exit(Run(Options{Log: log, ServiceArgs: []string{"--port", "1"}}, os.Stderr))
	}
	os.Exit(m.Run())
}

func TestRunStopsBrokerWhenSupervisorIsTerminated(t *testing.T) {
	log := filepath.Join(t.TempDir(), "service.log")
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(exe)
	cmd.Env = append(os.Environ(), brokerEnv+"=1", supervisorEnv+"="+log)
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cmd.Process.Kill(); _ = cmd.Wait() }()

	ready := regexp.MustCompile(`ready on 127\.0\.0\.1:1 pid=(\d+) args=\["--port" "1"\]`)
	var broker int
	for deadline := time.Now().Add(20 * time.Second); broker == 0; {
		if time.Now().After(deadline) {
			text, _ := os.ReadFile(log)
			t.Fatalf("broker did not start; log:\n%s", text)
		}
		text, _ := os.ReadFile(log)
		if match := ready.FindSubmatch(text); match != nil {
			broker, _ = strconv.Atoi(string(match[1]))
		}
		time.Sleep(50 * time.Millisecond)
	}
	text, _ := os.ReadFile(log)
	if !strings.Contains(string(text), "tuna supervise: supervising ") {
		t.Fatalf("missing supervisor event in log:\n%s", text)
	}

	handle, err := windows.OpenProcess(windows.SYNCHRONIZE, false, uint32(broker))
	if err != nil {
		t.Fatalf("open broker %d: %v", broker, err)
	}
	defer windows.CloseHandle(handle)
	// Stop-ScheduledTask terminates the supervisor the same way.
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	event, err := windows.WaitForSingleObject(handle, 10_000)
	if err != nil || event != windows.WAIT_OBJECT_0 {
		t.Fatalf("broker %d survived its supervisor: event %d, %v", broker, event, err)
	}
}

func TestRunRejectsUnwritableLog(t *testing.T) {
	var stderr strings.Builder
	log := filepath.Join(t.TempDir(), "missing", "service.log")
	if code := Run(Options{Log: log}, &stderr); code != 70 {
		t.Fatalf("Run = %d, want 70", code)
	}
	if !strings.Contains(stderr.String(), "open log") {
		t.Fatalf("stderr = %q", stderr.String())
	}
}
