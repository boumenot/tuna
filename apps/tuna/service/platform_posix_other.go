//go:build !windows && !linux

package service

import (
	"fmt"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
)

func currentAccount() (*user.User, error) { return user.Current() }

func accountDataDir(home string) string {
	return filepath.Join(home, "Library", "Application Support", "tuna")
}

// Reject all ACLs conservatively; ls -q makes names with newlines unambiguous.
func rejectACL(path string) error {
	cmd := exec.Command("/bin/ls", "-ldeq", "--", path)
	cmd.Env = []string{"LC_ALL=C"}
	output, err := cmd.Output()
	if err != nil {
		return fmt.Errorf("inspect ACL of %q: %w", path, err)
	}
	if strings.Count(string(output), "\n") != 1 {
		return fmt.Errorf("%q must not have an access control list", path)
	}
	return nil
}
