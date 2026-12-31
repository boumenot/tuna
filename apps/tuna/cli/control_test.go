package cli

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/boumenot/tuna/apps/tuna/attribution"
	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/transport"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
)

type compatibilityServer struct {
	pb.UnimplementedControlServiceServer
	version  string
	protocol uint32
	status   *pb.BrokerStatus
}

func (s compatibilityServer) GetHealth(context.Context, *pb.GetHealthRequest) (*pb.Health, error) {
	protocol := s.protocol
	if protocol == 0 {
		protocol = contract.ProtocolVersion
	}
	return &pb.Health{Live: true, ServiceIdentity: contract.ServiceIdentity, ServiceVersion: s.version,
		ProtocolVersion: protocol, MinProtocolVersion: protocol}, nil
}

func (s compatibilityServer) GetStatus(context.Context, *pb.GetStatusRequest) (*pb.BrokerStatus, error) {
	if s.status != nil {
		return s.status, nil
	}
	return &pb.BrokerStatus{}, nil
}

func TestControlRequiresCompatibleBroker(t *testing.T) {
	for _, tt := range []struct {
		version  string
		protocol uint32
		want     int
	}{
		{"release candidate protocol", 2, 70},
		{"other service version", contract.ProtocolVersion, 0},
	} {
		t.Run(tt.version, func(t *testing.T) {
			listener, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			server := grpc.NewServer()
			pb.RegisterControlServiceServer(server, compatibilityServer{version: "9.9.9", protocol: tt.protocol})
			go server.Serve(listener)
			t.Cleanup(server.Stop)

			var stdout, stderr bytes.Buffer
			port := strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
			code, handled := Run(context.Background(), []string{"status", "--port", port}, &stdout, &stderr, "3.0.0")
			if !handled || code != tt.want {
				t.Fatalf("status against %s = %d, handled %v; stdout %q, stderr %q",
					tt.version, code, handled, stdout.String(), stderr.String())
			}
		})
	}
}

func TestControlRejectsInvalidArgumentsBeforeConnecting(t *testing.T) {
	for _, args := range [][]string{
		{"capacity"},
		{"capacity", "0"},
		{"capacity", "4294967296"},
		{"capacity", "4", "6"},
		{"load-limit"},
		{"load-limit", "0"},
		{"load-limit", "NaN"},
		{"status", "--port", "0"},
		{"pause", "unexpected"},
		{"reorder", "abc"},
		{"cancel"},
		{"status", "--unknown"},
	} {
		var stdout, stderr bytes.Buffer
		code, handled := Run(context.Background(), args, &stdout, &stderr, contract.ServiceVersion)
		if !handled || code != 64 || stdout.Len() != 0 || stderr.Len() == 0 {
			t.Fatalf("%v = %d,%v stdout=%q stderr=%q", args, code, handled, stdout.String(), stderr.String())
		}
	}
}

type capacityServer struct{ compatibilityServer }

func (s capacityServer) SetCapacity(_ context.Context, req *pb.SetCapacityRequest) (*pb.BrokerStatus, error) {
	return &pb.BrokerStatus{Capacity: req.GetCapacity()}, nil
}

func (s capacityServer) SetLoadLimit(_ context.Context, req *pb.SetLoadLimitRequest) (*pb.BrokerStatus, error) {
	return &pb.BrokerStatus{LoadLimitPercent: proto.Uint32(req.GetLoadLimitPercent())}, nil
}

