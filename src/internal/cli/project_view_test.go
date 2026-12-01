package cli

import (
	"crypto/rand"
	"encoding/hex"
	"strings"
	"testing"

	"github.com/simtabi/dbpantry/src/internal/project"
	"github.com/simtabi/dbpantry/src/internal/ui"
)

// A project as scripts/new-project --format json reports it. The password in
// the block is generated per run, so the test never holds a literal one.
func provisioned(password string) project.Provisioned {
	return project.Provisioned{
		Engine: "pg", Title: "PostgreSQL", Database: "myapp", Owner: "myapp_user", Readonly: "myapp_user_readonly",
		Extensions: []string{"vector", "pg_stat_statements"},
		Secrets: []project.Secret{
			{Role: "myapp_user", File: "secrets/pg_myapp_user_password.txt", Action: "generated"},
			{Role: "myapp_user_readonly", File: "secrets/pg_myapp_user_readonly_password.txt", Action: "generated"},
		},
		TLSAlways: true, Network: "mdb_net", URLScheme: "postgresql",
		Described: map[string]string{"version": "17.12", "encoding": "UTF8", "ext.vector": "0.8.6", "ext.pg_stat_statements": "1.11"},
		Block:     "DB_CONNECTION=pgsql\nDB_HOST=pg\nDB_DATABASE=myapp\nDB_USERNAME=myapp_user\nDB_PASSWORD=" + password + "\n",
	}
}

// project new is one grid tree (design.md D-122): the credentials merged
// into the roles, a Database row, the extensions' versions, and a footer
// that says how to connect and ends with a count.
func TestProjectScreenIsOneGrid(t *testing.T) {
	p := provisioned("x")
	grid := strings.Join(ui.Style{}.GridTree([]string{"NAME", "DETAIL", "FILE", "STATUS"}, projectSections(p, nil, "127.0.0.1:54000"), 100), "\n")
	for _, want := range []string{
		"├─ Database", "└─ ✓ myapp ", "myapp_user · UTF8 · 127.0.0.1:54000",
		"├─ Roles", "├─ ✓ myapp_user ", "pg_myapp_user_password.txt", "password generated",
		"└─ Extensions", "v0.8.6", "v1.11",
	} {
		if !strings.Contains(grid, want) {
			t.Errorf("grid lacks %q:\n%s", want, grid)
		}
	}
	if strings.Contains(grid, "Credentials") {
		t.Errorf("each user is listed once, under Roles:\n%s", grid)
	}
	foot := strings.Join(projectFooter(ui.Style{}, p, connectURL(p, "127.0.0.1:54000"), nil, 100), "\n")
	for _, want := range []string{"Connect   postgresql://myapp_user@127.0.0.1:54000/myapp", "Secrets   2 files in secrets/", "1 database · 2 roles · 2 extensions", "ready"} {
		if !strings.Contains(foot, want) {
			t.Errorf("footer lacks %q:\n%s", want, foot)
		}
	}
	if got := serverVersion("11.8.9-MariaDB-ubu2404"); got != "11.8.9" {
		t.Errorf("a server version is kept to its number: %q", got)
	}
}

// By default the .env block names the password's file and how to print it;
// the password itself never reaches the screen (design.md D-122).
func TestEnvBlockHidesThePasswordByDefault(t *testing.T) {
	pw := newTestPassword(t)
	p := provisioned(pw)
	got := hidePassword(p.Block, "/srv/dbpantry", p)
	if strings.Contains(got, pw) {
		t.Fatalf("the password reached the block:\n%s", got)
	}
	for _, want := range []string{"secrets/pg_myapp_user_password.txt", "cat /srv/dbpantry/secrets/pg_myapp_user_password.txt", "\nDB_PASSWORD=\n", "DB_USERNAME=myapp_user"} {
		if !strings.Contains(got+"\n", want) {
			t.Errorf("block lacks %q:\n%s", want, got)
		}
	}
	for _, c := range []struct {
		flag bool
		env  string
		want bool
	}{{false, "", false}, {true, "", true}, {false, "plain", true}, {false, "PLAIN", true}, {false, "file", false}} {
		env := c.env
		a := &app{revealSecrets: c.flag, environ: func() []string { return []string{"DBPANTRY_SECRETS=" + env} }}
		if a.showSecrets() != c.want {
			t.Errorf("--show-secrets=%v DBPANTRY_SECRETS=%q: showSecrets %v, want %v", c.flag, c.env, !c.want, c.want)
		}
	}
}

// newTestPassword is a password made for this run, never a literal.
func newTestPassword(t *testing.T) string {
	t.Helper()
	b := make([]byte, 20)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(b)
}
