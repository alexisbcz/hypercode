// Ported from vscode/src/vs/editor/browser/view/viewOverlays.ts (MIT)
//
// Dropped: `omitLinesWhileEmpty`, which only the GPU editor uses.
//
// Upstream overrides `shouldRender` to ask the overlays too. The view reads `needs_render` of the part, so here `overlay_watcher`, an
// event handler behind those of all overlays, copies their wish to render into the part.
package editor_browser

import "base:runtime"
import "hc:dom"
import ec "hc:editor_common"

View_Overlays_Kind :: enum u8 {
	Content,
	Margin,
}

// `ViewOverlays` with its subclasses `ContentViewOverlays` and `MarginViewOverlays`: a row per visible line in which every overlay draws.
View_Overlays :: struct {
	using part:       View_Part,
	kind:             View_Overlays_Kind,
	visible_lines:    Visible_Lines_Collection(^View_Overlay_Line), // its dom_node is the node of the part
	dynamic_overlays: [dynamic]^Dynamic_View_Overlay, // owned
	overlay_watcher:  ec.View_Event_Handler,
	is_focused:       bool,
	content_width:    f64,
	content_left:     f64,
}

@(private)
View_Overlay_Line :: struct {
	overlays:         ^View_Overlays, // borrowed
	dom_node:         ^dom.Element, // the row; destroyed by the collection
	rendered_content: Overlay_Html,
}

content_view_overlays_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^View_Overlays {
	v := create(ctx, doc, .Content)
	dom.style_set_px(v.visible_lines.dom_node, .Height, 0)
	return v
}

margin_view_overlays_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^View_Overlays {
	v := create(ctx, doc, .Margin)
	dom.set_class_name(v.visible_lines.dom_node, "margin-view-overlays")
	dom.style_set_px(v.visible_lines.dom_node, .Width, 1)
	return v
}

view_overlays_get_dom_node :: proc(v: ^View_Overlays) -> ^dom.Element {return v.visible_lines.dom_node}

// Takes over the overlay.
view_overlays_add_dynamic_overlay :: proc(v: ^View_Overlays, overlay: ^Dynamic_View_Overlay) {
	append(&v.dynamic_overlays, overlay)
	// The watcher must see the events after the overlay did.
	ec.view_context_remove_event_handler(v.ctx, &v.overlay_watcher)
	ec.view_context_add_event_handler(v.ctx, &v.overlay_watcher)
}

@(private = "file")
read_config :: proc(v: ^View_Overlays) {
	options := v.ctx.configuration.options
	v.content_width = f64(options.layout_info.content_width)
	v.content_left = f64(options.layout_info.content_left)
	apply_font_info(v.visible_lines.dom_node, options.font_info)
}