func TestAdmissionLimitCommands(t *testing.T) {
	base := compatibilityServer{version: contract.ServiceVersion}
	for _, tt := range []struct {
		name   string
		args   []string
		server pb.ControlServiceServer
		code   int
		stdout string
		stderr string
	}{
		{"capacity", []string{"capacity", "4294967295"}, capacityServer{base}, 0, "capacity: 4294967295", ""},
		{"capacity on older broker", []string{"capacity", "4"}, base, 70, "", "upgrade the broker"},
		{"load limit", []string{"load-limit", "160"}, capacityServer{base}, 0, "Sharing CPU load limit: 160%", ""},
		{"load limit on older broker", []string{"load-limit", "160"}, base, 70, "", "upgrade the broker"},
		{"weights on older broker", []string{"weights"}, base, 70, "", "upgrade the broker"},
		{"weights", []string{"weights"}, weightServer{base}, 0, "     5        2  2 default     2       -     - boumenot/tuna: go test", ""},
	} {
		t.Run(tt.name, func(t *testing.T) {
			listener, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			server := grpc.NewServer()
			pb.RegisterControlServiceServer(server, tt.server)
			go server.Serve(listener)
			t.Cleanup(server.Stop)

			var stdout, stderr bytes.Buffer
			port := strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
			code, handled := Run(context.Background(), append(tt.args, "--port", port),
				&stdout, &stderr, contract.ServiceVersion)
			if !handled || code != tt.code ||
				(tt.stdout == "" && stdout.Len() != 0) || !strings.Contains(stdout.String(), tt.stdout) ||
				(tt.stderr == "" && stderr.Len() != 0) || !strings.Contains(stderr.String(), tt.stderr) {
				t.Fatalf("%v = %d, handled %v; stdout %q, stderr %q", tt.args, code, handled, stdout.String(), stderr.String())
			}
		})
	}
}

func TestControlStatusJSONLoadAverageOrder(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	status := &pb.BrokerStatus{
		LoadAverage_1M: proto.Float64(1.25), LoadAverage_5M: proto.Float64(0), LoadAverage_15M: proto.Float64(3.75),
	}
	server := grpc.NewServer()
	pb.RegisterControlServiceServer(server, compatibilityServer{version: contract.ServiceVersion, status: status})
	go server.Serve(listener)
	t.Cleanup(server.Stop)

	var stdout, stderr bytes.Buffer
	port := strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
	code, handled := Run(context.Background(), []string{"status", "--port", port, "--json"}, &stdout, &stderr, contract.ServiceVersion)
	if !handled || code != 0 {
		t.Fatalf("status --json = %d, handled %v; stdout %q, stderr %q", code, handled, stdout.String(), stderr.String())
	}
	decoder := json.NewDecoder(bytes.NewReader(stdout.Bytes()))
	if token, err := decoder.Token(); err != nil || token != json.Delim('{') {
		t.Fatalf("invalid JSON object start %v: %v", token, err)
	}
	var keys []string
	for decoder.More() {
		token, err := decoder.Token()
		if err != nil {
			t.Fatal(err)
		}
		name, ok := token.(string)
		if !ok {
			t.Fatalf("invalid JSON key %v", token)
		}
		keys = append(keys, name)
		var value json.RawMessage
		if err := decoder.Decode(&value); err != nil {
			t.Fatal(err)
		}
	}
	if token, err := decoder.Token(); err != nil || token != json.Delim('}') {
		t.Fatalf("invalid JSON object end %v: %v", token, err)
	}
	want := []string{"loadAverage1m", "loadAverage5m", "loadAverage15m"}
	start := slices.Index(keys, want[0])
	if start < 0 || start+len(want) > len(keys) || !slices.Equal(keys[start:start+len(want)], want) {
		t.Errorf("load keys %v are not consecutive in serialized fields %v", want, keys)
	}
	var decoded pb.BrokerStatus
	if err := protojson.Unmarshal(stdout.Bytes(), &decoded); err != nil {
		t.Fatal(err)
	}
	if !proto.Equal(&decoded, status) {
		t.Errorf("decoded status = %v, want %v", &decoded, status)
	}
}

func TestHumanStatusShowsOnlyKnownLoadAverages(t *testing.T) {
	var out bytes.Buffer
	if err := printResult(&out, &pb.BrokerStatus{LoadAverage_1M: proto.Float64(0), LoadAverage_15M: proto.Float64(2.5)}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "Load averages: 1m=0.00 15m=2.50") || strings.Contains(out.String(), " 5m=") {
		t.Fatalf("load output = %q", out.String())
	}
}

