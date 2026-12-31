// Ported from xterm.js/src/common/public/BufferApiView.ts and BufferLineApiView.ts (MIT)
// Random access to the grid as text: rows, logical (unwrapped) lines, and markers that follow a line through scrolling,
// reflow and history pruning. Rows are "screen" rows: 0 is the oldest row of the scrollback of the active screen.
// This is for features that read a few rows. Drawing uses frame.odin.
package hc_terminal

import "base:runtime"
import "core:unicode/utf8"
import "hc:ghostty"

Position :: struct {
	x, y: int, // y is a screen row
}

// Cells from start up to and including end.
Range :: struct {
	start, end: Position,
}

// Text of one row. `starts[x]` is the byte offset of the cell in column x, `starts[cols]` is the length of `text`.
// A cell without content is a space; the tail of a wide character is empty.
Row_Text :: struct {
	text:    string,
	starts:  []int,
	content: int,  // columns up to the last cell with content
	wrapped: bool, // continues the row above
}

// Consecutive rows as one string, without the padding at the end.
Line_Text :: struct {
	text:   string,
	cells:  []Position, // the cell of every byte, plus one entry for the end
	first:  int,
	last:   int,
}

@(private)
get :: proc(t: ghostty.Terminal, data: ghostty.Terminal_Data, $T: typeid) -> (value: T) {
	ghostty.terminal_get(t, data, &value)
	return
}

@(private)
get_string :: proc(t: ghostty.Terminal, data: ghostty.Terminal_Data) -> string {
	return ghostty.from_string(get(t, data, ghostty.String))
}

@(private)
point :: proc(tag: ghostty.Point_Tag, x, y: int) -> (p: ghostty.Point) {
	p.tag = tag
	p.value.coordinate = {u16(max(x, 0)), u32(max(y, 0))}
	return
}

grid_columns :: proc(s: ^Session) -> int {return int(get(s.vt, .Cols, u16))}
grid_rows :: proc(s: ^Session) -> int {return int(get(s.vt, .Rows, u16))}
grid_total_rows :: proc(s: ^Session) -> int {return int(get(s.vt, .Total_Rows, uint))}
// First row of the active area.
grid_base_row :: proc(s: ^Session) -> int {return int(get(s.vt, .Scrollback_Rows, uint))}
// First visible row.
grid_viewport_row :: proc(s: ^Session) -> int {return int(get(s.vt, .Scrollbar, ghostty.Terminal_Scrollbar).offset)}
grid_is_alternate :: proc(s: ^Session) -> bool {return get(s.vt, .Active_Screen, ghostty.Terminal_Screen) == .Alternate}

grid_cursor :: proc(s: ^Session) -> Position {
	return {int(get(s.vt, .Cursor_X, u16)), grid_base_row(s) + int(get(s.vt, .Cursor_Y, u16))}
}

@(private)
cell_ref :: proc(s: ^Session, x, y: int) -> (ref: ghostty.Grid_Ref, ok: bool) {
	if x < 0 || y < 0 do return
	ok = ghostty.terminal_grid_ref(s.vt, point(.Screen, x, y), &ref) == .Success
	return
}

grid_row_is_wrapped :: proc(s: ^Session, y: int) -> bool {
	ref, ok := cell_ref(s, 0, y)
	if !ok do return false
	row: ghostty.Row
	wrapped: bool
	ghostty.grid_ref_row(&ref, &row)
	ghostty.row_get(row, .Wrap_Continuation, &wrapped)
	return wrapped
}

// First and last row of the logical line that contains row y, at most `limit` rows away from it.
grid_logical_line :: proc(s: ^Session, y: int, limit := max(int)) -> (first, last: int) {
	first, last = y, y
	for y - first < limit && first > 0 && grid_row_is_wrapped(s, first) do first -= 1
	total := grid_total_rows(s)
	for last - y < limit && last + 1 < total && grid_row_is_wrapped(s, last + 1) do last += 1
	return
}

grid_row_text :: proc(s: ^Session, y: int, allocator := context.temp_allocator) -> (row: Row_Text, ok: bool) {
	cols := grid_columns(s)
	if _, exists := cell_ref(s, 0, y); !exists do return
	bytes := make([dynamic]u8, 0, cols + 16, allocator)
	starts := make([]int, cols + 1, allocator)
	for x in 0 ..< cols {
		starts[x] = len(bytes)
		ref := cell_ref(s, x, y) or_continue
		cell: ghostty.Cell
		ghostty.grid_ref_cell(&ref, &cell)
		wide: ghostty.Cell_Wide
		ghostty.cell_get(cell, .Wide, &wide)
		if wide == .Spacer_Tail || wide == .Spacer_Head do continue
		if append_cell_text(&bytes, &ref, cell) {
			row.content = x + (2 if wide == .Wide else 1)
		} else {
			append(&bytes, ' ')
		}
	}
	starts[cols] = len(bytes)
	row.content = min(row.content, cols)
	row.text = string(bytes[:])
	row.starts = starts
	row.wrapped = grid_row_is_wrapped(s, y)
	return row, true
}

