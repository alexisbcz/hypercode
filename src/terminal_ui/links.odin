// Ported from vscode/src/vs/workbench/contrib/terminalContrib/links/browser/{terminalLink,terminalLinkManager}.ts and terminal/browser/widgets/terminalHoverWidget.ts (MIT)
// Links under the pointer: underline, hand, tooltip, and the click with cmd.
package terminal_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:terminal"

@(private)
Link_State :: struct {
	active:        bool,
	range:         terminal.Range, // buffer rows
	covered:       string, // the text of the cells, owned; the link is gone when it changes
	confident:     bool,   // not just a word to search for
	modifier_down: bool,
	pressed:       bool,   // the click began on a link
	pressed_at:    terminal.Position,

	pending:       bool,   // paths at the pointer are being looked up
	inside:        bool,
	position:      gfx.Vec2, // of the pointer
	origin:        gfx.Vec2, // where the delay of the tooltip began
	delay:         base.Timeout_Timer,
	tooltip:       Maybe(base_ui.Shown_Hover),
	overlays:      [dynamic]^dom.Element, // over the cells of the link while there is a tooltip
}

@(private)
links_init :: proc(v: ^Terminal_View) {v.links.overlays.allocator = v.allocator}

@(private)
links_destroy :: proc(v: ^Terminal_View) {
	link_leave(v)
	base.timeout_timer_destroy(&v.links.delay)
	delete(v.links.overlays)
}

@(private = "file")
is_modifier :: proc(v: ^Terminal_View, mods: gfx.Modifiers) -> bool {
	return .Alt in mods if v.settings.links_open_with_alt else .Meta in mods
}

@(private)
link_modifiers_changed :: proc(v: ^Terminal_View, mods: gfx.Modifiers) {
	down := is_modifier(v, mods)
	if v.links.modifier_down == down do return
	v.links.modifier_down = down
	if !v.links.active do return
	update_pointer(v, mods)
	dom.canvas_commit(v.canvas)
}

@(private)
link_move :: proc(v: ^Terminal_View, e: ^dom.Event) {
	l := &v.links
	l.position, l.inside = mouse_position(e), true
	link_modifiers_changed(v, e.mods)
	find_link(v)
	if l.active && l.confident && l.tooltip == nil {
		// The delay starts again when the pointer moves on.
		slack := 2 * v.fonts.scale
		if abs(l.position.x - l.origin.x) > slack || abs(l.position.y - l.origin.y) > slack do start_delay(v)
	}
}

@(private = "file")
start_delay :: proc(v: ^Terminal_View) {
	v.links.origin = v.links.position
	base.timeout_timer_cancel_and_set(&v.links.delay, v, proc(data: rawptr) {show_tooltip(cast(^Terminal_View)data)}, v.settings.hover_delay)
}

// Finds out which link is under the pointer now.
@(private = "file")
find_link :: proc(v: ^Terminal_View) {
	l := &v.links
	s := v.session
	p, inside := terminal.session_position_at(s, l.position)
	if !inside {
		link_leave(v, true)
		return
	}
	if l.active && terminal.range_contains(l.range, p) && !l.pending do return
	link, ok, pending := terminal.session_link_at(s, p)
	l.pending = pending
	if !ok {
		if l.active do link_leave(v, true)
		return
	}
	if l.active && l.range == link.range do return
	link_leave(v, true)
	l.active, l.range, l.confident = true, link.range, link.type != .Search
	l.covered = terminal.grid_range_text(s, l.range, v.allocator)
	if l.confident do start_delay(v)
	dom.canvas_commit(v.canvas)
}

// terminal.Links_Checked: paths were looked up.
@(private)
link_checked :: proc(v: ^Terminal_View) {
	if !v.links.pending || !v.links.inside || v.session == nil do return
	find_link(v)
}

