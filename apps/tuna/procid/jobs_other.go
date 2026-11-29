//go:build !windows && !linux

package procid

// ContainmentMetadata is never sent here: the platform has no job
// containment registry.
const ContainmentMetadata = "tuna-job-containment"

func NewJobRegistry() JobContainment { return nil }