@(private = "file")
append_cell_text :: proc(bytes: ^[dynamic]u8, ref: ^ghostty.Grid_Ref, cell: ghostty.Cell) -> bool {
	tag: ghostty.Cell_Content_Tag
	ghostty.cell_get(cell, .Content_Tag, &tag)
	if tag != .Codepoint && tag != .Codepoint_Grapheme do return false
	if tag == .Codepoint_Grapheme {
		buffer: [32]u32
		points := buffer[:]
		count: uint
		result := ghostty.grid_ref_graphemes(ref, &buffer[0], len(buffer), &count)
		if result == .Out_Of_Space {
			points = make([]u32, int(count), context.temp_allocator)
			result = ghostty.grid_ref_graphemes(ref, raw_data(points), count, &count)
		}
		if result != .Success || count == 0 do return false
		for cp in points[:count] do append_rune(bytes, rune(cp))
		return true
	}
	cp: u32
	ghostty.cell_get(cell, .Codepoint, &cp)
	if cp == 0 do return false
	append_rune(bytes, rune(cp))
	return true
}

@(private)
append_rune :: proc(bytes: ^[dynamic]u8, r: rune) {
	encoded, n := utf8.encode_rune(r)
	append(bytes, ..encoded[:n])
}

// Text of the cells in columns start ..< end. `trim` leaves out cells without content at the end of the row.
row_slice :: proc(row: Row_Text, start := 0, end := max(int), trim := true) -> string {
	last := min(end, len(row.starts) - 1)
	if trim do last = min(last, row.content)
	first := clamp(start, 0, len(row.starts) - 1)
	if last <= first do return ""
	return row.text[row.starts[first]:row.starts[last]]
}

// Joins the rows first ..= last. Rows that are followed by a wrapped row keep their full width.
grid_line_text :: proc(s: ^Session, first, last: int, allocator := context.temp_allocator) -> Line_Text {
	bytes := make([dynamic]u8, allocator)
	cells := make([dynamic]Position, allocator)
	end := Position{0, first}
	for y in first ..= last {
		row := grid_row_text(s, y, context.temp_allocator) or_break
		count := row.content
		if y < last && grid_row_is_wrapped(s, y + 1) do count = max(count, wrap_column(row))
		for x in 0 ..< count {
			for _ in row.starts[x] ..< row.starts[x + 1] do append(&cells, Position{x, y})
		}
		append(&bytes, row.text[:row.starts[count]])
		end = {count, y}
	}
	append(&cells, end)
	return {string(bytes[:]), cells[:], first, last}
}

// A row that wraps early because a wide character did not fit ends with an empty cell that is not part of the text.
@(private)
wrap_column :: proc(row: Row_Text) -> int {
	cols := len(row.starts) - 1
	return cols - 1 if cols > 0 && row.starts[cols - 1] == row.starts[cols] && row.content < cols else cols
}

// Cells covered by the bytes start ..< end.
line_text_range :: proc(line: Line_Text, start, end: int) -> Range {
	first := line.cells[clamp(start, 0, len(line.cells) - 1)]
	last := line.cells[clamp(end - 1, 0, len(line.cells) - 1)]
	return {first, last}
}

range_contains :: proc(r: Range, p: Position) -> bool {
	if p.y < r.start.y || p.y > r.end.y do return false
	if p.y == r.start.y && p.x < r.start.x do return false
	return p.y != r.end.y || p.x <= r.end.x
}

grid_cell_style :: proc(s: ^Session, x, y: int) -> (style: ghostty.Style, ok: bool) {
	ref := cell_ref(s, x, y) or_return
	ok = ghostty.grid_ref_style(&ref, &style) == .Success
	return
}

// Text of a selection-like range of cells, with one '\n' between logical lines.
grid_range_text :: proc(s: ^Session, r: Range, allocator := context.allocator) -> string {
	bytes := make([dynamic]u8, allocator)
	for y in r.start.y ..= r.end.y {
		row := grid_row_text(s, y) or_break
		if y > r.start.y && !row.wrapped do append(&bytes, '\n')
		start := r.start.x if y == r.start.y else 0
		end := r.end.x + 1 if y == r.end.y else max(int)
		append(&bytes, row_slice(row, start, end))
	}
	return string(bytes[:])
}

// ---------------------------------------------------------------------------------------------------------------------
// Markers

// Follows a cell. The zero value is "no marker".
Marker :: struct {
	ref: ghostty.Tracked_Grid_Ref,
}

@(private)
marker_create :: proc(s: ^Session, y: int, x := 0) -> (m: Marker) {
	if y >= 0 do ghostty.terminal_grid_ref_track(s.vt, point(.Screen, x, y), &m.ref)
	return
}

@(private)
marker_at_cursor :: proc(s: ^Session) -> Marker {
	return marker_create(s, grid_cursor(s).y)
}

@(private)
marker_destroy :: proc(m: ^Marker) {
	if m.ref != nil do ghostty.tracked_grid_ref_free(m.ref)
	m^ = {}
}

@(private)
marker_clone :: proc(s: ^Session, m: Marker, offset := 0) -> Marker {
	line, ok := marker_line(m)
	return marker_create(s, line + offset) if ok else {}
}

// Screen row of the marker. Not ok when it was never set or its line left the scrollback.
marker_line :: proc(m: Marker) -> (line: int, ok: bool) {
	if m.ref == nil || !ghostty.tracked_grid_ref_has_value(m.ref) do return
	coordinate: ghostty.Point_Coordinate
	if ghostty.tracked_grid_ref_point(m.ref, .Screen, &coordinate) != .Success do return
	return int(coordinate.y), true
}

@(private)
clone_string :: proc(s: string, allocator: runtime.Allocator) -> string {
	bytes := make([]u8, len(s), allocator)
	copy(bytes, s)
	return string(bytes)
}

@(private)
replace_string :: proc(target: ^string, value: string, allocator: runtime.Allocator) {
	fresh := clone_string(value, allocator)
	delete(target^, allocator)
	target^ = fresh
}