func TestHumanStatusShowsEffectiveLoadAndHeadBlock(t *testing.T) {
	status := &pb.BrokerStatus{
		ProcessorCount:    proto.Uint32(6),
		CpuLoadPercent:    proto.Float64(301.67),
		LoadAverage_1M:    proto.Float64(18.10),
		LoadAverage_5M:    proto.Float64(2.87),
		LoadAverage_15M:   proto.Float64(2.15),
		LoadLimitPercent:  proto.Uint32(100),
		HeadBlockedReason: pb.BlockedReason_BLOCKED_REASON_RESOURCE_CHECK,
		HeadResourceBlock: &pb.ResourceBlock{
			Check: pb.ResourceBlock_CPU_LOAD, ObservedPercent: 301.67, ThresholdPercent: 100,
		},
	}
	var out bytes.Buffer
	if err := printResult(&out, status); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"Load averages: 1m=18.10 5m=2.87 15m=2.15\n", "Queue head: Waiting for CPU load: 302% of 6 cores (limit 100%)"} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("status output %q missing %q", out.String(), want)
		}
	}
	out.Reset()
	status.HeadBlockedReason = pb.BlockedReason_BLOCKED_REASON_UNSPECIFIED
	status.HeadResourceBlock = nil
	if err := printResult(&out, status); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(out.String(), "%") {
		t.Errorf("unblocked status should not display CPU percentages: %q", out.String())
	}
}

func TestHumanJobTimesUseLocalZone(t *testing.T) {
	oldLocal := time.Local
	time.Local = time.FixedZone("test", -7*60*60)
	t.Cleanup(func() { time.Local = oldLocal })
	var out bytes.Buffer
	job := &pb.Job{QueuedAt: contract.Timestamp(time.Date(2026, 11, 26, 22, 0, 0, 123456789, time.UTC).UnixNano())}
	if err := printJobDetails(&out, job); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "Queued: 2026-11-26T15:00:00.123456789-07:00") ||
		strings.Contains(out.String(), "Finished:") {
		t.Fatalf("local time output = %q", out.String())
	}
}

func TestHumanForcedJobIsDistinct(t *testing.T) {
	var out bytes.Buffer
	if err := printJob(&out, &pb.Job{JobId: "job", Command: "echo", Forced: true}); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "FORCED") {
		t.Fatalf("output = %q", out.String())
	}
}

func TestHumanJobShowsClampedReservationWeight(t *testing.T) {
	var out bytes.Buffer
	clamped := &pb.Job{JobId: "job", Command: "echo", Weight: 8, Grant: &pb.Grant{Weight: 4}}
	if err := printJob(&out, clamped); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), " weight=8 effective_weight=4 ") {
		t.Fatalf("output = %q", out.String())
	}
	out.Reset()
	if err := printJob(&out, &pb.Job{JobId: "job", Command: "echo", Weight: 2, Grant: &pb.Grant{Weight: 2}}); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(out.String(), "effective_weight") {
		t.Fatalf("output = %q", out.String())
	}
}

type weightServer struct{ compatibilityServer }

func (weightServer) GetWeightReport(context.Context, *pb.GetWeightReportRequest) (*pb.WeightReport, error) {
	return &pb.WeightReport{Capacity: 4, CoresPerSlot: 1.5, Keys: []*pb.WeightReport_Key{
		{MatchKey: "boumenot/grobid-rs#24: cargo test", Jobs: 12, CurrentWeight: 2, SuggestedWeight: 3,
			Suggestion: &pb.WeightDecision{Basis: pb.WeightDecision_BASIS_HISTORY, Runs: 8,
				MedianCores: proto.Float64(2.1), P90Cores: proto.Float64(4.3)}},
		{MatchKey: "boumenot/tuna: go test", Jobs: 5, CurrentWeight: 2, SuggestedWeight: 2,
			Suggestion: &pb.WeightDecision{Basis: pb.WeightDecision_BASIS_DEFAULT, Runs: 2, RunsNeeded: 5}},
	}}, nil
}

