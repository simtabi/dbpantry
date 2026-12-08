package dashboard

import (
	"bytes"
	"net/http/httptest"
	"strings"
	"testing"
)

// F-023: a log line with no newline must not grow the buffer without end.
// A service that writes megabytes without a newline used to keep all of it
// in memory until the stream ended; now an over-long line is sent in parts.
func TestSSELinesBoundsAPartialLine(t *testing.T) {
	rec := httptest.NewRecorder()
	s := &sseLines{w: rec, fl: rec}
	chunk := bytes.Repeat([]byte("x"), 4096)
	for i := 0; i < 256; i++ { // 1 MiB, no newline
		if _, err := s.Write(chunk); err != nil {
			t.Fatal(err)
		}
	}
	if len(s.buf) > 64*1024 {
		t.Fatalf("the partial line holds %d bytes, want at most 64 KiB", len(s.buf))
	}
	if s.n == 0 {
		t.Fatal("no event was sent for 1 MiB without a newline")
	}
	// Ordinary lines are still one event each, split across writes.
	rec = httptest.NewRecorder()
	s = &sseLines{w: rec, fl: rec}
	for _, p := range []string{"al", "pha\nbe", "ta\n", "gamma"} {
		_, _ = s.Write([]byte(p))
	}
	s.flush()
	got := rec.Body.String()
	for _, want := range []string{`data: "alpha"`, `data: "beta"`, `data: "gamma"`} {
		if !strings.Contains(got, want) {
			t.Errorf("stream lacks %s:\n%s", want, got)
		}
	}
	if s.n != 3 {
		t.Errorf("sent %d events, want 3", s.n)
	}
}
