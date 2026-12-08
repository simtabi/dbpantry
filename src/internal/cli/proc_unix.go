//go:build !windows

package cli

import (
	"errors"
	"os"
	"os/exec"
	"syscall"
	"time"
)

// groupKillGrace is how long a cancelled group has to act on SIGTERM
// before it is sent SIGKILL (F-018). It matches the WaitDelay run.go sets.
const groupKillGrace = 5 * time.Second

// killGroupOnCancel runs cmd in a process group of its own and makes
// cancelling its context end the whole group: the script and whatever it
// started (docker compose, a build, a log follower). Killing the script
// alone left its children holding the output pipe, so a dashboard job kept
// running, and the one-change lock held, after an abort.
//
// The group gets SIGTERM first, so a script can clean up, and SIGKILL
// groupKillGrace later. Until the 2026-12-07 audit (F-018) there was no
// SIGKILL: WaitDelay killed the script alone, and a child that ignored
// SIGTERM ran on, orphaned.
func killGroupOnCancel(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		if cmd.Process == nil {
			return nil
		}
		// The group id is the script's pid (Setpgid with Pgid 0).
		pgid := -cmd.Process.Pid
		err := syscall.Kill(pgid, syscall.SIGTERM)
		if errors.Is(err, syscall.ESRCH) {
			return os.ErrProcessDone
		}
		time.AfterFunc(groupKillGrace, func() {
			// ESRCH: the whole group has already gone, as it should.
			_ = syscall.Kill(pgid, syscall.SIGKILL)
		})
		return err
	}
}
