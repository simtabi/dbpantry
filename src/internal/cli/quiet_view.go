package cli

import (
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/simtabi/dbpantry/src/internal/stackview"
	"github.com/simtabi/dbpantry/src/internal/ui"
)

// quietStep is one step of a quiet screen and the label it is drawn with.
type quietStep struct {
	label string
	step  step
}

// verboseOn is --verbose or DBPANTRY_VERBOSE set to a true value: print the
// scripts' own output in full, as --plain does, instead of a quiet screen.
func (a *app) verboseOn() bool {
	if a.verbose {
		return true
	}
	switch strings.ToLower(strings.TrimSpace(a.env("DBPANTRY_VERBOSE"))) {
	case "1", "true", "yes", "on":
		return true
	}
	return false
}

// runQuiet runs steps that print a lot and ask nothing, as a quiet screen on
// a terminal (design.md D-122): one line per step with its last three lines
// of output while it runs, then its last line as the summary, and everything
// it printed only when it fails. With --verbose, off a terminal, or under
// --dry-run it is runSteps. A step that reads a confirmation from standard
// input must not come here: its prompt would be hidden.
func (a *app) runQuiet(c *cobra.Command, title string, qs ...quietStep) error {
	steps := make([]step, len(qs))
	for i, q := range qs {
		steps[i] = q.step
	}
	if !a.formatted() || a.verboseOn() {
		return a.runSteps(c, steps...)
	}
	root, err := a.root()
	if err != nil {
		return err
	}
	env, err := a.scriptEnv(c.Context(), root)
	if err != nil {
		return err
	}
	sc := a.newScreen(title)
	nodes := make([]*ui.Node, len(qs))
	for i, q := range qs {
		nodes[i] = sc.add(q.label, "")
	}
	sc.start()
	for i, q := range qs {
		out, err := sc.run(c.Context(), root, env, nodes[i], q.step, nil)
		if err != nil {
			return sc.fail(q.step.Args[0], out, err)
		}
		sc.update(func() { nodes[i].Detail = lastLine(out) })
	}
	sc.stop()
	return nil
}

// lastLine is a step's last non-empty line, its summary when it succeeds.
func lastLine(out string) string {
	lines := strings.Split(strings.TrimRight(out, "\n"), "\n")
	for i := len(lines) - 1; i >= 0; i-- {
		if l := strings.TrimSpace(lines[i]); l != "" {
			return sanitize(strings.TrimLeft(l, "✓✔ "))
		}
	}
	return ""
}

// buildFormatted is `images build` on a terminal (design.md D-122): one row
// per image with a bar over its build steps, read from BuildKit's own
// progress (BUILDKIT_PROGRESS=rawjson), instead of hundreds of lines of it.
// A failed image is named with the step and its last output.
func (a *app) buildFormatted(c *cobra.Command, args []string) error {
	root, err := a.root()
	if err != nil {
		return err
	}
	env, err := a.scriptEnv(c.Context(), root)
	if err != nil {
		return err
	}
	facts := []string{"all images"}
	if len(args) > 0 {
		facts = []string{strings.Join(args, ", ")}
	}
	sc := a.newScreen("images build", facts...)
	build := sc.add("Build images", "📦")
	sc.start()

	bp := newBuildProgress()
	view := bp.view
	started := time.Now()
	stop := sc.watch(func() {
		build.Children = view.Nodes()
		if p := view.Overall(started); p.Total > 0 && build.State == ui.Running {
			build.Progress = &p
		} else {
			build.Progress = nil
		}
	})
	onLine := bp.feed
	st := script(append([]string{"scripts/build"}, args...)...)
	st.Env = append(st.Env, "BUILDKIT_PROGRESS=rawjson")
	_, err = sc.run(c.Context(), root, env, build, st, onLine)
	stop()
	if err != nil {
		if bf := view.BuildFailure(); bf != nil {
			lines := append(bf.Lines(), withoutErrorObjects(view.Log())...)
			return sc.failWith("the image build", bf.Headline(), strings.Join(lines, "\n"), err)
		}
		return sc.fail("scripts/build", strings.Join(view.Log(), "\n"), err)
	}
	sc.update(func() {
		build.Detail = bp.summary
		for _, w := range bp.warnings {
			build.Add(sanitize(w), ui.Warning)
		}
	})
	sc.stop()
	return nil
}

// buildProgress reads scripts/build's output: its "building <image>" line
// starts an image, BuildKit's progress in between is that image's steps, and
// "✓ built N image(s)" ends the run.
type buildProgress struct {
	view             *stackview.View
	current, summary string
	warnings         []string
}

func newBuildProgress() *buildProgress { return &buildProgress{view: stackview.New()} }

func (b *buildProgress) finish() {
	if b.current != "" {
		b.view.Feed(`{"id":"Image ` + b.current + `","status":"Done","text":"Built"}`)
	}
}

func (b *buildProgress) feed(line string) {
	t := strings.TrimSpace(line)
	switch {
	case strings.HasPrefix(line, "building "):
		b.finish()
		b.current = strings.TrimSpace(strings.TrimPrefix(line, "building "))
		b.view.Feed(`{"id":"Image ` + b.current + `","status":"Working","text":"Building"}`)
	case strings.HasPrefix(t, "from ") && strings.HasPrefix(line, "  "):
		// The base the script names for each image; --verbose prints it.
	case strings.HasPrefix(t, "✓ built "):
		b.finish()
		b.current, b.summary = "", strings.TrimPrefix(t, "✓ ")
	case strings.HasPrefix(t, "WARNING:"):
		b.warnings = append(b.warnings, strings.TrimSpace(strings.TrimPrefix(t, "WARNING:")))
	default:
		b.view.Feed(line)
	}
}
