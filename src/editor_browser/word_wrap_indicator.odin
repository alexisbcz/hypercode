// Ported from vscode/src/vs/editor/browser/viewParts/wordWrapIndicator/wordWrapIndicator.ts (MIT)
package editor_browser

import ec "hc:editor_common"

// U+21A9 - LEFTWARDS ARROW WITH HOOK
@(private = "file")
WORD_WRAP_INDICATOR :: "\u21A9"

// A small glyph at the wrapping column of every view line that is soft wrapped, so that a wrapped line can be told apart from a real
// line break. End it with dynamic_view_overlay_destroy.
Word_Wrap_Indicator_Overlay :: struct {
	using overlay: Dynamic_View_Overlay,
	options:       Options,
	result:        Line_Outputs,
}

// What the overlay reads of the configuration, kept so that changes that do not affect it are recognized.
@(private = "file")
Options :: struct {
	word_wrap_indicator: bool,
	is_wrapping:         bool,
	indicator_left:      f64,
}

word_wrap_indicator_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Word_Wrap_Indicator_Overlay {
	// While the overlay paints nothing every event is answered with false, so the view never repaints for it.
	is_enabled :: proc(data: rawptr) -> bool {return enabled((cast(^Word_Wrap_Indicator_Overlay)data).options)}

	o := new(Word_Wrap_Indicator_Overlay)
	dynamic_view_overlay_init(&o.overlay, o, ctx)
	o.options = read_options(ctx)
	o.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		o := cast(^Word_Wrap_Indicator_Overlay)data
		old := o.options
		o.options = read_options(o.ctx)
		return (enabled(old) || enabled(o.options)) && old != o.options
	}
	o.on_decorations_changed = proc(data: rawptr, _: ec.View_Decorations_Changed_Event) -> bool {return is_enabled(data)}
	o.on_flushed = proc(data: rawptr, _: ec.View_Flushed_Event) -> bool {return is_enabled(data)}
	// Which lines continue with a wrapped line is decided by the line mapping.
	o.on_line_mapping_changed = proc(data: rawptr, _: ec.View_Line_Mapping_Changed_Event) -> bool {return is_enabled(data)}
	o.on_lines_changed = proc(data: rawptr, _: ec.View_Lines_Changed_Event) -> bool {return is_enabled(data)}
	o.on_lines_deleted = proc(data: rawptr, _: ec.View_Lines_Deleted_Event) -> bool {return is_enabled(data)}
	o.on_lines_inserted = proc(data: rawptr, _: ec.View_Lines_Inserted_Event) -> bool {return is_enabled(data)}
	o.on_scroll_changed = proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return e.scroll_top_changed && is_enabled(data)}
	o.on_zones_changed = proc(data: rawptr, _: ec.View_Zones_Changed_Event) -> bool {return is_enabled(data)}

	o.prepare_render = proc(data: rawptr, ctx: ^Rendering_Context) {
		o := cast(^Word_Wrap_Indicator_Overlay)data
		start, end := ctx.viewport_data.start_line_number, ctx.viewport_data.end_line_number
		line_outputs_reset(&o.result, end - start + 1 if enabled(o.options) else 0)
		for &out, i in o.result.lines[:o.result.count] {
			// Otherwise the line ends with a real line break, or is the last line of the model
			if !ec.viewport_data_get_view_line_continues_with_wrapped_line(ctx.viewport_data, start + i) do continue
			overlay_open(&out, vp_div_atom(), "wwi")
			overlay_style_px(&out, .Left, o.options.indicator_left)
			overlay_style_px(&out, .Height, rendering_context_get_line_height_for_line_number(ctx, start + i))
			overlay_text(&out, WORD_WRAP_INDICATOR)
			overlay_close(&out)
		}
	}
	o.render = proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html) {
		line_outputs_render(&(cast(^Word_Wrap_Indicator_Overlay)data).result, start_line_number, line_number, out)
	}
	o.destroy = proc(data: rawptr) {
		o := cast(^Word_Wrap_Indicator_Overlay)data
		line_outputs_destroy(&o.result)
		free(o)
	}
	return o
}

@(private = "file")
enabled :: proc(o: Options) -> bool {return o.word_wrap_indicator && o.is_wrapping}

@(private = "file")
read_options :: proc(ctx: ^ec.View_Context) -> Options {
	options := ctx.configuration.options
	wrapping_column := options.wrapping_info.wrapping_column
	return {options.word_wrap_indicator, wrapping_column != -1, f64(wrapping_column) * options.font_info.typical_halfwidth_character_width}
}
