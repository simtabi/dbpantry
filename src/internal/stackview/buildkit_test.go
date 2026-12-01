package stackview

import (
	"encoding/base64"
	"strings"
	"testing"

	"github.com/simtabi/dbpantry/src/internal/ui"
)

// b64 is how BuildKit carries a step's output in a logs entry.
func b64(s string) string { return base64.StdEncoding.EncodeToString([]byte(s)) }

// A Bake build shaped like the one that failed `make up` on 2026-12-01: pg's
// postgres_exporter step times out fetching a module, and BuildKit cancels
// mysql's step that was still running.
func bakeRun() []string {
	return []string{
		`{"id":"Image localhost/dbpantry-pg:17","status":"Working","text":"Building"}`,
		`{"id":"Image localhost/dbpantry-mysql:8.4","status":"Working","text":"Building"}`,
		`{"vertexes":[{"digest":"sha256:int","name":"[internal] load local bake definitions","started":"2026-12-01T13:59:31Z"}]}`,
		`{"vertexes":[{"digest":"sha256:a","name":"[pg gotools 1/7] FROM docker.io/library/golang:1.27.4","started":"2026-12-01T13:59:31Z","completed":"2026-12-01T13:59:32Z"}]}`,
		`{"vertexes":[{"digest":"sha256:b","name":"[pg gotools 7/7] RUN build-go-tool postgres_exporter https://github.com/prometheus-community/postgres_exporter","started":"2026-12-01T13:59:33Z"}]}`,
		`{"vertexes":[{"digest":"sha256:c","name":"[mysql stage-1  5/15] RUN mdb-os-upgrade","started":"2026-12-01T13:59:33Z"}]}`,
		`{"statuses":[{"id":"resolve docker.io/library/golang","vertex":"sha256:a","current":0}]}`,
		`{}`,
		`{"logs":[{"vertex":"sha256:b","stream":2,"data":"` + b64("go: downloading github.com/lib/pq v1.10.9\n") + `"}]}`,
	}
}

func failure() []string {
	return []string{
		`{"logs":[{"vertex":"sha256:b","stream":2,"data":"` + b64(`github.com/klauspost/compress/zstd: Get "https://storage.googleapis.com/proxy-golang-org-prod/x.zip?Expires=1&Signature=abcdef": dial tcp 192.0.2.10:443: i/o timeout`+"\n") + `"}]}`,
		`{"vertexes":[{"digest":"sha256:b","name":"[pg gotools 7/7] RUN build-go-tool postgres_exporter https://github.com/prometheus-community/postgres_exporter","started":"2026-12-01T13:59:33Z","completed":"2026-12-01T14:01:25Z","error":"process \"/bin/sh -c build-go-tool postgres_exporter\" did not complete successfully: exit code: 1"}]}`,
		`{"vertexes":[{"digest":"sha256:c","name":"[mysql stage-1  5/15] RUN mdb-os-upgrade","started":"2026-12-01T13:59:33Z","completed":"2026-12-01T14:01:25Z","error":"process \"/bin/sh -c mdb-os-upgrade\" did not complete successfully: exit code: 137: context canceled: context canceled"}]}`,
		`{"error":true,"message":"Dockerfile:140\n\ntarget pg: failed to solve"}`,
	}
}

func TestBuildKitProgressIsReadNotLogged(t *testing.T) {
	v := New()
	for _, l := range bakeRun() {
		v.Feed(l)
	}
	for _, l := range v.Log() {
		if strings.HasPrefix(strings.TrimSpace(l), "{") {
			t.Errorf("BuildKit's raw JSON reached the log: %s", l)
		}
	}
	img := v.Nodes()[0].Children[0]
	if strings.TrimSpace(img.Label) != "localhost/dbpantry-pg:17" {
		t.Fatalf("first image is pg, got %q", img.Label)
	}
	if img.Progress == nil || img.Progress.Done != 1 || img.Progress.Total != 2 {
		t.Fatalf("pg: 1 of its 2 visible steps done (internal ones hidden), got %+v", img.Progress)
	}
	if len(img.Log) != 1 || !strings.Contains(img.Log[0], "gotools 7/7 RUN build-go-tool") {
		t.Errorf("pg's running step is shown under it: %v", img.Log)
	}
}

