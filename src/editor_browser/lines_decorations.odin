// Ported from vscode/src/vs/editor/browser/viewParts/linesDecorations/linesDecorations.ts (MIT)
package editor_browser

import "core:strings"
import ec "hc:editor_common"

// Decorations between the line numbers and the text. End it with dynamic_view_overlay_destroy.
Lines_Decorations_Overlay :: struct {
	using overlay:     Dynamic_View_Overlay,
	decorations_left:  f64,
	decorations_width: f64,
	result:            Line_Outputs,
}

lines_decorations_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Lines_Decorations_Overlay {
	o := new(Lines_Decorations_Overlay)
	dynamic_view_overlay_init(&o.overlay, o, ctx)
	read_options(o)
	vp_render_after_changes(&o.handler)
	o.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		read_options(cast(^Lines_Decorations_Overlay)data)
		return true
	}
	o.on_decorations_changed = vp_render_after_decorations_changed
	o.prepare_render = prepare_render
	o.render = proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html) {
		line_outputs_render(&(cast(^Lines_Decorations_Overlay)data).result, start_line_number, line_number, out)
	}
	o.destroy = proc(data: rawptr) {
		o := cast(^Lines_Decorations_Overlay)data
		line_outputs_destroy(&o.result)
		free(o)
	}
	return o
}

@(private = "file")
read_options :: proc(o: ^Lines_Decorations_Overlay) {
	layout_info := o.ctx.configuration.options.layout_info
	o.decorations_left = f64(layout_info.decorations_left)
	o.decorations_width = f64(layout_info.decorations_width)
}

@(private = "file")
prepare_render :: proc(data: rawptr, ctx: ^Rendering_Context) {
	o := cast(^Lines_Decorations_Overlay)data
	start, end := ctx.visible_range.start_line_number, ctx.visible_range.end_line_number
	line_outputs_reset(&o.result, end - start + 1)
	to_render := make([dynamic]Decoration_To_Render, context.temp_allocator)
	for d in rendering_context_get_decorations_in_viewport(ctx) {
		p := d.options
		first := d.range.start_line_number
		if p.lines_decorations_class_name != "" {
			append(&to_render, Decoration_To_Render{first, d.range.end_line_number, p.lines_decorations_class_name, p.lines_decorations_tooltip, p.z_index})
		}
		if p.first_line_decoration_class_name != "" {
			append(&to_render, Decoration_To_Render{first, first, p.first_line_decoration_class_name, p.lines_decorations_tooltip, p.z_index})
		}
	}
	dedup_overlay_render(start, end, to_render[:], &o.result, proc(data: rawptr, d: Decoration_To_Render, out: ^Overlay_Html) {
		o := cast(^Lines_Decorations_Overlay)data
		overlay_open(out, vp_div_atom(), strings.concatenate({"cldr ", d.class_name}, context.temp_allocator))
		if d.tooltip != "" do overlay_attr(out, "title", vp_html_attribute_decode_value(d.tooltip))
		overlay_style_px(out, .Left, o.decorations_left)
		overlay_style_px(out, .Width, o.decorations_width)
		overlay_close(out)
	}, o)
}
