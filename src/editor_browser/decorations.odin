// Ported from vscode/src/vs/editor/browser/viewParts/decorations/decorations.ts (MIT)
package editor_browser

import "core:slice"
import "core:strings"
import ec "hc:editor_common"

// Decorations with a `class_name`, behind the text. End it with dynamic_view_overlay_destroy.
Decorations_Overlay :: struct {
	using overlay:                     Dynamic_View_Overlay,
	typical_halfwidth_character_width: f64,
	result:                            Line_Outputs,
}

decorations_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Decorations_Overlay {
	o := new(Decorations_Overlay)
	dynamic_view_overlay_init(&o.overlay, o, ctx)
	o.typical_halfwidth_character_width = ctx.configuration.options.font_info.typical_halfwidth_character_width
	vp_render_after_changes(&o.handler)
	o.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		o := cast(^Decorations_Overlay)data
		o.typical_halfwidth_character_width = o.ctx.configuration.options.font_info.typical_halfwidth_character_width
		return true
	}
	o.on_decorations_changed = vp_render_after_decorations_changed
	o.on_scroll_changed = proc(_: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return e.scroll_top_changed || e.scroll_width_changed}
	o.prepare_render = prepare_render
	o.render = proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html) {
		line_outputs_render(&(cast(^Decorations_Overlay)data).result, start_line_number, line_number, out)
	}
	o.destroy = proc(data: rawptr) {
		o := cast(^Decorations_Overlay)data
		line_outputs_destroy(&o.result)
		free(o)
	}
	return o
}

@(private = "file")
prepare_render :: proc(data: rawptr, ctx: ^Rendering_Context) {
	o := cast(^Decorations_Overlay)data
	// Keep only decorations with a class name
	decorations := make([dynamic]ec.View_Model_Decoration, context.temp_allocator)
	for d in rendering_context_get_decorations_in_viewport(ctx) do if d.options.class_name != "" do append(&decorations, d)

	// Sort decorations for consistent render output
	slice.stable_sort_by(decorations[:], proc(a, b: ec.View_Model_Decoration) -> bool {
		if a.options.z_index != b.options.z_index do return a.options.z_index < b.options.z_index
		if a.options.class_name != b.options.class_name do return a.options.class_name < b.options.class_name
		return ec.range_compare_ranges_using_starts(a.range, b.range) < 0
	})

	line_outputs_reset(&o.result, ctx.visible_range.end_line_number - ctx.visible_range.start_line_number + 1)
	// Render first whole line decorations and then regular decorations
	render_whole_line_decorations(o, ctx, decorations[:])
	render_normal_decorations(o, ctx, decorations[:])
}

@(private = "file")
render_whole_line_decorations :: proc(o: ^Decorations_Overlay, ctx: ^Rendering_Context, decorations: []ec.View_Model_Decoration) {
	visible_start_line_number, visible_end_line_number := ctx.visible_range.start_line_number, ctx.visible_range.end_line_number
	for d in decorations {
		if !d.options.is_whole_line do continue
		class := strings.concatenate({"cdr ", d.options.class_name}, context.temp_allocator)
		for line_number in max(d.range.start_line_number, visible_start_line_number) ..= min(d.range.end_line_number, visible_end_line_number) {
			out := &o.result.lines[line_number - visible_start_line_number]
			overlay_open(out, vp_div_atom(), class)
			overlay_style_px(out, .Left, 0)
			overlay_style(out, .Width, "100%")
			overlay_close(out)
		}
	}
}

@(private = "file")
render_normal_decorations :: proc(o: ^Decorations_Overlay, ctx: ^Rendering_Context, decorations: []ec.View_Model_Decoration) {
	Normal :: struct {
		range:                          ec.Range,
		class_name:                     string, // "" = none
		should_fill_line_on_line_break: bool,
		show_if_collapsed:              bool,
	}
	prev: Normal
	for d in decorations {
		if d.options.is_whole_line do continue
		class_name, show_if_collapsed := d.options.class_name, d.options.show_if_collapsed
		range := d.range
		if show_if_collapsed && range.end_column == 1 && range.end_line_number != range.start_line_number {
			last := range.end_line_number - 1
			range = ec.range_create(range.start_line_number, range.start_column, last, ec.view_model_get_line_max_column(o.ctx.view_model, last))
		}
		if prev.class_name == class_name && prev.show_if_collapsed == show_if_collapsed && ec.range_are_intersecting_or_touching(prev.range, range) {
			// merge into previous decoration
			prev.range = ec.range_plus_range(prev.range, range)
			continue
		}
		// flush previous decoration
		if prev.class_name != "" {
			render_normal_decoration(o, ctx, prev.range, prev.class_name, prev.should_fill_line_on_line_break, prev.show_if_collapsed)
		}
		prev = {range, class_name, d.options.should_fill_line_on_line_break, show_if_collapsed}
	}
	if prev.class_name != "" {
		render_normal_decoration(o, ctx, prev.range, prev.class_name, prev.should_fill_line_on_line_break, prev.show_if_collapsed)
	}
}

@(private = "file")
render_normal_decoration :: proc(
	o: ^Decorations_Overlay,
	ctx: ^Rendering_Context,
	range: ec.Range,
	class_name: string,
	should_fill_line_on_line_break, show_if_collapsed: bool,
) {
	class := strings.concatenate({"cdr ", class_name}, context.temp_allocator)
	for line in rendering_context_lines_visible_ranges_for_range(ctx, range, class_name == "findMatch") {
		if line.outside_rendered_line do continue
		index := line.line_number - ctx.visible_range.start_line_number
		if index < 0 || index >= o.result.count do continue
		out := &o.result.lines[index]

		if show_if_collapsed && len(line.ranges) == 1 {
			single := &line.ranges[0]
			if single.width < o.typical_halfwidth_character_width {
				// collapsed/very small range case => make the decoration visible by expanding its width
				// expand its size on both sides (both to the left and to the right, keeping it centered)
				center := vp_round(single.left + single.width / 2)
				left := max(0, vp_round(center - o.typical_halfwidth_character_width / 2))
				single^ = {left, o.typical_halfwidth_character_width}
			}
		}
		expand_to_left := should_fill_line_on_line_break && line.continues_on_next_line && len(line.ranges) == 1
		for r in line.ranges {
			overlay_open(out, vp_div_atom(), class)
			overlay_style_px(out, .Left, r.left)
			if expand_to_left do overlay_style(out, .Width, "100%")
			else do overlay_style_px(out, .Width, r.width)
			overlay_close(out)
		}
	}
}
