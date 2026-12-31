// Ported from vscode/src/vs/editor/browser/viewParts/viewZones/viewZones.ts (MIT)
package editor_browser

import "hc:dom"
import ec "hc:editor_common"

@(private = "file")
My_View_Zone :: struct {
	id:                string, // of the whitespace; borrowed from the layout
	delegate:          ^View_Zone, // borrowed
	is_in_hidden_area: bool,
	is_visible:        bool,
	dom_node:          ^dom.Element, // belongs to the owner of the zone
	margin_dom_node:   ^dom.Element, // the same; may be nil
	viewport_data:     Maybe(ec.View_Whitespace_Viewport_Data), // only during `render`
}

// Rectangles between the editor lines, for inline diffs, peeking an implementation, etc. End it with view_part_destroy.
View_Zones :: struct {
	using part:      View_Part,
	zones:           [dynamic]^My_View_Zone, // owned, in the order they were added
	zones_by_id:     map[string]^My_View_Zone,
	line_height:     f64,
	content_width:   f64,
	content_left:    f64,
	dom_node:        ^dom.Element,
	margin_dom_node: ^dom.Element,
}

view_zones_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document = nil) -> ^View_Zones {
	v := new(View_Zones)
	view_part_init(&v.part, v, ctx)
	v.zones.allocator = context.allocator
	v.zones_by_id.allocator = context.allocator
	read_options(v)
	document := vp_document(doc)
	v.dom_node = vp_div(document, "view-zones")
	v.margin_dom_node = vp_div(document, "margin-view-zones")
	for n in ([2]^dom.Element{v.dom_node, v.margin_dom_node}) {
		dom.style_set(n, .Position, "absolute")
		vp_set_presentation(n)
	}

	v.on_configuration_changed = proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
		v := cast(^View_Zones)data
		read_options(v)
		if ec.view_configuration_changed_event_has_changed(e, .Line_Height) do recompute_whitespaces_props(v)
		return true
	}
	v.on_line_mapping_changed = proc(data: rawptr, _: ec.View_Line_Mapping_Changed_Event) -> bool {
		return recompute_whitespaces_props(cast(^View_Zones)data)
	}
	v.on_lines_deleted = proc(_: rawptr, _: ec.View_Lines_Deleted_Event) -> bool {return true}
	v.on_lines_inserted = proc(_: rawptr, _: ec.View_Lines_Inserted_Event) -> bool {return true}
	v.on_zones_changed = proc(_: rawptr, _: ec.View_Zones_Changed_Event) -> bool {return true}
	v.on_scroll_changed = proc(_: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return e.scroll_top_changed || e.scroll_width_changed}
	v.render = render
	v.destroy = proc(data: rawptr) {
		v := cast(^View_Zones)data
		vp_detach_children(v.dom_node)
		vp_detach_children(v.margin_dom_node)
		for z in v.zones do free(z)
		delete(v.zones)
		delete(v.zones_by_id)
		vp_destroy_node(&v.dom_node)
		vp_destroy_node(&v.margin_dom_node)
		free(v)
	}
	return v
}

@(private = "file")
read_options :: proc(v: ^View_Zones) {
	options := v.ctx.configuration.options
	v.line_height = options.line_height
	v.content_width = f64(options.layout_info.content_width)
	v.content_left = f64(options.layout_info.content_left)
}

@(private = "file")
recompute_whitespaces_props :: proc(v: ^View_Zones) -> bool {
	if len(v.zones) == 0 do return false
	State :: struct {
		v:            ^View_Zones,
		old:          map[string]ec.Editor_Whitespace,
		had_a_change: bool,
	}
	s := State{v = v}
	s.old = make(map[string]ec.Editor_Whitespace, context.temp_allocator)
	for w in ec.view_layout_get_whitespaces(v.ctx.view_layout, context.temp_allocator) do s.old[w.id] = w
	ec.view_model_change_whitespace(v.ctx.view_model, &s, proc(data: rawptr, accessor: ^ec.Whitespace_Change_Accessor) {
		s := cast(^State)data
		for zone in s.v.zones {
			props := compute_whitespace_props(s.v, zone.delegate)
			zone.is_in_hidden_area = props.is_in_hidden_area
			old, ok := s.old[zone.id]
			if ok && (old.after_line_number != props.after_view_line_number || old.height != props.height_in_px) {
				accessor.change_one_whitespace(accessor.data, zone.id, props.after_view_line_number, props.height_in_px)
				call_on_computed_height(zone.delegate, props.height_in_px)
				s.had_a_change = true
			}
		}
	})
	return s.had_a_change
}

