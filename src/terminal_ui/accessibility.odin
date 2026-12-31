// Ported from xterm.js/src/browser/AccessibilityManager.ts (MIT)
// Also vscode/src/vs/workbench/contrib/terminalContrib/accessibility/browser/bufferContentTracker.ts (MIT).
// Text for screen readers: the content of the terminal, and new output as it arrives.
package terminal_ui

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:dom"
import "hc:gfx"
import "hc:terminal"

@(private)
Speech :: struct {
	row:        [2]u64, // id of the row up to which output was read out
	has_row:    bool,
	column:     int,
	quiet:      time.Tick, // of the last key: its echo is not output
	typed:      bool,
	delay:      base.Run_Once_Scheduler,
	value:      string, // of aria-valuetext, owned
	text:       dom.Accessible_Text,
	content:    Accessible_Content, // for `text`, of the last frame; made when somebody asks
	first:      int, // the buffer row of its first line
	has_content: bool,
}

@(private = "file")
MAX_ROWS_TO_READ :: 20

// The text of the terminal for an accessibility bridge. Offsets are in UTF-16 units of `text`.
Accessible_Content :: struct {
	text:            string16,
	line_starts:     []int, // of each row of the buffer
	cursor:          int,
	visible_start:   int, // what is on the screen
	visible_end:     int,
	selection_start: int,
	selection_end:   int, // == selection_start: nothing is selected
}

@(private)
speech_init :: proc(v: ^Terminal_View) {
	dom.set_attribute(v.screen, "role", "textbox")
	dom.set_attribute(v.screen, "aria-multiline", "true")
	dom.set_attribute(v.screen, "aria-label", "Terminal")
	dom.set_attribute(v.canvas, "aria-hidden", "true")
	bridge_init(v)
	base.run_once_scheduler_init(&v.speech.delay, v, proc(data: rawptr) {read_out(cast(^Terminal_View)data)}, 1000)
}

@(private)
speech_destroy :: proc(v: ^Terminal_View) {
	speech_reset(v)
	dom.set_accessible_text(v.screen, nil)
	bridge_forget(v)
	base.run_once_scheduler_destroy(&v.speech.delay)
	delete(v.speech.value, v.allocator)
}

// The name that a screen reader says, for example "Terminal 1, zsh".
view_set_accessible_name :: proc(v: ^Terminal_View, name: string) {dom.set_attribute(v.screen, "aria-label", name)}

// Free with accessible_content_destroy. Reads the whole scrollback from row `first` on at once: call it on demand, not per frame. The lines
// of the content count from `first`.
view_accessible_content :: proc(v: ^Terminal_View, first := 0, allocator := context.allocator) -> (content: Accessible_Content) {
	s := v.session
	if s == nil do return
	total := max(terminal.grid_total_rows(s) - first, 0)
	units := make([dynamic]u16, allocator)
	starts := make([]int, total + 1, allocator)
	position := terminal.session_scroll_position(s)
	cursor := terminal.grid_cursor(s)
	r, _, has_selection := terminal.session_selection_range(s)
	width :: proc(row: terminal.Row_Text, column: int) -> int {
		end := clamp(column, 0, len(row.starts) - 1)
		return len(base.string_to_utf16(row.text[:row.starts[end]], context.temp_allocator))
	}
	for y in 0 ..< total {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
		row, ok := terminal.grid_row_text(s, first + y)
		if y > 0 && !(ok && row.wrapped) do append(&units, '\n')
		starts[y] = len(units)
		if !ok do continue
		if first + y == cursor.y do content.cursor = starts[y] + width(row, cursor.x)
		if has_selection && first + y == r.start.y do content.selection_start = starts[y] + width(row, min(r.start.x, row.content))
		if has_selection && first + y == r.end.y do content.selection_end = starts[y] + width(row, min(r.end.x + 1, row.content))
		end := row.content
		if first + y == cursor.y do end = max(end, cursor.x)
		append(&units, ..base.text_units(base.string_to_utf16(terminal.row_slice(row, 0, end, false), context.temp_allocator)))
	}
	starts[total] = len(units)
	content.text, content.line_starts = string16(units[:]), starts
	content.visible_start = starts[clamp(position.offset - first, 0, total)]
	content.visible_end = starts[clamp(position.offset + position.rows - first, 0, total)]
	return
}

accessible_content_destroy :: proc(content: ^Accessible_Content, allocator := context.allocator) {
	delete(base.text_units(content.text), allocator)
	delete(content.line_starts, allocator)
	content^ = {}
}

