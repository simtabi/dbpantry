package cli

import (
	"strings"
	"testing"

	"github.com/simtabi/dbpantry/src/internal/ui"
)

// `images build` builds one image after another, each named by stage
// ("[builder 2/2]"), so a step belongs to the image building when BuildKit
// named it: a failure in the second image names it, not the first.
func TestBuildProgressFollowsImagesOneAfterAnother(t *testing.T) {
	b := newBuildProgress()
	for _, l := range []string{
		"building localhost/dbpantry-pgbouncer:dev",
		"  from docker.io/library/debian:12-slim + PGDG",
		`{"vertexes":[{"digest":"sha256:p1","name":"[1/9] FROM docker.io/library/debian:12-slim","started":"2026-12-01T17:00:00Z","completed":"2026-12-01T17:00:01Z"}]}`,
		"building localhost/dbpantry-caddy:dev",
		"  from the bases pinned in images/caddy/Dockerfile",
		`{"vertexes":[{"digest":"sha256:c2","name":"[builder 2/2] RUN xcaddy build","started":"2026-12-01T17:00:02Z"}]}`,
		`{"vertexes":[{"digest":"sha256:c2","name":"[builder 2/2] RUN xcaddy build","started":"2026-12-01T17:00:02Z","completed":"2026-12-01T17:00:30Z","error":"process \"/bin/sh -c xcaddy build\" did not complete successfully: exit code: 1"}]}`,
		"WARNING: mysql 9.9 builds from an override (MDB_MYSQL_BASE_IMAGE).",
	} {
		b.feed(l)
	}
	f := b.view.BuildFailure()
	if f == nil || f.Target != "caddy" || !strings.HasPrefix(f.Step, "builder 2/2") {
		t.Fatalf("the second image's failure names it: %+v", f)
	}
	imgs := b.view.Nodes()[0].Children
	if imgs[0].State != ui.Done || imgs[1].State != ui.Failed {
		t.Errorf("pgbouncer built, caddy failed: %v %v", imgs[0].State, imgs[1].State)
	}
	if len(b.warnings) != 1 || !strings.HasPrefix(b.warnings[0], "mysql 9.9") {
		t.Errorf("warnings are kept: %v", b.warnings)
	}
	for _, l := range b.view.Log() {
		if strings.Contains(l, "from ") || strings.HasPrefix(l, "building ") {
			t.Errorf("the script's own lines are read, not logged: %q", l)
		}
	}

	ok := newBuildProgress()
	ok.feed("building localhost/dbpantry-caddy:dev")
	ok.feed("✓ built 1 image(s)")
	if ok.summary != "built 1 image(s)" || ok.view.Nodes()[0].Children[0].State != ui.Done {
		t.Errorf("the closing line ends the run: %q", ok.summary)
	}
}

func TestVerboseAndLastLine(t *testing.T) {
	for _, c := range []struct {
		flag bool
		env  string
		want bool
	}{{false, "", false}, {true, "", true}, {false, "1", true}, {false, "yes", true}, {false, "0", false}} {
		env := c.env
		a := &app{verbose: c.flag, environ: func() []string { return []string{"DBPANTRY_VERBOSE=" + env} }}
		if a.verboseOn() != c.want {
			t.Errorf("--verbose=%v DBPANTRY_VERBOSE=%q: want %v", c.flag, c.env, c.want)
		}
	}
	if got := lastLine("one\n✓ built 8 image(s)\n\n"); got != "built 8 image(s)" {
		t.Errorf("the summary is the last line, its mark dropped: %q", got)
	}
}
