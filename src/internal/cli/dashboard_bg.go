package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// The dashboard `up` leaves running in the background, so it is ready
// whenever the stack is (owner, 2026-12-08: "the demo/ui dashboard should be
// ready when the tools/container starts", served by this binary). `down`
// stops it; `start` keeps serving it in the foreground instead.
//
// Its state is in the instance home's run/ directory: the pid, the log the
// process writes, and the URL it serves (with the one-time sign-in token,
// so the file is 0600), which the process writes once it is listening.
type bgDashboard struct {
	dir, pid, log, url string
}

func bgDashboardFor(home string) bgDashboard {
	dir := filepath.Join(home, "run")
	return bgDashboard{
		dir: dir,
		pid: filepath.Join(dir, "dashboard.pid"),
		log: filepath.Join(dir, "dashboard.log"),
		url: filepath.Join(dir, "dashboard.url"),
	}
}

// bgDashboardReady is how long `up` waits for the dashboard to write its URL.
var bgDashboardReady = 20 * time.Second

// spawnDashboard starts `dbpantry dashboard` detached from this process and
// returns its pid. A variable so the tests never start a real process.
var spawnDashboard = spawnDashboardProcess

// dashboardWanted says whether `up` should leave the dashboard running:
// not with --no-dashboard, MDB_DASHBOARD=off (the environment or .env), on
// CI (CI=true, where nothing would ever stop it), or on a dry run.
func (a *app) dashboardWanted(root string, noDashboard bool) bool {
	if noDashboard || a.dryRun {
		return false
	}
	env := envMap(a.environ())
	if strings.EqualFold(env["CI"], "true") {
		return false
	}
	v := env["MDB_DASHBOARD"]
	if v == "" {
		if s, err := a.settings(root); err == nil {
			v = s.Effective("MDB_DASHBOARD")
		}
	}
	switch strings.ToLower(strings.TrimSpace(v)) {
	case "off", "false", "0", "no":
		return false
	}
	return true
}

func envMap(environ []string) map[string]string {
	m := make(map[string]string, len(environ))
	for _, kv := range environ {
		if k, v, ok := strings.Cut(kv, "="); ok {
			m[k] = v
		}
	}
	return m
}

// running returns the background dashboard's pid and URL when it is
// alive: its pid is a live process and its address answers. A pid alone
// could be another process that reused it after a reboot.
func (b bgDashboard) running() (int, string, bool) {
	raw, err := os.ReadFile(b.pid)
	if err != nil {
		return 0, "", false
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil || pid <= 0 || !processAlive(pid) {
		return 0, "", false
	}
	u, err := os.ReadFile(b.url)
	if err != nil {
		return 0, "", false
	}
	link := strings.TrimSpace(string(u))
	if !answers(link) {
		return 0, "", false
	}
	return pid, link, true
}

// answers dials the URL's address: a TCP connect, no request, so a
// one-time sign-in token is never spent by the probe.
func answers(link string) bool {
	u, err := url.Parse(link)
	if err != nil || u.Host == "" {
		return false
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	conn, err := (&net.Dialer{}).DialContext(ctx, "tcp", u.Host)
	if err != nil {
		return false
	}
	_ = conn.Close()
	return true
}

// leaveDashboard runs ensureDashboard after a successful up, when wanted.
func (a *app) leaveDashboard(noDashboard bool) {
	root, err := a.root()
	if err != nil || !a.dashboardWanted(root, noDashboard) {
		return
	}
	a.ensureDashboard(root)
}

// ensureDashboard leaves the dashboard running and says where. A dashboard
// that does not come up is a warning: the stack is up either way.
func (a *app) ensureDashboard(root string) {
	home := a.home(root)
	b := bgDashboardFor(home)
	st := a.style()
	if pid, link, ok := b.running(); ok {
		_, _ = fmt.Fprintf(a.stdout, "\n %s %s  %s\n %s\n", st.Green("●"), st.Bold("dashboard"), st.Cyan(visibleURL(link)),
			st.Dim(fmt.Sprintf("already running (pid %d) · sign-in link in %s · dbpantry down stops it", pid, b.url)))
		return
	}
	if err := os.MkdirAll(b.dir, 0o700); err != nil {
		a.warnDashboard(b, err)
		return
	}
	_ = os.Remove(b.url)
	pid, err := spawnDashboard(a, root, home, b)
	if err != nil {
		a.warnDashboard(b, err)
		return
	}
	if err := os.WriteFile(b.pid, []byte(strconv.Itoa(pid)+"\n"), 0o600); err != nil {
		a.warnDashboard(b, err)
		return
	}
	deadline := time.Now().Add(bgDashboardReady)
	for time.Now().Before(deadline) {
		if raw, err := os.ReadFile(b.url); err == nil && len(strings.TrimSpace(string(raw))) > 0 {
			link := strings.TrimSpace(string(raw))
			_, _ = fmt.Fprintf(a.stdout, "\n %s %s  %s\n %s\n", st.Green("●"), st.Bold("dashboard"), st.Cyan(link),
				st.Dim(fmt.Sprintf("running in the background (pid %d) · log %s · dbpantry down stops it", pid, b.log)))
			return
		}
		if !processAlive(pid) {
			a.warnDashboard(b, errors.New("it exited"))
			return
		}
		time.Sleep(200 * time.Millisecond)
	}
	a.warnDashboard(b, fmt.Errorf("no URL after %s", bgDashboardReady))
}

// visibleURL drops the one-time token from a link the dashboard has already
// shown once: it starts one session, and a second browser needs a new link.
func visibleURL(link string) string {
	if u, err := url.Parse(link); err == nil {
		u.RawQuery = ""
		return u.String()
	}
	return link
}

func (a *app) warnDashboard(b bgDashboard, err error) {
	_, _ = fmt.Fprintf(a.stderr, "dbpantry: the stack is up, but the dashboard did not start (%v); see %s, or run dbpantry dashboard\n", err, b.log)
}

// stopDashboard ends the background dashboard. Not when this process is
// it: a dashboard job runs `down` inside the dashboard, which would end the
// page that asked.
func (a *app) stopDashboard(root string) {
	b := bgDashboardFor(a.home(root))
	pid, _, ok := b.running()
	if !ok || pid == os.Getpid() {
		return
	}
	if err := terminateProcess(pid); err != nil {
		_, _ = fmt.Fprintf(a.stderr, "dbpantry: could not stop the dashboard (pid %d): %v\n", pid, err)
		return
	}
	for i := 0; i < 50 && processAlive(pid); i++ {
		time.Sleep(100 * time.Millisecond)
	}
	_ = os.Remove(b.pid)
	_ = os.Remove(b.url)
	_, _ = fmt.Fprintf(a.stdout, "stopped the dashboard (pid %d)\n", pid)
}

// writeURLFile records the URL a dashboard serves, once it is listening.
func writeURLFile(path, link string) error {
	if path == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(link+"\n"), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
