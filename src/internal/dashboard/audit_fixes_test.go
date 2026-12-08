package dashboard

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/simtabi/dbpantry/src/internal/hooks"
	"github.com/simtabi/dbpantry/src/internal/jobs"
)

// The tests in this file each pin a finding of the 2026-11-24 codebase
// audit (.claude/design/dbpantry/audits/2026-11-24-codebase-audit.md).

// S7: the page a sign-in returns to is a path on this site. "/\evil.com" is
// read by browsers as "//evil.com", another site.
func TestSignInNeverRedirectsOffSite(t *testing.T) {
	m := newMgmt(t, AuthPassword, Defaults, false)
	for _, next := range []string{`/\evil.com`, `/\/evil.com`, "//evil.com", "https://evil.com", `/%5Cevil.com`} {
		r := m.do(call{method: http.MethodPost, path: "/login?next=" + url.QueryEscape(next), body: url.Values{"password": {testPassword}}.Encode(),
			header: map[string]string{"Content-Type": "application/x-www-form-urlencoded", "Sec-Fetch-Site": "same-origin"}})
		if loc := r.Header().Get("Location"); r.Code != http.StatusSeeOther || loc != "/" {
			t.Errorf("next=%q signed in to %d %q, want 303 to /", next, r.Code, loc)
		}
	}
}

// S9: a session is made for each cookieless GET in mode none, so a local
// poller would grow the session table without bound. It is capped, and
// expired sessions are dropped.
func TestSessionsAreBounded(t *testing.T) {
	m := newMgmt(t, AuthNone, Defaults, false)
	for range maxSessions + 200 {
		m.do(call{method: http.MethodGet, path: "/api/v1/actions"})
	}
	m.auth.mu.Lock()
	n := len(m.auth.session)
	m.auth.mu.Unlock()
	if n > maxSessions {
		t.Errorf("%d sessions after %d cookieless GETs, want at most %d", n, maxSessions+200, maxSessions)
	}
	// The newest still works.
	c, _ := m.session(t)
	if r := m.do(call{method: http.MethodGet, path: "/api/v1/actions", cookie: c}); r.Code != http.StatusOK {
		t.Errorf("the newest session = %d", r.Code)
	}
}