@(private = "file")
Computed_Props :: struct {
	is_in_hidden_area:      bool,
	after_view_line_number: int,
	height_in_px:           f64,
	min_width_in_px:        f64,
}

@(private = "file")
compute_whitespace_props :: proc(v: ^View_Zones, zone: ^View_Zone) -> Computed_Props {
	height := zone.height_in_px.? or_else v.line_height * (zone.height_in_lines.? or_else 1)
	min_width := zone.min_width_in_px.? or_else 0
	if zone.after_line_number == 0 do return {false, 0, height, min_width}

	model := v.ctx.view_model.model
	after: ec.Position
	if after_column, ok := zone.after_column.?; ok {
		after = ec.text_model_validate_position(model, {zone.after_line_number, after_column})
	} else {
		line_number := ec.text_model_validate_position(model, {zone.after_line_number, 1}).line_number
		after = {line_number, ec.text_model_get_line_max_column(model, line_number)}
	}
	before: ec.Position
	if after.column == ec.text_model_get_line_max_column(model, after.line_number) {
		before = ec.text_model_validate_position(model, {after.line_number + 1, 1})
	} else {
		before = ec.text_model_validate_position(model, {after.line_number, after.column + 1})
	}

	c := v.ctx.view_model.coordinates_converter
	view_position := c.convert_model_position_to_view_position(c.data, after, zone.after_column_affinity.? or_else .None, true)
	is_visible := zone.show_in_hidden_areas || c.model_position_is_visible(c.data, before)
	return {!is_visible, view_position.line_number, height if is_visible else 0, min_width}
}

// Whether the zones changed.
view_zones_change_view_zones :: proc(v: ^View_Zones, data: rawptr, callback: View_Zone_Change_Callback) -> bool {
	State :: struct {
		v:                  ^View_Zones,
		data:               rawptr,
		callback:           View_Zone_Change_Callback,
		accessor:           ^ec.Whitespace_Change_Accessor,
		zones_have_changed: bool,
	}
	s := State{v = v, data = data, callback = callback}
	ec.view_model_change_whitespace(v.ctx.view_model, &s, proc(data: rawptr, accessor: ^ec.Whitespace_Change_Accessor) {
		s := cast(^State)data
		s.accessor = accessor
		s.callback(s.data, {
			data = s,
			add_zone = proc(data: rawptr, zone: ^View_Zone) -> string {
				s := cast(^State)data
				s.zones_have_changed = true
				return add_zone(s.v, s.accessor, zone)
			},
			remove_zone = proc(data: rawptr, id: string) {
				s := cast(^State)data
				if remove_zone(s.v, s.accessor, id) do s.zones_have_changed = true
			},
			layout_zone = proc(data: rawptr, id: string) {
				s := cast(^State)data
				if layout_zone(s.v, s.accessor, id) do s.zones_have_changed = true
			},
		})
	})
	return s.zones_have_changed
}

@(private = "file")
VIEW_ZONE_ATTRIBUTE :: "monaco-view-zone"
@(private = "file")
VISIBLE_VIEW_ZONE_ATTRIBUTE :: "monaco-visible-view-zone"

@(private = "file")
add_zone :: proc(v: ^View_Zones, accessor: ^ec.Whitespace_Change_Accessor, delegate: ^View_Zone) -> string {
	props := compute_whitespace_props(v, delegate)
	ordinal := delegate.ordinal.? or_else (delegate.after_column.? or_else 10000)
	id := accessor.insert_whitespace(accessor.data, props.after_view_line_number, ordinal, props.height_in_px, props.min_width_in_px)
	zone := new(My_View_Zone, v.zones.allocator)
	zone^ = {
		id                = id,
		delegate          = delegate,
		is_in_hidden_area = props.is_in_hidden_area,
		dom_node          = delegate.dom_node,
		margin_dom_node   = delegate.margin_dom_node,
	}
	call_on_computed_height(delegate, props.height_in_px)

	attach :: proc(parent, n: ^dom.Element, id: string) {
		if n == nil do return
		dom.style_set(n, .Position, "absolute")
		dom.style_set(n, .Width, "100%")
		dom.style_set(n, .Display, "none")
		dom.set_attribute(n, VIEW_ZONE_ATTRIBUTE, id)
		dom.append_child(parent, n)
	}
	attach(v.dom_node, zone.dom_node, id)
	attach(v.margin_dom_node, zone.margin_dom_node, id)
	append(&v.zones, zone)
	v.zones_by_id[id] = zone
	ec.view_event_handler_set_should_render(&v.handler)
	return id
}