func TestHumanJobExplainsAutomaticWeight(t *testing.T) {
	for _, tt := range []struct {
		decision *pb.WeightDecision
		want     string
	}{
		{&pb.WeightDecision{Basis: pb.WeightDecision_BASIS_HISTORY, Runs: 20, P90Cores: proto.Float64(4.26)},
			" weight=3 (auto: p90 4.3 cores, 20 runs) "},
		{&pb.WeightDecision{Basis: pb.WeightDecision_BASIS_HISTORY, Runs: 6, P90Cores: proto.Float64(30), Capped: true},
			" weight=3 (auto: p90 30.0 cores, 6 runs, capped at capacity) "},
		{&pb.WeightDecision{Basis: pb.WeightDecision_BASIS_HISTORY, Runs: 9, P90Cores: proto.Float64(1), TargetWeight: 1, LoweringLimited: true},
			" weight=3 (auto: p90 1.0 cores, 9 runs, lowering toward 1) "},
		{&pb.WeightDecision{Basis: pb.WeightDecision_BASIS_DEFAULT, Runs: 3, RunsNeeded: 5},
			" weight=3 (auto: default, 3 of 5 runs) "},
	} {
		var out bytes.Buffer
		if err := printResult(&out, &pb.Job{JobId: "job", Command: "go test", Weight: 3, WeightDecision: tt.decision,
			MatchKey: proto.String("repo: go test"), Attribution: &pb.Attribution{}}); err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(out.String(), tt.want) || !strings.Contains(out.String(), "  Match key: repo: go test\n") {
			t.Fatalf("output = %q, want %q", out.String(), tt.want)
		}
	}
}

func TestHumanFinishedJobShowsFailureReason(t *testing.T) {
	failed := &pb.Job{JobId: "job", Command: "dart test", State: pb.JobState_JOB_STATE_FINISHED,
		Outcome: &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: proto.Int64(127)}}
	var out bytes.Buffer
	if err := printResult(&out, failed); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), ` outcome=failed reason="Command not found · exit code 127"`+"\n") ||
		!strings.Contains(out.String(), "  Reason: Command not found · exit code 127\n") {
		t.Fatalf("failed job output = %q", out.String())
	}

	succeeded := &pb.Job{JobId: "job", Command: "dart test", State: pb.JobState_JOB_STATE_FINISHED,
		Outcome: &pb.Outcome{Kind: pb.OutcomeKind_OUTCOME_KIND_EXITED, ExitCode: proto.Int64(0)}}
	out.Reset()
	if err := printResult(&out, succeeded); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), " outcome=success\n") || strings.Contains(out.String(), "eason") {
		t.Fatalf("successful job output = %q", out.String())
	}
}

func TestHumanJobShowsRecordedAttribution(t *testing.T) {
	s := proto.String
	job := &pb.Job{JobId: "job", Command: "make", Cwd: s("/work"),
		Client: &pb.ClientInfo{Name: s("tuna"), Version: s("2.0.0"), Os: pb.ClientOS_CLIENT_OS_MACOS,
			OsVersion: s("26.1"), Architecture: pb.ClientArchitecture_CLIENT_ARCHITECTURE_ARM64},
		Attribution: &pb.Attribution{Repository: s("boumenot/tuna"), Branch: s("main"), Worklog: s("boumenot/tuna#33"),
			AgentSession: s("abc"), Extra: map[string]string{
				attribution.RepositoryHostKey: "github.com", attribution.AIAgentKey: attribution.CopilotAppAgent,
				attribution.WorklogURLKey: "https://github.com/boumenot/tuna/issues/33"}}}
	var out bytes.Buffer
	if err := printResult(&out, job); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{
		"  Repository: github.com/boumenot/tuna\n",
		"  Branch: main\n",
		"  Worklog: boumenot/tuna#33 https://github.com/boumenot/tuna/issues/33\n",
		"  Agent session: abc ghapp://sessions/abc\n",
		"  Client: tuna 2.0.0 · macOS 26.1 · arm64\n",
		"  Cwd: /work\n",
	} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("output lacks %q:\n%s", want, out.String())
		}
	}
	if strings.Contains(out.String(), "Commit") {
		t.Errorf("unrecorded commit shown:\n%s", out.String())
	}
}

type maintenanceServer struct {
	compatibilityServer
	begin, end int
	polls      int
	quiesceAt  int
}

