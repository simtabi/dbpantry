//go:build windows

package cli

import "errors"

// On Windows the stack commands run inside WSL (wsl.go), where the Linux
// binary leaves the dashboard running; a native `up` never gets here.
func spawnDashboardProcess(*app, string, string, bgDashboard) (int, error) {
	return 0, errors.New("the background dashboard runs inside WSL on Windows")
}

func processAlive(int) bool { return false }

func terminateProcess(int) error { return nil }