// The pointer left the link, or the link moved away. A tooltip stays while the pointer goes into it.
@(private)
link_leave :: proc(v: ^Terminal_View, by_pointer := false) {
	l := &v.links
	base.timeout_timer_cancel(&l.delay)
	if !by_pointer do links_hide_tooltip(v)
	if !l.active do return
	l.active = false
	delete(l.covered, v.allocator)
	l.covered = ""
	if !v.destroyed do dom.canvas_commit(v.canvas)
}

// After each frame: does the link still say the same?
@(private)
link_rows_changed :: proc(v: ^Terminal_View) {
	l := &v.links
	if !l.active do return
	if terminal.grid_range_text(v.session, l.range, context.temp_allocator) == l.covered do return
	link_leave(v)
	if l.inside do find_link(v)
}

@(private)
link_press :: proc(v: ^Terminal_View, e: ^dom.Event) -> bool {
	l := &v.links
	l.pressed = false
	if !is_modifier(v, e.mods) do return false
	p := terminal.session_position_at(v.session, mouse_position(e)) or_return
	link, ok, _ := terminal.session_link_at(v.session, p)
	if !ok do return false
	l.pressed, l.pressed_at = true, link.range.start
	return true
}

@(private)
link_release :: proc(v: ^Terminal_View, e: ^dom.Event) -> bool {
	l := &v.links
	if !l.pressed do return false
	l.pressed = false
	p, inside := terminal.session_position_at(v.session, mouse_position(e))
	if !inside do return true
	link, ok, _ := terminal.session_link_at(v.session, p)
	if ok && link.range.start == l.pressed_at do send_event(v, Open_Link{link, e.mods})
	return true
}

// ---- Tooltip

@(private)
links_hide_tooltip :: proc(v: ^Terminal_View) {
	l := &v.links
	base.timeout_timer_cancel(&l.delay)
	tooltip, shown := l.tooltip.?
	l.tooltip = nil
	if shown && tooltip.dispose != nil do tooltip.dispose(tooltip.data)
	remove_overlays(v)
}

@(private = "file")
remove_overlays :: proc(v: ^Terminal_View) {
	l := &v.links
	if len(l.overlays) == 0 do return
	for el in l.overlays do dom.destroy(el)
	clear(&l.overlays)
	if !v.destroyed do dom.canvas_commit(v.canvas)
}

@(private = "file")
show_tooltip :: proc(v: ^Terminal_View) {
	l := &v.links
	if !l.active || v.session == nil do return
	context.allocator = v.allocator
	delegate := base_ui.get_base_layer_hover_delegate()
	if delegate.show_instant_hover == nil do return
	link, ok, _ := terminal.session_link_at(v.session, l.range.start)
	if !ok || link.range != l.range do return
	links_hide_tooltip(v)

	cell_w, cell_h := f64(v.fonts.cell.x) / f64(v.fonts.scale), f64(v.fonts.cell.y) / f64(v.fonts.scale)
	for y in l.range.start.y ..= l.range.end.y {
		row := y - v.renderer.offset
		if row < 0 || row >= len(v.renderer.rows) do continue
		first, last := link_columns(v, y)
		el := child(v.screen, "div", "terminal-link-target")
		dom.style_set_px(el, .Left, GUTTER_WIDTH + f64(first) * cell_w)
		dom.style_set_px(el, .Top, v.renderer.top + f64(row) * cell_h)
		dom.style_set_px(el, .Width, f64(last - first + 1) * cell_w)
		dom.style_set_px(el, .Height, cell_h)
		append(&l.overlays, el)
	}
	if len(l.overlays) == 0 do return

	content: base.Markdown_String
	base.markdown_string_init(&content, link_markdown(v, link), {is_trusted = true}, context.temp_allocator)
	tooltip := delegate.show_instant_hover(delegate.data, {
		content = content,
		target = {
			target_elements = l.overlays[:],
			data = v,
			dispose = proc(data: rawptr) {
				view := cast(^Terminal_View)data
				view.links.tooltip = nil
				remove_overlays(view)
			},
		},
		data = v,
		link_handler = proc(data: rawptr, _: string) {
			view := cast(^Terminal_View)data
			if view.session == nil || len(view.links.overlays) == 0 do return
			opened, found, _ := terminal.session_link_at(view.session, view.links.pressed_at)
			if found do send_event(view, Open_Link{link = opened})
			// Not at once: the tooltip is still handling the click.
			if !view.destroyed do base.timeout_timer_cancel_and_set(&view.links.delay, view, proc(data: rawptr) {links_hide_tooltip(cast(^Terminal_View)data)}, 0)
		},
	}, false)
	if tooltip == nil {
		remove_overlays(v)
		return
	}
	l.tooltip = tooltip
	l.pressed_at = l.range.start // for the link in the tooltip
	dom.canvas_commit(v.canvas)
}

