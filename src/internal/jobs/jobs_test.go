package jobs

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

type exitErr int

func (e exitErr) Error() string { return fmt.Sprintf("exit status %d", int(e)) }
func (e exitErr) ExitCode() int { return int(e) }

// gated is an Exec that prints its args, then waits for release, then
// returns code (0: success).
func gated(release <-chan struct{}, code int) Exec {
	return func(ctx context.Context, args []string, out io.Writer) error {
		_, _ = fmt.Fprintln(out, "start", strings.Join(args, " "))
		select {
		case <-release:
		case <-ctx.Done():
			return ctx.Err()
		}
		_, _ = fmt.Fprintln(out, "done")
		if code != 0 {
			return exitErr(code)
		}
		return nil
	}
}

// testSecret is a value generated per run, never a literal (testing.md).
func testSecret(t *testing.T) string {
	t.Helper()
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(b)
}

func waitEnd(t *testing.T, r *Runner, id string) Job {
	t.Helper()
	var final Job
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := r.Watch(ctx, id, 0, func(int, string, time.Time) error { return nil }, func(j Job) error { final = j; return nil }); err != nil {
		t.Fatal(err)
	}
	return final
}

// TestOneMutationAtATime is the lock (plan §3.2): a second job while one
// runs is refused, naming the running one, and the next is accepted once it
// ends.
func TestOneMutationAtATime(t *testing.T) {
	release := make(chan struct{})
	audit := filepath.Join(t.TempDir(), "audit", "dashboard.jsonl")
	r := New(gated(release, 0), audit, 10)
	defer r.Close()
	first, err := r.Start("stack.up", "admin", true, []string{"up"}, []string{"up"})
	if err != nil {
		t.Fatal(err)
	}
	_, err = r.Start("stack.down", "admin", true, []string{"down"}, []string{"down"})
	var busy ErrBusy
	if !errors.As(err, &busy) || busy.Job.ID != first.ID {
		t.Fatalf("second Start = %v, want ErrBusy naming %s", err, first.ID)
	}
	if j, ok := r.Running(); !ok || j.ID != first.ID {
		t.Fatalf("Running = %v %v", j.ID, ok)
	}
	// A read is never refused, and does not take the lock.
	read, err := r.Start("ha.status", "admin", false, []string{"ha", "status"}, []string{"ha", "status"})
	if err != nil {
		t.Fatalf("a read while a change runs was refused: %v", err)
	}
	if j, _ := r.Running(); j.ID != first.ID {
		t.Fatalf("the read took the lock from %s", first.ID)
	}
	_ = read
	close(release)
	if j := waitEnd(t, r, first.ID); j.State != Succeeded || len(j.Lines) != 2 {
		t.Fatalf("first job ended %s with %d lines: %v", j.State, len(j.Lines), j.Lines)
	}
	if _, err := r.Start("stack.down", "admin", true, []string{"down"}, []string{"down"}); err != nil {
		t.Fatalf("Start after the first ended: %v", err)
	}
}

