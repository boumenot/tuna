//go:build darwin

package service

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestDefaultDirectoryIgnoresHomeEnvironment(t *testing.T) {
	if os.Getenv("TUNA_TEST_ACCOUNT_HOME") == "1" {
		dir, err := DefaultDataDir()
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		fmt.Fprintln(os.Stdout, dir)
		os.Exit(0)
	}
	var paths []string
	for range 2 {
		cmd := exec.Command(os.Args[0], "-test.run=^TestDefaultDirectoryIgnoresHomeEnvironment$")
		cmd.Env = append(os.Environ(), "TUNA_TEST_ACCOUNT_HOME=1", "HOME="+t.TempDir())
		output, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("resolve directory: %v: %s", err, output)
		}
		paths = append(paths, string(output))
	}
	if paths[0] != paths[1] {
		t.Fatalf("different HOME values changed the per-user directory: %q, %q", paths[0], paths[1])
	}
}

func TestSingletonRejectsDirectoryACL(t *testing.T) {
	dir := t.TempDir()
	if err := os.Chmod(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	output, err := exec.Command("/bin/chmod", "+a", "everyone allow list,search", dir).CombinedOutput()
	if err != nil {
		t.Fatalf("add test ACL: %v: %s", err, output)
	}
	lock, err := AcquireLock(dir)
	if err == nil {
		lock.Release()
		t.Fatal("lock accepted a directory with an ACL")
	}
}

func TestStorageRejectsACL(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "broker.db-wal")
	if err := os.WriteFile(path, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	output, err := exec.Command("/bin/chmod", "+a", "everyone allow read", path).CombinedOutput()
	if err != nil {
		t.Fatalf("add test ACL: %v: %s", err, output)
	}
	if err := privateStorageFiles(dir); err == nil {
		t.Fatal("accepted a sidecar with an ACL")
	}
}
