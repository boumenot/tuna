package broker

import (
	"context"
	"net/http"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/durationpb"
	"google.golang.org/protobuf/types/known/timestamppb"
)

func TestGetJobAnalyticsValidationAndREST(t *testing.T) {
	_, _, client, port := controlServer(t, 100000)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	now := time.Now()
	from := timestamppb.New(now.Add(-3 * time.Hour))

	response, err := client.GetJobAnalytics(ctx, &pb.GetJobAnalyticsRequest{
		From: from, To: timestamppb.New(now.Add(time.Hour)), IncludeHostCpu: true,
	})
	if err != nil {
		t.Fatal(err)
	}
	if response.Bucket.AsDuration() != time.Hour || len(response.Buckets) < 3 || len(response.Buckets) > 4 ||
		response.To.AsTime().After(time.Now()) || response.MachineId == "" {
		t.Fatalf("defaults and clamping: %v", response)
	}

	for _, tt := range []struct {
		name string
		req  *pb.GetJobAnalyticsRequest
	}{
		{"missing from", &pb.GetJobAnalyticsRequest{}},
		{"pre-epoch", &pb.GetJobAnalyticsRequest{From: contract.Timestamp(-1)}},
		{"future from", &pb.GetJobAnalyticsRequest{From: timestamppb.New(now.Add(time.Hour))}},
		{"empty range", &pb.GetJobAnalyticsRequest{From: from, To: from}},
		{"short bucket", &pb.GetJobAnalyticsRequest{From: from, Bucket: durationpb.New(59 * time.Second)}},
		{"long bucket", &pb.GetJobAnalyticsRequest{From: from, Bucket: durationpb.New(25 * time.Hour)}},
		{"fractional bucket", &pb.GetJobAnalyticsRequest{From: from, Bucket: durationpb.New(90*time.Second + time.Millisecond)}},
		{"too many buckets", &pb.GetJobAnalyticsRequest{From: timestamppb.New(now.Add(-48 * time.Hour)), Bucket: durationpb.New(time.Minute)}},
		{"empty repository", &pb.GetJobAnalyticsRequest{From: from, Repository: proto.String("")}},
		{"empty client", &pb.GetJobAnalyticsRequest{From: from, ClientName: proto.String("")}},
	} {
		if _, err := client.GetJobAnalytics(ctx, tt.req); status.Code(err) != codes.InvalidArgument {
			t.Errorf("%s: error = %v, want InvalidArgument", tt.name, err)
		}
	}

	fixed := timestamppb.New(now.Add(-2 * time.Hour).Truncate(time.Hour))
	fixedTo := timestamppb.New(fixed.AsTime().Add(time.Hour))
	grpcResponse, err := client.GetJobAnalytics(ctx, &pb.GetJobAnalyticsRequest{
		From: fixed, To: fixedTo, Bucket: durationpb.New(30 * time.Minute)})
	if err != nil {
		t.Fatal(err)
	}
	code, data := rest(t, port, http.MethodGet, "/analytics/jobs?from="+fixed.AsTime().Format(time.RFC3339Nano)+
		"&to="+fixedTo.AsTime().Format(time.RFC3339Nano)+"&bucket=1800s", "")
	var restResponse pb.GetJobAnalyticsResponse
	if code != http.StatusOK || protojson.Unmarshal(data, &restResponse) != nil || !proto.Equal(grpcResponse, &restResponse) {
		t.Fatalf("REST differs from gRPC: %d %s, gRPC=%v", code, data, grpcResponse)
	}
	if code, data := rest(t, port, http.MethodGet, "/analytics/jobs?from="+fixed.AsTime().Format(time.RFC3339Nano)+"&bucket=1s", ""); code != http.StatusBadRequest {
		t.Fatalf("REST accepted a 1s bucket: %d %s", code, data)
	}
}
