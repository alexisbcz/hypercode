// Ported from xterm.js/src/browser/{Viewport,decorations/OverviewRulerRenderer}.ts (MIT)
// The scrollbar of the scrollback, and on it the marks of search matches and commands.
package terminal_ui

import "core:math"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:gfx"
import "hc:terminal"

@(private)
Ruler_Mark :: struct {
	y:     int, // buffer row
	lane:  Ruler_Lane,
	color: gfx.Color,
}

@(private)
Ruler_Lane :: enum u8 {
	Left,
	Center,
	Right,
	Full,
}

@(private)
Scrollbar :: struct {
	container:  ^dom.Element,
	scrollable: base.Scrollable,
	element:    ^base_ui.Scrollable_Element,
	ruler:      ^dom.Element, // canvas
	marks:      [dynamic]Ruler_Mark,
	total:      int, // rows
	syncing:    bool, // the position comes from the session
	listener:   base.Disposable,
}

@(private)
scrollbar_init :: proc(v: ^Terminal_View) {
	b := &v.scrollbar
	b.marks.allocator = v.allocator
	b.container = child(v.root, "div", "terminal-scrollbar")
	b.ruler = child(b.container, "canvas", "terminal-ruler")
	dom.canvas_set_painter(b.ruler, v, paint_ruler)
	base.scrollable_init(&b.scrollable, {}) // no smooth scrolling, which would need frames
	content := dom.create_element(v.doc, "div")
	b.element = base_ui.smooth_scrollable_element_create(content, {
		class_name              = "terminal-scrollable",
		use_shadows             = false,
		handle_mouse_wheel      = false,
		horizontal              = .Hidden,
		vertical                = .Auto,
		vertical_scrollbar_size = SCROLLBAR_WIDTH,
		listen_on_dom_node      = v.root,
	}, &b.scrollable)
	dom.append_child(b.container, base_ui.scrollable_element_get_dom_node(b.element))
	b.listener = base.subscribe(&b.element.on_scroll, v, proc(data: rawptr, e: base.Scroll_Event) {
		view := cast(^Terminal_View)data
		if view.scrollbar.syncing || !e.scroll_top_changed || view.session == nil do return
		terminal.session_scroll_to_row(view.session, int(math.round(e.scroll_top / row_height(view))))
	})
}

@(private)
scrollbar_destroy :: proc(v: ^Terminal_View) {
	b := &v.scrollbar
	base.dispose(&b.listener)
	dom.canvas_set_painter(b.ruler, nil, nil)
	base_ui.scrollable_element_destroy(b.element)
	base.scrollable_destroy(&b.scrollable)
	delete(b.marks)
}

@(private)
row_height :: proc(v: ^Terminal_View) -> f64 {return f64(v.fonts.cell.y) / f64(v.fonts.scale)}

@(private)
scrollbar_update :: proc(v: ^Terminal_View) {
	b := &v.scrollbar
	b.syncing = true
	defer b.syncing = false
	clear(&b.marks)
	s := v.session
	if s == nil {
		b.total = 0
		base_ui.scrollable_element_set_scroll_dimensions(b.element, {height = v.height, scroll_height = v.height, width = 0, scroll_width = 0})
		dom.canvas_commit(b.ruler)
		return
	}
	position := terminal.session_scroll_position(s)
	b.total = position.total
	row := row_height(v)
	base_ui.scrollable_element_set_scroll_dimensions(b.element, {
		width = SCROLLBAR_WIDTH, scroll_width = SCROLLBAR_WIDTH,
		height = v.height, scroll_height = v.height + f64(max(0, position.total - position.rows)) * row,
	})
	// While the user drags the slider it stays between two rows.
	top := base_ui.scrollable_element_get_scroll_position(b.element).scroll_top
	if int(math.round(top / row)) != position.offset {
		base_ui.scrollable_element_set_scroll_position(b.element, {scroll_top = f64(position.offset) * row})
	}

	if !terminal.grid_is_alternate(s) {
		if v.settings.decorations == .Both || v.settings.decorations == .Overview_Ruler {
			for c in terminal.commands_list(s) {
				y := terminal.marker_line(c.start) or_continue
				failed := false
				if code, ok := c.exit_code.?; ok do failed = code != 0
				color := v.theme.command_error if failed else v.theme.command_success
				if c.exit_code == nil do color = v.theme.command_default
				append(&b.marks, Ruler_Mark{y, .Right if failed else .Left, color})
			}
			for mark in s.marks {
				if mark.hidden do continue
				y := terminal.marker_line(mark.marker) or_continue
				append(&b.marks, Ruler_Mark{y, .Left, v.theme.command_default})
			}
		}
		if s.search.query != "" do for y in terminal.session_search_match_rows(s, context.temp_allocator) {
			append(&b.marks, Ruler_Mark{y, .Center, v.theme.overview_ruler_find})
		}
		if y, ok := navigation_row(v); ok do append(&b.marks, Ruler_Mark{y, .Full, v.theme.overview_ruler_cursor})
	}
	dom.canvas_commit(b.ruler)
}

@(private)
scrollbar_theme_changed :: proc(v: ^Terminal_View) {
	if v.session != nil do schedule_frame(v)
	dom.canvas_commit(v.scrollbar.ruler)
}

@(private = "file")
paint_ruler :: proc(data: rawptr, c: ^dom.Canvas_Context) {
	v := cast(^Terminal_View)data
	b := &v.scrollbar
	if v.session == nil || b.total == 0 || terminal.grid_is_alternate(v.session) do return
	scale := v.fonts.scale
	width, height := math.round(f32(c.width) * scale), math.round(f32(c.height) * scale)
	line :: proc(c: ^dom.Canvas_Context, scale, x, y, w, h: f32, color: gfx.Color) {
		append(c.out, gfx.Cmd_Rect{rect = {c.x + x / scale, c.y + y / scale, w / scale, h / scale}, fill = color})
	}
	pixel := math.round(scale)
	line(c, scale, 0, 0, pixel, height, v.colors.overview_ruler_border)

	inner := width - pixel
	outer := math.floor(inner / 3)
	center := math.ceil(inner / 3)
	per_line := height / f32(b.total)
	tall := math.round(clamp(per_line / scale, 6, 12) * scale)
	// Lanes first, full marks over them. Marks that fall on the same pixel are drawn once.
	Last :: struct {
		y:     f32,
		color: gfx.Color,
	}
	last: [Ruler_Lane]Last
	for &entry in last do entry.y = -1
	for full in ([2]bool{false, true}) do for mark in b.marks {
		if (mark.lane == .Full) != full do continue
		h := 2 * pixel if full else tall
		y := math.round((height - pixel) * f32(mark.y) / f32(b.total) - h / 2)
		if last[mark.lane] == {y, mark.color} do continue
		last[mark.lane] = {y, mark.color}
		switch mark.lane {
		case .Left:   line(c, scale, pixel, y, outer, h, mark.color)
		case .Center: line(c, scale, pixel + outer, y, center, h, mark.color)
		case .Right:  line(c, scale, pixel + outer + center, y, inner - outer - center, h, mark.color)
		case .Full:   line(c, scale, pixel, y, inner, h, mark.color)
		}
	}
}
