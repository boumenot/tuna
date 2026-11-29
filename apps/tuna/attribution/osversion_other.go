//go:build !darwin && !windows && !linux

package attribution

// OSVersion is not collected on this platform; the client OS version stays unknown.
func OSVersion() string { return "" }
