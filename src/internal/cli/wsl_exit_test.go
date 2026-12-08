//go:build !windows

package cli

import (
	"context"
	"errors"
	"os/exec"
	"testing"
)

// The 2026-12-07 audit (F-022): when the WSL child was ended by a signal,
// ExitCode is -1 and the hand-off returned it, which a shell reads as 255
// and a Windows caller as a negative status. A child that did not exit with
// a status is a failure, 1.
func TestChildExitMapsASignalToOne(t *testing.T) {
	err := exec.CommandContext(context.Background(), "sh", "-c", "kill -9 $$").Run()
	var ee *exec.ExitError
	if !errors.As(err, &ee) {
		t.Fatalf("a killed child returned %v, want an *exec.ExitError", err)
	}
	if ee.ExitCode() != -1 {
		t.Fatalf("the control: a killed child's ExitCode = %d, want -1", ee.ExitCode())
	}
	if got := childExit(ee); got != 1 {
		t.Errorf("childExit of a killed child = %d, want 1", got)
	}
	err = exec.CommandContext(context.Background(), "sh", "-c", "exit 3").Run()
	if !errors.As(err, &ee) || childExit(ee) != 3 {
		t.Errorf("childExit of exit 3 = %v, want 3", err)
	}
}
