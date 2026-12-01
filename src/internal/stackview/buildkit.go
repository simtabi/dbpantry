package stackview

import (
	"encoding/json"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/simtabi/dbpantry/src/internal/ui"
)

// BuildKit's own progress. When Compose builds through Bake it passes
// BuildKit's solve status through as it comes, one object per line with
// vertexes, statuses, logs and warnings (docker/buildx util/progress,
// rawjson mode), log data base64-encoded. Read as plain lines, that reached
// the screen as raw JSON (design.md D-121); read here, each build step
// becomes progress under its image, and the step that failed is named with
// the last lines it printed.

type bkVertex struct {
	Digest    string     `json:"digest"`
	Name      string     `json:"name"`
	Started   *time.Time `json:"started"`
	Completed *time.Time `json:"completed"`
	Cached    bool       `json:"cached"`
	Error     string     `json:"error"`
}

type bkLog struct {
	Vertex string `json:"vertex"`
	Data   []byte `json:"data"`
}

type bkStatus struct {
	Vertexes []bkVertex        `json:"vertexes"`
	Statuses []json.RawMessage `json:"statuses"`
	Logs     []bkLog           `json:"logs"`
	Warnings []json.RawMessage `json:"warnings"`
}

// bkStep is one build step: a vertex BuildKit named "[head rest] command".
// With several images building at once (Bake), head is the build target
// ("db"); with one image built on its own, BuildKit leaves the target out and
// head is the Dockerfile stage ("builder"). Which it is depends on the images
// in the run, so the step keeps both parts and owner decides.
type bkStep struct {
	head, rest string
	hidden     bool
	// image is the image that was building alone when BuildKit named the
	// step, for a step whose head is a stage and not a target.
	image *resource
	state ui.State
	err   string
	log   []string
	order int
}

// stepLog is how many of a step's last output lines are kept.
const stepLog = 15

// stepName reads "[db stage-2  6/14] RUN set -eux; ..." as head "db" and
// the rest "stage-2 6/14 RUN set -eux; ...".
var stepName = regexp.MustCompile(`^\[(\S+)(?:\s+([^\]]*))?\]\s*(.*)$`)

// buildkit takes one line if it is BuildKit's progress, reporting whether
// it was. Call with v.mu held.
func (v *View) buildkit(line string) bool {
	t := strings.TrimSpace(line)
	if t == "{}" {
		return true
	}
	var s bkStatus
	if !strings.HasPrefix(t, "{") || json.Unmarshal([]byte(t), &s) != nil {
		return false
	}
	if s.Vertexes == nil && s.Statuses == nil && s.Logs == nil && s.Warnings == nil {
		return false
	}
	if v.steps == nil {
		v.steps = map[string]*bkStep{}
	}
	for _, x := range s.Vertexes {
		st := v.step(x.Digest)
		if x.Name != "" {
			st.head, st.rest, st.hidden = parseStep(x.Name)
			// A cached step can come back in the next image's build, so
			// it belongs to whichever image is building alone now.
			if r := v.soleBuilding(); r != nil {
				st.image = r
			}
		}
		switch {
		case x.Error != "":
			st.err = x.Error
			st.state = ui.Failed
			if strings.Contains(x.Error, "context canceled") {
				st.state = ui.Skipped
			}
		case x.Cached || x.Completed != nil:
			st.state = ui.Done
		case x.Started != nil:
			st.state = ui.Running
		}
	}
	for _, l := range s.Logs {
		st := v.step(l.Vertex)
		for _, seg := range strings.Split(string(l.Data), "\n") {
			if i := strings.LastIndex(seg, "\r"); i >= 0 {
				seg = seg[i+1:] // a progress counter redrawn in place: its last state
			}
			if seg = strings.TrimRight(seg, " \t"); seg != "" {
				st.log = append(st.log, seg)
			}
		}
		if len(st.log) > stepLog {
			st.log = st.log[len(st.log)-stepLog:]
		}
	}
	return true
}