@(private = "file")
remove_zone :: proc(v: ^View_Zones, accessor: ^ec.Whitespace_Change_Accessor, id: string) -> bool {
	zone, ok := v.zones_by_id[id]
	if !ok do return false
	delete_key(&v.zones_by_id, id)
	for z, i in v.zones do if z == zone {
		ordered_remove(&v.zones, i)
		break
	}
	for n in ([2]^dom.Element{zone.dom_node, zone.margin_dom_node}) do if n != nil {
		dom.remove_attribute(n, VISIBLE_VIEW_ZONE_ATTRIBUTE)
		dom.remove_attribute(n, VIEW_ZONE_ATTRIBUTE)
		dom.remove(n)
	}
	accessor.remove_whitespace(accessor.data, zone.id) // last: this frees the id
	free(zone, v.zones.allocator)
	ec.view_event_handler_set_should_render(&v.handler)
	return true
}

@(private = "file")
layout_zone :: proc(v: ^View_Zones, accessor: ^ec.Whitespace_Change_Accessor, id: string) -> bool {
	zone, ok := v.zones_by_id[id]
	if !ok do return false
	props := compute_whitespace_props(v, zone.delegate)
	zone.is_in_hidden_area = props.is_in_hidden_area
	accessor.change_one_whitespace(accessor.data, zone.id, props.after_view_line_number, props.height_in_px)
	call_on_computed_height(zone.delegate, props.height_in_px)
	ec.view_event_handler_set_should_render(&v.handler)
	return true
}

view_zones_should_suppress_mouse_down_on_view_zone :: proc(v: ^View_Zones, id: string) -> bool {
	zone, ok := v.zones_by_id[id]
	return ok && zone.delegate.suppress_mouse_down
}

@(private = "file")
call_on_computed_height :: proc(zone: ^View_Zone, height: f64) {
	if zone.on_computed_height != nil do zone.on_computed_height(zone.data, height)
}

@(private = "file")
render :: proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
	v := cast(^View_Zones)data
	has_visible_zone := false
	for w in ctx.viewport_data.whitespace_viewport_data {
		zone, ok := v.zones_by_id[w.id]
		if !ok || zone.is_in_hidden_area do continue
		zone.viewport_data = w
		has_visible_zone = true
	}

	for zone in v.zones {
		new_top, new_height: f64
		new_display := "none"
		absolute_top := -1000000.0
		if w, ok := zone.viewport_data.?; ok {
			new_top = w.vertical_offset - ctx.big_numbers_delta
			new_height = w.height
			new_display = "block"
			absolute_top = w.vertical_offset
			if !zone.is_visible do dom.set_attribute(zone.dom_node, VISIBLE_VIEW_ZONE_ATTRIBUTE, "true")
			zone.is_visible = true
			zone.viewport_data = nil
		} else if zone.is_visible {
			dom.remove_attribute(zone.dom_node, VISIBLE_VIEW_ZONE_ATTRIBUTE)
			zone.is_visible = false
		}
		if d := zone.delegate; d.on_dom_node_top != nil do d.on_dom_node_top(d.data, rendering_context_get_scrolled_top_from_absolute_top(ctx, absolute_top))
		for n in ([2]^dom.Element{zone.dom_node, zone.margin_dom_node}) do if n != nil {
			dom.style_set_px(n, .Top, new_top)
			dom.style_set_px(n, .Height, new_height)
			dom.style_set(n, .Display, new_display)
		}
	}

	if has_visible_zone {
		dom.style_set_px(v.dom_node, .Width, max(ctx.scroll_width, v.content_width))
		dom.style_set_px(v.margin_dom_node, .Width, v.content_left)
	}
}
