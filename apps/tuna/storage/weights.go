package storage

import (
	"database/sql"
	"errors"
	"strings"
	"unicode/utf8"

	pb "github.com/boumenot/tuna/apps/tuna/gen/tunapb"
	"github.com/boumenot/tuna/apps/tuna/weights"
	"google.golang.org/protobuf/proto"
)

// MaxMatchKeyBytes bounds SubmitJobRequest.match_key.
const MaxMatchKeyBytes = 256

// MatchKey is the request's explicit key, or the one computed from its
// attribution and command.
func MatchKey(req *pb.SubmitJobRequest) string {
	if req.MatchKey != nil {
		return *req.MatchKey
	}
	if a := req.GetAttribution(); a != nil {
		return weights.MatchKey(a.Repository, a.Worklog, req.Command)
	}
	return weights.MatchKey(nil, nil, req.Command)
}

// WeightResolution is an automatic weight decided in the accepting
// transaction and written with the job.
type WeightResolution struct {
	Decision     weights.Decision
	CoresPerSlot float64
}

// ResolveWeight applies the estimator to the key's usable history and
// durable state as of this transaction. It changes nothing; Submit writes
// the decision and any new state only with the job it accepts.
func (r *Reader) ResolveWeight(key string, capacity uint32, coresPerSlot float64) (WeightResolution, error) {
	in, err := r.weightInput(key, capacity, coresPerSlot)
	if err != nil {
		return WeightResolution{}, err
	}
	return WeightResolution{Decision: weights.Estimate(in), CoresPerSlot: coresPerSlot}, nil
}

func (r *Reader) weightInput(key string, capacity uint32, coresPerSlot float64) (weights.Input, error) {
	in := weights.Input{Capacity: capacity, CoresPerSlot: coresPerSlot}
	rows, err := r.q.QueryContext(r.ctx, `SELECT seq, cores FROM weight_observations
		WHERE match_key=? ORDER BY seq DESC LIMIT ?`, key, weights.Window)
	if err != nil {
		r.err = errors.Join(r.err, err)
		return in, err
	}
	for rows.Next() {
		var o weights.Observation
		if err = rows.Scan(&o.Seq, &o.Cores); err != nil {
			break
		}
		in.Observations = append(in.Observations, o)
	}
	if err = errors.Join(err, rows.Err(), rows.Close()); err != nil {
		r.err = errors.Join(r.err, err)
		return in, err
	}
	var state weights.State
	err = r.scan("SELECT weight, step_seq FROM weight_estimates WHERE match_key=?", []any{key}, &state.Weight, &state.StepSeq)
	switch {
	case err == nil:
		in.State = &state
	case !errors.Is(err, sql.ErrNoRows):
		return in, err
	}
	if err := r.scan("SELECT count(*) FROM weight_observations WHERE match_key=? AND seq>?",
		[]any{key, state.StepSeq}, &in.Since); err != nil {
		return in, err
	}
	return in, nil
}

func (tx *Tx) saveWeightDecision(id, key string, w WeightResolution) error {
	d := w.Decision
	basis := "default"
	var median, p90 *float64
	if d.Basis == weights.BasisHistory {
		basis, median, p90 = "history", &d.MedianCores, &d.P90Cores
	}
	if err := tx.exec(`INSERT INTO job_weight_decisions(job_id,basis,runs,runs_needed,median_cores,p90_cores,
		cores_per_slot,target_weight,previous_weight,capped,lowering_limited) VALUES (?,?,?,?,?,?,?,?,?,?,?)`,
		id, basis, d.Runs, weights.MinRuns, median, p90, w.CoresPerSlot, d.Target, d.Previous, d.Capped, d.LoweringLimited); err != nil {
		return err
	}
	if d.Next == nil {
		return nil
	}
	return tx.exec(`INSERT INTO weight_estimates(match_key,weight,step_seq) VALUES (?,?,?)
		ON CONFLICT(match_key) DO UPDATE SET weight=excluded.weight,step_seq=excluded.step_seq`,
		key, d.Next.Weight, d.Next.StepSeq)
}

func (r *Reader) weightDecision(id string) (*pb.WeightDecision, error) {
	d := &pb.WeightDecision{}
	var basis string
	err := r.scan(`SELECT basis,runs,runs_needed,median_cores,p90_cores,cores_per_slot,target_weight,
		previous_weight,capped,lowering_limited FROM job_weight_decisions WHERE job_id=?`, []any{id},
		&basis, &d.Runs, &d.RunsNeeded, &d.MedianCores, &d.P90Cores, &d.CoresPerSlot, &d.TargetWeight,
		&d.PreviousWeight, &d.Capped, &d.LoweringLimited)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	d.Basis = pb.WeightDecision_Basis(pb.WeightDecision_Basis_value["BASIS_"+strings.ToUpper(basis)])
	return d, nil
}

