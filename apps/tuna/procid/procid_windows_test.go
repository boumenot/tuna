//go:build windows

package procid

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"syscall"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"
)

func TestWindowsIdentityHelper(t *testing.T) {
	if os.Getenv("TUNA_IDENTITY_HELPER") != "1" {
		return
	}
	fmt.Println("ready")
	_, _ = io.Copy(io.Discard, os.Stdin)
	os.Exit(0)
}

func TestWindowsIdentityAndBoundTermination(t *testing.T) {
	cmd := exec.Command(os.Args[0], "-test.run=^TestWindowsIdentityHelper$")
	cmd.Env = append(os.Environ(), "TUNA_IDENTITY_HELPER=1")
	in, _ := cmd.StdinPipe()
	out, _ := cmd.StdoutPipe()
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = in.Close(); _ = cmd.Process.Kill(); _ = cmd.Wait() })
	if line, err := bufio.NewReader(out).ReadString('\n'); err != nil || line != "ready\n" {
		t.Fatalf("child handshake: %q %v", line, err)
	}
	id, err := Of(cmd.Process.Pid)
	if err != nil {
		t.Fatal(err)
	}
	if exited, err := Exited(id); err != nil || exited {
		t.Fatalf("live child: exited=%v error=%v", exited, err)
	}
	wrong := proto.Clone(id).(*pb.ProcessIdentity)
	wrong.StartTime = timestamppb.New(id.StartTime.AsTime().Add(-100 * time.Nanosecond))
	if err := Signal(wrong, syscall.SIGKILL); !errors.Is(err, ErrMismatch) {
		t.Fatalf("wrong incarnation was not refused: %v", err)
	}
	if err := Signal(id, syscall.SIGKILL); err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	if cmd.ProcessState.ExitCode() != 137 {
		t.Fatalf("native cancellation exit code: %d", cmd.ProcessState.ExitCode())
	}
	if exited, err := Exited(id); err != nil || !exited {
		t.Fatalf("terminated child: exited=%v error=%v", exited, err)
	}
}
