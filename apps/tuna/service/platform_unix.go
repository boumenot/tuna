//go:build !windows

package service

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// DefaultDataDir uses the account database, not the caller's HOME environment.
func DefaultDataDir() (string, error) {
	if os.Getuid() != os.Geteuid() {
		return "", errors.New("broker does not support differing real and effective users")
	}
	account, err := user.Current()
	if err != nil {
		return "", fmt.Errorf("resolve user account: %w", err)
	}
	if !filepath.IsAbs(account.HomeDir) {
		return "", errors.New("user account has no absolute home directory")
	}
	return filepath.Join(account.HomeDir, "Library", "Application Support", "tuna"), nil
}

// AcquireLock takes a non-blocking exclusive flock on dir/broker.lock.
func AcquireLock(dir string) (*Lock, error) {
	if err := privateDir(dir); err != nil {
		return nil, err
	}
	path := filepath.Join(dir, "broker.lock")
	fd, err := unix.Open(path, unix.O_CREAT|unix.O_RDWR|unix.O_CLOEXEC|unix.O_NOFOLLOW, 0o600)
	if err != nil {
		return nil, fmt.Errorf("open singleton lock: %w", err)
	}
	f := os.NewFile(uintptr(fd), path)
	if err := privateFileInfo(f); err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("singleton lock: %w", err)
	}
	if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		_ = f.Close()
		if errors.Is(err, unix.EWOULDBLOCK) {
			return nil, ErrLocked
		}
		return nil, fmt.Errorf("lock singleton: %w", err)
	}
	return &Lock{file: f}, nil
}

func privateDir(dir string) error {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("create broker directory: %w", err)
	}
	info, err := os.Lstat(dir)
	if err != nil {
		return fmt.Errorf("inspect broker directory: %w", err)
	}
	if !info.IsDir() || info.Mode().Perm()&0o077 != 0 || !ownedByCurrentUser(info) {
		return fmt.Errorf("broker directory %q must be owned by the current user and private (0700); mode is %04o", dir, info.Mode().Perm())
	}
	return rejectACL(dir)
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

func ownedByCurrentUser(info os.FileInfo) bool {
	stat, ok := info.Sys().(*syscall.Stat_t)
	return ok && stat.Uid == uint32(os.Geteuid())
}

func privateFileInfo(f *os.File) error {
	info, err := f.Stat()
	if err != nil {
		return err
	}
	if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 || !ownedByCurrentUser(info) {
		return fmt.Errorf("%q must be a private regular file owned by the current user", f.Name())
	}
	return rejectACL(f.Name())
}

func privateStorageFiles(dir string) error {
	for _, name := range []string{"broker.db", "broker.db-wal", "broker.db-shm"} {
		path := filepath.Join(dir, name)
		info, err := os.Lstat(path)
		if errors.Is(err, os.ErrNotExist) {
			continue
		}
		if err != nil {
			return fmt.Errorf("inspect storage file %q: %w", path, err)
		}
		if !info.Mode().IsRegular() || info.Mode().Perm()&0o077 != 0 || !ownedByCurrentUser(info) {
			return fmt.Errorf("storage file %q must be a private regular file owned by the current user", path)
		}
		if err := rejectACL(path); err != nil {
			return err
		}
	}
	return nil
}
