// Ported from vscode/src/vs/editor/browser/viewParts/marginDecorations/marginDecorations.ts (MIT)
package editor_browser

import "core:strings"
import ec "hc:editor_common"

// Decorations with a `margin_class_name`. End it with dynamic_view_overlay_destroy.
Margin_View_Line_Decorations_Overlay :: struct {
	using overlay: Dynamic_View_Overlay,
	result:        Line_Outputs,
}

margin_view_line_decorations_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Margin_View_Line_Decorations_Overlay {
	o := new(Margin_View_Line_Decorations_Overlay)
	dynamic_view_overlay_init(&o.overlay, o, ctx)
	vp_render_after_changes(&o.handler)
	o.on_configuration_changed = proc(_: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {return true}
	o.on_decorations_changed = vp_render_after_decorations_changed
	o.prepare_render = proc(data: rawptr, ctx: ^Rendering_Context) {
		o := cast(^Margin_View_Line_Decorations_Overlay)data
		start, end := ctx.visible_range.start_line_number, ctx.visible_range.end_line_number
		line_outputs_reset(&o.result, end - start + 1)
		to_render := make([dynamic]Decoration_To_Render, context.temp_allocator)
		for d in rendering_context_get_decorations_in_viewport(ctx) {
			if d.options.margin_class_name == "" do continue
			append(&to_render, Decoration_To_Render{d.range.start_line_number, d.range.end_line_number, d.options.margin_class_name, "", d.options.z_index})
		}
		dedup_overlay_render(start, end, to_render[:], &o.result, proc(_: rawptr, d: Decoration_To_Render, out: ^Overlay_Html) {
			overlay_open(out, vp_div_atom(), strings.concatenate({"cmdr ", d.class_name}, context.temp_allocator))
			overlay_close(out)
		})
	}
	o.render = proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html) {
		line_outputs_render(&(cast(^Margin_View_Line_Decorations_Overlay)data).result, start_line_number, line_number, out)
	}
	o.destroy = proc(data: rawptr) {
		o := cast(^Margin_View_Line_Decorations_Overlay)data
		line_outputs_destroy(&o.result)
		free(o)
	}
	return o
}
