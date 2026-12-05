package scheduler

import (
	"context"
	"errors"
	"testing"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/procid"
	"github.com/boumenot/tuna/apps/tuna/storage"
	"google.golang.org/grpc/metadata"
	"google.golang.org/protobuf/proto"
)

type fakeContainment struct {
	empty     bool
	err       error
	adoptions int
	forgot    bool
	durable   string // returned by Adopt
	seen      []string
}

func (c *fakeContainment) Adopt(context.Context, string, *pb.RunnerIncarnation, *pb.ProcessIdentity, string) (string, error) {
	c.adoptions++
	return c.durable, c.err
}
func (c *fakeContainment) Empty(_ context.Context, _ *pb.Job, ref string) (bool, error) {
	c.seen = append(c.seen, ref)
	return c.empty, c.err
}
func (c *fakeContainment) Terminate(_ context.Context, _ *pb.Job, ref string) error {
	c.seen = append(c.seen, ref)
	return c.err
}
func (c *fakeContainment) Forget(_ *pb.Job, ref string) error {
	c.seen = append(c.seen, ref)
	c.forgot = true
	return nil
}
func (c *fakeContainment) Close() error { return nil }

func TestFinishRequiresEmptyAcquiredJob(t *testing.T) {
	probe := &fakeProbe{}
	h, _ := launchHarness(t, 1, probe)
	containment := &fakeContainment{}
	h.s.containment = containment
	l := h.granted(1)
	h.start1(&l, 4242)
	probe.exit(4242)
	if _, _, err := h.s.ReportFinished(h.ctx, l.id, l.grant, l.req.Runner, l.proc, exited(0)); err != nil {
		t.Fatal(err)
	}
	if h.job(l.id).State == pb.JobState_JOB_STATE_FINISHED || containment.forgot {
		t.Fatal("released a nonempty job")
	}
	containment.empty = true
	containment.err = errors.New("accounting denied")
	if _, err := h.s.Reconcile(h.ctx); err != nil {
		t.Fatal(err)
	}
	if h.job(l.id).State == pb.JobState_JOB_STATE_FINISHED {
		t.Fatal("released after an accounting failure")
	}
	containment.err = nil
	if _, err := h.s.Reconcile(h.ctx); err != nil {
		t.Fatal(err)
	}
	h.expectState(l.id, pb.JobState_JOB_STATE_FINISHED)
	if !containment.forgot {
		t.Fatal("verified release did not close the acquired handle")
	}
}

func TestContainmentMetadataRejectsUnverifiedIncarnation(t *testing.T) {
	h, _ := launchHarness(t, 1, &fakeProbe{})
	l := h.granted(1)
	h.start1(&l, 4242)
	containment := &fakeContainment{}
	h.s.containment = containment
	ctx := metadata.NewIncomingContext(h.ctx, metadata.Pairs(procid.ContainmentMetadata, "123"))
	stale := proto.Clone(l.req.Runner).(*pb.RunnerIncarnation)
	stale.IncarnationId = uuid4(t)
	if err := h.s.AdoptContainment(ctx, l.id, l.grant, stale, l.proc); !errors.Is(err, storage.ErrIdentity) {
		t.Fatalf("stale runner accepted: %v", err)
	}
	if containment.adoptions != 0 {
		t.Fatal("interpreted unverified runner handle")
	}
	if err := h.s.AdoptContainment(h.ctx, l.id, l.grant, l.req.Runner, l.proc); err == nil {
		t.Fatal("missing handle accepted")
	}
	if err := h.s.AdoptContainment(ctx, l.id, l.grant, l.req.Runner, l.proc); err != nil {
		t.Fatal(err)
	}
	if containment.adoptions != 1 {
		t.Fatal("verified handle was not adopted")
	}
}

func TestDurableContainmentReachesReleaseChecks(t *testing.T) {
	probe := &fakeProbe{}
	h, _ := launchHarness(t, 1, probe)
	containment := &fakeContainment{durable: "7:job"}
	h.s.containment = containment
	l := h.granted(1)
	if err := h.s.AdoptContainment(h.ctx, l.id, l.grant, l.req.Runner, nil); err != nil || containment.adoptions != 0 {
		t.Fatalf("value is optional before the root exists: %v %d", err, containment.adoptions)
	}
	ctx := metadata.NewIncomingContext(h.ctx, metadata.Pairs(procid.ContainmentMetadata, "value"))
	if err := h.s.AdoptContainment(ctx, l.id, l.grant, l.req.Runner, nil); err != nil || containment.adoptions != 1 {
		t.Fatalf("claim-time adoption: %v %d", err, containment.adoptions)
	}
	h.start1(&l, 4242)
	probe.exit(4242)
	containment.empty = true
	if _, _, err := h.s.ReportFinished(h.ctx, l.id, l.grant, l.req.Runner, l.proc, exited(0)); err != nil {
		t.Fatal(err)
	}
	if _, err := h.s.Reconcile(h.ctx); err != nil {
		t.Fatal(err)
	}
	h.expectState(l.id, pb.JobState_JOB_STATE_FINISHED)
	if len(containment.seen) == 0 {
		t.Fatal("containment was not consulted")
	}
	for _, ref := range containment.seen {
		if ref != "7:job" {
			t.Fatalf("containment saw %q, want the recorded reference", containment.seen)
		}
	}
	containment.durable = "8:job"
	h2, _ := launchHarness(t, 1, probe)
	h2.s.containment = containment
	l2 := h2.granted(1)
	if err := h2.s.AdoptContainment(ctx, l2.id, l2.grant, l2.req.Runner, nil); err != nil {
		t.Fatal(err)
	}
	containment.durable = "9:job"
	if err := h2.s.AdoptContainment(ctx, l2.id, l2.grant, l2.req.Runner, nil); !errors.Is(err, storage.ErrIdentity) {
		t.Fatalf("changed durable reference accepted: %v", err)
	}
}