@(private = "file")
link_markdown :: proc(v: ^Terminal_View, link: ^terminal.Link) -> string {
	target := link.text
	#partial switch link.type {
	case .Local_File, .Local_Folder_In_Workspace, .Local_Folder_Outside_Workspace:
		target = base.uri_to_string(link.uri, allocator = context.temp_allocator)
	}
	// Link targets of markdown have no white space.
	if strings.contains_any(target, " \t\r\n<>") || target == "" do target = "Link"
	label := link.label
	if label == "" {
		#partial switch link.type {
		case .Local_File:                     label = "Open file in editor"
		case .Local_Folder_In_Workspace:      label = "Focus folder in explorer"
		case .Local_Folder_Outside_Workspace: label = "Open folder in new window"
		case:                                 label = "Follow link"
		}
	}
	// The text of a hyperlink may name another place than its target.
	shown := strings.builder_make(context.temp_allocator)
	for r in label {
		if strings.contains_rune("\\`*_{}[]()#+-.!|<>~$", r) do strings.write_byte(&shown, '\\')
		strings.write_rune(&shown, r)
	}
	closing, _ := strings.replace_all(target, ")", "%29", context.temp_allocator)
	closing, _ = strings.replace_all(closing, "(", "%28", context.temp_allocator)
	result := fmt.tprintf("[%s](%s) (%s + click)", strings.to_string(shown), closing, "option" if v.settings.links_open_with_alt else "cmd")
	if link.is_hyperlink {
		fence, _ := strings.replace_all(link.text, "`", "%60", context.temp_allocator)
		fence, _ = strings.replace_all(fence, "\n", " ", context.temp_allocator)
		result = fmt.tprintf("%s\n\n`%s`", result, fence)
	}
	return result
}

// ---- Painting

@(private = "file")
link_columns :: proc(v: ^Terminal_View, y: int) -> (first, last: int) {
	l := &v.links
	first = l.range.start.x if y == l.range.start.y else 0
	last = l.range.end.x if y == l.range.end.y else v.renderer.cols - 1
	return first, max(first, min(last, v.renderer.cols - 1))
}

// Under the text the highlight that goes with a tooltip, over it the underline.
@(private)
paint_link :: proc(v: ^Terminal_View, out: ^[dynamic]gfx.Command, cell: gfx.Vec2, over_text: bool) {
	l := &v.links
	if !l.active || over_text && !l.confident && !l.modifier_down || !over_text && len(l.overlays) == 0 do return
	height := f32(v.fonts.line_width) / v.fonts.scale
	for y in l.range.start.y ..= l.range.end.y {
		row := y - v.renderer.offset
		if row < 0 || row >= len(v.renderer.rows) do continue
		first, last := link_columns(v, y)
		area := gfx.Rect{f32(first) * cell.x, f32(row) * cell.y, f32(last - first + 1) * cell.x, cell.y}
		if !over_text {
			append(out, gfx.Cmd_Rect{rect = area, fill = v.theme.hover_highlight})
			continue
		}
		top := min(f32(v.fonts.baseline + v.fonts.line_width) / v.fonts.scale, cell.y - height)
		append(out, gfx.Cmd_Rect{rect = {area.x, area.y + top, area.w, height}, fill = terminal.to_gfx_color(v.renderer.foreground)})
	}
}
