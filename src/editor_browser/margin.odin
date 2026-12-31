// Ported from vscode/src/vs/editor/browser/viewParts/margin/margin.ts (MIT)
package editor_browser

import "hc:dom"
import ec "hc:editor_common"

MARGIN_CLASS_NAME :: "glyph-margin"
MARGIN_OUTER_CLASS_NAME :: "margin"

// The vertical strip on the left of the editor's content area: line numbers, folding markers and decorations. End it with
// view_part_destroy.
Margin :: struct {
	using part:                       View_Part,
	dom_node:                         ^dom.Element,
	glyph_margin_background_dom_node: ^dom.Element,
	can_use_layer_hinting:            bool,
	content_left:                     f64,
	glyph_margin_left:                f64,
	glyph_margin_width:               f64,
}

margin_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^Margin {
	m := new(Margin)
	view_part_init(&m.part, m, ctx)
	read_options(m)
	document := vp_document(doc)
	m.dom_node = vp_div(document, MARGIN_OUTER_CLASS_NAME)
	dom.style_set(m.dom_node, .Position, "absolute")
	vp_set_presentation(m.dom_node)
	m.glyph_margin_background_dom_node = vp_div(document, MARGIN_CLASS_NAME)
	dom.append_child(m.dom_node, m.glyph_margin_background_dom_node)

	m.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		read_options(cast(^Margin)data)
		return true
	}
	m.on_scroll_changed = proc(_: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return e.scroll_top_changed}
	m.render = proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
		m := cast(^Margin)data
		vp_set_layer_hinting(m.dom_node, m.can_use_layer_hinting)
		dom.style_set(m.dom_node, .Contain, "strict")
		dom.style_set_px(m.dom_node, .Top, -(ctx.scroll_top - ctx.big_numbers_delta))
		height := min(ctx.scroll_height, 1000000)
		dom.style_set_px(m.dom_node, .Height, height)
		dom.style_set_px(m.dom_node, .Width, m.content_left)
		dom.style_set_px(m.glyph_margin_background_dom_node, .Left, m.glyph_margin_left)
		dom.style_set_px(m.glyph_margin_background_dom_node, .Width, m.glyph_margin_width)
		dom.style_set_px(m.glyph_margin_background_dom_node, .Height, height)
	}
	m.destroy = proc(data: rawptr) {
		m := cast(^Margin)data
		vp_destroy_node(&m.dom_node)
		free(m)
	}
	return m
}

margin_get_dom_node :: proc(m: ^Margin) -> ^dom.Element {return m.dom_node}

@(private = "file")
read_options :: proc(m: ^Margin) {
	options := m.ctx.configuration.options
	m.can_use_layer_hinting = !options.disable_layer_hinting
	m.content_left = f64(options.layout_info.content_left)
	m.glyph_margin_left = f64(options.layout_info.glyph_margin_left)
	m.glyph_margin_width = f64(options.layout_info.glyph_margin_width)
}
