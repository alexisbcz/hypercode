// Ported from vscode/src/vs/editor/browser/viewParts/whitespace/whitespace.ts (MIT)
package editor_browser

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"

// Shows certain whitespace, depending on the configuration (boundary, selection, etc.). End it with dynamic_view_overlay_destroy.
Whitespace_Overlay :: struct {
	using overlay: Dynamic_View_Overlay,
	options:       Options,
	selections:    [dynamic]ec.Range,
	svg, path:     dom.Atom,
	result:        Line_Outputs,
}

@(private = "file")
Options :: struct {
	render_whitespace:                  ec.Render_Whitespace,
	render_with_svg:                    bool,
	space_width:                        f64,
	middot_width:                       f64,
	wsmiddot_width:                     f64,
	can_use_halfwidth_rightwards_arrow: bool,
	line_height:                        f64,
	stop_rendering_line_after:          int,
}

whitespace_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Whitespace_Overlay {
	o := new(Whitespace_Overlay)
	dynamic_view_overlay_init(&o.overlay, o, ctx)
	o.options = read_options(ctx)
	o.selections.allocator = context.allocator
	o.svg, o.path = dom.atom("svg"), dom.atom("path")

	vp_render_after_changes(&o.handler)
	o.on_configuration_changed = proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
		o := cast(^Whitespace_Overlay)data
		new_options := read_options(o.ctx)
		if o.options == new_options do return ec.view_configuration_changed_event_has_changed(e, .Layout_Info)
		o.options = new_options
		return true
	}
	o.on_cursor_state_changed = proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
		o := cast(^Whitespace_Overlay)data
		clear(&o.selections)
		for s in e.selections do append(&o.selections, s.range)
		return o.options.render_whitespace == .Selection
	}
	o.on_decorations_changed = vp_render_after_decorations_changed
	o.prepare_render = proc(data: rawptr, ctx: ^Rendering_Context) {
		o := cast(^Whitespace_Overlay)data
		start, end := ctx.viewport_data.start_line_number, ctx.viewport_data.end_line_number
		line_outputs_reset(&o.result, 0 if o.options.render_whitespace == .None else end - start + 1)
		for &out, i in o.result.lines[:o.result.count] do apply_render_whitespace(o, ctx, start + i, &out)
	}
	o.render = proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html) {
		line_outputs_render(&(cast(^Whitespace_Overlay)data).result, start_line_number, line_number, out)
	}
	o.destroy = proc(data: rawptr) {
		o := cast(^Whitespace_Overlay)data
		delete(o.selections)
		line_outputs_destroy(&o.result)
		free(o)
	}
	return o
}

@(private = "file")
read_options :: proc(ctx: ^ec.View_Context) -> Options {
	options := ctx.configuration.options
	font_info := &options.font_info
	return {
		// with .Off whitespace is rendered in the view line
		render_whitespace                  = .None if options.experimental_whitespace_rendering == .Off else options.render_whitespace,
		render_with_svg                    = options.experimental_whitespace_rendering == .Svg,
		space_width                        = font_info.space_width,
		middot_width                       = font_info.middot_width,
		wsmiddot_width                     = font_info.wsmiddot_width,
		can_use_halfwidth_rightwards_arrow = font_info.can_use_halfwidth_rightwards_arrow,
		line_height                        = options.line_height,
		stop_rendering_line_after          = options.stop_rendering_line_after,
	}
}

