package ui

import "strings"

// GridSection is one group of a grid tree: a heading, a status for the whole
// group (a count, "2 created"), and its rows.
type GridSection struct {
	Title, Status string
	Rows          []GridRow
}

// GridRow is one leaf of a grid tree: its state mark, its name, its middle
// columns and its status, which is drawn right-aligned in the last column.
type GridRow struct {
	State  State
	Name   string
	Cols   []string
	Status string
}

// GridTree draws sections as one tree with one column grid shared by every
// row (design.md D-122): the names, then one column per header after the
// first, the status right-aligned under the last. The trunk runs unbroken
// from the first section to the last, through a spacer line between them,
// so the groups read as one tree rather than separate lists.
//
// headers names the columns: NAME, the middle columns, STATUS. width is the
// widest a line may be (0 for 100). The grid is as wide as its content up to
// that, and every row's status ends at the same column.
func (s Style) GridTree(headers []string, secs []GridSection, width int) []string {
	if width <= 0 {
		width = 100
	}
	// The middle columns' headers: everything between NAME and STATUS.
	var mids []string
	if len(headers) > 2 {
		mids = headers[1 : len(headers)-1]
	}
	middle := len(mids)

	// The name column: the trunk and branch (6 cells), the mark and a space
	// (2), the name. A section's title starts 3 cells in.
	const rowLead, titleLead = 6, 3
	nameW := 0
	for _, sec := range secs {
		nameW = max(nameW, titleLead+Width(sec.Title))
		for _, r := range sec.Rows {
			nameW = max(nameW, rowLead+2+Width(r.Name))
		}
	}
	colW := make([]int, middle)
	for i, h := range mids {
		colW[i] = Width(h)
	}
	statusW := 0
	if len(headers) > 1 {
		statusW = Width(headers[len(headers)-1])
	}
	for _, sec := range secs {
		statusW = max(statusW, Width(sec.Status))
		for _, r := range sec.Rows {
			for i := 0; i < middle && i < len(r.Cols); i++ {
				colW[i] = max(colW[i], Width(r.Cols[i]))
			}
			statusW = max(statusW, Width(r.Status))
		}
	}

	// The grid is as wide as its content, up to width: the status column
	// then sits at the same edge on every row. Content wider than that takes
	// room from the widest middle column (a long file path), never from the
	// status, which is the part a reader scans for.
	natural := nameW + 3 + statusW
	for _, w := range colW {
		natural += 2 + w
	}
	if over := natural - width; over > 0 && middle > 0 {
		widest := 0
		for i, w := range colW {
			if w > colW[widest] {
				widest = i
			}
		}
		colW[widest] = max(Width(mids[widest]), colW[widest]-over)
		natural -= over
	}
	width = min(width, natural)

	line := func(name string, cols []string, status string, paint func(string) string) string {
		var b strings.Builder
		b.WriteString(Pad(name, nameW))
		for i := 0; i < middle; i++ {
			b.WriteString("  ")
			v := ""
			if i < len(cols) {
				v = cols[i]
			}
			b.WriteString(Pad(Truncate(v, colW[i]), colW[i]))
		}
		left := strings.TrimRight(b.String(), " ")
		if status == "" {
			return fit(left, width)
		}
		gap := width - Width(left) - Width(status)
		if gap < 3 {
			gap = 3
		}
		return fit(left+strings.Repeat(" ", gap)+paint(status), width)
	}

	var out []string
	if len(headers) > 0 {
		head := make([]string, middle)
		for i, h := range mids {
			head[i] = s.Dim(h)
		}
		status := ""
		if len(headers) > 1 {
			status = headers[len(headers)-1]
		}
		out = append(out, line(strings.Repeat(" ", rowLead+2)+s.Dim(headers[0]), head, status, s.Dim))
	}
	for i, sec := range secs {
		last := i == len(secs)-1
		branch, trunk := "├─ ", "│  "
		if last {
			branch, trunk = "└─ ", "   "
		}
		if i > 0 {
			out = append(out, s.Dim("│"))
		}
		out = append(out, line(s.Dim(branch)+s.Bold(sec.Title), nil, sec.Status, s.Dim))
		for j, r := range sec.Rows {
			leaf := "├─ "
			if j == len(sec.Rows)-1 {
				leaf = "└─ "
			}
			name := s.Dim(trunk+leaf) + s.Icon(r.State, 0) + " " + r.Name
			cols := make([]string, len(r.Cols))
			for k, c := range r.Cols {
				cols[k] = s.Dim(c)
			}
			paint := s.Dim
			switch r.State {
			case Warning, Skipped:
				paint = s.Yellow
			case Failed:
				paint = s.Red
			}
			out = append(out, line(name, cols, r.Status, paint))
		}
	}
	return out
}