func (v *View) step(digest string) *bkStep {
	st, ok := v.steps[digest]
	if !ok {
		st = &bkStep{order: len(v.steps), hidden: true, state: ui.Pending}
		v.steps[digest] = st
	}
	return st
}

// parseStep splits a vertex name. Steps without a target in brackets, and
// BuildKit's own bookkeeping ("internal", "auth"), are hidden: they are not
// the Dockerfile's steps, and counting them would make every bar jump.
func parseStep(name string) (head, rest string, hidden bool) {
	m := stepName.FindStringSubmatch(strings.TrimSpace(name))
	if m == nil {
		return "", short(name), true
	}
	head, stage, cmd := m[1], strings.Join(strings.Fields(m[2]), " "), m[3]
	if head == "internal" || head == "auth" || stage == "internal" {
		return head, short(name), true
	}
	return head, short(strings.TrimSpace(stage + " " + cmd)), false
}

// short collapses whitespace and keeps a step's label to one line.
func short(s string) string {
	s = strings.Join(strings.Fields(s), " ")
	if utf8.RuneCountInString(s) > 72 {
		s = string([]rune(s)[:71]) + "…"
	}
	return s
}

// imageBase is an image's name without registry, tag or digest:
// "localhost/dbpantry-db:1" is "dbpantry-db".
func imageBase(image string) string {
	base := image
	if i := strings.LastIndex(base, "/"); i >= 0 {
		base = base[i+1:]
	}
	if i := strings.IndexAny(base, ":@"); i >= 0 {
		base = base[:i]
	}
	return base
}

// imageShort is what a person calls the image: "dbpantry-db" is "db".
func imageShort(image string) string {
	return strings.TrimPrefix(imageBase(image), "dbpantry-")
}

// matches reports whether a step's head names this image's build target.
func matches(image, head string) bool {
	base := imageBase(image)
	return head != "" && (base == head || strings.HasSuffix(base, "-"+head))
}

// owner is the image a step builds: the one its head names as a target,
// else the image that was building alone when the step was named (its steps
// then name the Dockerfile's stages, not a target). Call with v.mu held.
func (v *View) owner(st *bkStep) *resource {
	for _, r := range v.res {
		if r.kind == "Image" && matches(r.name, st.head) {
			return r
		}
	}
	return st.image
}

// soleBuilding is the one image still building, or nil when none or several
// are: a single image built on its own, or one of `images build`'s images,
// which it builds one after another. Call with v.mu held.
func (v *View) soleBuilding() *resource {
	var only *resource
	for _, r := range v.res {
		if r.kind != "Image" || r.state != ui.Running {
			continue
		}
		if only != nil {
			return nil
		}
		only = r
	}
	return only
}

// label is how a step reads under its image: the target is the image's own
// name and is left out; a stage name is kept ("builder 2/2 RUN xcaddy ...").
func (v *View) label(st *bkStep) string {
	if r := v.owner(st); r != nil && matches(r.name, st.head) {
		return st.rest
	}
	return short(strings.TrimSpace(st.head + " " + st.rest))
}

// imageSteps are the visible steps that build an image, in order. Call with
// v.mu held.
func (v *View) imageSteps(r *resource) []*bkStep {
	var out []*bkStep
	for _, st := range v.steps {
		if !st.hidden && v.owner(st) == r {
			out = append(out, st)
		}
	}
	sort.Slice(out, func(i, j int) bool { return out[i].order < out[j].order })
	return out
}

// buildNode shows an image's build from BuildKit's own steps: a bar over
// the steps it has reported, the steps running now, and how it ended when
// it failed or was cancelled. It changes nothing when the image has no
// steps. Call with v.mu held.
func (v *View) buildNode(r *resource, n *ui.Node) {
	if r.kind != "Image" || r.state != ui.Running || len(v.steps) == 0 {
		return
	}
	steps := v.imageSteps(r)
	if len(steps) == 0 {
		return
	}
	p := &ui.Progress{Total: int64(len(steps)), Started: r.started}
	var running []string
	cancelled := false
	for _, st := range steps {
		switch st.state {
		case ui.Done:
			p.Done++
		case ui.Running:
			running = append(running, v.label(st))
		case ui.Failed:
			n.State, n.Progress, n.Log = ui.Failed, nil, nil
			n.Detail = "failed at " + v.label(st)
			return
		case ui.Skipped:
			cancelled = true
		}
	}
	if cancelled {
		n.State, n.Progress, n.Log = ui.Skipped, nil, nil
		n.Detail = "cancelled: another build failed"
		return
	}
	n.Progress = p
	if len(running) > 2 {
		running = running[len(running)-2:]
	}
	n.Log = running
}

