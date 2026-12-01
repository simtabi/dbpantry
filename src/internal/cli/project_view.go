package cli

import (
	"bytes"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/simtabi/dbpantry/src/internal/endpoint"
	"github.com/simtabi/dbpantry/src/internal/project"
	"github.com/simtabi/dbpantry/src/internal/ui"
)

// projectFormatted is `project new` on a terminal, with stepEnv added to the
// script's environment (the fixture's, under --fixture): the script's JSON drawn as
// a tree of what was done, a table of the project, its warnings, and the
// paste-ready block between rules, unindented so it copies cleanly.
func (a *app) projectFormatted(c *cobra.Command, argv, stepEnv []string) (*project.Provisioned, error) {
	root, err := a.root()
	if err != nil {
		return nil, err
	}
	env, err := a.scriptEnv(c.Context(), root)
	if err != nil {
		return nil, err
	}
	name := ""
	for i, v := range argv {
		if v == "--name" && i+1 < len(argv) {
			name = argv[i+1]
		}
	}
	sc := a.newScreen("project new", name)
	node := sc.add("Provision "+name, "🧱")
	sc.start()

	var stdout bytes.Buffer
	var logs []string
	stderr := &lineWriter{fn: func(l string) {
		sc.update(func() {
			logs = append(logs, l)
			node.Log = tail(logs, 3)
		})
	}}
	sc.update(func() { node.Start(time.Now()) })
	err = a.runStepTo(c.Context(), root, env, step{Args: append(argv, "--format", "json"), Env: stepEnv}, &stdout, stderr)
	stderr.flush()
	var p project.Provisioned
	if err == nil {
		p, err = project.Parse(stdout.Bytes())
	}
	if err != nil {
		sc.update(func() { node.Log = nil; node.Finish(ui.Failed, "", time.Now()) })
		return nil, sc.fail("scripts/new-project", strings.Join(logs, "\n"), err)
	}

	warnings := warningsOf(logs)
	title := sanitize(p.Title)
	if v := p.Described["version"]; v != "" {
		title += " " + sanitize(serverVersion(v))
	}
	sc.update(func() {
		node.Log = nil
		node.Label = fmt.Sprintf("Provisioned %s on %s", sanitize(p.Database), title)
		state := ui.Done
		if len(warnings) > 0 {
			state = ui.Warning
		}
		node.Finish(state, "", time.Now())
	})
	sc.stop()

	st := a.style()
	w := a.width()
	grid := min(w, 100)
	addr, family := a.projectAddress(root, env, p.Engine)
	lines := st.GridTree([]string{"NAME", "DETAIL", "FILE", "STATUS"}, projectSections(p, warnings, addr), grid)
	if len(lines) > 0 {
		// The footer's rules and verdict end where the grid's status column does.
		grid = ui.Width(lines[0])
	}
	_, _ = fmt.Fprintln(a.stdout)
	a.printLines(lines)
	_, _ = fmt.Fprintln(a.stdout)
	a.printLines(projectFooter(st, p, connectURL(p, family, addr), warnings, grid))
	_, _ = fmt.Fprintln(a.stdout)

	// The block is printed flush left, so it pastes into an .env unchanged.
	// The password stays off the screen unless asked for (design.md D-122).
	block := sanitize(strings.TrimRight(p.Block, "\n"))
	if !a.showSecrets() {
		block = hidePassword(block, a.home(root), p)
	}
	_, _ = fmt.Fprintln(a.stdout, st.Rule("Paste into your app's .env", w))
	_, _ = fmt.Fprint(a.stdout, block+"\n")
	_, _ = fmt.Fprintln(a.stdout, st.Rule("Your app's compose file joins the network", w))
	_, _ = fmt.Fprintf(a.stdout, "networks:\n  default:\n    external: true\n    name: %s\n", sanitize(p.Network))
	_, _ = fmt.Fprintln(a.stdout, st.Rule("", w))
	_, _ = fmt.Fprintln(a.stdout)
	return &p, nil
}

// serverVersion keeps the version a server reports to its number:
// MariaDB's "11.8.9-MariaDB-ubu2404" is "11.8.9".
func serverVersion(v string) string {
	if i := strings.IndexAny(v, "- "); i > 0 {
		return v[:i]
	}
	return v
}

// projectSections are the grid's groups: the database, its roles with their
// password files, and its extensions (design.md D-122).
func projectSections(p project.Provisioned, warnings []string, addr string) []ui.GridSection {
	// A rerun changes nothing it finds already there.
	created := "created"
	if len(p.Secrets) > 0 && p.Secrets[0].Action != "generated" {
		created = "unchanged"
	}
	where := []string{sanitize(p.Owner)}
	if e := p.Described["encoding"]; e != "" {
		where = append(where, sanitize(e))
	}
	if addr != "" {
		where = append(where, addr)
	}
	secs := []ui.GridSection{{
		Title:  "Database",
		Status: "1 " + created,
		Rows:   []ui.GridRow{{State: ui.Done, Name: sanitize(p.Database), Cols: []string{"owner", strings.Join(where, " · ")}, Status: created}},
	}}

	roles := ui.GridSection{Title: "Roles", Status: fmt.Sprint(len(p.Secrets))}
	for _, s := range p.Secrets {
		kind := "owner"
		if s.Role == p.Readonly {
			kind = "read-only"
		}
		// The file's name only: the footer says they are all in secrets/.
		row := ui.GridRow{State: ui.Done, Name: sanitize(s.Role), Cols: []string{kind, filepath.Base(sanitize(s.File))}, Status: "password " + sanitize(s.Action)}
		if s.Action == "missing" {
			row.State = ui.Warning
		}
		roles.Rows = append(roles.Rows, row)
	}
	secs = append(secs, roles)

	if len(p.Extensions) > 0 {
		ext := ui.GridSection{Title: "Extensions"}
		made := 0
		for _, e := range p.Extensions {
			row := ui.GridRow{State: ui.Done, Name: sanitize(e), Status: created}
			if v := p.Described["ext."+e]; v != "" {
				row.Cols = []string{"v" + sanitize(v)}
			}
			if failedExtension(warnings, e) {
				row.State, row.Status = ui.Warning, "not created"
			} else {
				made++
			}
			ext.Rows = append(ext.Rows, row)
		}
		ext.Status = fmt.Sprintf("%d %s", made, created)
		secs = append(secs, ext)
	}
	return secs
}

