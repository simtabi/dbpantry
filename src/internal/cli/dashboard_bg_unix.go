//go:build !windows

package cli

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"syscall"
)

// spawnDashboardProcess starts this binary's `dashboard` in a session of its
// own, so closing the terminal (SIGHUP) or a make job ending does not take it
// down, with its output in the home's run/dashboard.log.
func spawnDashboardProcess(a *app, root, home string, b bgDashboard) (int, error) {
	exe, err := os.Executable()
	if err != nil {
		return 0, err
	}
	logf, err := os.OpenFile(b.log, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return 0, err
	}
	defer func() { _ = logf.Close() }()
	// context.Background: the dashboard outlives this command on purpose.
	cmd := exec.CommandContext(context.Background(), exe, "--root", root, "--home", home, "--no-color", "dashboard", "--url-file", b.url) // #nosec G204 -- this binary, fixed arguments
	cmd.Env = a.environ()
	cmd.Stdin = nil
	cmd.Stdout = logf
	cmd.Stderr = logf
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return 0, err
	}
	pid := cmd.Process.Pid
	// Reap it if it exits while this process still runs, so it is not left
	// a zombie that processAlive would read as alive.
	go func() { _ = cmd.Wait() }()
	return pid, nil
}

// processAlive: signal 0 checks the process exists without touching it.
// EPERM means it exists under another user, which is not ours either.
func processAlive(pid int) bool {
	err := syscall.Kill(pid, 0)
	return err == nil
}

func terminateProcess(pid int) error {
	err := syscall.Kill(pid, syscall.SIGTERM)
	if errors.Is(err, syscall.ESRCH) {
		return nil
	}
	return err
}
