package cli

import (
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// No test may start a real dashboard: `up` runs in many of them.
func TestMain(m *testing.M) {
	spawnDashboard = func(*app, string, string, bgDashboard) (int, error) {
		return 0, errors.New("spawning a dashboard is disabled in the tests")
	}
	os.Exit(m.Run())
}

// listening returns a URL on a live loopback listener, closed with the test.
func listening(t *testing.T) string {
	t.Helper()
	ln, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			_ = c.Close()
		}
	}()
	return "http://" + ln.Addr().String() + "/?token=t0k"
}

// fakeSpawn stands in for the process: it writes the URL as the dashboard
// does once listening, and reports the pid given.
func fakeSpawn(t *testing.T, pid int, link string) *int {
	t.Helper()
	calls := 0
	prev := spawnDashboard
	spawnDashboard = func(_ *app, _, _ string, b bgDashboard) (int, error) {
		calls++
		return pid, writeURLFile(b.url, link)
	}
	t.Cleanup(func() { spawnDashboard = prev })
	return &calls
}

// Owner, 2026-12-08: the dashboard is ready whenever the stack is. `up`
// leaves it running in the background and prints where.
func TestUpLeavesTheDashboardRunning(t *testing.T) {
	root, log := stubRoot(t)
	link := listening(t)
	calls := fakeSpawn(t, os.Getpid(), link)
	code, out, errs, _ := runStub(t, root, log, nil, "", "up")
	if code != ExitOK {
		t.Fatalf("exit %d: %s", code, errs)
	}
	if *calls != 1 {
		t.Fatalf("up started the dashboard %d times, want once", *calls)
	}
	if !strings.Contains(out, link) {
		t.Errorf("up does not print the dashboard's sign-in link %s:\n%s", link, out)
	}
	raw, err := os.ReadFile(filepath.Join(root, "run", "dashboard.pid")) // #nosec G304 -- the test's own temp home
	if err != nil || strings.TrimSpace(string(raw)) != strconv.Itoa(os.Getpid()) {
		t.Errorf("the pid is not recorded in run/dashboard.pid: %q %v", raw, err)
	}
	if fi, err := os.Stat(filepath.Join(root, "run", "dashboard.url")); err != nil || fi.Mode().Perm() != 0o600 {
		t.Errorf("run/dashboard.url holds a sign-in token and is not 0600: %v %v", fi, err)
	}

	// A second up finds it running and starts no other.
	code, out, errs, _ = runStub(t, root, log, nil, "", "up")
	if code != ExitOK || *calls != 1 {
		t.Fatalf("a second up started another dashboard (%d) or failed: %d %s", *calls, code, errs)
	}
	if !strings.Contains(out, "already running") || strings.Contains(out, "t0k") {
		t.Errorf("a running dashboard is not reported without its spent token:\n%s", out)
	}
}

func TestUpLeavesNoDashboardWhenToldNotTo(t *testing.T) {
	for _, tc := range []struct {
		name string
		env  []string
		args []string
	}{
		{"--no-dashboard", nil, []string{"up", "--no-dashboard"}},
		{"MDB_DASHBOARD=off", []string{"MDB_DASHBOARD=off"}, []string{"up"}},
		{"CI", []string{"CI=true"}, []string{"up"}},
		{"start serves it itself", nil, []string{"start", "--no-dashboard"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root, log := stubRoot(t)
			calls := fakeSpawn(t, os.Getpid(), listening(t))
			code, _, errs, _ := runStub(t, root, log, tc.env, "", tc.args...)
			if code != ExitOK {
				t.Fatalf("exit %d: %s", code, errs)
			}
			if *calls != 0 {
				t.Errorf("%s still started the dashboard", tc.name)
			}
		})
	}
}

// down stops the background dashboard, but not from inside it: a
// dashboard job runs `down` in the dashboard's own process.
func TestDownStopsTheDashboardButNotItself(t *testing.T) {
	root, log := stubRoot(t)
	b := bgDashboardFor(root)
	if err := writeURLFile(b.url, listening(t)); err != nil {
		t.Fatal(err)
	}

	// From inside: the pid is this process.
	if err := os.WriteFile(b.pid, []byte(strconv.Itoa(os.Getpid())), 0o600); err != nil {
		t.Fatal(err)
	}
	if code, _, errs, _ := runStub(t, root, log, nil, "", "down"); code != ExitOK {
		t.Fatalf("exit %d: %s", code, errs)
	}
	if _, err := os.Stat(b.pid); err != nil {
		t.Fatal("down from inside the dashboard stopped it")
	}

	// From outside: a separate process.
	sleeper := exec.CommandContext(t.Context(), "sleep", "30")
	if err := sleeper.Start(); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { _ = sleeper.Wait(); close(done) }()
	t.Cleanup(func() { _ = sleeper.Process.Kill() })
	if err := os.WriteFile(b.pid, []byte(strconv.Itoa(sleeper.Process.Pid)), 0o600); err != nil {
		t.Fatal(err)
	}
	code, out, errs, _ := runStub(t, root, log, nil, "", "down")
	if code != ExitOK {
		t.Fatalf("exit %d: %s", code, errs)
	}
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("down did not stop the background dashboard")
	}
	if !strings.Contains(out, "stopped the dashboard") {
		t.Errorf("down does not say it stopped the dashboard:\n%s", out)
	}
	if _, err := os.Stat(b.pid); !os.IsNotExist(err) {
		t.Error("run/dashboard.pid is left behind")
	}
}