// BuildFailure is the build step that failed, with what it printed last.
type BuildFailure struct {
	Target, Step, Error string
	Log                 []string
	Cancelled           []string // other targets BuildKit stopped
}

// BuildFailure reports the first build step that failed, or nil.
func (v *View) BuildFailure() *BuildFailure {
	v.mu.Lock()
	defer v.mu.Unlock()
	var first *bkStep
	cancelled := map[string]bool{}
	for _, st := range v.steps {
		switch st.state {
		case ui.Failed:
			if first == nil || st.order < first.order {
				first = st
			}
		case ui.Skipped:
			if !st.hidden {
				cancelled[v.stepImage(st)] = true
			}
		}
	}
	if first == nil {
		return nil
	}
	f := &BuildFailure{Target: v.stepImage(first), Step: v.label(first), Error: shortError(first.err)}
	for _, l := range first.log {
		f.Log = append(f.Log, shortURLs(l))
	}
	delete(cancelled, f.Target)
	delete(cancelled, "")
	for t := range cancelled {
		f.Cancelled = append(f.Cancelled, t)
	}
	sort.Strings(f.Cancelled)
	return f
}

// Headline is the one line that says which image failed and where.
func (f *BuildFailure) Headline() string {
	h := "the " + f.Target + " image failed to build at " + f.Step
	if f.Error != "" {
		h += " (" + f.Error + ")"
	}
	return h
}

// Lines are what to print under the headline: the step's last output, the
// builds that were stopped, and what to do about a network failure.
func (f *BuildFailure) Lines() []string {
	var out []string
	if len(f.Log) > 0 {
		out = append(out, "its last output:")
		for _, l := range f.Log {
			out = append(out, "  "+l)
		}
	}
	if len(f.Cancelled) > 0 {
		out = append(out, "stopped with it: "+strings.Join(f.Cancelled, ", ")+" (BuildKit cancels the other builds when one fails)")
	}
	if f.Transient() {
		out = append(out, "this looks like a network failure, not a fault in the image: run the same command again")
	}
	return out
}

// transient are the errors a retry is likely to clear.
var transient = regexp.MustCompile(`(?i)i/o timeout|tls handshake timeout|connection reset|connection refused|temporary failure in name resolution|no such host|unexpected eof|status code 5\d\d|50[234] `)

// Transient reports whether the failure looks like the network's.
func (f *BuildFailure) Transient() bool {
	for _, l := range append([]string{f.Error}, f.Log...) {
		if transient.MatchString(l) {
			return true
		}
	}
	return false
}

// shortError keeps BuildKit's "process ... did not complete successfully:
// exit code: 1" to its end; the command is already the step's label.
func shortError(e string) string {
	const marker = "did not complete successfully: "
	if i := strings.LastIndex(e, marker); i >= 0 {
		e = e[i+len(marker):]
	}
	return short(e)
}

// shortURLs cuts the query off a URL: signed download links are hundreds
// of characters of signature that say nothing.
var urlQuery = regexp.MustCompile(`(https?://[^\s"?]+)\?[^\s"]*`)

func shortURLs(l string) string { return urlQuery.ReplaceAllString(l, "$1?…") }

// stepImage names the image a step builds, or its head when no image in the
// run is known to own it. Call with v.mu held.
func (v *View) stepImage(st *bkStep) string {
	if r := v.owner(st); r != nil {
		return imageShort(r.name)
	}
	return st.head
}
