package supervisor

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestLoopThrottlesRestartsFromEachStart(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	clock := time.Unix(0, 0)
	runtimes := []time.Duration{time.Second, time.Minute, 0}
	results := []error{nil, nil, errors.New("access denied")}
	var delays []time.Duration
	var logs []string
	starts := 0
	Loop(ctx, func() (int, error) {
		i := starts
		starts++
		clock = clock.Add(runtimes[i])
		return 75, results[i]
	}, Throttle, func() time.Time { return clock },
		func(_ context.Context, d time.Duration) bool {
			delays = append(delays, d)
			clock = clock.Add(d)
			if len(delays) == len(runtimes) {
				cancel()
				return false
			}
			return true
		},
		func(format string, args ...any) { logs = append(logs, fmt.Sprintf(format, args...)) })
	if want := []time.Duration{29 * time.Second, 0, Throttle}; !reflect.DeepEqual(delays, want) {
		t.Fatalf("delays = %v, want %v", delays, want)
	}
	text := strings.Join(logs, "\n")
	for _, want := range []string{"broker exited with code 75", "cannot start broker: access denied", "restarting broker in 29s"} {
		if !strings.Contains(text, want) {
			t.Errorf("logs %q missing %q", text, want)
		}
	}
}

func TestSleepStopsWithContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if Sleep(ctx, time.Hour) {
		t.Fatal("a cancelled sleep reported completion")
	}
	if !Sleep(context.Background(), 0) {
		t.Fatal("a zero sleep did not complete")
	}
}

func TestRotateLogKeepsOnePreviousLog(t *testing.T) {
	path := filepath.Join(t.TempDir(), "service.log")
	if err := RotateLog(path, 4); err != nil {
		t.Fatalf("missing log: %v", err)
	}
	for _, step := range []struct {
		content, current, previous string
	}{
		{"1234", "1234", ""},
		{"12345", "", "12345"},
		{"abcdef", "", "abcdef"},
	} {
		if err := os.WriteFile(path, []byte(step.content), 0600); err != nil {
			t.Fatal(err)
		}
		if err := RotateLog(path, 4); err != nil {
			t.Fatal(err)
		}
		current, _ := os.ReadFile(path)
		previous, _ := os.ReadFile(path + ".1")
		if string(current) != step.current || (step.previous != "" && string(previous) != step.previous) {
			t.Fatalf("after %q: current %q previous %q", step.content, current, previous)
		}
	}
}
