package broker

import (
	"context"
	"fmt"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/storage"
)

const (
	defaultAnalyticsBucket = time.Hour
	minAnalyticsBucket     = time.Minute
	maxAnalyticsBucket     = 24 * time.Hour
)

// GetJobAnalytics reads a consistent snapshot of retained history; it is
// observational and does not take the scheduler lock.
func (c *Control) GetJobAnalytics(ctx context.Context, req *pb.GetJobAnalyticsRequest) (*pb.GetJobAnalyticsResponse, error) {
	if req == nil {
		return nil, invalid("request", "request is required")
	}
	now := time.Now().UnixNano()
	from, err := contract.UnixNano(req.From)
	if err != nil {
		return nil, invalid("from", err.Error())
	}
	if from < 0 {
		return nil, invalid("from", "must not precede the Unix epoch")
	}
	to := now
	if req.To != nil {
		if to, err = contract.UnixNano(req.To); err != nil {
			return nil, invalid("to", err.Error())
		}
		to = min(to, now)
	}
	if from >= to {
		return nil, invalid("to", "end must be after start and start must be in the past")
	}
	bucket := defaultAnalyticsBucket
	if req.Bucket != nil {
		if err := req.Bucket.CheckValid(); err != nil {
			return nil, invalid("bucket", err.Error())
		}
		bucket = req.Bucket.AsDuration()
		if bucket%time.Second != 0 || bucket < minAnalyticsBucket || bucket > maxAnalyticsBucket {
			return nil, invalid("bucket", "expected whole seconds from 1m to 24h")
		}
	}
	if n := storage.AnalyticsBuckets(from, to, int64(bucket)); n > storage.MaxAnalyticsBuckets {
		return nil, invalid("bucket", fmt.Sprintf("range needs %d buckets, more than %d; use a coarser bucket or a shorter range",
			n, storage.MaxAnalyticsBuckets))
	}
	if req.Repository != nil && *req.Repository == "" {
		return nil, invalid("repository", "filter must be nonempty when set")
	}
	if req.ClientName != nil && *req.ClientName == "" {
		return nil, invalid("client_name", "filter must be nonempty when set")
	}
	var result *pb.GetJobAnalyticsResponse
	err = c.store.View(ctx, func(r *storage.Reader) error {
		var err error
		result, err = r.JobAnalytics(storage.AnalyticsQuery{
			FromNs: from, ToNs: to, BucketNs: int64(bucket), NowNs: now,
			Repository: req.Repository, ClientName: req.ClientName, IncludeHost: req.IncludeHostCpu,
		})
		return err
	})
	if err != nil {
		return nil, controlError(err)
	}
	return result, nil
}
