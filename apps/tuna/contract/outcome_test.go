package contract

import (
	"encoding/json"
	"os"
	"testing"

	tunapb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/encoding/protojson"
)

// TestFailureReasonCases checks every shared case that the monitors' Core
// tests also check, so the CLI and monitors cannot drift apart.
func TestFailureReasonCases(t *testing.T) {
	data, err := os.ReadFile("../../../docs/design/monitor/failure-reasons.json")
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Cases []struct {
			Name    string          `json:"name"`
			Job     json.RawMessage `json:"job"`
			Outcome string          `json:"outcome"`
			Reason  *string         `json:"reason"`
			Detail  *string         `json:"detail"`
		} `json:"cases"`
	}
	if err := json.Unmarshal(data, &file); err != nil {
		t.Fatal(err)
	}
	if len(file.Cases) == 0 {
		t.Fatal("no failure-reason cases")
	}
	for _, c := range file.Cases {
		t.Run(c.Name, func(t *testing.T) {
			job := &tunapb.Job{}
			if err := protojson.Unmarshal(c.Job, job); err != nil {
				t.Fatal(err)
			}
			if got := ClassifyOutcome(job); string(got) != c.Outcome {
				t.Errorf("outcome = %q, want %q", got, c.Outcome)
			}
			reason, ok := ReasonForFailure(job)
			if c.Reason == nil {
				if ok {
					t.Errorf("reason = %+v, want none", reason)
				}
				return
			}
			want := FailureReason{Reason: *c.Reason}
			if c.Detail != nil {
				want.Detail = *c.Detail
			}
			if !ok || reason != want {
				t.Errorf("reason = %+v (%t), want %+v", reason, ok, want)
			}
		})
	}
}
