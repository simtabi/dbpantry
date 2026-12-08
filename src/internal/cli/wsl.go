package cli

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
)

// Windows runs dbpantry through WSL 2 (docs/runbooks/windows.md): the scripts
// need a real bash, GNU tools and the Linux filesystem for their 0600 secrets,
// so a native Windows run fails on its first script with "%1 is not a valid
// Win32 application". The Windows binary therefore hands every command that
// runs a script to the Linux dbpantry inside WSL, and keeps only the commands
// that run none (version, help, completion). WSL 2 forwards a server's ports to
// Windows' localhost, so `dbpantry.exe dashboard` opens in a Windows browser
// (design.md D-111).

// wslWanted reports whether this command line goes to WSL: on Windows, unless
// DBPANTRY_NO_WSL is 1 or true, for any command that runs a script.
func wslWanted(goos string, args, environ []string) bool {
	return goos == "windows" && !noWSL(environ) && scriptCommand(args) != ""
}

// nativeScriptRefused stops a command that runs the scripts when DBPANTRY_NO_WSL
// keeps it native on Windows: it cannot work there, and without this it fails
// later on the kit's file modes, which NTFS cannot hold (found live
// 2026-12-02), instead of saying what to do.
func nativeScriptRefused(goos string, args, environ []string) error {
	cmd := scriptCommand(args)
	if goos != "windows" || !noWSL(environ) || cmd == "" {
		return nil
	}
	return usagef("%s runs the scripts, which need WSL; natively on Windows only version, help and completion work. Unset DBPANTRY_NO_WSL to run it through WSL (docs/runbooks/windows.md)", cmd)
}

// noWSL reports whether DBPANTRY_NO_WSL is 1 or true.
func noWSL(environ []string) bool {
	for _, kv := range environ {
		if k, v, _ := strings.Cut(kv, "="); k == "DBPANTRY_NO_WSL" && (v == "1" || strings.EqualFold(v, "true")) {
			return true
		}
	}
	return false
}

// scriptCommand is the command a command line runs when that command runs a
// script, and "" for one that runs none (version, help, completion, or a help
// flag anywhere).
func scriptCommand(args []string) string {
	cmd := ""
	for i := 0; i < len(args); i++ {
		a := args[i]
		switch a {
		case "-h", "--help", "--version":
			return ""
		case "--home", "--root":
			// The global flags that take a value as the next word: that word is
			// the value, not the command (root.go's PersistentFlags).
			i++
			continue
		}
		if cmd == "" && !strings.HasPrefix(a, "-") {
			cmd = a
		}
	}
	switch cmd {
	case "", "version", "help", "completion":
		return ""
	}
	return cmd
}

// wslLocalBin puts ~/.local/bin, where the install instructions put dbpantry,
// on PATH for the command that follows. A login shell adds it only where the
// distribution's ~/.profile does (Ubuntu's does, Alpine's does not), so it is
// stated here rather than left to the distribution (found live 2026-12-02).
const wslLocalBin = `PATH="$HOME/.local/bin:$PATH" `

// wslProbe asks WSL whether dbpantry is there to hand the command to.
const wslProbe = wslLocalBin + "command -v dbpantry"

// wslArgs is wsl.exe's command line: the caller's directory, a login bash with
// ~/.local/bin on PATH, and the arguments as positional parameters.
func wslArgs(cwd string, args []string) []string {
	return append([]string{"--cd", cwd, "-e", "bash", "-lc", wslLocalBin + `exec dbpantry "$@"`, "dbpantry"}, args...)
}

// wslMissing says what to install when there is no WSL, or no dbpantry in it.
func wslMissing(why string) error {
	return usagef(`%s. On Windows, dbpantry runs inside WSL 2:
  1. wsl --install                (then restart, and open the Linux distribution once)
  2. In WSL, download dbpantry_linux_amd64 (or _arm64) and checksums.txt from
     https://github.com/simtabi/dbpantry/releases, check it with
     sha256sum --ignore-missing -c checksums.txt, and install it:
     install -m 0755 dbpantry_linux_amd64 ~/.local/bin/dbpantry
  3. Install Docker Desktop with the WSL 2 backend, or Docker Engine inside WSL.
Then run dbpantry.exe again, or dbpantry inside WSL. Set DBPANTRY_NO_WSL=1 to
run this binary natively instead (only version, help and completion work there)`, why)
}

// runInWSL runs the command line through WSL's dbpantry and returns its exit
// status, which wsl.exe passes through.
func runInWSL(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	wsl, err := exec.LookPath("wsl.exe")
	if err != nil {
		return writeError(stderr, wslMissing("no wsl.exe on PATH"), false)
	}
	probe := exec.CommandContext(ctx, wsl, "-e", "bash", "-lc", wslProbe) // #nosec G204 -- a fixed probe
	if err := probe.Run(); err != nil {
		return writeError(stderr, wslMissing("no dbpantry in WSL"), false)
	}
	cwd, err := os.Getwd()
	if err != nil {
		return writeError(stderr, err, false)
	}
	cmd := exec.CommandContext(ctx, wsl, wslArgs(cwd, args)...) // #nosec G204 -- the caller's own command line, as positional parameters
	cmd.Stdin, cmd.Stdout, cmd.Stderr = stdin, stdout, stderr
	err = cmd.Run()
	var ee *exec.ExitError
	switch {
	case err == nil:
		return ExitOK
	case errors.As(err, &ee):
		return childExit(ee)
	default:
		return writeError(stderr, fmt.Errorf("wsl.exe: %w", err), false)
	}
}

// childExit is the exit status to pass on for a child that failed. A child
// ended by a signal has no status (ExitCode is -1), which a shell would read
// as 255; it is a failure, 1 (the 2026-12-07 audit, F-022).
func childExit(ee *exec.ExitError) int {
	if code := ee.ExitCode(); code >= 0 {
		return code
	}
	return ExitError
}