// recordWeightObservation adds the finished job's usable run, once. It needs
// a reported total CPU source, so runs from before schema 2 never count. It
// waits for the finished state, after which cancellation is impossible: a
// cancel accepted while descendants keep the job finishing makes it unusable.
func (tx *Tx) recordWeightObservation(id string) error {
	var key *string
	var outcome string
	var code, cancelled, elapsed, total *int64
	var source *string
	err := tx.scan(`SELECT j.match_key, coalesce(j.outcome_kind,''), j.exit_code, j.cancel_requested_at_ns,
		s.elapsed_ms, s.total_cpu_time_ms, s.total_cpu_source
		FROM jobs j JOIN job_resource_summaries s ON s.job_id=j.id WHERE j.id=? AND j.state='finished'`,
		[]any{id}, &key, &outcome, &code, &cancelled, &elapsed, &total, &source)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if key == nil || code == nil || elapsed == nil || total == nil {
		return nil
	}
	cores, ok := weights.Run{Exited: outcome == "exited", ExitCode: *code, Cancelled: cancelled != nil,
		ElapsedMs: *elapsed, TotalCPUMs: *total, SourceKnown: source != nil}.Cores()
	if !ok {
		return nil
	}
	return tx.exec(`INSERT INTO weight_observations(job_id,match_key,cores) VALUES (?,?,?)
		ON CONFLICT(job_id) DO NOTHING`, id, *key, cores)
}

func totalCPUSource(source pb.CpuTotalSource) any {
	return optionalEnum(source.String(), "CPU_TOTAL_SOURCE_")
}

// WeightReport lists every retained key with the weight an automatic
// submission would get now, without changing any state.
func (r *Reader) WeightReport(capacity uint32, coresPerSlot float64) (*pb.WeightReport, error) {
	report := &pb.WeightReport{Capacity: capacity, CoresPerSlot: coresPerSlot}
	rows, err := r.q.QueryContext(r.ctx, `SELECT match_key, count(*),
		(SELECT weight FROM jobs l WHERE l.match_key=j.match_key ORDER BY l.queued_at_ns DESC, l.id DESC LIMIT 1)
		FROM jobs j WHERE match_key IS NOT NULL GROUP BY match_key ORDER BY count(*) DESC, match_key`)
	if err != nil {
		r.err = errors.Join(r.err, err)
		return nil, err
	}
	for rows.Next() {
		k := &pb.WeightReport_Key{}
		if err = rows.Scan(&k.MatchKey, &k.Jobs, &k.CurrentWeight); err != nil {
			break
		}
		report.Keys = append(report.Keys, k)
	}
	if err = errors.Join(err, rows.Err(), rows.Close()); err != nil {
		r.err = errors.Join(r.err, err)
		return nil, err
	}
	for _, k := range report.Keys {
		w, err := r.ResolveWeight(k.MatchKey, capacity, coresPerSlot)
		if err != nil {
			return nil, err
		}
		k.SuggestedWeight = w.Decision.Weight
		k.Suggestion = DecisionProto(w)
	}
	return report, nil
}

// DecisionProto is the contract form of a resolution.
func DecisionProto(w WeightResolution) *pb.WeightDecision {
	d := w.Decision
	out := &pb.WeightDecision{Basis: pb.WeightDecision_BASIS_DEFAULT, Runs: uint32(d.Runs), RunsNeeded: weights.MinRuns,
		CoresPerSlot: w.CoresPerSlot, TargetWeight: d.Target, PreviousWeight: d.Previous,
		Capped: d.Capped, LoweringLimited: d.LoweringLimited}
	if d.Basis == weights.BasisHistory {
		out.Basis = pb.WeightDecision_BASIS_HISTORY
		out.MedianCores, out.P90Cores = proto.Float64(d.MedianCores), proto.Float64(d.P90Cores)
	}
	return out
}

func validWeightRequest(req *pb.SubmitJobRequest) error {
	switch req.WeightMode {
	case pb.WeightMode_WEIGHT_MODE_UNSPECIFIED:
		if req.Weight == 0 {
			return errors.New("positive weight is required")
		}
	case pb.WeightMode_WEIGHT_MODE_AUTO:
		if req.Weight != 0 {
			return errors.New("automatic weight requires weight 0")
		}
	default:
		return errors.New("unsupported weight mode")
	}
	if k := req.MatchKey; k != nil && (*k == "" || len(*k) > MaxMatchKeyBytes || !utf8.ValidString(*k) || strings.ContainsRune(*k, 0)) {
		return errors.New("match key must be nonempty UTF-8 without NUL of at most 256 bytes")
	}
	return nil
}