func (s *maintenanceServer) status() *pb.BrokerStatus {
	return &pb.BrokerStatus{QueueMode: pb.QueueMode_QUEUE_MODE_MAINTENANCE, Paused: true,
		UnreleasedReservations: 1, MaintenanceQuiescent: s.quiesceAt >= 0 && s.polls >= s.quiesceAt}
}

func (s *maintenanceServer) BeginMaintenance(context.Context, *pb.BeginMaintenanceRequest) (*pb.BrokerStatus, error) {
	s.begin++
	return s.status(), nil
}

func (s *maintenanceServer) EndMaintenance(context.Context, *pb.EndMaintenanceRequest) (*pb.BrokerStatus, error) {
	s.end++
	return &pb.BrokerStatus{QueueMode: pb.QueueMode_QUEUE_MODE_ENABLED}, nil
}

func (s *maintenanceServer) GetStatus(context.Context, *pb.GetStatusRequest) (*pb.BrokerStatus, error) {
	s.polls++
	return s.status(), nil
}

func serveMaintenance(t *testing.T, server *maintenanceServer, opts ...grpc.ServerOption) string {
	t.Helper()
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	g := grpc.NewServer(opts...)
	pb.RegisterControlServiceServer(g, server)
	go g.Serve(listener)
	t.Cleanup(g.Stop)
	return strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
}

func TestMaintenanceCommands(t *testing.T) {
	run := func(server *maintenanceServer, args ...string) (int, string, string) {
		var stdout, stderr bytes.Buffer
		code, handled := Run(context.Background(), append(args, "--port", serveMaintenance(t, server)), &stdout, &stderr, "3.0.0")
		if !handled {
			t.Fatalf("%v was not handled", args)
		}
		return code, stdout.String(), stderr.String()
	}
	server := &maintenanceServer{quiesceAt: 2}
	if code, out, errOut := run(server, "maintenance", "begin", "--wait"); code != 0 || server.begin != 1 || server.polls != 2 ||
		!strings.Contains(out, "Mode: maintenance") || !strings.Contains(out, "quiescent: true") {
		t.Fatalf("begin --wait = %d, begin %d polls %d; %q %q", code, server.begin, server.polls, out, errOut)
	}
	server = &maintenanceServer{quiesceAt: -1}
	if code, _, errOut := run(server, "maintenance", "begin", "--wait", "--timeout", "600ms"); code != 75 {
		t.Fatalf("begin --wait timeout = %d; %q", code, errOut)
	}
	server = &maintenanceServer{quiesceAt: -1}
	if code, out, _ := run(server, "maintenance", "begin"); code != 0 || server.polls != 0 || !strings.Contains(out, "quiescent: false") {
		t.Fatalf("begin = %d polls %d; %q", code, server.polls, out)
	}
	if code, out, _ := run(server, "maintenance", "end"); code != 0 || server.end != 1 || !strings.Contains(out, "Mode: enabled") {
		t.Fatalf("end = %d; %q", code, out)
	}
	if code, out, _ := run(server, "maintenance", "status", "--json"); code != 0 || !strings.Contains(out, `"maintenanceQuiescent"`) {
		t.Fatalf("status = %d; %q", code, out)
	}
	for _, args := range [][]string{{"maintenance"}, {"maintenance", "begin", "--wait", "extra"}, {"maintenance", "end", "--wait"}} {
		var stdout, stderr bytes.Buffer
		if code, handled := Run(context.Background(), args, &stdout, &stderr, "3.0.0"); !handled || code != 64 {
			t.Errorf("%v = %d handled %v", args, code, handled)
		}
	}
}

