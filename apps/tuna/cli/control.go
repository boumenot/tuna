package cli

import (
	"context"
	"flag"
	"fmt"
	"io"
	"math"
	"strconv"
	"strings"
	"text/tabwriter"
	"time"

	"github.com/boumenot/tuna/apps/tuna/attribution"
	"github.com/boumenot/tuna/apps/tuna/contract"
	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/transport"
	"google.golang.org/genproto/googleapis/rpc/errdetails"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/encoding/protojson"
	"google.golang.org/protobuf/proto"
	"google.golang.org/protobuf/types/known/timestamppb"
)

const Usage = "Controls: tuna <status|queue|jobs|job|weights|pause|resume|reorder|priority|cancel|force-start> [options]\n" +
	"          tuna capacity N [options]\n" +
	"          tuna load-limit PERCENT [options]\n" +
	"          tuna maintenance <begin|end|status> [options]\n" +
	"          tuna logs JOB [options]\n" +
	"          tuna wait JOB [--timeout DURATION] [--port PORT]\n" +
	"  --port PORT (default TUNA_PORT, else 49783), --json,\n" +
	"  --timeout DURATION (default 5s)\n" +
	"  job/cancel/force-start: --job UUID; cancel: --reason TEXT\n" +
	"  job: also accepts the UUID as its argument and adds captured output\n" +
	"  logs: --streams (out │/err │ prefixes), --timestamps[=wall|utc] (elapsed,\n" +
	"    local or UTC receive times), --tail N, --stdout or --stderr\n" +
	"    (no --json; default --timeout 30s)\n" +
	"  wait: wait for a full job UUID to finish without modifying it\n" +
	"    (no --json; default --timeout 1h; exits 75 on timeout)\n" +
	"  reorder: --job UUID and one of --front, --back, --before UUID, --after UUID\n" +
	"  priority: --job UUID --priority INTEGER\n" +
	"  jobs: --page-size N, --page-token TOKEN (newest first)\n" +
	"  weights: each match key's runs and the weight --weight auto would get\n" +
	"    now (read-only)\n" +
	"  maintenance begin: --wait waits until all reservations are released;\n" +
	"    --deadline DURATION (default 10m with --wait, else none; 0 is none)\n" +
	"    makes the broker restore the previous mode if reservations are still\n" +
	"    unreleased then (default --timeout: deadline + 5m, or 1h without one);\n" +
	"    exits 75 if the wait times out or the deadline restores the mode\n" +
	"Controls never prompt. Cancel and force-start execute immediately.\n"

