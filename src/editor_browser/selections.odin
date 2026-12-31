// Ported from vscode/src/vs/editor/browser/viewParts/selections/selections.ts (MIT)
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
CSS :: `
/*
	Keeping name short for faster parsing.
	cslr = core selections layer rendering (div)
*/
.monaco-editor .lines-content .cslr {
	position: absolute;
}

.monaco-editor .focused .selected-text {
	background-color: var(--vscode-editor-selectionBackground);
}

.monaco-editor .selected-text {
	background-color: var(--vscode-editor-inactiveSelectionBackground);
}

.monaco-editor .top-left-radius { border-top-left-radius: 3px; }
.monaco-editor .bottom-left-radius { border-bottom-left-radius: 3px; }
.monaco-editor .top-right-radius { border-top-right-radius: 3px; }
.monaco-editor .bottom-right-radius { border-bottom-right-radius: 3px; }

.monaco-editor.hc-black .top-left-radius { border-top-left-radius: 0; }
.monaco-editor.hc-black .bottom-left-radius { border-bottom-left-radius: 0; }
.monaco-editor.hc-black .top-right-radius { border-top-right-radius: 0; }
.monaco-editor.hc-black .bottom-right-radius { border-bottom-right-radius: 0; }

.monaco-editor.hc-light .top-left-radius { border-top-left-radius: 0; }
.monaco-editor.hc-light .bottom-left-radius { border-bottom-left-radius: 0; }
.monaco-editor.hc-light .top-right-radius { border-top-right-radius: 0; }
.monaco-editor.hc-light .bottom-right-radius { border-bottom-right-radius: 0; }
`

@(private = "file")
ROUNDED_PIECE_WIDTH :: 10

@(private = "file")
Corner_Style :: enum u8 {
	Extern,
	Intern,
	Flat,
}

@(private = "file")
End_Point_Style :: struct {
	top, bottom: Corner_Style,
}

@(private = "file")
Styled_Range :: struct {
	left, width: f64,
	has_style:   bool,
	start, end:  End_Point_Style,
}

@(private = "file")
Styled_Line :: struct {
	line_number: int,
	ranges:      []Styled_Range, // in the memory of the frame
}

// What the next frame needs of a line: its first range.
@(private = "file")
Previous_Line :: struct {
	line_number: int,
	range:       Styled_Range,
}

@(private = "file")
Line_Pieces :: struct {
	inner_corners, rest: Overlay_Html,
}

// Displays the selected text. Every line has its own selection overlay. End it with dynamic_view_overlay_destroy.
Selections_Overlay :: struct {
	using overlay:                     Dynamic_View_Overlay,
	rounded_selection:                 bool,
	typical_halfwidth_character_width: f64,
	selections:                        [dynamic]ec.Range,
	// The corners of the inner side are built separately, as they can interfere with other selections: they come before the rest.
	lines:                             [dynamic]Line_Pieces, // reused; only the first `line_count` belong to the frame
	line_count:                        int,
	previous_lines:                    [dynamic]Previous_Line,
	previous_ends:                     [dynamic]int, // for every selection, where its lines end in previous_lines
	div:                               dom.Atom,
}

selections_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Selections_Overlay {
	s := new(Selections_Overlay)
	dynamic_view_overlay_init(&s.overlay, s, ctx)
	s.selections.allocator = context.allocator
	s.lines.allocator = context.allocator
	s.previous_lines.allocator = context.allocator
	s.previous_ends.allocator = context.allocator
	s.div = dom.atom("div")
	read_options(s)

	s.on_configuration_changed = proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
		read_options(cast(^Selections_Overlay)data)
		return true
	}
	s.on_cursor_state_changed = proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
		s := cast(^Selections_Overlay)data
		clear(&s.selections)
		for selection in e.selections do append(&s.selections, selection.range)
		return true
	}
	// true for inline decorations that can end up relayouting text
	s.on_decorations_changed = proc(data: rawptr, e: ec.View_Decorations_Changed_Event) -> bool {return true}
	s.on_flushed = proc(data: rawptr, e: ec.View_Flushed_Event) -> bool {return true}
	s.on_lines_changed = proc(data: rawptr, e: ec.View_Lines_Changed_Event) -> bool {return true}
	s.on_lines_deleted = proc(data: rawptr, e: ec.View_Lines_Deleted_Event) -> bool {return true}
	s.on_lines_inserted = proc(data: rawptr, e: ec.View_Lines_Inserted_Event) -> bool {return true}
	s.on_scroll_changed = proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return e.scroll_top_changed}
	s.on_zones_changed = proc(data: rawptr, e: ec.View_Zones_Changed_Event) -> bool {return true}

	s.prepare_render = prepare_render
	s.render = proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html) {
		s := cast(^Selections_Overlay)data
		index := line_number - start_line_number
		if index < 0 || index >= s.line_count do return
		overlay_append(out, &s.lines[index].inner_corners)
		overlay_append(out, &s.lines[index].rest)
	}
	s.destroy = proc(data: rawptr) {
		s := cast(^Selections_Overlay)data
		delete(s.selections)
		for &l in s.lines {
			overlay_html_destroy(&l.inner_corners)
			overlay_html_destroy(&l.rest)
		}
		delete(s.lines)
		delete(s.previous_lines)
		delete(s.previous_ends)
		free(s)
	}
	return s
}

