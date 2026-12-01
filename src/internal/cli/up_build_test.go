package cli

import (
	"bytes"
	"encoding/base64"
	"strings"
	"testing"

	"github.com/simtabi/dbpantry/src/internal/stackview"
)

// `make up` on 2026-12-01: the pg image's postgres_exporter step timed out
// fetching a module, and the failure printed BuildKit's whole progress
// stream, base64 logs and all, under "scripts/runtime up said" (design.md
// D-121). The failure names the image and step, shows the step's last
// output decoded, and prints no raw JSON.
func TestBuildFailurePrintsTheStepNotTheStream(t *testing.T) {
	data := base64.StdEncoding.EncodeToString([]byte("go: github.com/klauspost/compress: dial tcp 192.0.2.10:443: i/o timeout\n"))
	view := stackview.New()
	for _, l := range []string{
		`{"id":"Image localhost/dbpantry-pg:17","status":"Working","text":"Building"}`,
		`{"vertexes":[{"digest":"sha256:b","name":"[pg gotools 7/7] RUN build-go-tool postgres_exporter","started":"2026-12-01T13:59:33Z"}]}`,
		`{"logs":[{"vertex":"sha256:b","stream":2,"data":"` + data + `"}]}`,
		`{"vertexes":[{"digest":"sha256:b","name":"[pg gotools 7/7] RUN build-go-tool postgres_exporter","started":"2026-12-01T13:59:33Z","completed":"2026-12-01T14:01:25Z","error":"process \"/bin/sh -c x\" did not complete successfully: exit code: 1"}]}`,
		`{"error":true,"message":"Dockerfile:140\n\ntarget pg: failed to solve"}`,
		`exit 1`,
	} {
		view.Feed(l)
	}
	bf := view.BuildFailure()
	if bf == nil {
		t.Fatal("the failed step is read as a build failure")
	}
	var buf bytes.Buffer
	a := &app{stdout: &buf, environ: func() []string { return nil }, pretty: true, noColor: true}
	sc := a.newScreen("up")
	sc.add("Start the stack", "🚀")
	sc.start()
	lines := append(bf.Lines(), withoutErrorObjects(view.Log())...)
	_ = sc.failWith("the image build", bf.Headline(), strings.Join(lines, "\n"), exitStatus(1))
	out := buf.String()
	if !strings.Contains(out, "✗ the pg image failed to build at gotools 7/7 RUN build-go-tool postgres_exporter (exit code: 1)") {
		t.Errorf("the headline names the image and the step:\n%s", out)
	}
	if !strings.Contains(out, "i/o timeout") || !strings.Contains(out, "run the same command again") {
		t.Errorf("the step's decoded output and the retry hint are shown:\n%s", out)
	}
	for _, raw := range []string{`{"vertexes"`, `{"logs"`, `"data":`, `{"error":true`} {
		if strings.Contains(out, raw) {
			t.Errorf("raw BuildKit JSON %s reached the screen:\n%s", raw, out)
		}
	}
}
