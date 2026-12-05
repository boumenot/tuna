package storage

import "errors"

// HostSample is one whole-machine sample; nil fields are unknown.
type HostSample struct {
	AtNs                 int64
	IntervalMs           int64
	BootID               string
	LogicalCPUs          int64
	CPUBusyPercent       *float64
	MemoryTotalBytes     *int64
	MemoryAvailableBytes *int64
}

// RecordHostSample stores a sample for this database's machine and removes
// samples recorded before pruneBeforeNs.
func (tx *Tx) RecordHostSample(sample HostSample, pruneBeforeNs int64) error {
	// Validate before writing: a failed statement would make the store's
	// failure sticky and stop admission for an observational sample.
	cpu, total, available := sample.CPUBusyPercent, sample.MemoryTotalBytes, sample.MemoryAvailableBytes
	switch {
	case cpu == nil && total == nil:
		return errors.New("host sample has no metrics")
	case sample.IntervalMs < 1 || sample.LogicalCPUs < 1:
		return errors.New("invalid host sample interval or processor count")
	case cpu != nil && !(*cpu >= 0 && *cpu <= 100):
		return errors.New("invalid host CPU busy percentage")
	case (total == nil) != (available == nil),
		total != nil && (*total <= 0 || *available < 0 || *available > *total):
		return errors.New("invalid host memory sample")
	}
	if err := tx.exec(`INSERT INTO host_samples (machine_id, boot_id, at_ns, interval_ms, logical_cpus,
			cpu_busy_percent, memory_total_bytes, memory_available_bytes)
		SELECT machine_id, ?1, ?2, ?3, ?4, ?5, ?6, ?7 FROM broker_state WHERE id = 1`,
		sample.BootID, sample.AtNs, sample.IntervalMs, sample.LogicalCPUs,
		sample.CPUBusyPercent, sample.MemoryTotalBytes, sample.MemoryAvailableBytes); err != nil {
		return err
	}
	return tx.exec(`DELETE FROM host_samples WHERE at_ns < ?1`, pruneBeforeNs)
}
