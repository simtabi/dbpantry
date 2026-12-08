package hooks

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestSignRoundTrip(t *testing.T) {
	body := []byte(`{"type":"job.succeeded"}`)
	ts := "1700000000"
	sig := Sign("dbphook_test", ts, body)
	if !Verify("dbphook_test", ts, "sha256="+sig, body, time.Unix(1700000000, 0)) {
		t.Fatal("valid signature rejected")
	}
	if Verify("wrong", ts, sig, body, time.Unix(1700000000, 0)) {
		t.Fatal("wrong secret accepted")
	}
}

func TestHTTPSOnlyExceptLoopback(t *testing.T) {
	if err := validateURL("http://example.com/hook"); err == nil {
		t.Fatal("plain http to the internet must be refused")
	}
	if err := validateURL("http://127.0.0.1:9/hook"); err != nil {
		t.Fatal(err)
	}
	if err := validateURL("https://hooks.example.com/x"); err != nil {
		t.Fatal(err)
	}
}

func TestDeliverSignedWebhook(t *testing.T) {
	type delivery struct {
		sig, ts, event string
		body           []byte
	}
	got := make(chan delivery, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		got <- delivery{
			sig:   r.Header.Get("X-Dbpantry-Signature"),
			ts:    r.Header.Get("X-Dbpantry-Timestamp"),
			event: r.Header.Get("X-Dbpantry-Event"),
			body:  body,
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()

	path := filepath.Join(t.TempDir(), "hooks.json")
	b, err := New(path, 50)
	if err != nil {
		t.Fatal(err)
	}
	ep, err := b.CreateEndpoint(srv.URL, []string{JobSucceeded})
	if err != nil {
		t.Fatal(err)
	}
	if ep.Secret == "" {
		t.Fatal("create must show the secret once")
	}
	b.Emit(context.Background(), Event{Type: JobSucceeded, Payload: map[string]any{"action": "verify"}})
	var d delivery
	select {
	case d = <-got:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for webhook delivery")
	}
	if d.event != JobSucceeded {
		t.Fatalf("event header = %q", d.event)
	}
	if !Verify(ep.Secret, d.ts, d.sig, d.body, time.Now()) {
		t.Fatalf("delivery signature invalid: %s body=%s", d.sig, d.body)
	}
	var decoded Event
	if err := json.Unmarshal(d.body, &decoded); err != nil || decoded.Type != JobSucceeded {
		t.Fatalf("body = %s err=%v", d.body, err)
	}
	deadline := time.Now().Add(2 * time.Second)
	var listed []Endpoint
	for time.Now().Before(deadline) {
		listed = b.ListEndpoints()
		if len(listed) == 1 && listed[0].Secret == "" && listed[0].LastStatus == 204 {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("list = %+v", listed)
}

func TestWatchReceivesEmit(t *testing.T) {
	b, err := New("", 10)
	if err != nil {
		t.Fatal(err)
	}
	cancel := make(chan struct{})
	ch := b.Watch(cancel)
	b.Emit(context.Background(), Event{Type: AlertRaised, Severity: "error", Payload: map[string]any{"msg": "x"}})
	select {
	case e := <-ch:
		if e.Type != AlertRaised {
			t.Fatalf("%+v", e)
		}
	case <-time.After(time.Second):
		t.Fatal("watch timed out")
	}
	close(cancel)
}

// The 2026-12-07 audit (P7): a webhook URL is checked when it is saved, but the
// client followed redirects and dialled whatever the name resolved to, so an
// admin-set https URL could reach cloud metadata (169.254.169.254) or a private
// service. Delivery now refuses redirects and refuses those addresses at dial
// time, after resolution. Loopback stays allowed: http to loopback is a feature.
func TestDialRefusesInternalAddresses(t *testing.T) {
	for _, tc := range []struct {
		ip    string
		allow bool
	}{
		{"169.254.169.254", false}, // cloud metadata
		{"fe80::1", false},
		{"10.1.2.3", false},
		{"172.16.0.1", false},
		{"192.168.1.10", false},
		{"fd00::1", false},
		{"0.0.0.0", false},
		{"::", false},
		{"224.0.0.1", false},
		{"100.100.100.200", false}, // shared address space (RFC 6598): Alibaba Cloud metadata
		{"100.64.0.1", false},
		{"100.127.255.254", false},
		{"192.0.0.1", false},  // IETF protocol assignments (RFC 6890)
		{"198.18.0.1", false}, // benchmarking (RFC 2544)
		{"198.19.255.254", false},
		{"100.63.255.255", true}, // just below 100.64.0.0/10: public
		{"100.128.0.0", true},    // just above it
		{"127.0.0.1", true},
		{"::1", true},
		{"93.184.215.14", true},
		{"2606:4700::1111", true},
	} {
		err := dialAllowed(net.ParseIP(tc.ip))
		if tc.allow && err != nil {
			t.Errorf("%s: refused, want allowed: %v", tc.ip, err)
		}
		if !tc.allow && err == nil {
			t.Errorf("%s: allowed, want refused", tc.ip)
		}
	}
}

func TestDeliveryRefusesPrivateAddress(t *testing.T) {
	b, err := New(filepath.Join(t.TempDir(), "hooks.json"), 50)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := b.CreateEndpoint("https://10.255.255.1:9/hook", []string{JobSucceeded}); err != nil {
		t.Fatal(err)
	}
	b.Emit(context.Background(), Event{Type: JobSucceeded})
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if l := b.ListEndpoints(); len(l) == 1 && strings.Contains(l[0].LastError, "not allowed") {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("delivery to a private address was not refused at dial time: %+v", b.ListEndpoints())
}

func TestDeliveryDoesNotFollowRedirects(t *testing.T) {
	hit := make(chan struct{}, 1)
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		hit <- struct{}{}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer target.Close()
	redirect := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, target.URL, http.StatusTemporaryRedirect)
	}))
	defer redirect.Close()

	b, err := New(filepath.Join(t.TempDir(), "hooks.json"), 50)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := b.CreateEndpoint(redirect.URL, []string{JobSucceeded}); err != nil {
		t.Fatal(err)
	}
	b.Emit(context.Background(), Event{Type: JobSucceeded})
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-hit:
			t.Fatal("the delivery followed a redirect")
		default:
		}
		if l := b.ListEndpoints(); len(l) == 1 && l[0].LastStatus == http.StatusTemporaryRedirect {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("a redirect was not recorded as the delivery's status: %+v", b.ListEndpoints())
}

// The 2026-12-07 audit (F-021): when webhooks.json could not be read, the
// dashboard fell back to a bus with no file, so a webhook created afterwards
// was answered 201, delivered until the restart, and then gone. New now
// returns a bus that keeps the error and refuses changes with ErrNotSaved,
// leaving the unreadable file as it is.
func TestUnreadableStoreRefusesChanges(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hooks.json")
	if err := os.WriteFile(path, []byte("{not json"), 0o600); err != nil {
		t.Fatal(err)
	}
	b, err := New(path, 50)
	if err == nil {
		t.Fatal("New read a corrupt store without an error")
	}
	if b == nil {
		t.Fatal("New returned no bus for a corrupt store; events and the stream still need one")
	}
	if _, err := b.CreateEndpoint("https://hooks.example.com/x", []string{JobSucceeded}); !errors.Is(err, ErrNotSaved) {
		t.Fatalf("create on an unreadable store = %v, want ErrNotSaved", err)
	}
	if l := b.ListEndpoints(); len(l) != 0 {
		t.Fatalf("a refused create is still listed: %+v", l)
	}
	if got, _ := os.ReadFile(path); string(got) != "{not json" { // #nosec G304 -- the test's own temp file
		t.Fatalf("the unreadable store was overwritten: %q", got)
	}
}

// F-036: a change the store refuses to save is not made. Delete and enable
// used to change the bus first, so a failed save left the running dashboard
// disagreeing with the file it reloads at the next start.
func TestFailedSaveLeavesEndpointsUnchanged(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "store")
	b, err := New(filepath.Join(dir, "hooks.json"), 50)
	if err != nil {
		t.Fatal(err)
	}
	ep, err := b.CreateEndpoint("https://hooks.example.com/x", []string{JobSucceeded})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(dir, 0o500); err != nil { // #nosec G302 -- read-only on purpose, so the save fails
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(dir, 0o700) }) // #nosec G302 -- restore for TempDir's cleanup
	if probe := filepath.Join(dir, "probe"); os.WriteFile(probe, nil, 0o600) == nil {
		t.Skip("the directory is still writable (running as root?), so no save can fail")
	}
	if err := b.DeleteEndpoint(ep.ID); err == nil {
		t.Fatal("delete reported success though the store could not be saved")
	}
	if l := b.ListEndpoints(); len(l) != 1 || l[0].ID != ep.ID {
		t.Fatalf("a delete that was not saved still removed the endpoint: %+v", l)
	}
	if _, err := b.SetEnabled(ep.ID, false); err == nil {
		t.Fatal("disabling reported success though the store could not be saved")
	}
	if l := b.ListEndpoints(); len(l) != 1 || !l[0].Enabled {
		t.Fatalf("a disable that was not saved still took effect: %+v", l)
	}
	_, err = b.CreateEndpoint("https://hooks.example.com/y", nil)
	if err == nil || errors.Is(err, ErrInvalidURL) {
		t.Fatalf("create on an unwritable store = %v, want a storage error that is not ErrInvalidURL", err)
	}
	if _, err := b.CreateEndpoint("http://hooks.example.com/y", nil); !errors.Is(err, ErrInvalidURL) {
		t.Fatalf("create with a plain-http URL = %v, want ErrInvalidURL", err)
	}
}

// F-019: a delivery's outcome survives a restart. mark saved the store, but
// the file had no fields for it, so the status reset to nothing on reload.
func TestDeliveryStatusSurvivesRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "hooks.json")
	b, err := New(path, 50)
	if err != nil {
		t.Fatal(err)
	}
	ep, err := b.CreateEndpoint("https://hooks.example.com/x", nil)
	if err != nil {
		t.Fatal(err)
	}
	b.mark(ep.ID, http.StatusBadGateway, "HTTP 502 Bad Gateway")
	again, err := New(path, 50)
	if err != nil {
		t.Fatal(err)
	}
	l := again.ListEndpoints()
	if len(l) != 1 || l[0].LastStatus != http.StatusBadGateway || l[0].LastError != "HTTP 502 Bad Gateway" || l[0].LastAt.IsZero() {
		t.Fatalf("after a restart the endpoint is %+v, want last_status 502, its error and a time", l)
	}
}