@(private = "file")
read_options :: proc(s: ^Selections_Overlay) {
	options := s.ctx.configuration.options
	s.rounded_selection = options.rounded_selection
	s.typical_halfwidth_character_width = options.font_info.typical_halfwidth_character_width
}

@(private = "file")
enrich_visible_ranges_with_style :: proc(s: ^Selections_Overlay, viewport: ec.Range, lines: []Styled_Line, previous_frame: []Previous_Line) {
	epsilon := s.typical_halfwidth_character_width / 4
	previous_top, previous_bottom: Styled_Range // without style = none

	if len(previous_frame) > 0 && len(lines) > 0 {
		if top := lines[0].line_number; top == viewport.start_line_number {
			for p in previous_frame do if p.line_number == top {
				previous_top = p.range
				break
			}
		}
		if bottom := slice.last(lines).line_number; bottom == viewport.end_line_number {
			#reverse for p in previous_frame do if p.line_number == bottom {
				previous_bottom = p.range
				break
			}
		}
	}

	for line, i in lines {
		// There is precisely one range on each line
		cur := &line.ranges[0]
		cur_left, cur_right := cur.left, cur.left + cur.width
		start, end: End_Point_Style

		if i > 0 {
			// Look above
			above := lines[i - 1].ranges[0]
			prev_left, prev_right := above.left, above.left + above.width
			if abs(cur_left - prev_left) < epsilon do start.top = .Flat
			else if cur_left > prev_left do start.top = .Intern
			if abs(cur_right - prev_right) < epsilon do end.top = .Flat
			else if prev_left < cur_right && cur_right < prev_right do end.top = .Intern
		} else if previous_top.has_style {
			// Accept some hiccups near the viewport edges to save on repaints
			start.top, end.top = previous_top.start.top, previous_top.end.top
		}

		if i + 1 < len(lines) {
			// Look below
			below := lines[i + 1].ranges[0]
			next_left, next_right := below.left, below.left + below.width
			if abs(cur_left - next_left) < epsilon do start.bottom = .Flat
			else if next_left < cur_left && cur_left < next_right do start.bottom = .Intern
			if abs(cur_right - next_right) < epsilon do end.bottom = .Flat
			else if cur_right < next_right do end.bottom = .Intern
		} else if previous_bottom.has_style {
			start.bottom, end.bottom = previous_bottom.start.bottom, previous_bottom.end.bottom
		}

		cur.start, cur.end, cur.has_style = start, end, true
	}
}

// Sorted top to bottom and left to right, in the memory of the frame.
@(private = "file")
get_visible_ranges_with_style :: proc(s: ^Selections_Overlay, selection: ec.Range, ctx: ^Rendering_Context, previous_frame: []Previous_Line) -> []Styled_Line {
	visible := rendering_context_lines_visible_ranges_for_range(ctx, selection, true)
	lines := make([dynamic]Styled_Line, 0, len(visible), context.temp_allocator)
	have_gaps := false
	for v in visible {
		if len(v.ranges) == 0 do continue
		if len(v.ranges) > 1 do have_gaps = true
		ranges := make([]Styled_Range, len(v.ranges), context.temp_allocator)
		for r, i in v.ranges do ranges[i] = {left = r.left, width = r.width}
		append(&lines, Styled_Line{v.line_number, ranges})
	}
	if !have_gaps && s.rounded_selection do enrich_visible_ranges_with_style(s, ctx.visible_range, lines[:], previous_frame)
	return lines[:]
}

