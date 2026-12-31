// Ported from vscode/src/vs/editor/browser/viewParts/overviewRuler/overviewRuler.ts (MIT)
package editor_browser

import "hc:dom"
import ec "hc:editor_common"

// A ruler underneath the editor scrollbar that shows zones, as in the diff editor. It belongs to whoever created it.
Overview_Ruler :: struct {
	using handler: ec.View_Event_Handler,
	ctx:           ^ec.View_Context, // borrowed
	dom_node:      ^dom.Element,
	zone_manager:  ec.Overview_Zone_Manager,
	frame:         Canvas_Frame,
}

// The caller inserts the node.
overview_ruler_create :: proc(ctx: ^ec.View_Context, css_class_name: string, doc: ^dom.Document = nil) -> ^Overview_Ruler {
	r := new(Overview_Ruler)
	r.ctx = ctx
	ec.view_event_handler_init(&r.handler, r)
	options := ctx.configuration.options

	r.dom_node = dom.create_element(vp_document(doc), "canvas")
	dom.set_class_name(r.dom_node, css_class_name)
	dom.style_set(r.dom_node, .Position, "absolute")
	vp_set_layer_hinting(r.dom_node, true)
	dom.style_set(r.dom_node, .Contain, "strict")
	canvas_frame_init(&r.frame, r.dom_node)

	ec.overview_zone_manager_init(&r.zone_manager, r, proc(data: rawptr, line_number: int) -> f64 {
		return ec.view_layout_get_vertical_offset_for_line_number((cast(^Overview_Ruler)data).ctx.view_layout, line_number)
	})
	ec.overview_zone_manager_set_dom_width(&r.zone_manager, 0)
	ec.overview_zone_manager_set_dom_height(&r.zone_manager, 0)
	ec.overview_zone_manager_set_outer_height(&r.zone_manager, ec.view_layout_get_scroll_height(ctx.view_layout))
	ec.overview_zone_manager_set_line_height(&r.zone_manager, options.line_height)
	ec.overview_zone_manager_set_pixel_ratio(&r.zone_manager, options.pixel_ratio)

	r.on_configuration_changed = proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
		r := cast(^Overview_Ruler)data
		options := r.ctx.configuration.options
		if ec.view_configuration_changed_event_has_changed(e, .Line_Height) {
			ec.overview_zone_manager_set_line_height(&r.zone_manager, options.line_height)
			render(r)
		}
		if ec.view_configuration_changed_event_has_changed(e, .Pixel_Ratio) {
			ec.overview_zone_manager_set_pixel_ratio(&r.zone_manager, options.pixel_ratio)
			apply_size(r)
			render(r)
		}
		return true
	}
	r.on_flushed = proc(data: rawptr, _: ec.View_Flushed_Event) -> bool {
		render(cast(^Overview_Ruler)data)
		return true
	}
	r.on_scroll_changed = proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {
		r := cast(^Overview_Ruler)data
		if e.scroll_height_changed {
			ec.overview_zone_manager_set_outer_height(&r.zone_manager, e.scroll_height)
			render(r)
		}
		return true
	}
	r.on_zones_changed = proc(data: rawptr, _: ec.View_Zones_Changed_Event) -> bool {
		render(cast(^Overview_Ruler)data)
		return true
	}
	ec.view_context_add_event_handler(ctx, &r.handler)
	return r
}

overview_ruler_destroy :: proc(r: ^Overview_Ruler) {
	if r == nil do return
	ec.view_context_remove_event_handler(r.ctx, &r.handler)
	vp_destroy_node(&r.dom_node)
	canvas_frame_destroy(&r.frame)
	ec.overview_zone_manager_destroy(&r.zone_manager)
	free(r)
}

overview_ruler_get_dom_node :: proc(r: ^Overview_Ruler) -> ^dom.Element {return r.dom_node}

@(private = "file")
apply_size :: proc(r: ^Overview_Ruler) {
	m := &r.zone_manager
	dom.style_set_px(r.dom_node, .Width, ec.overview_zone_manager_get_dom_width(m))
	dom.style_set_px(r.dom_node, .Height, ec.overview_zone_manager_get_dom_height(m))
	canvas_frame_set_size(&r.frame, int(ec.overview_zone_manager_get_canvas_width(m)), int(ec.overview_zone_manager_get_canvas_height(m)))
}

overview_ruler_set_layout :: proc(r: ^Overview_Ruler, position: ec.Overview_Ruler_Position) {
	dom.style_set_px(r.dom_node, .Top, f64(position.top))
	dom.style_set_px(r.dom_node, .Right, f64(position.right))
	width_changed := ec.overview_zone_manager_set_dom_width(&r.zone_manager, f64(position.width))
	height_changed := ec.overview_zone_manager_set_dom_height(&r.zone_manager, f64(position.height))
	if width_changed || height_changed {
		apply_size(r)
		render(r)
	}
}

// Copies the zones.
overview_ruler_set_zones :: proc(r: ^Overview_Ruler, zones: []ec.Overview_Ruler_Zone) {
	ec.overview_zone_manager_set_zones(&r.zone_manager, zones)
	render(r)
}

@(private = "file")
render :: proc(r: ^Overview_Ruler) {
	m := &r.zone_manager
	if ec.overview_zone_manager_get_outer_height(m) == 0 do return
	color_zones := ec.overview_zone_manager_resolve_color_zones(m, context.temp_allocator)
	id_to_color := ec.overview_zone_manager_get_id2color(m)
	width := f64(r.frame.width)

	canvas_frame_begin(&r.frame)
	defer canvas_frame_end(&r.frame)
	current: ec.Color_Zone // color id 0 = none
	color: dom.Color
	for zone in color_zones {
		if zone.color_id == current.color_id && current.to >= zone.from {
			current.to = max(current.to, zone.to)
			continue
		}
		if current.color_id != 0 do canvas_frame_rect(&r.frame, 0, f64(current.from), width, f64(current.to - current.from), color)
		if zone.color_id != current.color_id do color, _ = dom.color_parse(id_to_color[zone.color_id])
		current = zone
	}
	if current.color_id != 0 do canvas_frame_rect(&r.frame, 0, f64(current.from), width, f64(current.to - current.from), color)
}
