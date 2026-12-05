package service

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/hostmetrics"
	"github.com/boumenot/tuna/apps/tuna/storage"
)

type fakeHost struct{}

func (fakeHost) CPU() (hostmetrics.CPUCounters, error) {
	return hostmetrics.CPUCounters{}, errors.New("unavailable")
}
func (fakeHost) Memory() (hostmetrics.Memory, error) {
	return hostmetrics.Memory{TotalBytes: 1000, AvailableBytes: 250}, nil
}

func TestSampleHostRecordsImmediately(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	store, err := storage.Open(ctx, filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	start := time.Now()
	done := make(chan struct{})
	go func() { sampleHost(ctx, store, fakeHost{}, t.Logf); close(done) }()
	deadline := time.Now().Add(5 * time.Second)
	for {
		end := time.Now()
		var got int
		err := store.View(ctx, func(r *storage.Reader) error {
			response, err := r.JobAnalytics(storage.AnalyticsQuery{FromNs: start.UnixNano() - int64(time.Minute),
				ToNs: end.UnixNano() + 1, BucketNs: int64(time.Hour), NowNs: end.UnixNano() + 1, IncludeHost: true})
			if err != nil {
				return err
			}
			for _, b := range response.Buckets {
				if b.HostCpuSamples != 0 {
					t.Fatalf("CPU recorded without counters: %v", b)
				}
				if b.HostMemorySamples > 0 && *b.HostMemoryUsedAvgBytes == 750 {
					got++
				}
			}
			return nil
		})
		if err != nil {
			t.Fatal(err)
		}
		if got > 0 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("no host sample recorded")
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	<-done
}