// The visible text, for example for an accessible view. Owned by the caller.
view_visible_text :: proc(v: ^Terminal_View, allocator := context.allocator) -> string {
	if v.session == nil do return ""
	position := terminal.session_scroll_position(v.session)
	last := terminal.Position{v.session.cols - 1, position.offset + position.rows - 1}
	return terminal.grid_range_text(v.session, {{0, position.offset}, last}, allocator)
}

@(private)
speech_reset :: proc(v: ^Terminal_View) {
	t := &v.speech
	t.has_row, t.typed = false, false
	base.run_once_scheduler_cancel(&t.delay)
}

@(private)
speech_typed :: proc(v: ^Terminal_View) {
	v.speech.quiet, v.speech.typed = time.tick_now(), true
}

@(private)
speech_update :: proc(v: ^Terminal_View) {
	t := &v.speech
	bridge_forget(v)
	dom.accessible_changed(v.screen, .Value)
	dom.accessible_changed(v.screen, .Selection)
	if !v.settings.screen_reader {
		if t.has_row do speech_reset(v)
		return
	}
	if !t.has_row {
		remember(v)
		return
	}
	if !base.run_once_scheduler_is_scheduled(&t.delay) do base.run_once_scheduler_schedule(&t.delay)
}

@(private = "file")
remember :: proc(v: ^Terminal_View) {
	t := &v.speech
	r := &v.renderer
	t.has_row = r.cursor.y >= 0 && r.cursor.y < len(r.rows) && r.offset == terminal.grid_base_row(v.session)
	if t.has_row do t.row, t.column = r.rows[r.cursor.y].id, r.cursor.x
}

// The buffer row that was read last; not found once it has left the screen.
@(private = "file")
last_row :: proc(v: ^Terminal_View) -> (y: int, ok: bool) {
	for slot, i in v.renderer.rows do if slot.id == v.speech.row do return v.renderer.offset + i, true
	return
}

@(private = "file")
read_out :: proc(v: ^Terminal_View) {
	t := &v.speech
	s := v.session
	if s == nil || !v.settings.screen_reader do return
	context.allocator = v.allocator
	visible := view_visible_text(v, context.temp_allocator)
	if visible != t.value {
		delete(t.value, v.allocator)
		t.value = clone_text(visible, v.allocator)
		dom.set_attribute(v.screen, "aria-valuetext", t.value)
	}
	if !t.has_row || terminal.grid_is_alternate(s) || !v.focused {
		remember(v)
		return
	}
	if v.renderer.offset != terminal.grid_base_row(s) do return // the user reads older output
	from, ok := last_row(v)
	column := t.column
	cursor := terminal.Position{v.renderer.cursor.x, v.renderer.offset + v.renderer.cursor.y} // as drawn, like the ids of the rows
	is_echo := t.typed && time.tick_since(t.quiet) < 2 * time.Second && ok && cursor.y == from
	t.typed = false
	remember(v)
	if is_echo do return
	if !ok || cursor.y - from > MAX_ROWS_TO_READ {
		dom.announce(v.doc, "Too much output to announce, navigate to rows manually to read", true)
		return
	}
	if cursor.y < from || cursor.y == from && cursor.x <= column do return
	text := terminal.grid_range_text(s, {{column, from}, {max(cursor.x - 1, 0), cursor.y}}, context.temp_allocator)
	text = strings.trim_space(text)
	if text != "" do dom.announce(v.doc, text, true)
}

@(private)
speech_command_finished :: proc(v: ^Terminal_View, c: ^terminal.Command) {
	if !v.settings.screen_reader || !v.focused do return
	if code, ok := c.exit_code.?; ok && code != 0 do dom.announce(v.doc, fmt.tprintf("Command failed, exit code %d", code))
}

// ---- the terminal as a text field, for dom.set_accessible_text ----

// Older rows are left out: every change of the terminal reads all of them again.
@(private = "file")
MAX_BRIDGE_ROWS :: 1000

