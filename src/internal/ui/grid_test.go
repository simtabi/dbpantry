package ui

import (
	"strings"
	"testing"
)

// The grid tree of design.md D-122: one column grid for every section, the
// status right-aligned at the edge, and a trunk that does not break between
// sections.
func TestGridTreeSharesOneGridAndKeepsTheTrunk(t *testing.T) {
	lines := Style{}.GridTree([]string{"NAME", "DETAIL", "FILE", "STATUS"}, []GridSection{
		{Title: "Database", Status: "1 created", Rows: []GridRow{
			{State: Done, Name: "myapp", Cols: []string{"owner", "myapp_user · UTF8"}, Status: "created"},
		}},
		{Title: "Roles", Status: "2", Rows: []GridRow{
			{State: Done, Name: "myapp_user", Cols: []string{"owner", "secrets/a.txt"}, Status: "password generated"},
			{State: Done, Name: "myapp_user_readonly", Cols: []string{"read-only", "secrets/b.txt"}, Status: "password generated"},
		}},
		{Title: "Extensions", Status: "1 created", Rows: []GridRow{
			{State: Warning, Name: "vector", Cols: []string{"0.8.6"}, Status: "not created"},
		}},
	}, 90)
	got := strings.Join(lines, "\n")
	want := []string{
		"├─ Database",
		"│  └─ ✓ myapp",
		"│\n├─ Roles",
		"│  ├─ ✓ myapp_user",
		"│  └─ ✓ myapp_user_readonly",
		"│\n└─ Extensions",
		"   └─ ⚠ vector",
	}
	for _, w := range want {
		if !strings.Contains(got, w) {
			t.Errorf("missing %q in:\n%s", w, got)
		}
	}
	// Every row ends at the same column, and its middle columns start at the
	// same columns as the header's.
	head := lines[0]
	detail, file := strings.Index(head, "DETAIL"), strings.Index(head, "FILE")
	for _, l := range lines[1:] {
		if strings.TrimSpace(l) == "│" || !strings.Contains(l, "─ ✓") {
			continue
		}
		if Width(l) != Width(lines[0]) {
			t.Errorf("a row with a status ends where the header does (%d), %d: %q", Width(lines[0]), Width(l), l)
		}
		if r := []rune(l); string(r[detail:detail+1]) == " " || string(r[file:file+1]) == " " {
			t.Errorf("columns line up with the header:\n%s\n%s", head, l)
		}
	}
	if Width(lines[0]) > 90 || !strings.HasSuffix(lines[0], "STATUS") {
		t.Errorf("STATUS ends the header, within the width: %q", lines[0])
	}

	// Too narrow: the widest middle column gives up room, the status does not.
	narrow := Style{}.GridTree([]string{"NAME", "FILE", "STATUS"}, []GridSection{{Title: "Roles", Rows: []GridRow{
		{State: Done, Name: "u", Cols: []string{strings.Repeat("f", 80)}, Status: "password generated"},
	}}}, 60)
	for _, l := range narrow {
		if Width(l) > 60 {
			t.Errorf("a line is wider than 60: %d %q", Width(l), l)
		}
	}
	if !strings.HasSuffix(narrow[len(narrow)-1], "password generated") || !strings.Contains(narrow[len(narrow)-1], "…") {
		t.Errorf("the file is cut, the status kept: %q", narrow[len(narrow)-1])
	}
}