// projectFooter is what follows the grid: how to connect, where the secrets
// are, TLS and the pooler, any warning, then a closing count and the verdict.
func projectFooter(st ui.Style, p project.Provisioned, url string, warnings []string, width int) []string {
	row := func(k, v string) string { return st.Bold(ui.Pad(k, 10)) + v }
	rule := st.Dim(strings.Repeat("─", width))
	lines := []string{rule}
	if url != "" {
		lines = append(lines, row("Connect", url))
	}
	lines = append(lines, row("Secrets", plural(len(p.Secrets), "1 file", "%d files")+" in secrets/  "+st.Dim("(mode 0600)")))
	tls := "in the prod profile " + st.Dim("(DB_SSL_CA)")
	if p.TLSAlways {
		tls = "always " + st.Dim("(verify-full)")
	}
	lines = append(lines, row("TLS", tls))
	if p.Pooler != nil {
		lines = append(lines, row("Pooler", sanitize(p.Pooler.Host)+":"+sanitize(p.Pooler.Port)+st.Yellow("  required in production")))
	}
	for _, w := range warnings {
		lines = append(lines, row("Warning", st.Yellow(sanitize(w))))
	}
	lines = append(lines, rule)

	counts := []string{"1 database", plural(len(p.Secrets), "1 role", "%d roles")}
	if n := len(p.Extensions); n > 0 {
		counts = append(counts, plural(n, "1 extension", "%d extensions"))
	}
	left := strings.Join(counts, " · ")
	verdict := st.Green("ready")
	if len(warnings) > 0 {
		verdict = st.Yellow(plural(len(warnings), "ready, 1 warning", "ready, %d warnings"))
	}
	gap := max(3, width-ui.Width(left)-ui.Width(verdict))
	return append(lines, left+strings.Repeat(" ", gap)+verdict)
}

// connectURL is the owner's connection string from this machine, with no
// password, for a family with a URL scheme; else the address alone.
func connectURL(p project.Provisioned, family, addr string) string {
	if addr == "" {
		return ""
	}
	scheme := map[string]string{"postgres": "postgresql", "mysql": "mysql", "mongodb": "mongodb"}[family]
	if scheme == "" {
		return addr
	}
	return fmt.Sprintf("%s://%s@%s/%s", scheme, sanitize(p.Owner), addr, sanitize(p.Database))
}

// projectAddress is where the engine is published on this machine and its
// family, or "" when nothing is published.
func (a *app) projectAddress(root string, env []string, engine string) (addr, family string) {
	m, _, err := a.manifest()
	if err != nil {
		return "", ""
	}
	s, err := a.settings(root)
	if err != nil {
		return "", ""
	}
	doc, err := endpoint.Resolve(m, s, endpoint.Options{Profiles: envValue(env, "COMPOSE_PROFILES")})
	if err != nil {
		return "", ""
	}
	for _, e := range doc.Endpoints {
		if e.Engine != engine {
			continue
		}
		if pub := e.Direct.Published; pub != nil {
			addr = fmt.Sprintf("%s:%d", pub.Address, pub.Port)
		}
		return addr, e.Family
	}
	return "", ""
}

// showSecrets is --show-secrets, or DBPANTRY_SECRETS=plain: print the
// password in the .env block. By default the block names the file instead.
func (a *app) showSecrets() bool {
	return a.revealSecrets || strings.EqualFold(strings.TrimSpace(a.env("DBPANTRY_SECRETS")), "plain")
}

// hidePassword replaces the block's DB_PASSWORD line with where the password
// is and the command that prints it, so it never reaches the scrollback.
func hidePassword(block, home string, p project.Provisioned) string {
	file := ""
	if len(p.Secrets) > 0 {
		file = sanitize(p.Secrets[0].File)
	}
	var out []string
	for _, l := range strings.Split(block, "\n") {
		if strings.HasPrefix(l, "DB_PASSWORD=") && file != "" {
			out = append(out,
				"# The password is in "+file+" and is not shown (--show-secrets shows it). To print it:",
				"#   cat "+shellQuote(filepath.Join(home, file)),
				"DB_PASSWORD=")
			continue
		}
		out = append(out, l)
	}
	return strings.Join(out, "\n")
}

// warningsOf picks the warnings out of the script's log lines.
func warningsOf(logs []string) []string {
	var out []string
	for _, l := range logs {
		if i := strings.Index(l, "WARNING:"); i >= 0 {
			out = append(out, strings.TrimSpace(l[i+len("WARNING:"):]))
		}
	}
	return out
}

func failedExtension(warnings []string, ext string) bool {
	for _, w := range warnings {
		if strings.Contains(w, "extension "+ext+" ") {
			return true
		}
	}
	return false
}

func plural(n int, one, many string) string {
	if n == 1 {
		return one
	}
	return fmt.Sprintf(many, n)
}
