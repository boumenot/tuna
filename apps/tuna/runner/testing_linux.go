//go:build linux

package runner

import "errors"

// DisableContainmentForTesting makes in-process runners in other packages'
// tests run uncontained without becoming subreapers. Acquiring a scope moves
// the whole test process, and its orphan reaper could collect children owned
// by other runners in the same process. Call it before any runner starts;
// containment is covered by this package's helper processes and by
// real-process integration tests.
func DisableContainmentForTesting() {
	acquireScope = func(string) (*runnerScope, error) { return nil, errors.New("disabled for in-process tests") }
	becomeReaper = false
}
