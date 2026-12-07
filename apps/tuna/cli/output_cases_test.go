package cli

import (
	"encoding/json"
	"os"
	"strconv"
	"strings"
	"testing"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/types/known/durationpb"
)

// TestOutputStatusCases checks the shared captured-output cases that the
// monitors' Core tests also check, so the CLI and monitors cannot drift.
func TestOutputStatusCases(t *testing.T) {
	data, err := os.ReadFile("../../../docs/design/monitor/output-status.json")
	if err != nil {
		t.Fatal(err)
	}
	var file struct {
		Cases []struct {
			Name     string          `json:"name"`
			Finished bool            `json:"finished"`
			Summary  json.RawMessage `json:"summary"`
			Status   []string        `json:"status"`
			Marker   *string         `json:"marker"`
		} `json:"cases"`
		Elapsed []struct {
			Elapsed json.RawMessage `json:"elapsed"`
			Text    string          `json:"text"`
		} `json:"elapsed"`
		Bytes []struct {
			Bytes string `json:"bytes"`
			Text  string `json:"text"`
		} `json:"bytes"`
	}
	if err := json.Unmarshal(data, &file); err != nil {
		t.Fatal(err)
	}
	if len(file.Cases) < 8 || len(file.Elapsed) == 0 || len(file.Bytes) == 0 {
		t.Fatal("missing output-status cases")
	}
	for _, c := range file.Cases {
		t.Run(c.Name, func(t *testing.T) {
			s := &pb.OutputSummary{}
			if err := protojson.Unmarshal(c.Summary, s); err != nil {
				t.Fatal(err)
			}
			got, ok := CaptureStatus(s, c.Finished)
			if want := strings.Join(c.Status, " · "); !ok || got != want {
				t.Errorf("status = %q (%t), want %q", got, ok, want)
			}
			if c.Marker != nil {
				if got := SkippedMarker(s); got != *c.Marker {
					t.Errorf("marker = %q, want %q", got, *c.Marker)
				}
			}
		})
	}
	for _, c := range file.Elapsed {
		d := &durationpb.Duration{}
		if err := protojson.Unmarshal(c.Elapsed, d); err != nil {
			t.Fatal(err)
		}
		if got := FormatElapsed(d.AsDuration()); got != c.Text {
			t.Errorf("elapsed %s = %q, want %q", c.Elapsed, got, c.Text)
		}
	}
	for _, c := range file.Bytes {
		n, err := strconv.ParseInt(c.Bytes, 10, 64)
		if err != nil {
			t.Fatal(err)
		}
		if got := FormatBytes(n); got != c.Text {
			t.Errorf("bytes %d = %q, want %q", n, got, c.Text)
		}
	}
}