// S12: the Operations page lists API tokens to an admin only, as
// /api/v1/tokens does.
func TestOperationsListsTokensToAdminsOnly(t *testing.T) {
	m := newMgmt(t, AuthToken, Settings{Auth: AuthToken, Listen: "127.0.0.1:0", Confirm: ConfirmAll, SessionHours: 1}, false)
	read, _, err := m.tokens.Create("reader", ScopeRead, time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	admin, _, err := m.tokens.Create("adminbot", ScopeAdmin, time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	get := func(tok string) string {
		return m.do(call{method: http.MethodGet, path: "/operations", header: map[string]string{"Authorization": "Bearer " + tok}}).Body.String()
	}
	if b := get(read); strings.Contains(b, "adminbot") {
		t.Error("a read token sees the API tokens on /operations")
	}
	if b := get(admin); !strings.Contains(b, "adminbot") {
		t.Error("an admin does not see the API tokens on /operations")
	}
}

// S6: when the runtime does not answer, a service is unavailable, never
// "no such service".
func TestAnOutageIsNotANotFound(t *testing.T) {
	m := newMgmt(t, AuthNone, Defaults, false)
	down := func(ctx context.Context) (Snapshot, error) {
		s, err := fixture(ctx)
		s.Services, s.ServicesErr = nil, "the container runtime did not answer"
		return s, err
	}
	logs := func(context.Context, string, string, bool, io.Writer) error { return nil }
	h, err := Handler(Sources{Snapshot: down, Project: showFixture, Logs: logs}, Options{Auth: m.auth, Runner: m.runner, Settings: Defaults, Audit: m.audit})
	if err != nil {
		t.Fatal(err)
	}
	m.h = h
	c, csrf := m.session(t)
	if r := m.do(call{method: http.MethodGet, path: "/services/pg/logs", cookie: c}); r.Code != http.StatusServiceUnavailable {
		t.Errorf("the logs page during an outage = %d, want 503", r.Code)
	}
	if r := m.do(call{method: http.MethodGet, path: "/api/v1/services/pg/logs", cookie: c}); r.Code != http.StatusServiceUnavailable {
		t.Errorf("the log stream during an outage = %d, want 503", r.Code)
	}
	if r := m.post(c, csrf, `{"action":"service.restart","params":{"service":"pg"}}`); r.Code != http.StatusServiceUnavailable {
		t.Errorf("a service action during an outage = %d, want 503: %s", r.Code, r.Body)
	}
}

// S10: a value is never read as a flag. config set MDB_X -1 failed with an
// unknown shorthand, and a value of --help did nothing and succeeded.
func TestValuesAreNeverFlags(t *testing.T) {
	m := newMgmt(t, AuthNone, Defaults, false)
	c, csrf := m.session(t)
	r := m.post(c, csrf, `{"action":"config.set","params":{"key":"MDB_PROFILES","value":"--help"}}`)
	if r.Code != http.StatusAccepted {
		t.Fatalf("config.set = %d %s", r.Code, r.Body)
	}
	var j jobs.Job
	_ = json.Unmarshal(r.Body.Bytes(), &j)
	wait(t, m.runner, j.ID)
	m.mu.Lock()
	got := strings.Join(m.ran[len(m.ran)-1], " ")
	m.mu.Unlock()
	if got != "config set -- MDB_PROFILES --help" {
		t.Errorf("config.set ran %q, want the value after --", got)
	}
}

// G3: creating and deleting a webhook is audited, as an API token is. The
// URL is recorded by host only: a webhook URL's path is often the secret
// (an incoming-webhook URL is its own credential).
func TestWebhookChangesAreAudited(t *testing.T) {
	m := newMgmt(t, AuthToken, Settings{Auth: AuthToken, Listen: "127.0.0.1:0", Confirm: ConfirmAll, SessionHours: 1}, false)
	bus, err := hooks.New("", 50)
	if err != nil {
		t.Fatal(err)
	}
	h, err := Handler(Sources{Snapshot: fixture, Project: showFixture}, Options{Auth: m.auth, Runner: m.runner, Settings: Settings{Auth: AuthToken, Listen: "127.0.0.1:0", Confirm: ConfirmAll, SessionHours: 1}, Audit: m.audit, Hooks: bus})
	if err != nil {
		t.Fatal(err)
	}
	m.h = h
	admin, _, err := m.tokens.Create("hookadmin", ScopeAdmin, time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	hdr := map[string]string{"Authorization": "Bearer " + admin}
	secretPath := "/services/T000/B000/" + testPassword
	r := m.do(call{method: http.MethodPost, path: "/api/v1/hooks", body: `{"url":"https://hooks.example.com` + secretPath + `","events":[]}`, header: hdr})
	if r.Code != http.StatusCreated {
		t.Fatalf("create = %d %s", r.Code, r.Body)
	}
	var ep hooks.Endpoint
	_ = json.Unmarshal(r.Body.Bytes(), &ep)
	if r := m.do(call{method: http.MethodDelete, path: "/api/v1/hooks/" + ep.ID, header: hdr}); r.Code != http.StatusNoContent {
		t.Fatalf("delete = %d %s", r.Code, r.Body)
	}
	entries, err := jobs.ReadAudit(m.audit, 0)
	if err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for _, e := range entries {
		seen[e.Action] = true
		line := strings.Join(e.Args, " ")
		if strings.HasPrefix(e.Action, "hook.") && (!strings.Contains(line, ep.ID) || !strings.Contains(line, "hooks.example.com") || strings.Contains(line, testPassword)) {
			t.Errorf("%s audited as %q: want the id and the host, never the path", e.Action, line)
		}
	}
	if !seen["hook.create"] || !seen["hook.delete"] {
		t.Errorf("audit holds %v, want hook.create and hook.delete", seen)
	}
}

// G7: the routes no test touched. Logout ends the session; choices lists the
// stack's engines; the event list records a job; webhooks are an admin's.
func TestTheUntestedRoutes(t *testing.T) {
	m := newMgmt(t, AuthNone, Defaults, false)
	bus, err := hooks.New("", 50)
	if err != nil {
		t.Fatal(err)
	}
	h, err := Handler(Sources{Snapshot: fixture, Project: showFixture}, Options{Auth: m.auth, Runner: m.runner, Settings: Defaults, Audit: m.audit, Hooks: bus})
	if err != nil {
		t.Fatal(err)
	}
	m.h = h
	c, csrf := m.session(t)
	var choices Choices
	if err := json.Unmarshal(m.do(call{method: http.MethodGet, path: "/api/v1/choices", cookie: c}).Body.Bytes(), &choices); err != nil || len(choices.Engines) == 0 {
		t.Errorf("choices = %+v, %v; want the stack's engines", choices, err)
	}
	var j jobs.Job
	_ = json.Unmarshal(m.post(c, csrf, `{"action":"config.validate"}`).Body.Bytes(), &j)
	wait(t, m.runner, j.ID)
	var events []hooks.Event
	_ = json.Unmarshal(m.do(call{method: http.MethodGet, path: "/api/v1/events?limit=10", cookie: c}).Body.Bytes(), &events)
	if len(events) == 0 {
		t.Error("the event list holds nothing after a job")
	}
	// Webhooks are listed to an admin only.
	read, _, err := m.tokens.Create("evreader", ScopeRead, time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if r := m.do(call{method: http.MethodGet, path: "/api/v1/hooks", header: map[string]string{"Authorization": "Bearer " + read}}); r.Code != http.StatusForbidden {
		t.Errorf("a read token listing webhooks = %d, want 403", r.Code)
	}
	if r := m.do(call{method: http.MethodGet, path: "/api/v1/hooks", cookie: c}); r.Code != http.StatusOK {
		t.Errorf("the browser session listing webhooks = %d", r.Code)
	}
	// Logout needs CSRF like any change, then the session is gone.
	if r := m.do(call{method: http.MethodPost, path: "/logout", cookie: c, header: map[string]string{"Sec-Fetch-Site": "same-origin"}}); r.Code != http.StatusForbidden {
		t.Errorf("a logout with no CSRF token = %d, want 403", r.Code)
	}
	if r := m.do(call{method: http.MethodPost, path: "/logout", cookie: c, header: map[string]string{"Sec-Fetch-Site": "same-origin", "X-CSRF-Token": csrf}}); r.Code != http.StatusSeeOther {
		t.Fatalf("logout = %d", r.Code)
	}
	if r := m.post(c, csrf, `{"action":"config.validate"}`); r.Code != http.StatusForbidden && r.Code != http.StatusUnauthorized {
		t.Errorf("the old session after logout = %d, want it refused", r.Code)
	}
}

// The 2026-12-07 audit (F-017): a restart replayed the old job's argv without
// validating it again, so a job naming a service the stack no longer has ran
// anyway; and a restart refused because another job held the lock answered
// 500, where starting the same job answers 409.
func TestRestartValidatesAgainstTheStackAsItIsNow(t *testing.T) {
	m := newMgmt(t, AuthToken, Settings{Auth: AuthToken, Listen: "127.0.0.1:0", Confirm: ConfirmAll, SessionHours: 1}, false)
	plain, _, err := m.tokens.Create("op", ScopeOperate, time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	hdr := map[string]string{"Authorization": "Bearer " + plain}
	r := m.do(call{method: http.MethodPost, path: "/api/v1/jobs", body: `{"action":"service.restart","params":{"service":"caddy"}}`, header: hdr})
	if r.Code != http.StatusAccepted {
		t.Fatalf("start = %d %s", r.Code, r.Body)
	}
	var j jobs.Job
	_ = json.Unmarshal(r.Body.Bytes(), &j)
	wait(t, m.runner, j.ID)

	// The same runner, behind a handler whose stack no longer has caddy.
	h, err := Handler(Sources{Snapshot: fixture, Project: showFixture}, Options{
		Auth: m.auth, Runner: m.runner, Settings: Settings{Auth: AuthToken, Listen: "127.0.0.1:0", Confirm: ConfirmAll, SessionHours: 1},
		Audit: m.audit, BackupDir: "/srv/backups", Env: func(string) string { return "" },
		Choices: func(context.Context) (Choices, error) { return Choices{Services: []string{"pg"}}, nil },
	})
	if err != nil {
		t.Fatal(err)
	}
	ran := func() int { m.mu.Lock(); defer m.mu.Unlock(); return len(m.ran) }
	before := ran()
	req := httptest.NewRequestWithContext(context.Background(), http.MethodPost, "/api/v1/jobs/"+j.ID+"/control", strings.NewReader(`{"op":"restart"}`))
	req.Header.Set("Authorization", "Bearer "+plain)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnprocessableEntity {
		t.Errorf("restarting a job whose service is gone = %d, want 422: %s", rec.Code, rec.Body)
	}
	time.Sleep(20 * time.Millisecond)
	if got := ran(); got != before {
		t.Errorf("a refused restart ran %d command(s)", got-before)
	}
}

func TestRestartWhileBusyIsAConflict(t *testing.T) {
	m := newMgmt(t, AuthToken, Settings{Auth: AuthToken, Listen: "127.0.0.1:0", Confirm: ConfirmAll, SessionHours: 1}, true)
	plain, _, err := m.tokens.Create("op", ScopeOperate, time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	hdr := map[string]string{"Authorization": "Bearer " + plain}
	start := func(body string) jobs.Job {
		t.Helper()
		r := m.do(call{method: http.MethodPost, path: "/api/v1/jobs", body: body, header: hdr})
		if r.Code != http.StatusAccepted {
			t.Fatalf("start %s = %d %s", body, r.Code, r.Body)
		}
		var j jobs.Job
		_ = json.Unmarshal(r.Body.Bytes(), &j)
		return j
	}
	first := start(`{"action":"service.restart","params":{"service":"pg"}}`)
	if _, err := m.runner.Abort(first.ID); err != nil {
		t.Fatal(err)
	}
	wait(t, m.runner, first.ID)
	start(`{"action":"images.build","params":{"engine":"pg"}}`) // holds the lock
	r := m.do(call{method: http.MethodPost, path: "/api/v1/jobs/" + first.ID + "/control", body: `{"op":"restart"}`, header: hdr})
	if r.Code != http.StatusConflict {
		t.Errorf("restarting while another job runs = %d, want 409: %s", r.Code, r.Body)
	}
}

// The 2026-12-07 audit (F-020): the dashboard server set only
// ReadHeaderTimeout, so a client could hold a connection open sending a body
// slowly, or idle on a kept-alive connection, without limit. The server now
// sets ReadTimeout and IdleTimeout; a ReadTimeout must not cut an event
// stream, which outlives it, so the streams clear their read deadline.
func TestEventStreamOutlivesTheReadTimeout(t *testing.T) {
	m := newMgmt(t, AuthToken, Settings{Auth: AuthToken, Listen: "127.0.0.1:0", Confirm: ConfirmAll, SessionHours: 1}, true)
	plain, _, err := m.tokens.Create("op", ScopeOperate, time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	hdr := map[string]string{"Authorization": "Bearer " + plain}
	r := m.do(call{method: http.MethodPost, path: "/api/v1/jobs", body: `{"action":"images.build","params":{"engine":"pg"}}`, header: hdr})
	if r.Code != http.StatusAccepted {
		t.Fatalf("start = %d %s", r.Code, r.Body)
	}
	var j jobs.Job
	_ = json.Unmarshal(r.Body.Bytes(), &j)

	srv := httptest.NewUnstartedServer(m.h)
	srv.Config.ReadTimeout = 150 * time.Millisecond
	srv.Start()
	defer srv.Close()
	req, _ := http.NewRequestWithContext(context.Background(), http.MethodGet, srv.URL+"/api/v1/jobs/"+j.ID+"/events", nil)
	req.Header.Set("Authorization", "Bearer "+plain)
	res, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = res.Body.Close() }()
	if res.StatusCode != http.StatusOK {
		t.Fatalf("events = %d", res.StatusCode)
	}
	time.Sleep(400 * time.Millisecond) // well past the read timeout
	close(m.release)
	body, _ := io.ReadAll(res.Body)
	if !strings.Contains(string(body), "event: end") {
		t.Errorf("the stream ended before the job did, after the read timeout: %q", body)
	}
}

// F-036: a store that cannot be written is the server's problem, not the
// request's, so create answers 500 rather than 422, and a delete that was
// not saved leaves the webhook listed.
func TestWebhookStorageErrorsAreNotTheCallersFault(t *testing.T) {
	m := newMgmt(t, AuthToken, Settings{Auth: AuthToken, Listen: "127.0.0.1:0", Confirm: ConfirmAll, SessionHours: 1}, false)
	dir := filepath.Join(t.TempDir(), "store")
	bus, err := hooks.New(filepath.Join(dir, "hooks.json"), 50)
	if err != nil {
		t.Fatal(err)
	}
	h, err := Handler(Sources{Snapshot: fixture, Project: showFixture}, Options{Auth: m.auth, Runner: m.runner, Settings: Settings{Auth: AuthToken, Listen: "127.0.0.1:0", Confirm: ConfirmAll, SessionHours: 1}, Audit: m.audit, Hooks: bus})
	if err != nil {
		t.Fatal(err)
	}
	m.h = h
	admin, _, err := m.tokens.Create("hookadmin", ScopeAdmin, time.Hour, time.Now())
	if err != nil {
		t.Fatal(err)
	}
	hdr := map[string]string{"Authorization": "Bearer " + admin}
	r := m.do(call{method: http.MethodPost, path: "/api/v1/hooks", body: `{"url":"https://hooks.example.com/a","events":[]}`, header: hdr})
	if r.Code != http.StatusCreated {
		t.Fatalf("create = %d %s", r.Code, r.Body)
	}
	var ep hooks.Endpoint
	_ = json.Unmarshal(r.Body.Bytes(), &ep)
	if err := os.Chmod(dir, 0o500); err != nil { // #nosec G302 -- read-only on purpose, so the save fails
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0o700) }) // #nosec G302 -- restore for TempDir's cleanup
	if os.WriteFile(filepath.Join(dir, "probe"), nil, 0o600) == nil {
		t.Skip("the directory is still writable (running as root?), so no save can fail")
	}
	if r := m.do(call{method: http.MethodPost, path: "/api/v1/hooks", body: `{"url":"https://hooks.example.com/b","events":[]}`, header: hdr}); r.Code != http.StatusInternalServerError {
		t.Errorf("create on an unwritable store = %d, want 500: %s", r.Code, r.Body)
	}
	if r := m.do(call{method: http.MethodPost, path: "/api/v1/hooks", body: `{"url":"http://hooks.example.com/b","events":[]}`, header: hdr}); r.Code != http.StatusUnprocessableEntity {
		t.Errorf("create with a plain-http URL = %d, want 422", r.Code)
	}
	if r := m.do(call{method: http.MethodDelete, path: "/api/v1/hooks/" + ep.ID, header: hdr}); r.Code != http.StatusInternalServerError {
		t.Errorf("delete on an unwritable store = %d, want 500", r.Code)
	}
	if l := bus.ListEndpoints(); len(l) != 1 {
		t.Errorf("a delete that was not saved still removed the webhook: %+v", l)
	}
}
