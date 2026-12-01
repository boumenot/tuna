//go:build !windows

package runner

import (
	"context"
	"fmt"
	"net"
	"os"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
)

// shutdownGrace is how long a signalled runner may take to exit after its
// command exits. It is below the five-second user-manager stop timeout
// observed when the last session logs out without lingering (#117).
const shutdownGrace = 3 * time.Second

// TestSignalledRunnerExitsPromptlyWhenBrokerIsUnavailable models a service
// manager stopping the session: the broker has already stopped and the
// runner receives SIGTERM while its command runs.
func TestSignalledRunnerExitsPromptlyWhenBrokerIsUnavailable(t *testing.T) {
	for _, broker := range []string{"online", "offline", "unresponsive"} {
		t.Run("broker "+broker, func(t *testing.T) {
			var client pb.RunnerServiceClient
			var finish *blockedFinish
			switch broker {
			case "online", "unresponsive":
				finish = &blockedFinish{
					events: make(chan *pb.JobEvent), entered: make(chan struct{}),
					release: make(chan struct{}), reply: &pb.Job{},
				}
				if broker == "online" {
					close(finish.release)
				}
				client = finish
			default:
				client = unavailableBroker(t)
			}
			// A short window keeps a failing run bounded; production uses
			// DefaultReconnectWindow (two minutes).
			const window = 10 * time.Second
			var logMu sync.Mutex
			var logs strings.Builder
			logf := func(format string, args ...any) {
				logMu.Lock()
				defer logMu.Unlock()
				fmt.Fprintf(&logs, format+"\n", args...)
			}

			cmd := attemptTestCommand("wait")
			start := time.Now()
			if err := startCommand(cmd); err != nil {
				t.Fatal(err)
			}
			defer closeCommand(cmd)
			// A synthetic identity keeps the test independent of the
			// account's per-boot process-start anchor; only the finish
			// report carries it.
			identity := &pb.ProcessIdentity{Pid: int64(cmd.Process.Pid), StartTime: contract.Timestamp(1)}
			if err := resumeCommand(cmd, nil); err != nil {
				_ = cmd.Process.Kill()
				t.Fatal(err)
			}

			signals := make(chan os.Signal, 1)
			r := &runner{
				client: client, o: Options{ReconnectWindow: window, Signals: signals},
				inc: &pb.RunnerIncarnation{}, logf: logf,
			}
			r.interrupt, r.stopInterrupt = context.WithCancel(context.Background())
			defer r.stopInterrupt()
			r.setChild(cmd.Process)
			r.routeSignals()

			a := &attempt{
				r: r, jobID: "job", grant: &pb.Grant{GrantId: "grant"}, claimed: true, fenced: true,
				running: true, cmd: cmd, proc: identity, exited: make(chan childExit, 1),
				heartbeat: defaultHeartbeat,
			}
			childGone := make(chan struct{})
			go func() {
				exit := waitForCommand(cmd, start, func() { r.disarmChild(cmd.Process) }, logf)
				close(childGone)
				a.exited <- exit
			}()
			done := make(chan result, 1)
			go func() { done <- a.loop(context.Background()) }()

			signals <- syscall.SIGTERM
			select {
			case <-childGone:
			case <-time.After(5 * time.Second):
				_ = cmd.Process.Kill()
				<-childGone
				<-done
				t.Fatal("the forwarded SIGTERM did not stop the command")
			}
			exited := time.Now()
			select {
			case got := <-done:
				if want := 128 + int(syscall.SIGTERM); got.code != want || got.retryable {
					t.Fatalf("result = %+v, want code %d", got, want)
				}
				logMu.Lock()
				defer logMu.Unlock()
				held := strings.Contains(logs.String(), "finish report for job job not delivered") &&
					strings.Contains(logs.String(), "reservation stays held")
				if held != (broker != "online") {
					t.Fatalf("broker %s: undelivered finish report logged = %v; log:\n%s", broker, held, logs.String())
				}
				if finish != nil {
					select {
					case <-finish.entered:
					default:
						t.Fatal("the finish report was not attempted")
					}
					if outcome := finish.request.GetOutcome(); outcome == nil ||
						outcome.GetKind() != pb.OutcomeKind_OUTCOME_KIND_SIGNALED ||
						outcome.SignalNumber == nil || outcome.GetSignalNumber() != int32(syscall.SIGTERM) {
						t.Fatalf("reported outcome = %v, want SIGTERM", outcome)
					}
				}
			case <-time.After(shutdownGrace):
				got := <-done
				logMu.Lock()
				defer logMu.Unlock()
				t.Fatalf("runner exited %v after its command (grace %v, reconnect window %v); result %+v; log:\n%s",
					time.Since(exited).Round(10*time.Millisecond), shutdownGrace, window, got, logs.String())
			}
		})
	}
}

// unavailableBroker returns a client for a loopback port with no listener.
func unavailableBroker(t *testing.T) pb.RunnerServiceClient {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	if err := ln.Close(); err != nil {
		t.Fatal(err)
	}
	conn, err := grpc.NewClient(addr, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	return pb.NewRunnerServiceClient(conn)
}
