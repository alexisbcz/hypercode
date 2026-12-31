// Ported from vscode/src/vs/workbench/contrib/terminalContrib/stickyScroll/browser/terminalStickyScrollOverlay.ts (MIT)
// The prompt and command line of the output at the top of the view, when they are scrolled away.
package terminal_ui

import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:terminal"

@(private)
Sticky :: struct {
	header:   ^dom.Element,
	canvas:   ^dom.Element,
	overlay:  ^dom.Element,
	rows:     [dynamic]Row_Drawing,
	hashes:   [dynamic]u64,
	cols:     int,
	command:  string, // id, owned
	visible:  bool,
	show:     base.Timeout_Timer,
	waiting:  bool,
	hover:    base.Disposable,
}

@(private = "file")
SHARE_OF_VIEW :: 0.4
@(private = "file")
SHOW_DELAY :: 100 // ms

@(private)
sticky_init :: proc(v: ^Terminal_View) {
	t := &v.sticky
	t.rows.allocator, t.hashes.allocator = v.allocator, v.allocator
	t.header = child(v.root, "div", "terminal-sticky-scroll")
	t.canvas = child(t.header, "canvas", "terminal-sticky-canvas")
	t.overlay = child(t.header, "div", "hover-overlay")
	dom.set_attribute(t.overlay, "role", "button")
	dom.set_attribute(t.overlay, "aria-label", "Navigate to Command")
	dom.canvas_set_painter(t.canvas, v, paint_sticky)
	on :: proc(v: ^Terminal_View, type: dom.Event_Type, call: proc(data: rawptr, e: ^dom.Event)) {
		base.store_add(&v.store, dom.add_listener(v.sticky.overlay, type, v, call))
	}
	on(v, .Mouse_Down, proc(data: rawptr, e: ^dom.Event) {
		dom.stop_immediate_propagation(e)
		dom.prevent_default(e)
	})
	on(v, .Click, proc(data: rawptr, _: ^dom.Event) {
		view := cast(^Terminal_View)data
		c := find_command(view, view.sticky.command)
		if c == nil do return
		context.allocator = view.allocator
		reveal_command(view, c)
		view_focus(view)
	})
	on(v, .Contextmenu, proc(data: rawptr, e: ^dom.Event) {
		dom.stop_immediate_propagation(e)
		dom.prevent_default(e)
		send_event(cast(^Terminal_View)data, Open_Menu{e.client_x, e.client_y, true})
	})
	if hover := base_ui.get_base_layer_hover_delegate(); hover.setup_delayed_hover_at_mouse != nil {
		UP, DOWN :: "⌘↑" when ODIN_OS == .Darwin else "Ctrl+UpArrow", "⌘↓" when ODIN_OS == .Darwin else "Ctrl+DownArrow"
		title := "Navigate to Command" if v.settings.no_key_bindings else "Navigate to Command\nScroll to Previous Command (" + UP + ")\nScroll to Next Command (" + DOWN + ")"
		t.hover = hover.setup_delayed_hover_at_mouse(hover.data, t.overlay, {options = {content = title}}, {})
	}
}

@(private)
sticky_destroy :: proc(v: ^Terminal_View) {
	t := &v.sticky
	base.dispose(&t.hover)
	base.timeout_timer_destroy(&t.show)
	dom.canvas_set_painter(t.canvas, nil, nil)
	sticky_clear(v)
	delete(t.rows)
	delete(t.hashes)
	delete(t.command, v.allocator)
}

// Forgets the drawings; they come back with the next frame.
@(private)
sticky_clear :: proc(v: ^Terminal_View) {
	t := &v.sticky
	for &row in t.rows do row_drawing_destroy(&row, v.allocator)
	clear(&t.rows)
	clear(&t.hashes)
	if !v.destroyed do dom.canvas_commit(t.canvas)
}

@(private)
sticky_hide :: proc(v: ^Terminal_View) {
	t := &v.sticky
	base.timeout_timer_cancel(&t.show)
	t.waiting = false
	if !t.visible do return
	t.visible = false
	dom.remove_class(t.header, "visible")
}

@(private)
sticky_update :: proc(v: ^Terminal_View) {
	if !update(v) do sticky_hide(v)
}

