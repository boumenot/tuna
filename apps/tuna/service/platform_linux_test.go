//go:build linux

package service

import (
	"encoding/binary"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"
)

func TestLinuxDataDirectoryIgnoresEnvironment(t *testing.T) {
	before, err := DefaultDataDir()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", t.TempDir())
	t.Setenv("XDG_STATE_HOME", t.TempDir())
	t.Setenv("XDG_DATA_HOME", t.TempDir())
	after, err := DefaultDataDir()
	if err != nil {
		t.Fatal(err)
	}
	if before != after || !filepath.IsAbs(after) || !strings.HasSuffix(after, "/.local/state/tuna") {
		t.Fatalf("environment changed account-derived path: %q -> %q", before, after)
	}
}

// posixACL encodes an extended access ACL with a named-user entry, in the
// kernel's xattr format. Its mask is empty so the group mode bits stay 0.
func posixACL(uid uint32) []byte {
	const undefinedID = 0xffffffff
	entries := []struct {
		tag, perm uint16
		id        uint32
	}{{0x01, 6, undefinedID}, {0x02, 6, uid}, {0x04, 0, undefinedID}, {0x10, 0, undefinedID}, {0x20, 0, undefinedID}}
	acl := binary.LittleEndian.AppendUint32(nil, 2)
	for _, e := range entries {
		acl = binary.LittleEndian.AppendUint16(acl, e.tag)
		acl = binary.LittleEndian.AppendUint16(acl, e.perm)
		acl = binary.LittleEndian.AppendUint32(acl, e.id)
	}
	return acl
}

func TestLinuxRejectsPOSIXACL(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "broker")
	if err := privateDir(dir); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, "broker.db")
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := privateStorageFiles(dir); err != nil {
		t.Fatalf("file without ACL: %v", err)
	}
	if err := unix.Setxattr(path, "system.posix_acl_access", posixACL(uint32(os.Getuid())), 0); err != nil {
		if errors.Is(err, unix.EOPNOTSUPP) {
			t.Skipf("filesystem of %q has no POSIX ACL support", dir)
		}
		t.Fatal(err)
	}
	if err := privateStorageFiles(dir); err == nil || !strings.Contains(err.Error(), "access control list") {
		t.Fatalf("file ACL accepted: %v", err)
	}
	if err := unix.Setxattr(dir, "system.posix_acl_default", posixACL(uint32(os.Getuid())), 0); err != nil {
		t.Fatal(err)
	}
	if err := privateDir(dir); err == nil || !strings.Contains(err.Error(), "access control list") {
		t.Fatalf("directory default ACL accepted: %v", err)
	}
}