// TestWatchSendsEverythingInOrder: a stream opened after lines were written
// gets them first, then the rest, then the end, with the exit code.
func TestWatchSendsEverythingInOrder(t *testing.T) {
	release := make(chan struct{})
	r := New(gated(release, 3), "", 10)
	defer r.Close()
	j, err := r.Start("images.build", "admin", true, []string{"images", "build"}, []string{"images", "build"})
	if err != nil {
		t.Fatal(err)
	}
	// Let the first line land before watching.
	deadline := time.Now().Add(2 * time.Second)
	for {
		got, _ := r.Get(j.ID)
		if len(got.Lines) == 1 || time.Now().After(deadline) {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	go func() { time.Sleep(20 * time.Millisecond); close(release) }()
	var lines []string
	var final Job
	err = r.Watch(context.Background(), j.ID, 0, func(n int, l string, _ time.Time) error {
		if n != len(lines) {
			t.Errorf("line %d arrived as number %d", len(lines), n)
		}
		lines = append(lines, l)
		return nil
	}, func(f Job) error { final = f; return nil })
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(lines, "|") != "start images build|done" {
		t.Errorf("lines = %q", lines)
	}
	if final.State != Failed || final.ExitCode != 3 {
		t.Errorf("final = %s exit %d, want failed exit 3", final.State, final.ExitCode)
	}
	if _, err := r.Get("nope"); !errors.Is(err, ErrNoJob) {
		t.Errorf("Get(nope) = %v", err)
	}
}

// TestAuditRecordsEveryJob: one line per finished job, with its actor,
// action, redacted args, result and duration; read back newest first.
func TestAuditRecordsEveryJob(t *testing.T) {
	audit := filepath.Join(t.TempDir(), "audit", "dashboard.jsonl")
	open := make(chan struct{})
	close(open)
	r := New(gated(open, 0), audit, 10)
	defer r.Close()
	pw := testSecret(t)
	shown := Redact([]string{"restore", "--confirm", "app", fmt.Sprintf("%s=%s", "--password", pw)}, "--confirm", "--password")
	a, err := r.Start("backup.restore", "token:ci", true, []string{"restore"}, shown)
	if err != nil {
		t.Fatal(err)
	}
	waitEnd(t, r, a.ID)
	r2 := New(gated(open, 7), audit, 10)
	defer r2.Close()
	b, err := r2.Start("stack.down", "admin", true, []string{"down"}, []string{"down"})
	if err != nil {
		t.Fatal(err)
	}
	waitEnd(t, r2, b.ID)

	got, err := ReadAudit(audit, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 {
		t.Fatalf("audit has %d entries, want 2", len(got))
	}
	if got[0].ID != b.ID || got[0].Result != Failed || got[0].ExitCode != 7 {
		t.Errorf("newest entry = %+v", got[0])
	}
	if got[1].Actor != "token:ci" || strings.Join(got[1].Args, " ") != "restore --confirm *** --password=***" {
		t.Errorf("older entry = %+v", got[1])
	}
	for _, e := range got {
		if strings.Contains(strings.Join(e.Args, " "), pw) {
			t.Errorf("a secret reached the audit log: %v", e.Args)
		}
	}
}

func TestReadAuditMissingIsEmpty(t *testing.T) {
	got, err := ReadAudit(filepath.Join(t.TempDir(), "none.jsonl"), 0)
	if err != nil || len(got) != 0 {
		t.Fatalf("ReadAudit(missing) = %v, %v", got, err)
	}
}

// S8 (2026-11-24 audit): an aborted job cannot be paused. Abort set the
// state back to Running, Pause then succeeded, and the cancelled job's
// writer blocked for good, holding the lock.
func TestAnAbortedJobCannotBePaused(t *testing.T) {
	release := make(chan struct{})
	r := New(gated(release, 0), "", 10)
	defer r.Close()
	j, err := r.Start("images.build", "admin", true, []string{"images", "build"}, []string{"images", "build"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Abort(j.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := r.Pause(j.ID); err == nil {
		t.Error("an aborted job was paused")
	}
	close(release)
	waitEnd(t, r, j.ID)
}

// The 2026-12-07 audit (P8): Ctrl-C on the dashboard cancelled a running job
// through Close, so a restore could be cut off while the message said the
// dashboard was waiting. Shutdown lets a running job finish within a limit and
// aborts it only after that.
func TestShutdownLetsARunningJobFinish(t *testing.T) {
	release := make(chan struct{})
	r := New(gated(release, 0), "", 10)
	j, err := r.Start("backup", "admin", true, []string{"backup"}, []string{"backup"})
	if err != nil {
		t.Fatal(err)
	}
	go func() { time.Sleep(200 * time.Millisecond); close(release) }()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	r.Shutdown(ctx)
	got, err := r.Get(j.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got.State != Succeeded {
		t.Fatalf("a job that finishes within the limit ended %s, want %s", got.State, Succeeded)
	}
}

func TestShutdownAbortsAfterTheLimit(t *testing.T) {
	r := New(gated(make(chan struct{}), 0), "", 10)
	j, err := r.Start("restore", "admin", true, []string{"restore"}, []string{"restore"})
	if err != nil {
		t.Fatal(err)
	}
	start := time.Now()
	ctx, cancel := context.WithTimeout(context.Background(), 150*time.Millisecond)
	defer cancel()
	r.Shutdown(ctx)
	if d := time.Since(start); d > 3*time.Second {
		t.Fatalf("Shutdown took %s with a 150ms limit", d)
	}
	got, _ := r.Get(j.ID)
	if got.State != Cancelled {
		t.Fatalf("a job past the limit ended %s, want %s", got.State, Cancelled)
	}
}

// P10: output was kept without a cap, and a line over the scanner's 1 MiB
// buffer silently ended the capture. A job keeps its last maxJobLines lines
// with a marker for what was dropped, and a long line is cut, not fatal.
func TestOutputKeepsTheLastLines(t *testing.T) {
	total := maxJobLines + 2500
	r := New(func(_ context.Context, _ []string, out io.Writer) error {
		for i := 0; i < total; i++ {
			_, _ = fmt.Fprintf(out, "line %d\n", i)
		}
		return nil
	}, "", 10)
	defer r.Close()
	j, err := r.Start("logs", "admin", false, []string{"logs"}, []string{"logs"})
	if err != nil {
		t.Fatal(err)
	}
	waitEnd(t, r, j.ID)
	got, _ := r.Get(j.ID)
	if len(got.Lines) > maxJobLines+1 {
		t.Fatalf("job kept %d lines, cap is %d plus a marker", len(got.Lines), maxJobLines)
	}
	if !strings.Contains(got.Lines[0], "earlier lines dropped") {
		t.Fatalf("first kept line is %q, want a marker for the dropped lines", got.Lines[0])
	}
	if last := got.Lines[len(got.Lines)-1]; last != fmt.Sprintf("line %d", total-1) {
		t.Fatalf("last line is %q", last)
	}
	// Watch keeps absolute numbering, so a stream resumes where it left off.
	var lastN int
	var first string
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = r.Watch(ctx, j.ID, 0, func(n int, text string, _ time.Time) error {
		if first == "" {
			first = text
		}
		lastN = n
		return nil
	}, func(Job) error { return nil })
	if !strings.Contains(first, "earlier lines dropped") || lastN != total-1 {
		t.Fatalf("watch from 0: first %q, last n %d, want a marker and n %d", first, lastN, total-1)
	}
}

// F-051: Watch copied every kept line each time a new one woke it, though it
// needs that copy only once the job ends, so following a long job cost its
// length squared. The job here writes one line at a time, each after Watch has
// passed on the last, so the memory taken per line can be measured.
func TestWatchDoesNotCopyTheWholeOutputPerLine(t *testing.T) {
	const kept, more = 5000, 400
	next := make(chan struct{})
	r := New(func(ctx context.Context, _ []string, out io.Writer) error {
		for i := 0; i < kept; i++ {
			_, _ = fmt.Fprintln(out, i)
		}
		for i := 0; i < more; i++ {
			select {
			case <-next:
			case <-ctx.Done():
				return ctx.Err()
			}
			_, _ = fmt.Fprintln(out, kept+i)
		}
		return nil
	}, "", 10)
	defer r.Close()
	j, err := r.Start("logs", "admin", false, []string{"logs"}, []string{"logs"})
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
	defer cancel()
	var before, after runtime.MemStats
	seen, final := 0, 0
	err = r.Watch(ctx, j.ID, 0, func(n int, _ string, _ time.Time) error {
		seen++
		switch {
		case n == kept-1:
			runtime.ReadMemStats(&before)
		case n == kept+more-1:
			runtime.ReadMemStats(&after)
		}
		if n >= kept-1 && n < kept+more-1 {
			next <- struct{}{}
		}
		return nil
	}, func(j Job) error { final = len(j.Lines); return nil })
	if err != nil {
		t.Fatal(err)
	}
	if seen != kept+more || final != kept+more {
		t.Fatalf("saw %d lines and the finished job holds %d, want %d", seen, final, kept+more)
	}
	// One copy of the kept lines is at least 16 bytes a line.
	perLine := (after.TotalAlloc - before.TotalAlloc) / more
	if limit := uint64(kept * 16 / 4); perLine > limit {
		t.Fatalf("each new line took %d bytes with %d lines kept, limit %d: Watch copies the whole output", perLine, kept, limit)
	}
}

func TestALongLineDoesNotEndTheCapture(t *testing.T) {
	r := New(func(_ context.Context, _ []string, out io.Writer) error {
		_, _ = fmt.Fprintln(out, "before")
		_, _ = fmt.Fprintln(out, strings.Repeat("x", 2*maxLineBytes))
		_, _ = fmt.Fprintln(out, "after")
		return nil
	}, "", 10)
	defer r.Close()
	j, err := r.Start("logs", "admin", false, []string{"logs"}, []string{"logs"})
	if err != nil {
		t.Fatal(err)
	}
	waitEnd(t, r, j.ID)
	got, _ := r.Get(j.ID)
	if len(got.Lines) != 3 || got.Lines[0] != "before" || got.Lines[2] != "after" {
		t.Fatalf("lines around a 2 MiB line: %d kept, first %q, last %q", len(got.Lines), first(got.Lines), last(got.Lines))
	}
	if len(got.Lines[1]) > maxLineBytes+64 || !strings.Contains(got.Lines[1], "truncated") {
		t.Fatalf("the long line was kept at %d bytes without a truncation mark", len(got.Lines[1]))
	}
}

func first(s []string) string {
	if len(s) == 0 {
		return ""
	}
	return s[0]
}

func last(s []string) string {
	if len(s) == 0 {
		return ""
	}
	return s[len(s)-1]
}