// False = nothing to show.
@(private = "file")
update :: proc(v: ^Terminal_View) -> bool {
	t := &v.sticky
	s := v.session
	if !v.settings.sticky_scroll || terminal.grid_is_alternate(s) do return false
	top := v.renderer.offset
	c := terminal.commands_for_row(s, top)
	if c == nil || is_ignored(v, c) do return false
	is_partial := c == s.commands.current
	if is_partial && terminal.commands_executing(s) == nil do return false
	line := terminal.marker_line(c.start) or_return
	if c.prompt_start.ref != nil do terminal.marker_line(c.prompt_start) or_return // trimmed from the scrollback

	prompt_rows := terminal.command_prompt_row_count(s, c)
	all_rows := prompt_rows + terminal.command_row_count(c) - 1
	start := line - (prompt_rows - 1)
	if top <= start do return false
	end, has_end := terminal.marker_line(c.end)
	if is_partial do has_end = false
	// Rows above the terminal are left out instead of being clipped.
	skipped := max(top - end + 1, 0) if has_end else 0
	limit := min(clamp(v.settings.sticky_max_lines, 1, 10), int(f64(s.rows) * SHARE_OF_VIEW))
	count := min(all_rows, limit) - skipped
	if count <= 0 do return false

	cursor := terminal.grid_cursor(s)
	base_row := terminal.grid_base_row(s)
	if is_partial && top == base_row && cursor.y == base_row + s.rows - 1 {
		// A pager such as less or git log would lose its first row.
		if row, ok := terminal.grid_row_text(s, cursor.y); ok {
			if cursor.x == 1 && strings.has_prefix(row.text, ":") || cursor.x == 5 && strings.has_prefix(row.text, "(END)") do return false
		}
	}

	if !build_rows(v, start + skipped, count, count < all_rows) && is_partial do return false

	if t.command != c.id {
		delete(t.command, v.allocator)
		t.command = clone_text(c.id, v.allocator)
	}
	// The header moves up when the next command arrives, so that it never covers it.
	overlap := 0
	if has_end do overlap = max(0, top + count - min(end, cursor.y))
	height := row_height(v)
	dom.style_set_px(t.header, .Top, v.renderer.top - f64(overlap) * height)
	dom.style_set_px(t.canvas, .Height, f64(count) * height)
	dom.style_set_px(t.canvas, .Width, f64(s.cols) * f64(v.fonts.cell.x) / f64(v.fonts.scale))
	if !t.visible && !t.waiting {
		t.waiting = true
		base.timeout_timer_cancel_and_set(&t.show, v, proc(data: rawptr) {
			view := cast(^Terminal_View)data
			view.sticky.waiting, view.sticky.visible = false, true
			dom.add_class(view.sticky.header, "visible")
		}, SHOW_DELAY)
	}
	return true
}

@(private = "file")
is_ignored :: proc(v: ^Terminal_View, c: ^terminal.Command) -> bool {
	line := strings.trim_space(c.command_line)
	if line == "" do return false
	name := line
	if space := strings.index_any(line, " \t"); space >= 0 do name = line[:space]
	for ignored in v.settings.sticky_ignored_commands do if ignored == name || ignored == line do return true
	return false
}

// Keeps rows that look the same. Returns whether any of them has text.
@(private = "file")
build_rows :: proc(v: ^Terminal_View, start, count: int, is_truncated: bool) -> (has_text: bool) {
	t := &v.sticky
	if len(t.rows) != count || t.cols != v.session.cols {
		sticky_clear(v)
		resize(&t.rows, count)
		resize(&t.hashes, count)
		t.cols = v.session.cols
	}
	style := Row_Style{background = v.colors.sticky_background, minimum_contrast = 1}
	for i in 0 ..< count {
		cells, ok := buffer_row(v, start + i)
		if !ok do continue
		last := -1
		for cell, x in cells do if cell.text != "" && cell.text != " " {
			last = x
			has_text = true
		}
		if is_truncated && i == count - 1 && len(cells) > 0 {
			x := min(last + 2, len(cells) - 1)
			cells[x] = {text = "…", width = 1, fg = v.renderer.foreground, bg = v.renderer.background, underline_color = v.renderer.foreground}
		}
		row := terminal.Frame_Row{y = i, cells = cells}
		hash := row_hash(&v.fonts, &row, &style)
		if hash == t.hashes[i] do continue
		t.hashes[i] = hash
		row_drawing_destroy(&t.rows[i], v.allocator)
		t.rows[i] = row_build(&v.fonts, &row, &style, v.allocator)
		dom.canvas_commit(t.canvas)
	}
	return
}

@(private = "file")
paint_sticky :: proc(data: rawptr, c: ^dom.Canvas_Context) {
	v := cast(^Terminal_View)data
	scale := v.fonts.scale
	box := dom.get_bounding_client_rect(c.el)
	push_translation(c.out, {c.x + snap(f32(box.x), scale) - f32(box.x), c.y + snap(f32(box.y), scale) - f32(box.y)})
	height := f32(row_height(v))
	for row, y in v.sticky.rows {
		paint_commands(c.out, row.background, {0, f32(y) * height})
		paint_commands(c.out, row.text, {0, f32(y) * height})
		paint_commands(c.out, row.blinking, {0, f32(y) * height})
	}
	append(c.out, gfx.Cmd_Pop_Transform{})
}
