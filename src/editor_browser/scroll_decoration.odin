// Ported from vscode/src/vs/editor/browser/viewParts/scrollDecoration/scrollDecoration.ts (MIT)
package editor_browser

import "hc:dom"
import ec "hc:editor_common"

// The shadow at the top of a scrolled editor. End it with view_part_destroy.
Scroll_Decoration_View_Part :: struct {
	using part:  View_Part,
	dom_node:    ^dom.Element,
	scroll_top:  f64,
	width:       f64,
	should_show: bool,
	use_shadows: bool,
}

scroll_decoration_view_part_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^Scroll_Decoration_View_Part {
	s := new(Scroll_Decoration_View_Part)
	view_part_init(&s.part, s, ctx)
	update_width(s)
	s.use_shadows = ctx.configuration.options.scrollbar.use_shadows
	s.dom_node = vp_div(vp_document(doc))
	vp_set_presentation(s.dom_node)

	s.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		s := cast(^Scroll_Decoration_View_Part)data
		s.use_shadows = s.ctx.configuration.options.scrollbar.use_shadows
		update_width(s)
		update_should_show(s)
		return true
	}
	s.on_scroll_changed = proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {
		s := cast(^Scroll_Decoration_View_Part)data
		s.scroll_top = e.scroll_top
		return update_should_show(s)
	}
	s.render = proc(data: rawptr, _: ^Restricted_Rendering_Context) {
		s := cast(^Scroll_Decoration_View_Part)data
		dom.style_set_px(s.dom_node, .Width, s.width)
		dom.set_class_name(s.dom_node, "scroll-decoration" if s.should_show else "")
	}
	s.destroy = proc(data: rawptr) {
		s := cast(^Scroll_Decoration_View_Part)data
		vp_destroy_node(&s.dom_node)
		free(s)
	}
	return s
}

scroll_decoration_view_part_get_dom_node :: proc(s: ^Scroll_Decoration_View_Part) -> ^dom.Element {return s.dom_node}

@(private = "file")
update_should_show :: proc(s: ^Scroll_Decoration_View_Part) -> bool {
	new_should_show := s.use_shadows && s.scroll_top > 0
	if s.should_show == new_should_show do return false
	s.should_show = new_should_show
	return true
}

@(private = "file")
update_width :: proc(s: ^Scroll_Decoration_View_Part) {
	layout_info := s.ctx.configuration.options.layout_info
	minimap := layout_info.minimap
	if minimap.render_minimap == .None || (minimap.minimap_width > 0 && minimap.minimap_left == 0) do s.width = f64(layout_info.width)
	else do s.width = f64(layout_info.width - layout_info.vertical_scrollbar_width)
}
