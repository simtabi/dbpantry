//go:build !windows

package cli

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// F-018: an abort ends the whole group even when part of it ignores
// SIGTERM. Abort sent SIGTERM to the group and nothing after it; WaitDelay
// then killed the script alone, so a child that ignored the signal (a
// stuck docker compose, here sleep) went on running, orphaned.
func TestAbortKillsAGroupThatIgnoresSIGTERM(t *testing.T) {
	root := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "scripts"), 0o750); err != nil {
		t.Fatal(err)
	}
	pidFile := filepath.Join(root, "child.pid")
	body := "#!/usr/bin/env bash\ntrap '' TERM\n(trap '' TERM; exec sleep 60) &\necho $! > " + strconv.Quote(pidFile) + "\necho started\nwait\n"
	if err := os.WriteFile(filepath.Join(root, "scripts", "stubborn"), []byte(body), 0o700); err != nil { // #nosec G306 -- an executable stub in a test directory
		t.Fatal(err)
	}
	a := &app{environ: os.Environ}
	ctx, cancel := context.WithCancel(ContextWithJobKill(context.Background()))
	var out bytes.Buffer
	done := make(chan error, 1)
	go func() { done <- a.runStepTo(ctx, root, os.Environ(), script("scripts/stubborn"), &out, &out) }()
	var pid int
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); time.Sleep(50 * time.Millisecond) {
		if b, err := os.ReadFile(pidFile); err == nil { // #nosec G304 -- the test's own temp file
			if n, err := strconv.Atoi(strings.TrimSpace(string(b))); err == nil {
				pid = n
				break
			}
		}
	}
	if pid == 0 {
		cancel()
		t.Fatal("the stub never wrote its child's pid")
	}
	t.Cleanup(func() { _ = syscall.Kill(pid, syscall.SIGKILL) })
	cancel()
	select {
	case err := <-done:
		// The job was aborted, so it ends with an error; only its ending matters.
		_ = err
	case <-time.After(15 * time.Second):
		t.Fatal("the job did not end within 15s of the abort")
	}
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); time.Sleep(100 * time.Millisecond) {
		if err := syscall.Kill(pid, 0); errors.Is(err, syscall.ESRCH) {
			return
		}
	}
	t.Fatalf("the child that ignores SIGTERM (pid %d) is still running 10s after the job ended", pid)
}