// Run recognizes only controls, leaving runner/service dispatch to main.
func Run(ctx context.Context, args []string, stdout, stderr io.Writer, clientVersion string) (int, bool) {
	if len(args) == 0 {
		return 0, false
	}
	command := args[0]
	switch command {
	case "status", "queue", "jobs", "job", "weights", "logs", "wait", "capacity", "load-limit", "pause", "resume", "reorder", "priority", "cancel", "force-start":
	case "maintenance":
		if len(args) > 1 && (args[1] == "begin" || args[1] == "end" || args[1] == "status") {
			command, args = "maintenance "+args[1], args[1:]
		}
	default:
		return 0, false
	}
	fail := func(code int, err error) (int, bool) {
		if _, writeErr := fmt.Fprintln(stderr, "tuna:", err); writeErr != nil {
			return 70, true
		}
		return code, true
	}
	var job, before, after, reason, token string
	var limit uint32
	if (command == "capacity" || command == "load-limit") && len(args) > 1 && !strings.HasPrefix(args[1], "-") {
		value, err := strconv.ParseUint(args[1], 10, 32)
		if err != nil || value == 0 {
			return fail(64, fmt.Errorf("%s must be a positive 32-bit integer", command))
		}
		limit, args = uint32(value), append([]string{args[0]}, args[2:]...)
	}
	if (command == "job" || command == "logs" || command == "wait") && len(args) > 1 && !strings.HasPrefix(args[1], "-") {
		job, args = args[1], append([]string{args[0]}, args[2:]...)
	}
	positional := job != ""
	fs := flag.NewFlagSet(command, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	port := fs.Int("port", transport.DefaultPort, "broker port")
	jsonOutput := new(bool)
	if command != "logs" && command != "wait" {
		fs.BoolVar(jsonOutput, "json", false, "protobuf JSON")
	}
	timeout := fs.Duration("timeout", 5*time.Second, "total RPC deadline")
	if command == "wait" {
		*timeout = time.Hour
	}
	var logs logOptions
	var timestamps timestampFlag
	var tail uint
	var onlyStdout, onlyStderr bool
	if command == "logs" {
		*timeout = 30 * time.Second
		fs.BoolVar(&logs.streams, "streams", false, "prefix stream tags")
		fs.Var(&timestamps, "timestamps", "elapsed, wall (local), or utc receive times")
		fs.UintVar(&tail, "tail", 0, "last N lines")
		fs.BoolVar(&onlyStdout, "stdout", false, "stdout only")
		fs.BoolVar(&onlyStderr, "stderr", false, "stderr only")
	}
	var front, back bool
	var priority int32
	var prioritySet bool
	var pageSize uint
	var wait bool
	var drain time.Duration
	if command == "maintenance begin" {
		fs.BoolVar(&wait, "wait", false, "wait until quiescent")
		fs.DurationVar(&drain, "deadline", 0, "drain deadline")
	}
	switch command {
	case "job", "cancel", "force-start", "reorder", "priority":
		fs.Func("job", "job UUID", func(value string) error {
			if positional {
				return fmt.Errorf("give the job once")
			}
			job = value
			return nil
		})
	}
	if command == "cancel" {
		fs.StringVar(&reason, "reason", "", "cancellation reason")
	}
	if command == "reorder" {
		fs.BoolVar(&front, "front", false, "move to front")
		fs.BoolVar(&back, "back", false, "move to back")
		fs.StringVar(&before, "before", "", "move before job")
		fs.StringVar(&after, "after", "", "move after job")
	}
	if command == "priority" {
		fs.Func("priority", "queue admission priority", func(value string) error {
			n, err := strconv.ParseInt(value, 10, 32)
			if err != nil {
				return fmt.Errorf("priority must be a signed 32-bit integer")
			}
			priority, prioritySet = int32(n), true
			return nil
		})
	}
	if command == "jobs" {
		fs.UintVar(&pageSize, "page-size", 50, "page size")
		fs.StringVar(&token, "page-token", "", "page cursor")
	}
	if err := fs.Parse(args[1:]); err != nil {
		if err == flag.ErrHelp {
			if _, err := io.WriteString(stdout, Usage); err != nil {
				return 70, true
			}
			return 0, true
		}
		return fail(64, err)
	}
	if command == "maintenance" {
		return fail(64, fmt.Errorf("use tuna maintenance <begin|end|status>"))
	}
	if (command == "capacity" || command == "load-limit") && limit == 0 {
		return fail(64, fmt.Errorf("use tuna %s N [options]; N must be a positive 32-bit integer", command))
	}
	if wait {
		explicitTimeout, explicitDeadline := false, false
		fs.Visit(func(f *flag.Flag) {
			explicitTimeout = explicitTimeout || f.Name == "timeout"
			explicitDeadline = explicitDeadline || f.Name == "deadline"
		})
		if !explicitDeadline {
			drain = DefaultDrainDeadline
		}
		if !explicitTimeout {
			*timeout = time.Hour
			if drain > 0 {
				*timeout = drain + min(drainReportSlack, math.MaxInt64-drain)
			}
		}
	}
	portGiven := false
	fs.Visit(func(f *flag.Flag) { portGiven = portGiven || f.Name == "port" })
	if !portGiven {
		envPort, set, err := transport.EnvPort()
		if err != nil {
			return fail(64, err)
		}
		if set {
			*port = envPort
		}
	}
	if fs.NArg() != 0 || *port < 1 || *port > 65535 || *timeout <= 0 || drain < 0 || pageSize > 500 || tail > 10000 || (onlyStdout && onlyStderr) {
		return fail(64, fmt.Errorf("invalid arguments; use tuna %s --help", command))
	}
	if command == "logs" && job == "" {
		return fail(64, fmt.Errorf("logs needs a job"))
	}
	if command == "wait" && !waitUUID.MatchString(job) {
		return fail(64, fmt.Errorf("wait requires a full lowercase job UUIDv4"))
	}
	if (command == "job" || command == "cancel" || command == "force-start" || command == "reorder" || command == "priority") && job == "" {
		return fail(64, fmt.Errorf("--job is required"))
	}
	if command == "priority" && !prioritySet {
		return fail(64, fmt.Errorf("--priority is required"))
	}
	if command == "reorder" {
		targets := 0
		for _, present := range []bool{front, back, before != "", after != ""} {
			if present {
				targets++
			}
		}
		if targets != 1 {
			return fail(64, fmt.Errorf("reorder needs exactly one target"))
		}
	}
	ctx, cancel := context.WithTimeout(ctx, *timeout)
	defer cancel()
	dialOptions := []grpc.DialOption{grpc.WithTransportCredentials(insecure.NewCredentials())}
	if command == "wait" {
		dialOptions = append(dialOptions, waitConnection())
	}
	conn, err := grpc.NewClient("127.0.0.1:"+strconv.Itoa(*port), dialOptions...)
	if err != nil {
		return fail(70, err)
	}
	defer conn.Close()
	client := pb.NewControlServiceClient(conn)
	health, err := client.GetHealth(ctx, &pb.GetHealthRequest{})
	if err == nil {
		err = contract.CheckService(health, contract.ProtocolVersion)
	}
	if err != nil {
		if command == "wait" {
			code, err := waitError(ctx, job, status.Code(err), fmt.Errorf("broker unavailable or incompatible: %w", err))
			return fail(code, err)
		}
		return fail(70, fmt.Errorf("broker unavailable or incompatible: %w", err))
	}
	if command == "wait" {
		code, err := waitForJob(ctx, client, job)
		if err != nil {
			return fail(code, err)
		}
		return code, true
	}
	if command == "logs" {
		logs.timestamps, logs.tail, logs.tint = string(timestamps), uint32(tail), isTerminal(stdout)
		switch {
		case onlyStdout:
			logs.stream = pb.OutputStream_OUTPUT_STREAM_STDOUT
		case onlyStderr:
			logs.stream = pb.OutputStream_OUTPUT_STREAM_STDERR
		}
		if err := printLogs(ctx, client, job, logs, stdout, stderr); err != nil {
			return fail(70, describeError(err))
		}
		return 0, true
	}
	var result proto.Message
	var changedLoadLimit *pb.BrokerStatus
	switch command {
	case "status":
		result, err = client.GetStatus(ctx, &pb.GetStatusRequest{})
	case "queue":
		result, err = client.GetQueue(ctx, &pb.GetQueueRequest{})
	case "jobs":
		result, err = client.ListJobs(ctx, &pb.ListJobsRequest{PageSize: uint32(pageSize), PageToken: token})
	case "job":
		result, err = client.GetJob(ctx, &pb.GetJobRequest{JobId: job})
	case "weights":
		result, err = client.GetWeightReport(ctx, &pb.GetWeightReportRequest{})
		if status.Code(err) == codes.Unimplemented {
			return fail(70, fmt.Errorf("broker does not support automatic weights; upgrade the broker"))
		}
	case "capacity":
		result, err = client.SetCapacity(ctx, &pb.SetCapacityRequest{Capacity: limit})
		if status.Code(err) == codes.Unimplemented {
			return fail(70, fmt.Errorf("broker does not support live capacity changes; upgrade the broker"))
		}
	case "load-limit":
		changedLoadLimit, err = client.SetLoadLimit(ctx, &pb.SetLoadLimitRequest{LoadLimitPercent: limit})
		result = changedLoadLimit
		if status.Code(err) == codes.Unimplemented {
			return fail(70, fmt.Errorf("broker does not support live load limit changes; upgrade the broker"))
		}
	case "pause":
		result, err = client.PauseQueue(ctx, &pb.PauseQueueRequest{})
	case "resume":
		result, err = client.ResumeQueue(ctx, &pb.ResumeQueueRequest{})
	case "maintenance begin":
		var code int
		if result, code, err = beginMaintenance(ctx, client, drain, wait); code != 0 {
			return fail(code, err)
		}
	case "maintenance end":
		result, err = client.EndMaintenance(ctx, &pb.EndMaintenanceRequest{})
	case "maintenance status":
		result, err = client.GetStatus(ctx, &pb.GetStatusRequest{})
	case "cancel":
		req := &pb.CancelJobRequest{JobId: job}
		fs.Visit(func(f *flag.Flag) {
			if f.Name == "reason" {
				req.Reason = &reason
			}
		})
		result, err = client.CancelJob(ctx, req)
	case "force-start":
		result, err = client.ForceStartJob(ctx, &pb.ForceStartJobRequest{JobId: job})
	case "priority":
		result, err = client.SetJobPriority(ctx, &pb.SetJobPriorityRequest{JobId: job, Priority: &priority})
	case "reorder":
		req := &pb.MoveJobRequest{JobId: job}
		switch {
		case front:
			req.Target = &pb.MoveJobRequest_ToFront{ToFront: true}
		case back:
			req.Target = &pb.MoveJobRequest_ToBack{ToBack: true}
		case before != "":
			req.Target = &pb.MoveJobRequest_BeforeJobId{BeforeJobId: before}
		case after != "":
			req.Target = &pb.MoveJobRequest_AfterJobId{AfterJobId: after}
		}
		result, err = client.MoveJob(ctx, req)
	}
	if err != nil {
		return fail(70, describeError(err))
	}
	if result == nil || !result.ProtoReflect().IsValid() {
		return fail(70, fmt.Errorf("broker returned an empty response"))
	}
	if !*jsonOutput && changedLoadLimit != nil && changedLoadLimit.LoadLimitPercent != nil {
		if _, err := fmt.Fprintf(stdout, "Sharing CPU load limit: %d%%\n", changedLoadLimit.GetLoadLimitPercent()); err != nil {
			return fail(70, err)
		}
	}
	if *jsonOutput {
		data, err := (protojson.MarshalOptions{EmitDefaultValues: true}).Marshal(result)
		if err != nil {
			return fail(70, err)
		}
		if _, err := fmt.Fprintln(stdout, string(data)); err != nil {
			return fail(70, err)
		}
	} else if st, ok := result.(*pb.BrokerStatus); ok {
		if err := printBrokerStatus(stdout, st, readableJobs(ctx, client, st.MaintenanceBlockingJobIds), time.Now()); err != nil {
			return fail(70, err)
		}
	} else if err := printResult(stdout, result); err != nil {
		return fail(70, err)
	} else if job, ok := result.(*pb.Job); ok && command == "job" {
		out, err := client.GetJobOutput(ctx, &pb.GetJobOutputRequest{JobId: job.JobId, Tail: 10})
		if status.Code(err) == codes.Unimplemented {
			return 0, true
		}
		if err != nil {
			return fail(70, describeError(err))
		}
		if err := printCaptureDetails(stdout, out.Summary, out.Lines, job.State == pb.JobState_JOB_STATE_FINISHED); err != nil {
			return fail(70, err)
		}
	}
	return 0, true
}

func describeError(err error) error {
	s := status.Convert(contract.NormalizeError(err))
	for _, detail := range s.Details() {
		if info, ok := detail.(*errdetails.ErrorInfo); ok {
			return fmt.Errorf("%s/%s: %s", s.Code(), info.Reason, s.Message())
		}
	}
	return err
}

func printJob(w io.Writer, job *pb.Job) error {
	forced := ""
	if job.Forced {
		forced = " FORCED"
	}
	weight := fmt.Sprintf("weight=%d", job.Weight)
	if job.Grant != nil && job.Grant.Weight != job.Weight {
		// The broker clamps a weight above its capacity to the capacity.
		weight += fmt.Sprintf(" effective_weight=%d", job.Grant.Weight)
	}
	if d := job.WeightDecision; d != nil {
		weight += " (" + WeightDecisionText(d) + ")"
	}
	finished := ""
	if job.State == pb.JobState_JOB_STATE_FINISHED {
		finished = " outcome=" + string(contract.ClassifyOutcome(job))
		if reason, ok := contract.ReasonForFailure(job); ok {
			finished += fmt.Sprintf(" reason=%q", reason.Text())
		}
	}
	_, err := fmt.Fprintf(w, "%s %s %s priority=%d%s command=%q blocked=%s%s\n", job.JobId,
		strings.TrimPrefix(job.State.String(), "JOB_STATE_"), weight, job.Priority, forced, job.Command,
		strings.TrimPrefix(job.BlockedReason.String(), "BLOCKED_REASON_"), finished)
	return err
}

func printJobDetails(w io.Writer, job *pb.Job) error {
	a := job.Attribution
	var lines [][2]string
	add := func(label, value string) {
		if value != "" {
			lines = append(lines, [2]string{label, value})
		}
	}
	if a.GetRepository() != "" {
		add("Repository", attribution.Repository{Host: a.GetExtra()[attribution.RepositoryHostKey], Path: a.GetRepository()}.String())
	}
	add("Branch", a.GetBranch())
	add("Commit", a.GetCommitSha())
	if link, ok := attribution.LinkWorklog(a); ok {
		add("Worklog", strings.TrimSpace(link.Label+" "+link.URL))
	}
	if a.GetAgentSession() != "" {
		add("Agent session", strings.TrimSpace(a.GetAgentSession()+" "+attribution.SessionLink(a)))
	}
	add("Purpose", a.GetPurpose())
	add("Match key", job.GetMatchKey())
	add("Client", attribution.ClientText(job.Client))
	add("Cwd", job.GetCwd())
	for _, field := range []struct {
		label string
		time  *timestamppb.Timestamp
	}{
		{"Queued", job.QueuedAt},
		{"Admitted", job.AdmittedAt},
		{"Started", job.StartedAt},
		{"Finished", job.FinishedAt},
	} {
		if field.time == nil {
			continue
		}
		if err := field.time.CheckValid(); err != nil {
			return fmt.Errorf("invalid %s timestamp: %w", field.label, err)
		}
		add(field.label, field.time.AsTime().Local().Format(time.RFC3339Nano))
	}
	if reason, ok := contract.ReasonForFailure(job); ok && job.State == pb.JobState_JOB_STATE_FINISHED {
		add("Reason", reason.Text())
	}
	for _, line := range lines {
		if _, err := fmt.Fprintf(w, "  %s: %s\n", line[0], line[1]); err != nil {
			return err
		}
	}
	return nil
}

func printResult(w io.Writer, result proto.Message) error {
	switch value := result.(type) {
	case *pb.Job:
		if err := printJob(w, value); err != nil {
			return err
		}
		return printJobDetails(w, value)
	case *pb.Queue:
		if _, err := fmt.Fprintf(w, "Queue: %d jobs; state: %s; head blocked=%s\n", len(value.Jobs),
			enumName(value.QueueState.String(), "QUEUE_STATE_"), value.HeadBlockedReason); err != nil {
			return err
		}
		if value.HeadBlockedReason == pb.BlockedReason_BLOCKED_REASON_RESOURCE_CHECK {
			if _, err := fmt.Fprintln(w, "Queue head:", resourceBlockText(value.GetHeadResourceBlock(), nil)); err != nil {
				return err
			}
		}
		for _, job := range value.Jobs {
			if err := printJob(w, job); err != nil {
				return err
			}
		}
	case *pb.ListJobsResponse:
		for _, job := range value.Jobs {
			if err := printJob(w, job); err != nil {
				return err
			}
		}
		if value.NextPageToken != "" {
			_, err := fmt.Fprintln(w, "Next page token:", value.NextPageToken)
			return err
		}
	case *pb.WeightReport:
		return printWeightReport(w, value)
	case *pb.BrokerStatus:
		return printBrokerStatus(w, value, nil, time.Now())
	default:
		return fmt.Errorf("unsupported response %T", result)
	}
	return nil
}

func printBrokerStatus(w io.Writer, value *pb.BrokerStatus, blockingJobs map[string]*pb.Job, now time.Time) error {
	if _, err := fmt.Fprintf(w, "Mode: %s; state: %s; capacity: %d; occupied: %d; queued: %d; running: %d; recovering: %t; storage unavailable: %t\n",
		enumName(value.QueueMode.String(), "QUEUE_MODE_"), enumName(value.QueueState.String(), "QUEUE_STATE_"),
		value.Capacity, value.Occupied, value.QueuedJobs, value.RunningJobs, value.Recovering, value.StorageUnavailable); err != nil {
		return err
	}
	block := value.GetHeadResourceBlock()
	if value.QueueMode == pb.QueueMode_QUEUE_MODE_MAINTENANCE {
		if _, err := fmt.Fprintln(w, maintenanceText(value, blockingJobs, now)); err != nil {
			return err
		}
		since := "unknown"
		if value.MaintenanceAt.CheckValid() == nil {
			since = value.MaintenanceAt.AsTime().Local().Format(time.RFC3339)
		}
		if _, err := fmt.Fprintf(w, "Maintenance since %s; previous mode: %s; unreleased reservations: %d; quiescent: %t\n",
			since, enumName(value.ModeBeforeMaintenance.String(), "QUEUE_MODE_"), value.UnreleasedReservations,
			value.MaintenanceQuiescent); err != nil {
			return err
		}
	}
	var loads []string
	for _, field := range []struct {
		label string
		value *float64
	}{
		{"1m", value.LoadAverage_1M},
		{"5m", value.LoadAverage_5M},
		{"15m", value.LoadAverage_15M},
	} {
		if field.value != nil {
			loads = append(loads, fmt.Sprintf("%s=%.2f", field.label, *field.value))
		}
	}
	if len(loads) > 0 {
		if _, err := fmt.Fprintln(w, "Load averages:", strings.Join(loads, " ")); err != nil {
			return err
		}
	}
	if value.HeadBlockedReason == pb.BlockedReason_BLOCKED_REASON_RESOURCE_CHECK {
		_, err := fmt.Fprintln(w, "Queue head:", resourceBlockText(block, value))
		return err
	}
	return nil
}

func resourceBlockText(block *pb.ResourceBlock, status *pb.BrokerStatus) string {
	switch block.GetCheck() {
	case pb.ResourceBlock_CPU_LOAD:
		if status == nil {
			return fmt.Sprintf("Waiting for CPU: %.0f%% (limit %.0f%%)", block.ObservedPercent, block.ThresholdPercent)
		}
		if status.LoadAverage_1M == nil {
			return fmt.Sprintf("Waiting for CPU utilization: %.0f%% (limit %.0f%%)", block.ObservedPercent, block.ThresholdPercent)
		}
		if cores := status.GetProcessorCount(); cores > 0 {
			return fmt.Sprintf("Waiting for CPU load: %.0f%% of %d cores (limit %.0f%%)", block.ObservedPercent, cores, block.ThresholdPercent)
		}
		return fmt.Sprintf("Waiting for CPU load: %.0f%% (limit %.0f%%)", block.ObservedPercent, block.ThresholdPercent)
	case pb.ResourceBlock_FREE_MEMORY:
		return fmt.Sprintf("Waiting for free memory: %.1f%% (floor %g%%)", block.ObservedPercent, block.ThresholdPercent)
	case pb.ResourceBlock_SETTLING:
		return fmt.Sprintf("waiting for %g s between admissions", block.GetSettleInterval().AsDuration().Seconds())
	case pb.ResourceBlock_SAMPLE_UNAVAILABLE:
		return "waiting for resource readings"
	default:
		return "waiting for memory/load checks"
	}
}

// enumName prints an enum value in lower case without its prefix; an older
// broker that omits the field reports "unknown".
func enumName(name, prefix string) string {
	name = strings.ToLower(strings.TrimPrefix(name, prefix))
	if name == "unspecified" {
		return "unknown"
	}
	return name
}

// WeightDecisionText explains an automatic weight, for example
// "auto: p90 4.3 cores, 20 runs" or "auto: default, 3 of 5 runs".
func WeightDecisionText(d *pb.WeightDecision) string {
	if d.Basis != pb.WeightDecision_BASIS_HISTORY {
		return fmt.Sprintf("auto: default, %d of %d runs", d.Runs, d.RunsNeeded)
	}
	text := fmt.Sprintf("auto: p90 %.1f cores, %d runs", d.GetP90Cores(), d.Runs)
	if d.Capped {
		text += ", capped at capacity"
	}
	if d.LoweringLimited {
		text += fmt.Sprintf(", lowering toward %d", d.TargetWeight)
	}
	return text
}

func printWeightReport(w io.Writer, report *pb.WeightReport) error {
	if _, err := fmt.Fprintf(w, "Capacity %d; %.2f cores per slot; suggested = ceil(p90 cores / cores per slot) over the newest 20 usable runs\n",
		report.Capacity, report.CoresPerSlot); err != nil {
		return err
	}
	tw := tabwriter.NewWriter(w, 0, 0, 2, ' ', tabwriter.AlignRight)
	if _, err := fmt.Fprintln(tw, "JOBS\tCURRENT\tSUGGESTED\tRUNS\tMEDIAN\tP90\t KEY"); err != nil {
		return err
	}
	for _, k := range report.Keys {
		d := k.GetSuggestion()
		median, p90, suggested := "-", "-", fmt.Sprintf("%d", k.SuggestedWeight)
		if d.GetBasis() == pb.WeightDecision_BASIS_HISTORY {
			median, p90 = fmt.Sprintf("%.2f", d.GetMedianCores()), fmt.Sprintf("%.2f", d.GetP90Cores())
		} else {
			suggested += " default"
		}
		if _, err := fmt.Fprintf(tw, "%d\t%d\t%s\t%d\t%s\t%s\t %s\n", k.Jobs, k.CurrentWeight, suggested,
			d.GetRuns(), median, p90, k.MatchKey); err != nil {
			return err
		}
	}
	return tw.Flush()
}
