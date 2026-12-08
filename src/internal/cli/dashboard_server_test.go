package cli

import (
	"net/http"
	"testing"
	"time"
)

// The 2026-12-07 audit (F-020): the dashboard server set only
// ReadHeaderTimeout, so a client could send a request body slowly, or keep an
// idle connection open, without limit. It sets ReadTimeout and IdleTimeout
// too, and no WriteTimeout, which would cut the event streams (the dashboard
// package's TestEventStreamOutlivesTheReadTimeout covers ReadTimeout there).
func TestDashboardServerTimeouts(t *testing.T) {
	s := dashboardServer(http.NotFoundHandler())
	if s.ReadHeaderTimeout <= 0 || s.ReadHeaderTimeout > 10*time.Second {
		t.Errorf("ReadHeaderTimeout = %v", s.ReadHeaderTimeout)
	}
	if s.ReadTimeout <= 0 || s.ReadTimeout > time.Minute {
		t.Errorf("ReadTimeout = %v, want a bound of at most a minute", s.ReadTimeout)
	}
	if s.IdleTimeout <= 0 || s.IdleTimeout > 5*time.Minute {
		t.Errorf("IdleTimeout = %v, want a bound of at most five minutes", s.IdleTimeout)
	}
	if s.WriteTimeout != 0 {
		t.Errorf("WriteTimeout = %v: it would cut the event streams", s.WriteTimeout)
	}
}