@(private = "file")
render_one_selection :: proc(s: ^Selections_Overlay, visible_start_line_number: int, has_multiple_selections: bool, lines: []Styled_Line) {
	Piece :: struct {
		div:         dom.Atom,
		top, bottom: f64,
	}
	add_piece :: proc(out: ^Overlay_Html, p: Piece, class: string, left, width: f64) {
		overlay_open(out, p.div, class)
		overlay_style_px(out, .Top, p.top)
		overlay_style_px(out, .Bottom, p.bottom)
		overlay_style_px(out, .Left, left)
		overlay_style_px(out, .Width, width)
		overlay_close(out)
	}
	// The selection (blue layer), and over it the background (white layer) with an inverse border radius.
	add_inner_corner :: proc(out: ^Overlay_Html, p: Piece, style: End_Point_Style, top_class, bottom_class: string, left: f64) {
		if style.top != .Intern && style.bottom != .Intern do return
		add_piece(out, p, "cslr selected-text", left, ROUNDED_PIECE_WIDTH)
		class := strings.concatenate(
			{"cslr monaco-editor-background", top_class if style.top == .Intern else "", bottom_class if style.bottom == .Intern else ""},
			context.temp_allocator,
		)
		add_piece(out, p, class, left, ROUNDED_PIECE_WIDTH)
	}

	if len(lines) == 0 do return
	first_line_number, last_line_number := lines[0].line_number, slice.last(lines).line_number
	for line in lines {
		index := line.line_number - visible_start_line_number
		if index < 0 || index >= s.line_count do continue
		out := &s.lines[index]
		piece := Piece{div = s.div}
		if has_multiple_selections {
			if line.line_number == first_line_number do piece.top = 1
			else if line.line_number == last_line_number do piece.bottom = 1
		}
		for r in line.ranges {
			class := "cslr selected-text"
			if r.has_style {
				add_inner_corner(&out.inner_corners, piece, r.start, " top-right-radius", " bottom-right-radius", r.left - ROUNDED_PIECE_WIDTH)
				add_inner_corner(&out.inner_corners, piece, r.end, " top-left-radius", " bottom-left-radius", r.left + r.width)
				class = strings.concatenate({
					class,
					" top-left-radius" if r.start.top == .Extern else "",
					" bottom-left-radius" if r.start.bottom == .Extern else "",
					" top-right-radius" if r.end.top == .Extern else "",
					" bottom-right-radius" if r.end.bottom == .Extern else "",
				}, context.temp_allocator)
			}
			add_piece(&out.rest, piece, class, r.left, r.width)
		}
	}
}

@(private = "file")
prepare_render :: proc(data: rawptr, ctx: ^Rendering_Context) {
	s := cast(^Selections_Overlay)data
	visible_start_line_number := ctx.visible_range.start_line_number
	s.line_count = max(0, ctx.visible_range.end_line_number - visible_start_line_number + 1)
	if len(s.lines) < s.line_count do resize(&s.lines, s.line_count)
	for &l in s.lines[:s.line_count] {
		overlay_html_clear(&l.inner_corners)
		overlay_html_clear(&l.rest)
	}

	previous_lines := slice.clone(s.previous_lines[:], context.temp_allocator)
	previous_ends := slice.clone(s.previous_ends[:], context.temp_allocator)
	clear(&s.previous_lines)
	clear(&s.previous_ends)
	for selection, i in s.selections {
		if !ec.range_is_empty(selection) {
			previous_frame: []Previous_Line
			if i < len(previous_ends) do previous_frame = previous_lines[previous_ends[i - 1] if i > 0 else 0:previous_ends[i]]
			lines := get_visible_ranges_with_style(s, selection, ctx, previous_frame)
			for line in lines do append(&s.previous_lines, Previous_Line{line.line_number, line.ranges[0]})
			render_one_selection(s, visible_start_line_number, len(s.selections) > 1, lines)
		}
		append(&s.previous_ends, len(s.previous_lines))
	}
}

@(init, private = "file")
register :: proc "contextless" () {
	ui.register_widget_css("editor-selections", CSS)
	context = runtime.default_context()
	platform.register_theming_participant(nil, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		color, ok := platform.color_theme_get_color(theme, platform.EDITOR_SELECTION_FOREGROUND).?
		if !ok || base.color_is_transparent(color) do return
		collector.add_rule(
			collector.data,
			fmt.tprintf(".monaco-editor .view-line span.inline-selected-text {{ color: %s; }}", base.color_to_string(color, context.temp_allocator)),
		)
	})
}