@(private = "file")
bridge_init :: proc(v: ^Terminal_View) {
	v.speech.text = {
		data = v,
		info = proc(data: rawptr) -> gfx.Accessible_Text_Info {
			c := bridge_content(cast(^Terminal_View)data)
			i := gfx.Accessible_Text_Info{length = len(c.text), start = c.cursor, end = c.cursor, visible_start = c.visible_start, visible_end = c.visible_end}
			if c.selection_end > c.selection_start do i.start, i.end = c.selection_start, c.selection_end
			return i
		},
		slice = proc(data: rawptr, start, end: int, allocator: runtime.Allocator) -> string16 {
			return base.text_clone_utf16(bridge_content(cast(^Terminal_View)data).text[start:end], allocator)
		},
		line_at = proc(data: rawptr, offset: int) -> int {return line_of(bridge_content(cast(^Terminal_View)data), offset)},
		line = proc(data: rawptr, line: int) -> (start, end: int, ok: bool) {
			c := bridge_content(cast(^Terminal_View)data)
			if line < 0 || line + 1 >= len(c.line_starts) do return
			return c.line_starts[line], c.line_starts[line + 1], true
		},
		bounds = bridge_bounds,
		offset_at = proc(data: rawptr, x, y: f64) -> (int, bool) {
			v := cast(^Terminal_View)data
			if v.session == nil do return 0, false
			c := bridge_content(v)
			sync_origin(v)
			p, _ := terminal.session_position_at(v.session, {f32(x), f32(y)})
			line := p.y - v.speech.first
			if line < 0 || line + 1 >= len(c.line_starts) do return 0, false
			row, ok := terminal.grid_row_text(v.session, p.y)
			if !ok do return 0, false
			units := base.utf16_length(row.text[:row.starts[clamp(p.x, 0, len(row.starts) - 1)]])
			return min(c.line_starts[line] + units, max(c.line_starts[line + 1] - 1, c.line_starts[line])), true
		},
		select = proc(data: rawptr, start, end: int) {
			v := cast(^Terminal_View)data
			if v.session == nil do return
			terminal.session_clear_selection(v.session)
			if end <= start do return
			c := bridge_content(v)
			a, b := cell_of(v, c, start), cell_of(v, c, end - 1)
			terminal.session_select_range(v.session, {a, b})
		},
		replace = proc(data: rawptr, text: string16, all: bool) {
			v := cast(^Terminal_View)data
			if v.session != nil && !all do terminal.session_handle_text(v.session, text)
		},
	}
	dom.set_accessible_text(v.screen, &v.speech.text)
}

@(private = "file")
bridge_forget :: proc(v: ^Terminal_View) {
	if !v.speech.has_content do return
	accessible_content_destroy(&v.speech.content, v.allocator)
	v.speech.has_content = false
}

@(private = "file")
bridge_content :: proc(v: ^Terminal_View) -> Accessible_Content {
	t := &v.speech
	if !t.has_content && v.session != nil {
		t.first = max(0, min(terminal.grid_total_rows(v.session) - MAX_BRIDGE_ROWS, terminal.session_scroll_position(v.session).offset))
		t.content = view_accessible_content(v, t.first, v.allocator)
		t.has_content = true
	}
	return t.content
}

@(private = "file")
line_of :: proc(c: Accessible_Content, offset: int) -> int {
	low, high := 0, max(len(c.line_starts) - 2, 0)
	for low < high {
		middle := (low + high + 1) / 2
		if c.line_starts[middle] <= offset do low = middle
		else do high = middle - 1
	}
	return low
}

// The cell of the buffer that shows the unit at `offset`.
@(private = "file")
cell_of :: proc(v: ^Terminal_View, c: Accessible_Content, offset: int) -> terminal.Position {
	line := line_of(c, offset)
	y := v.speech.first + line
	row, ok := terminal.grid_row_text(v.session, y)
	if !ok do return {0, y}
	rest := offset - c.line_starts[line]
	for x in 0 ..< len(row.starts) - 1 {
		width := base.utf16_length(row.text[row.starts[x]:row.starts[x + 1]])
		if rest < width do return {x, y}
		rest -= width
	}
	return {max(len(row.starts) - 2, 0), y}
}

@(private = "file")
bridge_bounds :: proc(data: rawptr, start, end: int) -> (box: dom.Box, ok: bool) {
	v := cast(^Terminal_View)data
	c := bridge_content(v)
	if v.session == nil || len(c.line_starts) < 2 do return
	position := terminal.session_scroll_position(v.session)
	a, b := cell_of(v, c, start), cell_of(v, c, max(end - 1, start))
	if b.y < position.offset || a.y >= position.offset + position.rows do return
	top, bottom := max(a.y, position.offset), min(b.y, position.offset + position.rows - 1)
	origin := grid_origin(v)
	width, height := f64(v.fonts.cell.x) / f64(v.fonts.scale), f64(v.fonts.cell.y) / f64(v.fonts.scale)
	box = {f64(origin.x), f64(origin.y) + f64(top - position.offset) * height, f64(v.session.cols) * width, f64(bottom - top + 1) * height}
	if a.y == b.y {
		box.x += f64(a.x) * width
		box.w = max(f64(b.x - a.x + 1) * width, 1) if end > start else 1
	}
	return box, true
}
