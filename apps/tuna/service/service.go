// Package service runs the per-user Tuna broker: it owns the singleton lock,
// the database, the one scheduler and the loopback transport.
package service

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"time"

	"github.com/boumenot/tuna/apps/tuna/attribution"
	"github.com/boumenot/tuna/apps/tuna/broker"
	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/hostmetrics"
	"github.com/boumenot/tuna/apps/tuna/jobmetrics"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"github.com/boumenot/tuna/apps/tuna/scheduler"
	"github.com/boumenot/tuna/apps/tuna/storage"
	"github.com/boumenot/tuna/apps/tuna/transport"
)

const MaintenanceInterval = time.Second

var ErrLocked = errors.New("another Tuna broker holds the per-user singleton lock")

type Options struct {
	Port int

	DataDir string
	// LockDir is for isolated embedding and tests. The CLI always uses the
	// account's stable default directory, independent of DataDir and HOME.
	LockDir string
	// Capacity 0 selects the default for this machine.
	Capacity uint32
	// LoadLimitPercent 0 selects the default CPU sharing limit.
	LoadLimitPercent uint32
	// BackfillLimit nil selects the default; a pointer to zero disables backfill.
	BackfillLimit  *uint32
	ServiceVersion string
	Log            io.Writer
	// Sampler defaults to the host's native resource sampler.
	Sampler scheduler.Sampler
	// JobSampler observes historical job resources independently of admission.
	JobSampler jobmetrics.Source
	// HostMetrics defaults to the host's native analytics source; samples
	// are observational and never used for admission.
	HostMetrics hostmetrics.Source
	// EventMaxAge and EventMaxCount bound durable event replay; zero selects
	// the initial 24-hour/100,000-event limits. Job history is unaffected.
	EventMaxAge   time.Duration
	EventMaxCount int64
	// LaunchTimeout defaults to scheduler.LaunchTimeout.
	LaunchTimeout time.Duration
	// Cancellation timeouts default to the scheduler's initial deadlines.
	CancelAckTimeout        time.Duration
	CancelCompletionTimeout time.Duration
	// Ready, when set, is called once the transport listens and admission
	// is open.
	Ready func(port int)
}

// Lock is the held singleton. The OS releases it when its owner exits; the
// lock file is never unlinked, so its inode stays stable.
type Lock struct{ file *os.File }

func (l *Lock) Release() error { return l.file.Close() }

// Run serves until ctx is cancelled or the transport fails, then closes the
// transport and records a clean scheduler stop. A listener conflict is
// returned (wrapping transport.ErrPortInUse); another port is never chosen.
// Reservations left by an earlier run stay held as occupied capacity until
// reconciliation establishes the required release evidence.
func Run(ctx context.Context, o Options) (err error) {
	if runtime.GOOS != "darwin" && runtime.GOOS != "linux" && runtime.GOOS != "windows" {
		return errors.New("the Tuna broker is implemented only on macOS, Linux and Windows")
	}
	var logMu sync.Mutex
	logf := func(format string, args ...any) {
		logMu.Lock()
		defer logMu.Unlock()
		if o.Log != nil {
			_, _ = fmt.Fprintf(o.Log, logTime(time.Now())+" tuna service: "+format+"\n", args...)
		}
	}
	if o.LockDir == "" {
		if o.LockDir, err = DefaultDataDir(); err != nil {
			return err
		}
	}
	if o.DataDir == "" {
		o.DataDir = o.LockDir
	}
	if o.Sampler == nil {
		o.Sampler = scheduler.DefaultSampler()
	}
	if o.Capacity == 0 {
		sample, err := o.Sampler.Sample(ctx)
		if err != nil {
			return fmt.Errorf("default capacity: %w", err)
		}
		o.Capacity = scheduler.DefaultCapacity(runtime.NumCPU(), sample.TotalMemoryBytes)
	}
	lock, err := AcquireLock(o.LockDir)
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, lock.Release()) }()

	if err := privateDir(o.DataDir); err != nil {
		return err
	}
	if err := privateStorageFiles(o.DataDir); err != nil {
		return err
	}
	store, err := storage.Open(ctx, filepath.Join(o.DataDir, "broker.db"))
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, store.Close()) }()

	hub := broker.NewHub()
	lifecycle := newLifecycleLog(logf)
	cfg := scheduler.DefaultConfig(o.Capacity)
	if o.LoadLimitPercent != 0 {
		cfg.MaxCPULoadPercent = o.LoadLimitPercent
	}
	if o.BackfillLimit != nil {
		cfg.BackfillLimit = *o.BackfillLimit
	}
	if o.LaunchTimeout != 0 {
		cfg.LaunchTimeout = o.LaunchTimeout
	}
	if o.CancelAckTimeout != 0 {
		cfg.CancelAckTimeout = o.CancelAckTimeout
	}
	if o.CancelCompletionTimeout != 0 {
		cfg.CancelCompletionTimeout = o.CancelCompletionTimeout
	}
	containment := procid.NewJobRegistry()
	if containment != nil {
		defer func() { err = errors.Join(err, containment.Close()) }()
	}
	sched, _, err := scheduler.Start(ctx, store, scheduler.Options{
		Config:         cfg,
		ServiceVersion: o.ServiceVersion,
		PID:            int64(os.Getpid()),
		Sampler:        o.Sampler,
		Publish: func(events []*pb.BrokerEvent) {
			hub.Publish(events)
			lifecycle.observe(events)
		},
		Processes:   procid.Probe{},
		Terminator:  procid.Terminator{},
		Containment: containment,
		Warnf:       logf,
		Infof:       logf,
	})
	if err != nil {
		return err
	}
	defer func() { err = errors.Join(err, sched.Stop(context.WithoutCancel(ctx))) }()

	b, err := newBroker(sched, store, hub, o)
	if err != nil {
		return err
	}
	if err := b.resources.restore(ctx); err != nil {
		return fmt.Errorf("restore job resource summaries: %w", err)
	}
	server, err := transport.Listen(o.Port, b)
	if err != nil {
		return err
	}
	serveErr := make(chan error, 1)
	go func() { serveErr <- server.Serve() }()
	defer func() { err = errors.Join(err, server.Close()) }()

	// Earlier unreleased reservations are loaded as occupied capacity, so
	// opening admission cannot oversubscribe them.
	if _, err := sched.MarkReady(ctx); err != nil && !sched.Ready() {
		return fmt.Errorf("open admission: %w", err)
	}
	var wg sync.WaitGroup
	maintenance, stop := context.WithCancel(ctx)
	defer func() { stop(); wg.Wait() }()
	if runtime.GOOS == "windows" {
		wg.Add(1)
		go func() {
			defer wg.Done()
			sched.RunResourceSampling(maintenance)
		}()
	}
	logf("ready on 127.0.0.1:%d with capacity %d", server.Port(), o.Capacity)
	if o.Ready != nil {
		o.Ready(server.Port())
	}

	wg.Add(3)
	go func() {
		defer wg.Done()
		maintain(maintenance, sched, b, logf)
	}()
	go func() {
		defer wg.Done()
		hostSource := o.HostMetrics
		if hostSource == nil {
			hostSource = hostmetrics.Default()
		}
		sampleHost(maintenance, store, hostSource, logf)
	}()
	go func() {
		defer wg.Done()
		b.resources.run(maintenance, logf)
	}()

	select {
	case <-ctx.Done():
		// Queued runners that see the notice keep their jobs through a
		// restart within their long reconnect window.
		b.Runner.Shutdown(2 * time.Second)
		return nil
	case err := <-serveErr:
		if err == nil {
			err = errors.New("transport stopped")
		}
		return err
	}
}

