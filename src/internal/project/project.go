// Package project reads what the project scripts print with --format json:
// scripts/new-project's object describing a project on one engine, which the
// CLI draws as a tree and tables (project new) and the dashboard shows on the
// project's page (with --show, which provisions nothing); and scripts/project
// ls's listing of the databases the engines really have, which Join puts
// together with the password files (project ls, the Projects page).
package project

import (
	"bytes"
	"encoding/json"
	"errors"
)

// Provisioned is one project on one engine.
type Provisioned struct {
	Engine   string `json:"engine"`
	Title    string `json:"title"`
	Database string `json:"database"`
	Owner    string `json:"owner"`
	Readonly string `json:"readonly"`
	// Creator is the opt-in creator role (new-project --creator, design.md
	// D-124), empty when the project has none.
	Creator    string   `json:"creator"`
	Extensions []string `json:"extensions"`
	// ExtensionsActive are the extensions the database has, which are not
	// always those requested; nil when the engine's family cannot say.
	ExtensionsActive []string `json:"extensions_active"`
	Secrets          []Secret `json:"secrets"`
	TLSAlways        bool     `json:"tls_always"`
	Pooler           *Pooler  `json:"pooler"`
	Network          string   `json:"network"`
	// Described is what the engine says about the database, when its family
	// can (hook_describe_database): "version", "encoding" and "ext.<name>"
	// for each extension's version. Nil when it cannot.
	Described map[string]string `json:"described"`
	// URLScheme is the family's connection URL scheme (hook_url_scheme):
	// the URL's first part, before "://". Empty when the family has none.
	URLScheme string `json:"url_scheme"`
	// Block is the paste-ready .env block, password included.
	Block string `json:"block"`
}

// Secret is a role's password file and what the run did with it:
// generated, reused, or (under --show) existing or missing.
type Secret struct {
	Role   string `json:"role"`
	File   string `json:"file"`
	Action string `json:"action"`
}

// Pooler is the engine's pooler endpoint on the stack's network.
type Pooler struct {
	Host string `json:"host"`
	Port string `json:"port"`
}

// Parse reads the object from the script's standard output: its last
// non-empty line, after anything a hook printed despite the redirect.
func Parse(stdout []byte) (Provisioned, error) {
	var p Provisioned
	lines := bytes.Split(bytes.TrimSpace(stdout), []byte("\n"))
	if len(lines) == 0 || len(lines[len(lines)-1]) == 0 {
		return p, errors.New("scripts/new-project printed nothing")
	}
	err := json.Unmarshal(lines[len(lines)-1], &p)
	return p, err
}
