//go:build windows

package service

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

func TestWindowsLockHelper(t *testing.T) {
	if dir := os.Getenv("TUNA_WINDOWS_LOCK_HELPER"); dir != "" {
		lock, err := AcquireLock(dir)
		if errors.Is(err, ErrLocked) {
			os.Exit(75)
		}
		if err != nil {
			os.Exit(2)
		}
		defer lock.Release()
		fmt.Println("locked")
		if os.Getenv("TUNA_WINDOWS_LOCK_TRY") == "1" {
			os.Exit(0)
		}
		time.Sleep(time.Minute)
		os.Exit(0)
	}
}

func TestWindowsFilesCreatedInPrivateDirArePrivate(t *testing.T) {
	// Elevated administrators default new files' owner to Administrators.
	dir := filepath.Join(t.TempDir(), "broker")
	if err := privateDir(dir); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "broker.db"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := privateStorageFiles(dir); err != nil {
		t.Fatalf("file created by the broker account: %v", err)
	}
}

func TestWindowsStableLockSurvivesOwnerCrash(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "broker")
	cmd := exec.Command(os.Args[0], "-test.run=^TestWindowsLockHelper$")
	cmd.Env = append(os.Environ(), "TUNA_WINDOWS_LOCK_HELPER="+dir)
	out, err := cmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd.Stderr = os.Stderr
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cmd.Process.Kill(); _ = cmd.Wait() }()
	if line, err := bufio.NewReader(out).ReadString('\n'); err != nil || line != "locked\n" {
		t.Fatalf("lock handshake: %q %v", line, err)
	}
	before, err := os.Stat(filepath.Join(dir, "broker.lock"))
	if err != nil {
		t.Fatal(err)
	}
	probe := exec.Command(os.Args[0], "-test.run=^TestWindowsLockHelper$")
	probe.Env = append(cmd.Env, "TUNA_WINDOWS_LOCK_TRY=1")
	if err := probe.Run(); err == nil || probe.ProcessState.ExitCode() != 75 {
		t.Fatalf("second lock: %v", err)
	}
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	probe = exec.Command(os.Args[0], "-test.run=^TestWindowsLockHelper$")
	probe.Env = append(cmd.Env, "TUNA_WINDOWS_LOCK_TRY=1")
	if err := probe.Run(); err != nil {
		t.Fatal(err)
	}
	after, err := os.Stat(filepath.Join(dir, "broker.lock"))
	if err != nil {
		t.Fatal(err)
	}
	if !os.SameFile(before, after) {
		t.Fatal("singleton lock file was replaced after owner crash")
	}
}

func TestWindowsDataDirectoryIgnoresEnvironment(t *testing.T) {
	before, err := DefaultDataDir()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("LOCALAPPDATA", t.TempDir())
	t.Setenv("HOME", t.TempDir())
	t.Setenv("USERPROFILE", t.TempDir())
	after, err := DefaultDataDir()
	if err != nil {
		t.Fatal(err)
	}
	if before != after || !filepath.IsAbs(after) {
		t.Fatalf("environment changed account-derived path: %q -> %q", before, after)
	}
}