@(private = "file")
apply_render_whitespace :: proc(o: ^Whitespace_Overlay, ctx: ^Rendering_Context, line_number: int, out: ^Overlay_Html) {
	Offset_Range :: struct {
		start, end_exclusive: int,
	}
	// The line without its decorations, which would be read from the model for every line on every frame.
	line_data := ec.view_model_get_view_line_data(o.ctx.view_model, line_number, context.temp_allocator)
	mode := o.options.render_whitespace

	selections: [dynamic]Offset_Range
	if mode == .Selection {
		selections = make([dynamic]Offset_Range, context.temp_allocator)
		for s in o.selections {
			if s.end_line_number < line_number || s.start_line_number > line_number do continue // does not intersect the line
			start_column := s.start_column if s.start_line_number == line_number else line_data.min_column
			end_column := s.end_column if s.end_line_number == line_number else line_data.max_column
			if start_column < end_column do append(&selections, Offset_Range{start_column - 1, end_column - 1})
		}
		if len(selections) == 0 do return
	}
	if mode == .Trailing && line_data.continues_with_wrapped_line do return

	units := base.text_units(line_data.content)
	length := len(units)
	if o.options.stop_rendering_line_after != -1 do length = min(o.options.stop_rendering_line_after, length)
	line_height := rendering_context_get_line_height_for_line_number(ctx, line_number)
	space_width := o.options.space_width
	// U+2E31 - WORD SEPARATOR MIDDLE DOT
	// U+00B7 - MIDDLE DOT
	space_text := "\u2E31" if abs(o.options.wsmiddot_width - space_width) < abs(o.options.middot_width - space_width) else "\u00B7"
	tab_text := "\uFFEB" if o.options.can_use_halfwidth_rightwards_arrow else "\u2192"

	first_non_whitespace_index := base.first_non_whitespace_index(line_data.content)
	last_non_whitespace_index := length
	line_is_empty_or_whitespace := first_non_whitespace_index == -1
	if line_is_empty_or_whitespace do first_non_whitespace_index = length
	else do last_non_whitespace_index = base.last_non_whitespace_index(line_data.content)

	path := strings.builder_make(context.temp_allocator)
	current_selection := 0
	max_left: f64
	for i in line_data.min_column - 1 ..< length {
		code := units[i]
		if current_selection < len(selections) && selections[current_selection].end_exclusive <= i do current_selection += 1
		if code != '\t' && code != ' ' do continue
		// If rendering only trailing whitespace, check that the index points to trailing whitespace.
		if mode == .Trailing && !line_is_empty_or_whitespace && i <= last_non_whitespace_index do continue
		if mode == .Boundary {
			previous := units[i - 1] if i >= 1 else 0
			next := units[i + 1] if i + 1 < length else 0
			if i >= first_non_whitespace_index && i <= last_non_whitespace_index && code == ' ' && previous != ' ' && next != ' ' do continue
			is_single_trailing_space := code == ' ' && previous != ' ' && previous != '\t'
			if line_data.continues_with_wrapped_line && i == length - 1 && is_single_trailing_space do continue
		}
		if mode == .Selection {
			// If rendering whitespace on selection, check that the index falls within a selection
			if current_selection >= len(selections) do continue
			if s := selections[current_selection]; i < s.start || i >= s.end_exclusive do continue
		}
		position, ok := rendering_context_visible_range_for_position(ctx, {line_number, i + 1}).?
		if !ok do continue

		if o.options.render_with_svg {
			max_left = max(max_left, position.left)
			if code == '\t' do render_arrow(&path, line_height, space_width, position.left)
			else do render_circle(&path, line_height, space_width, position.left)
		} else {
			overlay_open(out, vp_div_atom(), "mwh")
			overlay_style_px(out, .Left, position.left)
			overlay_style_px(out, .Height, line_height)
			overlay_text(out, tab_text if code == '\t' else space_text)
			overlay_close(out)
		}
	}

	if strings.builder_len(path) > 0 {
		max_left = vp_round(max_left + space_width)
		overlay_open_svg(out, o.svg)
		overlay_style_px(out, .Bottom, 0)
		overlay_style(out, .Position, "absolute")
		overlay_style_px(out, .Width, max_left)
		overlay_style_px(out, .Height, line_height)
		overlay_attr(out, "viewBox", fmt.tprintf("0 0 %v %v", max_left, line_height))
		if color, ok := ec.editor_theme_get_color(&o.ctx.theme, ec.EDITOR_WHITESPACES).?; ok do overlay_attr(out, "fill", vp_color_css(color))
		overlay_open_svg(out, o.path)
		overlay_attr(out, "d", strings.to_string(path))
		overlay_close(out)
		overlay_close(out)
	}
}

@(private = "file")
render_circle :: proc(path: ^strings.Builder, line_height, space_width, left: f64) {
	radius := vp_round(space_width / 7 * 100) / 100
	center_x := left + space_width / 2
	fmt.sbprintf(
		path,
		"M %.2f %.2f a %.2f %.2f 0 1 0 %.2f 0 a %.2f %.2f 0 1 0 -%.2f 0 Z ",
		center_x - radius,
		line_height / 2,
		radius,
		radius,
		radius * 2,
		radius,
		radius,
		radius * 2,
	)
}

@(private = "file")
render_arrow :: proc(path: ^strings.Builder, line_height, space_width, left: f64) {
	stroke_width := space_width / 7
	dy := line_height / 2
	p1 := [2]f64{0, stroke_width / 2}
	p2 := [2]f64{100.0 / 125 * space_width, p1.y}
	p3 := [2]f64{p2.x - 0.2 * p2.x, p2.y + 0.2 * p2.x}
	p4 := [2]f64{p3.x + 0.1 * p2.x, p3.y + 0.1 * p2.x}
	p5 := [2]f64{p4.x + 0.35 * p2.x, p4.y - 0.35 * p2.x}
	upper := [?][2]f64{p1, p2, p3, p4, p5}
	strings.write_string(path, "M ")
	for p in upper do fmt.sbprintf(path, "%.2f %.2f L ", left + p.x, dy + p.y)
	// the same mirrored, backwards
	#reverse for p, i in upper do fmt.sbprintf(path, "%.2f %.2f%s", left + p.x, dy - p.y, " L " if i > 0 else " Z ")
}