func TestBuildFailureNamesTheStepAndItsLastOutput(t *testing.T) {
	v := New()
	for _, l := range append(bakeRun(), failure()...) {
		v.Feed(l)
	}
	f := v.BuildFailure()
	if f == nil {
		t.Fatal("a failed step is a build failure")
	}
	if f.Target != "pg" || !strings.Contains(f.Step, "gotools 7/7") || f.Error != "exit code: 1" {
		t.Errorf("pg failed at gotools 7/7 with exit 1: %+v", f)
	}
	if !strings.Contains(f.Headline(), "the pg image failed to build at gotools 7/7") {
		t.Errorf("headline: %q", f.Headline())
	}
	joined := strings.Join(f.Lines(), "\n")
	if !strings.Contains(joined, "i/o timeout") || strings.Contains(joined, "Signature=") {
		t.Errorf("the step's last output is shown, its signed URL cut: %s", joined)
	}
	if !f.Transient() || !strings.Contains(joined, "run the same command again") {
		t.Errorf("a timeout is called a network failure: %s", joined)
	}
	if len(f.Cancelled) != 1 || f.Cancelled[0] != "mysql" {
		t.Errorf("mysql was cancelled, not failed: %v", f.Cancelled)
	}
	imgs := v.Nodes()[0].Children
	if imgs[0].State != ui.Failed || !strings.Contains(imgs[0].Detail, "failed at gotools 7/7") {
		t.Errorf("pg is shown failed: %+v", imgs[0])
	}
	if imgs[1].State != ui.Skipped || !strings.Contains(imgs[1].Detail, "cancelled") {
		t.Errorf("mysql is shown cancelled: %+v", imgs[1])
	}
}

func TestNoBuildFailureWithoutAFailedStep(t *testing.T) {
	v := New()
	for _, l := range bakeRun() {
		v.Feed(l)
	}
	if f := v.BuildFailure(); f != nil {
		t.Errorf("nothing failed yet: %+v", f)
	}
}

func TestProgressRedrawnInPlaceKeepsItsLastState(t *testing.T) {
	v := New()
	v.Feed(`{"logs":[{"vertex":"sha256:z","data":"` + b64("(Reading database ... 5%\r(Reading database ... 100%\nok\n") + `"}]}`)
	got := v.steps["sha256:z"].log
	if len(got) != 2 || got[0] != "(Reading database ... 100%" || got[1] != "ok" {
		t.Errorf("a counter redrawn with \\r keeps its last state: %q", got)
	}
}

// `make up` on 2026-12-01, building only caddy: BuildKit names a single
// image's steps by Dockerfile stage ("[builder 2/2]"), not by target, and the
// failure read "the builder image failed", with caddy's row left "stopped".
func TestSingleImageBuildIsNamedByItsImageNotItsStage(t *testing.T) {
	v := New()
	for _, l := range []string{
		`{"id":"Image localhost/dbpantry-caddy:dev","status":"Working","text":"Building"}`,
		`{"vertexes":[{"digest":"sha256:f","name":"[builder 1/2] FROM docker.io/library/caddy:2.11.4-builder","started":"2026-12-01T17:00:00Z","completed":"2026-12-01T17:00:01Z"}]}`,
		`{"vertexes":[{"digest":"sha256:g","name":"[builder 2/2] RUN xcaddy build --with github.com/mholt/caddy-l4@v0.1.2","started":"2026-12-01T17:00:01Z"}]}`,
		`{"vertexes":[{"digest":"sha256:g","name":"[builder 2/2] RUN xcaddy build --with github.com/mholt/caddy-l4@v0.1.2","started":"2026-12-01T17:00:01Z","completed":"2026-12-01T17:00:54Z","error":"process \"/bin/sh -c xcaddy build\" did not complete successfully: exit code: 1"}]}`,
	} {
		v.Feed(l)
	}
	f := v.BuildFailure()
	if f == nil || f.Target != "caddy" {
		t.Fatalf("the failure names the image, caddy: %+v", f)
	}
	if !strings.HasPrefix(f.Step, "builder 2/2 RUN xcaddy") {
		t.Errorf("the step keeps its stage name: %q", f.Step)
	}
	if !strings.HasPrefix(f.Headline(), "the caddy image failed to build at builder 2/2") {
		t.Errorf("headline: %q", f.Headline())
	}
	img := v.Nodes()[0].Children[0]
	if img.State != ui.Failed || !strings.Contains(img.Detail, "failed at builder 2/2") {
		t.Errorf("caddy's row is failed, not stopped: %+v", img)
	}
}
