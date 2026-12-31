// Ported from vscode/src/vs/editor/browser/viewParts/lineNumbers/lineNumbers.ts (MIT)
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

LINE_NUMBERS_OVERLAY_CLASS_NAME :: "line-numbers"

// Renders line numbers to the left of the main view lines content. End it with dynamic_view_overlay_destroy.
Line_Numbers_Overlay :: struct {
	using overlay:              Dynamic_View_Overlay,
	line_height:                f64,
	render_line_numbers:        ec.Render_Line_Numbers_Type,
	render_custom_line_numbers: ec.Line_Numbers_Function,
	render_final_newline:       ec.Render_Final_Newline,
	line_numbers_left:          f64,
	line_numbers_width:         f64,
	last_cursor_model_position: ec.Position,
	active_model_line_number:   int,
	result:                     Line_Outputs,
}

line_numbers_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Line_Numbers_Overlay {
	n := new(Line_Numbers_Overlay)
	dynamic_view_overlay_init(&n.overlay, n, ctx)
	n.last_cursor_model_position = {1, 1}
	n.active_model_line_number = 1
	read_config(n)

	vp_render_after_changes(&n.handler)
	n.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		read_config(cast(^Line_Numbers_Overlay)data)
		return true
	}
	n.on_cursor_state_changed = proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
		n := cast(^Line_Numbers_Overlay)data
		n.last_cursor_model_position = vp_convert_view_position_to_model_position(n.ctx, ec.selection_get_position(e.selections[0]))
		should_render := n.render_line_numbers == .Relative || n.render_line_numbers == .Interval
		if n.active_model_line_number != n.last_cursor_model_position.line_number {
			n.active_model_line_number = n.last_cursor_model_position.line_number
			should_render = true
		}
		return should_render
	}
	n.on_decorations_changed = proc(_: rawptr, e: ec.View_Decorations_Changed_Event) -> bool {return e.affects_line_number}

	n.prepare_render = prepare_render
	n.render = proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html) {
		line_outputs_render(&(cast(^Line_Numbers_Overlay)data).result, start_line_number, line_number, out)
	}
	n.destroy = proc(data: rawptr) {
		n := cast(^Line_Numbers_Overlay)data
		line_outputs_destroy(&n.result)
		free(n)
	}
	return n
}

@(private = "file")
read_config :: proc(n: ^Line_Numbers_Overlay) {
	options := n.ctx.configuration.options
	n.line_height = options.line_height
	n.render_line_numbers = options.line_numbers.render_type
	n.render_custom_line_numbers = options.line_numbers.render_fn
	n.render_final_newline = options.render_final_newline
	n.line_numbers_left = f64(options.layout_info.line_numbers_left)
	n.line_numbers_width = f64(options.layout_info.line_numbers_width)
}

// `is_relative_current`: the number goes into a span of its own, as relative numbers surround it.
@(private = "file")
get_line_render_line_number :: proc(n: ^Line_Numbers_Overlay, model_position: ec.Position) -> (text: string, is_relative_current: bool) {
	if model_position.column != 1 do return
	model_line_number := model_position.line_number
	number := model_line_number
	if n.render_custom_line_numbers.call != nil {
		return n.render_custom_line_numbers.call(n.render_custom_line_numbers.data, model_line_number, context.temp_allocator), false
	}
	#partial switch n.render_line_numbers {
	case .Relative:
		diff := abs(n.last_cursor_model_position.line_number - model_line_number)
		if diff == 0 do is_relative_current = true
		else do number = diff
	case .Interval:
		if n.last_cursor_model_position.line_number != model_line_number &&
		   model_line_number % 10 != 0 &&
		   model_line_number != ec.view_model_get_line_count(n.ctx.view_model) {
			return
		}
	}
	return strconv.write_int(make([]u8, 24, context.temp_allocator), i64(number), 10), is_relative_current
}

@(private = "file")
prepare_render :: proc(data: rawptr, ctx: ^Rendering_Context) {
	n := cast(^Line_Numbers_Overlay)data
	if n.render_line_numbers == .Off {
		line_outputs_reset(&n.result, 0)
		return
	}
	line_height_class_name := ""
	when base.IS_LINUX do line_height_class_name = " lh-even" if int(n.line_height) % 2 == 0 else " lh-odd"
	visible_start_line_number, visible_end_line_number := ctx.visible_range.start_line_number, ctx.visible_range.end_line_number
	line_outputs_reset(&n.result, visible_end_line_number - visible_start_line_number + 1)

	decorations := make([dynamic]ec.View_Model_Decoration, context.temp_allocator)
	for d in ec.view_model_get_decorations_in_viewport(n.ctx.view_model, ctx.visible_range) {
		if d.options.line_number_class_name != "" do append(&decorations, d)
	}
	slice.stable_sort_by(decorations[:], proc(a, b: ec.View_Model_Decoration) -> bool {
		return ec.range_compare_ranges_using_ends(a.range, b.range) < 0
	})
	decoration_start_index := 0

	line_count := ec.view_model_get_line_count(n.ctx.view_model)
	for line_number in visible_start_line_number ..= visible_end_line_number {
		model_position := vp_convert_view_position_to_model_position(n.ctx, {line_number, 1})
		text, is_relative_current := get_line_render_line_number(n, model_position)

		class := make([dynamic]string, 0, 8, context.temp_allocator)
		append(&class, LINE_NUMBERS_OVERLAY_CLASS_NAME, line_height_class_name)
		base_count := len(class)
		// skip decorations whose end positions we've already passed
		for decoration_start_index < len(decorations) && decorations[decoration_start_index].range.end_line_number < line_number {
			decoration_start_index += 1
		}
		for d in decorations[decoration_start_index:] {
			if d.range.start_line_number <= line_number do append(&class, " ", d.options.line_number_class_name)
		}
		if text == "" && len(class) == base_count do continue

		if line_number == line_count && ec.view_model_get_line_length(n.ctx.view_model, line_number) == 0 {
			// this is the last line
			if n.render_final_newline == .Off do text = ""
			if n.render_final_newline == .Dimmed do append(&class, " dimmed-line-number")
		}
		if model_position.line_number == n.active_model_line_number do append(&class, " active-line-number")

		out := &n.result.lines[line_number - visible_start_line_number]
		overlay_open(out, vp_div_atom(), strings.concatenate(class[:], context.temp_allocator))
		overlay_style_px(out, .Left, n.line_numbers_left)
		overlay_style_px(out, .Width, n.line_numbers_width)
		if text != "" {
			if is_relative_current do overlay_open(out, vp_span_atom(), "relative-current-line-number")
			overlay_text(out, text)
			if is_relative_current do overlay_close(out)
		}
		overlay_close(out)
	}
}

@(init, private = "file")
register :: proc "contextless" () {
	context = runtime.default_context()
	platform.register_theming_participant(nil, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		color, ok := platform.color_theme_get_color(theme, ec.EDITOR_DIMMED_LINE_NUMBER).?
		if !ok {
			color, ok = platform.color_theme_get_color(theme, ec.EDITOR_LINE_NUMBERS).?
			if !ok do return
			color = base.color_transparent(color, 0.4)
		}
		collector.add_rule(collector.data, fmt.tprintf(".monaco-editor .line-numbers.dimmed-line-number {{ color: %s; }}", vp_color_css(color)))
	})
}