// logTime is the UTC, millisecond-precision timestamp prefixing every
// service log line.
func logTime(t time.Time) string {
	return t.UTC().Format("2006-01-02T15:04:05.000Z07:00")
}

func sampleHost(ctx context.Context, store *storage.Store, source hostmetrics.Source, logf func(string, ...any)) {
	sampler := hostmetrics.NewSampler(source)
	ticker := time.NewTicker(hostmetrics.Interval)
	defer ticker.Stop()
	failing := false
	for {
		now := time.Now()
		boot, err := procid.CurrentBootID()
		if err != nil {
			boot = ""
		}
		if sample, ok := sampler.Sample(now, boot); ok {
			_, err = store.Write(ctx, func(tx *storage.Tx) error {
				return tx.RecordHostSample(storage.HostSample{
					AtNs:                 now.UnixNano(),
					IntervalMs:           sample.Interval.Milliseconds(),
					BootID:               boot,
					LogicalCPUs:          int64(sample.LogicalCPUs),
					CPUBusyPercent:       sample.CPUBusyPercent,
					MemoryTotalBytes:     sample.MemoryTotalBytes,
					MemoryAvailableBytes: sample.MemoryAvailableBytes,
				}, now.Add(-hostmetrics.Retention).UnixNano())
			})
			if err != nil && ctx.Err() == nil && !failing {
				logf("host metrics: %v", err)
			}
			failing = err != nil
		}
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func maintain(ctx context.Context, sched *scheduler.Scheduler, b *composite, logf func(string, ...any)) {
	ticker := time.NewTicker(MaintenanceInterval)
	defer ticker.Stop()
	warned := map[string]bool{}
	warnTakeovers := func() {
		snapshot, err := sched.Snapshot(ctx)
		if err != nil {
			if ctx.Err() == nil {
				logf("inspect pending takeovers: %v", err)
			}
			return
		}
		active := map[string]bool{}
		for _, j := range snapshot.ActiveJobs {
			if j.BrokerTermination == nil || j.State == pb.JobState_JOB_STATE_FINISHED {
				continue
			}
			active[j.JobId] = true
			if !warned[j.JobId] {
				logf("job %s: takeover %s; force-stopping tracked processes with fingerprint-checked signals, reservation held until exit is verified",
					j.JobId, j.BrokerTermination.Reason)
			}
		}
		warned = active
	}
	warnTakeovers()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
		if _, err := sched.Tick(ctx); err != nil && ctx.Err() == nil {
			logf("grace maintenance: %v", err)
		}
		now := time.Now()
		if holders, _, err := sched.ExpireMaintenanceDrain(ctx, now); err != nil && ctx.Err() == nil {
			logf("maintenance drain deadline: %v", err)
		} else if len(holders) > 0 {
			logf("maintenance drain deadline passed with %d job(s) still holding reservations; restored the previous queue mode", len(holders))
			for _, j := range holders {
				logf("maintenance drain held by job %s (%s): running %s, command %q",
					j.JobId, attribution.JobLabel(j.Attribution, j.JobId), contract.RunningFor(j, now).Round(time.Second), j.Command)
			}
		}
		discovery, cancel := context.WithTimeout(ctx, jobSampleTimeout)
		err := sched.Discover(discovery, b.discovery)
		cancel()
		if err != nil && ctx.Err() == nil {
			logf("process discovery: %v", err)
		}
		if _, err := sched.Reconcile(ctx); err != nil && ctx.Err() == nil {
			logf("release reconciliation: %v", err)
		}
		warnTakeovers()
		if err := sched.Terminate(ctx); err != nil && ctx.Err() == nil {
			logf("takeover termination: %v", err)
		}
		if err := b.maintain(ctx); err != nil && ctx.Err() == nil {
			logf("event retention: %v", err)
		}
	}
}