func TestMaintenanceWaitRPCError(t *testing.T) {
	for _, tt := range []struct {
		name       string
		method     string
		elapsed    bool
		rpcErr     error
		exitCode   int
		diagnostic string
	}{
		{"elapsed poll deadline", pb.ControlService_GetStatus_FullMethodName, true, status.Error(codes.DeadlineExceeded, "poll deadline"), 75, "maintenance began, but quiescence was not confirmed"},
		{"early poll deadline", pb.ControlService_GetStatus_FullMethodName, false, status.Error(codes.DeadlineExceeded, "early broker deadline"), 70, "early broker deadline"},
		{"unrelated poll failure", pb.ControlService_GetStatus_FullMethodName, false, status.Error(codes.Internal, "status lookup failed"), 70, "status lookup failed"},
		{"unacknowledged begin", pb.ControlService_BeginMaintenance_FullMethodName, true, status.Error(codes.DeadlineExceeded, "begin deadline"), 70, "maintenance outcome is unknown"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			received := make(chan struct{})
			server := &maintenanceServer{quiesceAt: -1}
			port := serveMaintenance(t, server, grpc.UnaryInterceptor(func(ctx context.Context, req any, info *grpc.UnaryServerInfo, handler grpc.UnaryHandler) (any, error) {
				resp, err := handler(ctx, req)
				if err != nil || info.FullMethod != tt.method {
					return resp, err
				}
				close(received)
				if tt.elapsed {
					<-ctx.Done()
				}
				return nil, tt.rpcErr
			}))

			guard, cancel := context.WithTimeout(t.Context(), 5*time.Second)
			defer cancel()
			ctx := waitDeadlinePendingContext{Context: guard, deadline: time.Now().Add(1500 * time.Millisecond)}
			var stdout, stderr bytes.Buffer
			code, handled := Run(ctx, []string{"maintenance", "begin", "--wait", "--port", port},
				&stdout, &stderr, contract.ServiceVersion)
			select {
			case <-received:
			default:
				t.Fatalf("RPC %s did not reach the server; exit %d: %s", tt.method, code, &stderr)
			}
			if elapsed := time.Until(ctx.deadline) <= 0; ctx.Err() != nil || elapsed != tt.elapsed {
				t.Fatalf("deadline elapsed = %v, want %v; local context error = %v, want nil", elapsed, tt.elapsed, ctx.Err())
			}
			if !handled || code != tt.exitCode || stdout.Len() != 0 || !strings.Contains(stderr.String(), tt.diagnostic) ||
				(tt.exitCode != 75 && strings.Contains(stderr.String(), "maintenance began")) {
				t.Fatalf("begin --wait = %d, handled %v; stdout %q, stderr %q; want exit %d and %q",
					code, handled, stdout.String(), stderr.String(), tt.exitCode, tt.diagnostic)
			}
		})
	}
}

func TestControlPortFromFlagOrEnvironment(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := grpc.NewServer()
	pb.RegisterControlServiceServer(server, compatibilityServer{version: contract.ServiceVersion, status: &pb.BrokerStatus{}})
	go server.Serve(listener)
	t.Cleanup(server.Stop)
	port := strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)

	tests := []struct {
		name      string
		env       string
		args      []string
		code      int
		wantError string
	}{
		{name: "flag only", args: []string{"status", "--port", port}, code: 0},
		{name: "environment only", env: port, args: []string{"status"}, code: 0},
		{name: "flag overrides environment", env: "1", args: []string{"status", "--port=" + port}, code: 0},
		{name: "flag ignores invalid environment", env: "0", args: []string{"status", "--port", port}, code: 0},
		{name: "environment not a number", env: "abc", args: []string{"status"}, code: 64, wantError: "TUNA_PORT must be between 1 and 65535"},
		{name: "environment zero", env: "0", args: []string{"queue"}, code: 64, wantError: "TUNA_PORT must be between 1 and 65535"},
		{name: "environment too large", env: "65536", args: []string{"maintenance", "status"}, code: 64, wantError: "TUNA_PORT must be between 1 and 65535"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Setenv(transport.PortEnv, tt.env)
			var stdout, stderr bytes.Buffer
			code, handled := Run(context.Background(), append(tt.args, "--timeout", "2s"), &stdout, &stderr, contract.ServiceVersion)
			if !handled || code != tt.code || !strings.Contains(stderr.String(), tt.wantError) {
				t.Fatalf("%v = %d,%v; stdout %q, stderr %q", tt.args, code, handled, stdout.String(), stderr.String())
			}
		})
	}
}