@(private = "file")
create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document, kind: View_Overlays_Kind) -> ^View_Overlays {
	v := new(View_Overlays)
	view_part_init(&v.part, v, ctx)
	v.kind = kind
	visible_lines_collection_init(&v.visible_lines, ctx, vp_document(doc), Line_Operations(^View_Overlay_Line) {
		data = v,
		create_line = proc(data: rawptr) -> ^View_Overlay_Line {
			line := new(View_Overlay_Line, runtime.heap_allocator())
			line.overlays = cast(^View_Overlays)data
			return line
		},
		destroy_line = proc(line: ^View_Overlay_Line) {
			overlay_html_destroy(&line.rendered_content)
			free(line, runtime.heap_allocator())
		},
		on_content_changed = proc(_: ^^View_Overlay_Line) {},
		on_tokens_changed = proc(_: ^^View_Overlay_Line) {},
		get_dom_node = proc(line: ^View_Overlay_Line) -> ^dom.Element {return line.dom_node},
		set_dom_node = proc(line: ^View_Overlay_Line, node: ^dom.Element) {line.dom_node = node},
		render_line = render_line,
		layout_line = proc(line: ^View_Overlay_Line, _: int, delta_top, line_height: f64) {
			if line.dom_node == nil do return
			dom.style_set_px(line.dom_node, .Top, delta_top)
			dom.style_set_px(line.dom_node, .Height, line_height)
			dom.style_set_px(line.dom_node, .Line_Height, line_height)
		},
	})
	dom.set_class_name(v.visible_lines.dom_node, "view-overlays")
	read_config(v)

	ec.view_event_handler_init(&v.overlay_watcher, v)
	v.overlay_watcher.handle_events = proc(data: rawptr, _: []ec.View_Event) {
		self := cast(^View_Overlays)data
		for overlay in self.dynamic_overlays do if overlay.needs_render do self.needs_render = true
	}
	ec.view_context_add_event_handler(ctx, &v.overlay_watcher)

	v.destroy = proc(data: rawptr) {
		self := cast(^View_Overlays)data
		ec.view_context_remove_event_handler(self.ctx, &self.overlay_watcher)
		for overlay in self.dynamic_overlays do dynamic_view_overlay_destroy(overlay)
		delete(self.dynamic_overlays)
		visible_lines_collection_destroy(&self.visible_lines)
		free(self)
	}
	v.prepare_render = proc(data: rawptr, ctx: ^Rendering_Context) {
		self := cast(^View_Overlays)data
		for overlay in self.dynamic_overlays do if overlay.needs_render {
			if overlay.prepare_render != nil do overlay.prepare_render(overlay.data, ctx)
			ec.view_event_handler_on_did_render(&overlay.handler)
		}
	}
	v.render = render

	// ----- event handlers
	v.on_configuration_changed = proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
		self := cast(^View_Overlays)data
		visible_lines_collection_on_configuration_changed(&self.visible_lines, e)
		read_config(self)
		return true
	}
	v.on_flushed = proc(data: rawptr, e: ec.View_Flushed_Event) -> bool {
		return visible_lines_collection_on_flushed(&(cast(^View_Overlays)data).visible_lines, e)
	}
	v.on_focus_changed = proc(data: rawptr, e: ec.View_Focus_Changed_Event) -> bool {
		(cast(^View_Overlays)data).is_focused = e.is_focused
		return true
	}
	v.on_lines_changed = proc(data: rawptr, e: ec.View_Lines_Changed_Event) -> bool {
		return visible_lines_collection_on_lines_changed(&(cast(^View_Overlays)data).visible_lines, e)
	}
	v.on_lines_deleted = proc(data: rawptr, e: ec.View_Lines_Deleted_Event) -> bool {
		return visible_lines_collection_on_lines_deleted(&(cast(^View_Overlays)data).visible_lines, e)
	}
	v.on_lines_inserted = proc(data: rawptr, e: ec.View_Lines_Inserted_Event) -> bool {
		return visible_lines_collection_on_lines_inserted(&(cast(^View_Overlays)data).visible_lines, e)
	}
	v.on_scroll_changed = proc(_: rawptr, _: ec.View_Scroll_Changed_Event) -> bool {return true}
	v.on_tokens_changed = proc(data: rawptr, e: ec.View_Tokens_Changed_Event) -> bool {
		return visible_lines_collection_on_tokens_changed(&(cast(^View_Overlays)data).visible_lines, e)
	}
	v.on_zones_changed = proc(data: rawptr, e: ec.View_Zones_Changed_Event) -> bool {
		return visible_lines_collection_on_zones_changed(&(cast(^View_Overlays)data).visible_lines, e)
	}
	return v
}

@(private = "file")
render :: proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
	v := cast(^View_Overlays)data
	node := v.visible_lines.dom_node
	visible_lines_collection_render_lines(&v.visible_lines, ctx.viewport_data)
	switch v.kind {
	case .Content:
		dom.style_set_px(node, .Width, max(ctx.scroll_width, v.content_width))
	case .Margin:
		dom.style_set_px(node, .Height, min(ctx.scroll_height, 1000000))
		dom.style_set_px(node, .Width, v.content_left)
	}
	dom.toggle_class(node, "focused", v.is_focused)
}

@(private = "file")
render_line :: proc(
	line: ^View_Overlay_Line,
	line_number: int,
	delta_top, line_height: f64,
	viewport_data: ^ec.Viewport_Data,
	b: ^dom.Builder,
) -> bool {
	@(static) scratch: Overlay_Html
	overlay_html_clear(&scratch)
	for overlay in line.overlays.dynamic_overlays {
		if overlay.render != nil do overlay.render(overlay.data, viewport_data.start_line_number, line_number, &scratch)
	}
	// Upstream starts with `null`, which equals no text, so a new line always gets a row.
	if line.dom_node != nil && overlay_html_equals(&line.rendered_content, &scratch) do return false
	overlay_html_clear(&line.rendered_content)
	overlay_append(&line.rendered_content, &scratch)

	@(static) div: dom.Atom
	if div == 0 do div = dom.atom("div")
	dom.build_open_atom(b, div)
	dom.build_style_px(b, .Top, delta_top)
	dom.build_style_px(b, .Height, line_height)
	dom.build_style_px(b, .Line_Height, line_height)
	overlay_build(&line.rendered_content, b)
	dom.build_close(b)
	return true
}
