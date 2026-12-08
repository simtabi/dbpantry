package cli

import (
	"github.com/spf13/pflag"
	"strings"
	"testing"
)

// On Windows the binary hands every command that runs the scripts to the Linux
// dbpantry inside WSL 2, the one supported Windows path (docs/runbooks/
// windows.md); only commands that run no script stay native.
func TestWindowsHandsScriptCommandsToWSL(t *testing.T) {
	for _, c := range []struct {
		args []string
		want bool
	}{
		{[]string{"up"}, true},
		{[]string{"dashboard"}, true},
		{[]string{"--home", `C:\x`, "status"}, true},
		{[]string{"images", "build", "pgbouncer"}, true},
		{nil, false},
		{[]string{"version"}, false},
		{[]string{"--version"}, false},
		{[]string{"help"}, false},
		{[]string{"-h"}, false},
		{[]string{"up", "--help"}, false},
		{[]string{"completion", "powershell"}, false},
	} {
		if got := wslWanted("windows", c.args, nil); got != c.want {
			t.Errorf("windows %q: hand to WSL = %v, want %v", c.args, got, c.want)
		}
		if wslWanted("linux", c.args, nil) || wslWanted("darwin", c.args, nil) {
			t.Errorf("%q: handed to WSL off Windows", c.args)
		}
	}
	if wslWanted("windows", []string{"up"}, []string{"DBPANTRY_NO_WSL=1"}) {
		t.Error("DBPANTRY_NO_WSL=1 did not keep the command native")
	}
}

// The command line WSL runs: the caller's directory as the working directory
// (--cd takes an absolute Windows path), a login bash so ~/.local/bin is on
// PATH (wsl -e alone reads no profile), and the arguments as positional
// parameters, so none is ever re-parsed by a shell.
func TestWSLCommandLine(t *testing.T) {
	got := wslArgs(`C:\Users\me\proj`, []string{"up", "--profiles", "pg,ui", "it's"})
	want := []string{"--cd", `C:\Users\me\proj`, "-e", "bash", "-lc", `PATH="$HOME/.local/bin:$PATH" exec dbpantry "$@"`, "dbpantry", "up", "--profiles", "pg,ui", "it's"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Fatalf("wsl args = %q, want %q", got, want)
	}
}

// The install path the message and the runbook give, ~/.local/bin, is on PATH
// for the probe and the hand-off themselves: a login shell adds it only where
// the distribution's ~/.profile does (Ubuntu does, Alpine does not), so on
// Alpine under WSL dbpantry.exe reported "no dbpantry in WSL" with dbpantry
// installed there (found live 2026-12-02).
func TestWSLFindsDbpantryInLocalBin(t *testing.T) {
	if !strings.HasPrefix(wslProbe, `PATH="$HOME/.local/bin:$PATH" `) || !strings.HasSuffix(wslProbe, "command -v dbpantry") {
		t.Errorf("the probe does not put ~/.local/bin on PATH: %q", wslProbe)
	}
	script := wslArgs(`C:\p`, nil)[5]
	if !strings.HasPrefix(script, `PATH="$HOME/.local/bin:$PATH" `) {
		t.Errorf("the hand-off does not put ~/.local/bin on PATH: %q", script)
	}
}

// Without WSL, or without dbpantry inside it, the message says what to
// install and where to get it, instead of Windows' "%1 is not a valid Win32
// application" on the first script.
func TestWSLMissingSaysWhatToInstall(t *testing.T) {
	for _, why := range []string{"no wsl.exe", "no dbpantry in WSL"} {
		msg := wslMissing(why).Error()
		for _, want := range []string{why, "wsl --install", "github.com/simtabi/dbpantry/releases", "checksums.txt", "DBPANTRY_NO_WSL"} {
			if !strings.Contains(msg, want) {
				t.Errorf("%s: the message lacks %q:\n%s", why, want, msg)
			}
		}
	}
}

// With DBPANTRY_NO_WSL=1 a command that runs the scripts cannot work natively
// on Windows, so it is refused with what to do, before the kit is extracted:
// found live 2026-12-02, `status` failed instead with "the extracted kit does
// not verify: .env.example has mode 0666", which NTFS cannot hold as 0644.
func TestNativeWindowsRefusesScriptCommands(t *testing.T) {
	noWSL := []string{"DBPANTRY_NO_WSL=1"}
	err := nativeScriptRefused("windows", []string{"status"}, noWSL)
	if err == nil {
		t.Fatal("status was allowed natively on Windows with DBPANTRY_NO_WSL=1")
	}
	for _, want := range []string{"status", "WSL", "version, help and completion", "DBPANTRY_NO_WSL"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("the refusal lacks %q: %s", want, err)
		}
	}
	for _, args := range [][]string{{"version"}, {"help"}, {"--version"}, {"completion", "powershell"}, nil} {
		if err := nativeScriptRefused("windows", args, noWSL); err != nil {
			t.Errorf("%q was refused natively: %v", args, err)
		}
	}
	if nativeScriptRefused("windows", []string{"status"}, nil) != nil {
		t.Error("without DBPANTRY_NO_WSL the command goes to WSL and must not be refused here")
	}
	if nativeScriptRefused("linux", []string{"status"}, noWSL) != nil || nativeScriptRefused("darwin", []string{"up"}, noWSL) != nil {
		t.Error("a script command was refused off Windows")
	}
}

// A global flag's value is not the command: `--home C:\x version` runs
// version, natively, and must neither go to WSL nor be refused under
// DBPANTRY_NO_WSL (found in the 2026-12-07 audit).
func TestScriptCommandSkipsGlobalFlagValues(t *testing.T) {
	for _, c := range []struct {
		args []string
		want string
	}{
		{[]string{"--home", `C:\x`, "version"}, ""},
		{[]string{"--root", `C:\k`, "help"}, ""},
		{[]string{"--home", `C:\x`, "status"}, "status"},
		{[]string{"--home=C:\\x", "up"}, "up"},
		{[]string{"--dry-run", "up"}, "up"},
	} {
		if got := scriptCommand(c.args); got != c.want {
			t.Errorf("scriptCommand(%q) = %q, want %q", c.args, got, c.want)
		}
	}
	if err := nativeScriptRefused("windows", []string{"--home", `C:\x`, "version"}, []string{"DBPANTRY_NO_WSL=1"}); err != nil {
		t.Errorf("--home C:\\x version was refused natively: %v", err)
	}
}

// scriptCommand's list of value-taking global flags is checked against the
// real command tree, so a new one cannot be read as the command unnoticed.
func TestScriptCommandKnowsEveryValueTakingGlobalFlag(t *testing.T) {
	root := (&app{}).rootCmd()
	n := 0
	root.PersistentFlags().VisitAll(func(f *pflag.Flag) {
		if f.NoOptDefVal != "" || f.Value.Type() == "bool" || f.Value.Type() == "count" {
			return
		}
		n++
		if got := scriptCommand([]string{"--" + f.Name, "x", "version"}); got != "" {
			t.Errorf("--%s takes a value, but scriptCommand read its value as the command (%q)", f.Name, got)
		}
	})
	if n < 2 {
		t.Fatalf("found %d value-taking global flags; expected at least --home and --root", n)
	}
}
