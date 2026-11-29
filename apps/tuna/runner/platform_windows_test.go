//go:build windows

package runner

import (
	"bufio"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strconv"
	"testing"
	"time"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"golang.org/x/sys/windows"
	"google.golang.org/protobuf/proto"
)

func TestWindowsCommandHelper(t *testing.T) {
	switch os.Getenv("TUNA_WINDOWS_HELPER") {
	case "exit32":
		os.Exit(int(uint32(0xc000013a)))
	case "nested":
		env := append(os.Environ(), "TUNA_WINDOWS_HELPER=exit32", MarkerVariable+"=00000000-0000-4000-8000-000000000001")
		os.Exit(Run(context.Background(), Options{Env: env, Command: []string{os.Args[0], "-test.run=^TestWindowsCommandHelper$"}}))
	case "owner":
		cmd := newCommand(Options{Command: []string{os.Args[0], "-test.run=^TestWindowsCommandHelper$"},
			Stdin: os.Stdin, Stdout: os.Stdout, Stderr: os.Stderr}, append(os.Environ(), "TUNA_WINDOWS_HELPER=root"))
		if err := startCommand(cmd); err != nil {
			os.Exit(20)
		}
		fmt.Println(cmd.Process.Pid)
		if err := resumeCommand(cmd, nil); err != nil {
			os.Exit(21)
		}
		time.Sleep(time.Minute)
		os.Exit(0)
	case "leaf":
		time.Sleep(time.Minute)
		os.Exit(0)
	case "root":
		child := exec.Command(os.Args[0], "-test.run=^TestWindowsCommandHelper$")
		child.Env = append(os.Environ(), "TUNA_WINDOWS_HELPER=leaf")
		if err := child.Start(); err != nil {
			os.Exit(10)
		}
		fmt.Println(child.Process.Pid)
		_, _ = io.Copy(io.Discard, os.Stdin)
		os.Exit(0)
	}
}

func TestWindowsNestedRunnerPreservesNative32BitOutcome(t *testing.T) {
	cmd := newCommand(Options{Command: []string{os.Args[0], "-test.run=^TestWindowsCommandHelper$"},
		Stdin: os.Stdin, Stdout: os.Stdout, Stderr: os.Stderr}, append(os.Environ(), "TUNA_WINDOWS_HELPER=nested"))
	if err := startCommand(cmd); err != nil {
		t.Fatal(err)
	}
	defer closeCommand(cmd)
	if err := resumeCommand(cmd, nil); err != nil {
		t.Fatal(err)
	}
	_ = waitCommand(cmd)
	code, outcome := exitStatus(cmd.ProcessState)
	if uint32(code) != 0xc000013a || outcome.GetExitCode() != 3221225786 {
		t.Fatalf("nested native code lost: %d %v", code, outcome)
	}
}

func TestWindowsRunnerDeathClosesContainedTree(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestWindowsCommandHelper$")
	cmd.Env = append(os.Environ(), "TUNA_WINDOWS_HELPER=owner")
	stdin, err := cmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	defer stdin.Close()
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cmd.Process.Kill(); _ = cmd.Wait() }()
	reader := bufio.NewReader(out)
	var identities []*pb.ProcessIdentity
	for i := 0; i < 2; i++ {
		line, err := reader.ReadString('\n')
		if err != nil {
			t.Fatal(err)
		}
		pid, err := strconv.Atoi(line[:len(line)-1])
		if err != nil {
			t.Fatal(err)
		}
		identity, err := procid.Of(pid)
		if err != nil {
			t.Fatal(err)
		}
		identities = append(identities, identity)
	}
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	for _, identity := range identities {
		for {
			exited, err := procid.Exited(identity)
			if err != nil {
				t.Fatal(err)
			}
			if exited {
				break
			}
			select {
			case <-ctx.Done():
				t.Fatal("runner death left a contained process alive")
			case <-time.After(10 * time.Millisecond):
			}
		}
	}
}

func TestWindowsCancellationContainsDescendants(t *testing.T) {
	in, input, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}

	output, out, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	defer input.Close()
	defer output.Close()
	defer out.Close()
	cmd := newCommand(Options{Command: []string{os.Args[0], "-test.run=^TestWindowsCommandHelper$"},
		Stdin: in, Stdout: out, Stderr: os.Stderr}, append(os.Environ(), "TUNA_WINDOWS_HELPER=root"))
	if err := startCommand(cmd); err != nil {
		t.Fatal(err)
	}
	defer closeCommand(cmd)
	root, err := procid.Of(cmd.Process.Pid)
	if err != nil {
		t.Fatal(err)
	}
	self, err := procid.Self()
	if err != nil {
		t.Fatal(err)
	}
	incarnation := &pb.RunnerIncarnation{IncarnationId: "test-incarnation", Process: self}
	registry := procid.NewJobRegistry()
	defer registry.Close()
	job := &pb.Job{JobId: "test-job", Process: root, Grant: &pb.Grant{Runner: incarnation}}
	if empty, err := registry.Empty(context.Background(), job, ""); err == nil || empty {
		t.Fatalf("live runner without job handle accepted: empty=%v err=%v", empty, err)
	}
	value, _ := windowsCommands.Load(cmd.Process)
	native := value.(*windowsCommand)
	unrelated, err := procid.CreateContainedJob()
	if err != nil {
		t.Fatal(err)
	}
	defer windows.CloseHandle(unrelated)
	for name, handle := range map[string]windows.Handle{"process": native.process, "wrong-job": unrelated} {
		t.Run(name, func(t *testing.T) {
			if _, err := registry.Adopt(context.Background(), job.JobId, incarnation, root, strconv.FormatUint(uint64(handle), 10)); err == nil {
				t.Fatal("invalid handle was adopted")
			}
		})
	}
	stale := proto.Clone(incarnation).(*pb.RunnerIncarnation)
	stale.Process.StartTime.Nanos += 100
	if _, err := registry.Adopt(context.Background(), job.JobId, stale, root, strconv.FormatUint(uint64(native.job), 10)); err == nil {
		t.Fatal("stale runner handle was adopted")
	}
	if _, err := registry.Adopt(context.Background(), job.JobId, incarnation, root, strconv.FormatUint(uint64(native.job), 10)); err != nil {
		t.Fatal(err)
	}
	if empty, err := registry.Empty(context.Background(), job, ""); err != nil || empty {
		t.Fatalf("live job falsely empty: %v %v", empty, err)
	}
	if err := resumeCommand(cmd, nil); err != nil {
		t.Fatal(err)
	}
	line, err := bufio.NewReader(output).ReadString('\n')
	if err != nil {
		t.Fatal(err)
	}
	pid, err := strconv.Atoi(line[:len(line)-1])
	if err != nil {
		t.Fatal(err)
	}
	child, err := procid.Of(pid)
	if err != nil {
		t.Fatal(err)
	}
	owner := &runner{child: cmd.Process, childSignalable: true}
	if err := owner.stopTree(cmd.Process, root); err != nil {
		t.Fatal(err)
	}
	_ = waitCommand(cmd)
	if empty, err := registry.Empty(context.Background(), job, ""); err != nil || !empty {
		t.Fatalf("terminated job not empty: %v %v", empty, err)
	}
	if code, outcome := exitStatus(cmd.ProcessState); code != 137 || outcome.GetExitCode() != 137 {
		t.Fatalf("cancellation outcome: %d %v", code, outcome)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for {
		exited, err := procid.Exited(child)
		if err != nil {
			t.Fatal(err)
		}
		if exited {
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("contained descendant survived cancellation")
		case <-time.After(10 * time.Millisecond):
		}
	}
}
