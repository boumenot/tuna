package procid

import (
	"errors"
	"testing"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
)

func TestExitedRequiresIndependentObservation(t *testing.T) {
	denied := errors.New("access denied")
	for _, tc := range []struct {
		name        string
		recorded    string
		bootErr     error
		start       int64
		state       State
		observeErr  error
		wantExited  bool
		wantErr     error
	}{
		{name: "same boot live", recorded: "boot-a", start: 100, state: Live},
		{name: "unknown boot live", start: 100, state: Live, wantErr: ErrUnknownBoot},
		{name: "different boot live", recorded: "boot-b", start: 100, state: Live, wantErr: ErrMismatch},
		{name: "unknown but absent", state: Absent, wantExited: true},
		{name: "unknown but zombie", start: 100, state: Zombie, wantExited: true},
		{name: "unknown but replaced", start: 101, state: Live, wantExited: true},
		{name: "boot access denied", bootErr: denied, state: Absent, wantErr: denied},
		{name: "process access denied", recorded: "boot-a", state: Absent, observeErr: denied, wantErr: denied},
	} {
		t.Run(tc.name, func(t *testing.T) {
			identity := &pb.ProcessIdentity{Pid: 123, StartTime: contract.Timestamp(100), BootId: tc.recorded}
			got, err := exited(identity, func() (string, error) { return "boot-a", tc.bootErr },
				func(int) (int64, State, error) { return tc.start, tc.state, tc.observeErr })
			if got != tc.wantExited || !errors.Is(err, tc.wantErr) {
				t.Fatalf("exited=%v err=%v, want exited=%v err=%v", got, err, tc.wantExited, tc.wantErr)
			}
		})
	}
}
