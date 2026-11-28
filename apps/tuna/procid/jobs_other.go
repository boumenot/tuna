//go:build !windows

package procid

func NewJobRegistry() JobContainment { return nil }
