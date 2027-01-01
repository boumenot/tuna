package storage

import (
	"context"
	"errors"
	"sort"
	"strings"
	"testing"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/protobuf/proto"
)

func TestFinishedOrderPaginationAndSequence(t *testing.T) {
	f := setup(t)
	var jobs []*pb.Job
	for i := 0; i < 4; i++ {
		job := f.submit(f.request(), contract.AdmissionQueued, nil).Job
		jobs = append(jobs, job)
		f.write(func(tx *Tx) error {
			return tx.exec("UPDATE jobs SET queued_at_ns=? WHERE id=?", i+1, job.JobId)
		})
	}

	for _, step := range []struct {
		index int
		at    int64
	}{{1, 100}, {2, 200}, {0, 300}, {3, 300}} {
		f.write(func(tx *Tx) error {
			tx.at = step.at
			return tx.Cancel(jobs[step.index].JobId, nil)
		})
	}

	request := &pb.ListJobsRequest{
		States: []pb.JobState{pb.JobState_JOB_STATE_FINISHED}, PageSize: 1, OrderByFinishedAt: true,
	}
	var got []string
	var sequence int64
	err := f.store.View(f.ctx, func(r *Reader) error {
		var err error
		sequence, err = r.EventSequence()
		if err != nil {
			return err
		}
		for {
			page, err := r.ListJobs(request)
			if err != nil {
				return err
			}
			if page.EventSeq != sequence {
				t.Fatalf("snapshot sequence = %d, want %d", page.EventSeq, sequence)
			}
			for _, job := range page.Jobs {
				got = append(got, job.JobId)
			}
			if page.NextPageToken == "" {
				break
			}
			request.PageToken = page.NextPageToken
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	tied := []string{jobs[0].JobId, jobs[3].JobId}
	sort.Sort(sort.Reverse(sort.StringSlice(tied)))
	want := append(tied, jobs[2].JobId, jobs[1].JobId)
	if len(got) != len(want) {
		t.Fatalf("finished order = %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("finished order = %v, want %v", got, want)
		}
	}

	err = f.store.View(f.ctx, func(r *Reader) error {
		defaultOrder, err := r.ListJobs(&pb.ListJobsRequest{PageSize: 1})
		if err != nil {
			return err
		}
		if len(defaultOrder.Jobs) != 1 || defaultOrder.Jobs[0].JobId != jobs[3].JobId {
			t.Fatalf("default queued order changed: %v", defaultOrder.Jobs)
		}
		request.PageToken = defaultOrder.NextPageToken
		_, err = r.ListJobs(request)
		if !errors.Is(err, ErrPageToken) {
			t.Fatalf("cursor reused with different ordering: %v", err)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestFinishedPageAndSequenceShareAReadSnapshot(t *testing.T) {
	f := setup(t)
	job := f.submit(f.request(), contract.AdmissionQueued, nil).Job
	writer, err := Open(f.ctx, f.path)
	if err != nil {
		t.Fatal(err)
	}
	defer writer.Close()

	var oldSequence int64
	err = f.store.View(f.ctx, func(r *Reader) error {
		var err error
		oldSequence, err = r.EventSequence()
		if err != nil {
			return err
		}
		if _, err := writer.Write(context.Background(), func(tx *Tx) error {
			return tx.Cancel(job.JobId, nil)
		}); err != nil {
			return err
		}
		page, err := r.ListJobs(&pb.ListJobsRequest{
			States: []pb.JobState{pb.JobState_JOB_STATE_FINISHED}, OrderByFinishedAt: true,
		})
		if err != nil {
			return err
		}
		if page.EventSeq != oldSequence || len(page.Jobs) != 0 {
			t.Fatalf("page mixed snapshots: sequence=%d jobs=%v, before=%d", page.EventSeq, page.Jobs, oldSequence)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	err = f.store.View(f.ctx, func(r *Reader) error {
		page, err := r.ListJobs(&pb.ListJobsRequest{
			States: []pb.JobState{pb.JobState_JOB_STATE_FINISHED}, OrderByFinishedAt: true,
		})
		if err != nil {
			return err
		}
		if page.EventSeq <= oldSequence || len(page.Jobs) != 1 || page.Jobs[0].JobId != job.JobId {
			t.Fatalf("new snapshot: sequence=%d jobs=%v", page.EventSeq, page.Jobs)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestFinishedPageUsesCompletionIndex(t *testing.T) {
	f := setup(t)
	err := f.store.View(f.ctx, func(r *Reader) error {
		rows, err := r.q.QueryContext(r.ctx, `EXPLAIN QUERY PLAN SELECT id FROM `+finishedJobsSource+`
			WHERE state='finished' AND (finished_at_ns,id) < (?,?)
			ORDER BY finished_at_ns DESC,id DESC LIMIT ?`, 100, "id", 51)
		if err != nil {
			return err
		}
		defer rows.Close()
		var plan []string
		for rows.Next() {
			var id, parent, unused int
			var detail string
			if err := rows.Scan(&id, &parent, &unused, &detail); err != nil {
				return err
			}
			plan = append(plan, detail)
		}
		if err := rows.Err(); err != nil {
			return err
		}
		text := strings.Join(plan, "; ")
		if !strings.Contains(text, "jobs_finished") || strings.Contains(text, "TEMP B-TREE") {
			t.Fatalf("completion query is not index-ordered: %s", text)
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestListJobsFilters(t *testing.T) {
	f := setup(t)
	type spec struct{ repository, client string }
	specs := []spec{{"a/one", "cli"}, {"a/one", "ide"}, {"b/two", "cli"}, {"", "cli"}}
	var ids []string
	for i, s := range specs {
		req := f.request()
		req.Client = &pb.ClientInfo{Name: proto.String(s.client)}
		if s.repository != "" {
			req.Attribution = &pb.Attribution{Repository: proto.String(s.repository)}
		}
		job := f.submit(req, contract.AdmissionQueued, nil).Job
		ids = append(ids, job.JobId)
		f.write(func(tx *Tx) error {
			return tx.exec("UPDATE jobs SET queued_at_ns=? WHERE id=?", (i+1)*100, job.JobId)
		})
	}
	f.write(func(tx *Tx) error { return tx.Cancel(ids[1], nil) })

	list := func(req *pb.ListJobsRequest) ([]string, string, error) {
		var got []string
		var next string
		err := f.store.View(f.ctx, func(r *Reader) error {
			page, err := r.ListJobs(req)
			if err != nil {
				return err
			}
			for _, job := range page.Jobs {
				got = append(got, job.JobId)
			}
			next = page.NextPageToken
			return nil
		})
		return got, next, err
	}
	for name, tc := range map[string]struct {
		req  *pb.ListJobsRequest
		want []string
	}{
		"all":          {&pb.ListJobsRequest{}, []string{ids[3], ids[2], ids[1], ids[0]}},
		"queued":       {&pb.ListJobsRequest{States: []pb.JobState{pb.JobState_JOB_STATE_QUEUED}}, []string{ids[3], ids[2], ids[0]}},
		"finished":     {&pb.ListJobsRequest{States: []pb.JobState{pb.JobState_JOB_STATE_FINISHED}}, []string{ids[1]}},
		"two states":   {&pb.ListJobsRequest{States: []pb.JobState{pb.JobState_JOB_STATE_RUNNING, pb.JobState_JOB_STATE_FINISHED}}, []string{ids[1]}},
		"repository":   {&pb.ListJobsRequest{Repository: proto.String("a/one")}, []string{ids[1], ids[0]}},
		"client":       {&pb.ListJobsRequest{ClientName: proto.String("cli")}, []string{ids[3], ids[2], ids[0]}},
		"both":         {&pb.ListJobsRequest{Repository: proto.String("a/one"), ClientName: proto.String("cli")}, []string{ids[0]}},
		"no match":     {&pb.ListJobsRequest{Repository: proto.String("missing")}, nil},
		"after":        {&pb.ListJobsRequest{QueuedAfter: contract.Timestamp(200)}, []string{ids[3], ids[2], ids[1]}},
		"before":       {&pb.ListJobsRequest{QueuedBefore: contract.Timestamp(200)}, []string{ids[0]}},
		"window":       {&pb.ListJobsRequest{QueuedAfter: contract.Timestamp(200), QueuedBefore: contract.Timestamp(400)}, []string{ids[2], ids[1]}},
		"largest page": {&pb.ListJobsRequest{PageSize: 500}, []string{ids[3], ids[2], ids[1], ids[0]}},
	} {
		got, next, err := list(tc.req)
		if err != nil || next != "" || strings.Join(got, ",") != strings.Join(tc.want, ",") {
			t.Errorf("%s: got %v next=%q err=%v, want %v", name, got, next, err, tc.want)
		}
	}

	var got []string
	req := &pb.ListJobsRequest{ClientName: proto.String("cli"), PageSize: 2}
	for {
		page, next, err := list(req)
		if err != nil {
			t.Fatal(err)
		}
		got = append(got, page...)
		if next == "" {
			break
		}
		req.PageToken = next
	}
	if want := []string{ids[3], ids[2], ids[0]}; strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("filtered pages = %v, want %v", got, want)
	}

	_, next, err := list(&pb.ListJobsRequest{Repository: proto.String("a/one"), PageSize: 1})
	if err != nil || next == "" {
		t.Fatalf("first repository page: next=%q err=%v", next, err)
	}
	for name, req := range map[string]*pb.ListJobsRequest{
		"changed filter": {Repository: proto.String("b/two"), PageSize: 1, PageToken: next},
		"bad encoding":   {PageToken: "!"},
		"bad json":       {PageToken: "bm90LWpzb24"},
		"oversized page": {PageSize: 501},
	} {
		if _, _, err := list(req); !errors.Is(err, ErrPageToken) {
			t.Errorf("%s: err = %v, want ErrPageToken", name, err)
		}
	}
	for _, state := range []pb.JobState{pb.JobState_JOB_STATE_UNSPECIFIED, pb.JobState(99)} {
		if _, _, err := list(&pb.ListJobsRequest{States: []pb.JobState{state}}); err == nil {
			t.Errorf("state %v accepted", state)
		}
	}
}
