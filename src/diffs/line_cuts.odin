// Ported from pierre/packages/diffs/src/rows/LineCuts.ts (Apache-2.0)
// Cuts long lines off: how much of a line shows, and which lines the user expanded. The row is built in the DOM layer from
// Line_Cell.cut_length.
package diffs

import "base:runtime"

// The lines one expand button expands, by line number; 0 = none. An unchanged line of a diff has a number on each side.
Line_Expansion :: struct {
	addition_line_number: int,
	deletion_line_number: int,
}

// Zero value: ready, cuts nothing.
Line_Cuts :: struct {
	limit:        int, // 0 and INFINITE_LINES: nothing is cut
	expanded:     [Selection_Side]map[int]struct {},
	has_cut_rows: bool, // whether the last layout, or the one under way, was given a cut-off row
}

// Forgets every expanded line and frees the memory.
line_cuts_destroy :: proc(c: ^Line_Cuts) {
	for &set in c.expanded do delete(set)
	c^ = {limit = c.limit}
}

// Forgets every expanded line.
line_cuts_clear :: proc(c: ^Line_Cuts) {
	for &set in c.expanded do clear(&set)
}

// Called by a layout before it builds its rows.
line_cuts_start_layout :: proc(c: ^Line_Cuts) {
	c.has_cut_rows = false
}

line_cuts_expand :: proc(c: ^Line_Cuts, target: Line_Expansion) {
	for &set in c.expanded do if set.allocator.procedure == nil do set.allocator = runtime.heap_allocator()
	if target.addition_line_number > 0 do c.expanded[.Additions][target.addition_line_number] = {}
	if target.deletion_line_number > 0 do c.expanded[.Deletions][target.deletion_line_number] = {}
}

// Borrowed; valid as long as `c`.
line_cuts_expanded_lines :: proc(c: ^Line_Cuts) -> Expanded_Line_Sets {
	return {.Deletions = &c.expanded[.Deletions], .Additions = &c.expanded[.Additions]}
}

// Line_Cell.cut_length for a line: -1 when it fits or was expanded.
line_cuts_length :: proc(c: ^Line_Cuts, text: string16, side: Selection_Side, line_number: int) -> int {
	visible, cut := cut_line_length(text, c.limit)
	if !cut || line_number in c.expanded[side] do return -1
	c.has_cut_rows = true
	return visible
}

// How many units of a line show when it is longer than `limit`. `cut` is false when the whole line shows. The line break at
// the end does not count. A limit of 0 cuts nothing.
cut_line_length :: proc(text: string16, limit: int) -> (visible: int, cut: bool) #no_bounds_check {
	if limit <= 0 || len(text) <= limit do return
	if len(clean_last_newline(text)) <= limit do return
	// Never end on the first half of an emoji.
	last := text[limit - 1]
	return limit - 1 if last >= 0xD800 && last <= 0xDBFF else limit, true
}
