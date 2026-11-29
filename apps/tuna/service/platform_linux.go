//go:build linux

package service

import (
	"errors"
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"strconv"

	"golang.org/x/sys/unix"
)

// currentAccount reads the account database by uid. Unlike user.Current, the
// pure-Go lookup never falls back to $USER and $HOME, so an account that only
// NSS knows fails closed in a CGO_ENABLED=0 build instead of trusting HOME.
func currentAccount() (*user.User, error) {
	return user.LookupId(strconv.Itoa(os.Getuid()))
}

// accountDataDir is the XDG default state directory of the account home. It
// deliberately ignores HOME and XDG_STATE_HOME so that every Tuna process of
// the account resolves the same singleton lock.
func accountDataDir(home string) string {
	return filepath.Join(home, ".local", "state", "tuna")
}

// aclAttributes are the extended attributes that carry POSIX and NFSv4 ACLs.
var aclAttributes = []string{"system.posix_acl_access", "system.posix_acl_default", "system.nfs4_acl"}

// rejectACL rejects any stored ACL conservatively, including a minimal one
// equivalent to the mode bits. A filesystem without ACL support has none.
func rejectACL(path string) error {
	for _, name := range aclAttributes {
		size, err := unix.Lgetxattr(path, name, nil)
		if errors.Is(err, unix.ENODATA) || errors.Is(err, unix.EOPNOTSUPP) {
			continue
		}
		if err != nil {
			return fmt.Errorf("inspect ACL of %q: %w", path, err)
		}
		if size >= 0 {
			return fmt.Errorf("%q must not have an access control list", path)
		}
	}
	return nil
}
