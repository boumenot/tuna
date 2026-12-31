package runner

import (
	"bytes"
	"context"
	"net"
	"strings"
	"testing"

	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"google.golang.org/grpc"
	"google.golang.org/protobuf/proto"
)

type olderBroker struct {
	pb.UnimplementedControlServiceServer
}

func (olderBroker) GetHealth(context.Context, *pb.GetHealthRequest) (*pb.Health, error) {
	return &pb.Health{Live: true, Ready: true, ServiceIdentity: contract.ServiceIdentity, ServiceVersion: contract.ServiceVersion,
		ProtocolVersion: contract.ProtocolVersion, MinProtocolVersion: contract.MinProtocolVersion}, nil
}

func TestAutoWeightAndKeyRequireBrokerSupport(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := grpc.NewServer()
	pb.RegisterControlServiceServer(server, olderBroker{})
	go server.Serve(listener)
	t.Cleanup(server.Stop)
	for _, adjust := range []func(*Options){
		func(o *Options) { o.AutoWeight = true },
		func(o *Options) { o.MatchKey = proto.String("tests") },
	} {
		var log bytes.Buffer
		o := Options{Port: listener.Addr().(*net.TCPAddr).Port, Env: []string{}, Log: &log, Command: []string{"true"}}
		adjust(&o)
		if code := Run(context.Background(), o); code != ExitSoftware || !strings.Contains(log.String(), "upgrade the broker") {
			t.Fatalf("exit %d; log %q", code, log.String())
		}
	}
}
