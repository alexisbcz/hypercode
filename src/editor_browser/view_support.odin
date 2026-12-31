// Helpers shared by the view parts; no upstream counterpart.
package editor_browser

import "core:math"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

// `Math.round`: ties go up.
@(private)
vp_round :: proc(x: f64) -> f64 {return math.floor(x + 0.5)}

@(private)
vp_color :: proc(c: base.Color) -> dom.Color {
	return {f32(c.rgba.r) / 255, f32(c.rgba.g) / 255, f32(c.rgba.b) / 255, f32(c.rgba.a)}
}

@(private)
vp_color_css :: proc(c: base.Color, allocator := context.temp_allocator) -> string {
	return base.color_to_string(c, allocator)
}

// A theme colour; `ok` is false when the theme does not define it.
@(private)
vp_theme_color :: proc(theme: ^ec.Editor_Theme, id: string) -> (color: base.Color, ok: bool) {
	return ec.editor_theme_get_color(theme, id).?
}

// A detached <div>, owned by the caller until it is inserted.
@(private)
vp_div :: proc(doc: ^dom.Document, class := "") -> ^dom.Element {
	n := dom.create_element(doc, "div")
	if class != "" do dom.set_class_name(n, class)
	return n
}

// Destroys a node, attached or not, and clears the reference.
@(private)
vp_destroy_node :: proc(n: ^^dom.Element) {
	if n^ != nil do dom.destroy(n^)
	n^ = nil
}

// `renderResult`: what an overlay shows in each visible line. The memory is reused by the next frame. The zero value is ready to use.
@(private)
Line_Outputs :: struct {
	lines: [dynamic]Overlay_Html,
	count: int, // of `lines`, those that belong to the frame
}

// Starts a frame with empty lines.
@(private)
line_outputs_reset :: proc(o: ^Line_Outputs, count: int) {
	o.count = max(0, count)
	if len(o.lines) < o.count do resize(&o.lines, o.count)
	for &l in o.lines[:o.count] do overlay_html_clear(&l)
}

@(private)
line_outputs_render :: proc(o: ^Line_Outputs, start_line_number, line_number: int, out: ^Overlay_Html) {
	index := line_number - start_line_number
	if index >= 0 && index < o.count do overlay_append(out, &o.lines[index])
}

@(private)
line_outputs_destroy :: proc(o: ^Line_Outputs) {
	for &l in o.lines do overlay_html_destroy(&l)
	delete(o.lines)
	o^ = {}
}

// The atom of `div`, for overlays.
@(private)
vp_div_atom :: proc() -> dom.Atom {
	@(static) div: dom.Atom
	if div == 0 do div = dom.atom("div")
	return div
}

// The events after which most overlays render again.
@(private)
vp_render_after_changes :: proc(h: ^ec.View_Event_Handler) {
	h.on_flushed = proc(_: rawptr, _: ec.View_Flushed_Event) -> bool {return true}
	h.on_lines_changed = proc(_: rawptr, _: ec.View_Lines_Changed_Event) -> bool {return true}
	h.on_lines_deleted = proc(_: rawptr, _: ec.View_Lines_Deleted_Event) -> bool {return true}
	h.on_lines_inserted = proc(_: rawptr, _: ec.View_Lines_Inserted_Event) -> bool {return true}
	h.on_scroll_changed = proc(_: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return e.scroll_top_changed}
	h.on_zones_changed = proc(_: rawptr, _: ec.View_Zones_Changed_Event) -> bool {return true}
}

@(private)
vp_render_after_decorations_changed :: proc(_: rawptr, _: ec.View_Decorations_Changed_Event) -> bool {return true}

@(private)
vp_convert_view_position_to_model_position :: proc(ctx: ^ec.View_Context, position: ec.Position) -> ec.Position {
	c := ctx.view_model.coordinates_converter
	return c.convert_view_position_to_model_position(c.data, position)
}

@(private)
vp_convert_model_position_to_view_position :: proc(ctx: ^ec.View_Context, position: ec.Position) -> ec.Position {
	c := ctx.view_model.coordinates_converter
	return c.convert_model_position_to_view_position(c.data, position)
}

// `setLayerHinting`
@(private)
vp_set_layer_hinting :: proc(n: ^dom.Element, layer_hint: bool) {
	if layer_hint do dom.style_set(n, .Transform, "translate3d(0px, 0px, 0px)")
	else do dom.style_remove(n, .Transform)
}

@(private)
vp_document :: proc(doc: ^dom.Document) -> ^dom.Document {return doc if doc != nil else ui.get_active_document()}

@(private)
vp_set_presentation :: proc(n: ^dom.Element) {
	dom.set_attribute(n, "role", "presentation")
	dom.set_attribute(n, "aria-hidden", "true")
}

@(private)
vp_span_atom :: proc() -> dom.Atom {
	@(static) span: dom.Atom
	if span == 0 do span = dom.atom("span")
	return span
}

// Takes all children out without destroying them: for nodes that belong to others.
@(private)
vp_detach_children :: proc(n: ^dom.Element) {
	for n.first != nil do dom.remove(n.first)
}

// The opposite of base.html_attribute_encode_value, in the temporary allocator: attributes of DOM nodes are not parsed as HTML.
@(private)
vp_html_attribute_decode_value :: proc(s: string) -> string {
	result := s
	for pair in ([?][2]string{{"&lt;", "<"}, {"&gt;", ">"}, {"&quot;", "\""}, {"&apos;", "'"}, {"&#39;", "'"}, {"&amp;", "&"}}) {
		result, _ = strings.replace_all(result, pair[0], pair[1], context.temp_allocator)
	}
	return result
}
