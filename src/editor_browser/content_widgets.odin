// Ported from vscode/src/vs/editor/browser/viewParts/contentWidgets/contentWidgets.ts (MIT)
package editor_browser

import "core:math"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

// Kept between a widget that overflows the editor and the left and right edges of the window.
@(private = "file")
OVERFLOWING_WIDGET_WINDOW_PADDING :: 15
// Kept to the top and the bottom of the window.
@(private = "file")
TOP_PADDING :: 22
@(private = "file")
BOTTOM_PADDING :: 22

// Renders the content widgets: elements that belong to an editor position, such as suggestions or parameter hints. The view owns
// it: end it with view_part_destroy.
View_Content_Widgets :: struct {
	using part:                           View_Part,
	view_dom_node:                        ^dom.Element,
	dom_node:                             ^dom.Element,
	overflowing_content_widgets_dom_node: ^dom.Element,
	widgets:                              [dynamic]^Widget, // in the order in which they were added
}

view_content_widgets_create :: proc(ctx: ^ec.View_Context, view_dom_node: ^dom.Element) -> ^View_Content_Widgets {
	v := new(View_Content_Widgets)
	view_part_init(&v.part, v, ctx)
	v.view_dom_node = view_dom_node
	v.widgets.allocator = context.allocator

	v.dom_node = dom.create_element(view_dom_node.doc, "div")
	part_fingerprints_write(v.dom_node, .Content_Widgets)
	dom.set_class_name(v.dom_node, "contentWidgets")
	dom.style_set(v.dom_node, .Position, "absolute")
	dom.style_set_px(v.dom_node, .Top, 0)
	v.overflowing_content_widgets_dom_node = dom.create_element(view_dom_node.doc, "div")
	part_fingerprints_write(v.overflowing_content_widgets_dom_node, .Overflowing_Content_Widgets)
	dom.set_class_name(v.overflowing_content_widgets_dom_node, "overflowingContentWidgets")

	v.on_configuration_changed = proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
		v := cast(^View_Content_Widgets)data
		if ec.view_configuration_changed_event_has_changed(e, .Layout_Info) {
			for w in v.widgets do widget_read_layout(w)
		}
		return true
	}
	// true for inline decorations that can end up relayouting text
	v.on_decorations_changed = proc(data: rawptr, e: ec.View_Decorations_Changed_Event) -> bool {return true}
	v.on_flushed = proc(data: rawptr, e: ec.View_Flushed_Event) -> bool {return true}
	v.on_line_mapping_changed = proc(data: rawptr, e: ec.View_Line_Mapping_Changed_Event) -> bool {return update_anchors(data)}
	v.on_lines_changed = proc(data: rawptr, e: ec.View_Lines_Changed_Event) -> bool {return update_anchors(data)}
	v.on_lines_deleted = proc(data: rawptr, e: ec.View_Lines_Deleted_Event) -> bool {return update_anchors(data)}
	v.on_lines_inserted = proc(data: rawptr, e: ec.View_Lines_Inserted_Event) -> bool {return update_anchors(data)}
	v.on_scroll_changed = proc(data: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return true}
	v.on_zones_changed = proc(data: rawptr, e: ec.View_Zones_Changed_Event) -> bool {return true}

	v.on_before_render = proc(data: rawptr, viewport_data: ^ec.Viewport_Data) {
		v := cast(^View_Content_Widgets)data
		for w in v.widgets do widget_on_before_render(w, viewport_data)
	}
	v.prepare_render = proc(data: rawptr, ctx: ^Rendering_Context) {
		v := cast(^View_Content_Widgets)data
		for i := 0; i < len(v.widgets); i += 1 do v.widgets[i].render_data = widget_prepare_render(v.widgets[i], ctx)
	}
	v.render = proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
		v := cast(^View_Content_Widgets)data
		for i := 0; i < len(v.widgets); i += 1 do widget_render(v.widgets[i], ctx)
	}
	v.destroy = proc(data: rawptr) {
		v := cast(^View_Content_Widgets)data
		// Widgets outlive the view.
		for w in v.widgets {
			if w.dom_node.parent == v.dom_node || w.dom_node.parent == v.overflowing_content_widgets_dom_node do widget_detach(w)
			free(w)
		}
		delete(v.widgets)
		dom.destroy(v.dom_node)
		dom.destroy(v.overflowing_content_widgets_dom_node)
		free(v)
	}
	return v
}

@(private = "file")
update_anchors :: proc(data: rawptr) -> bool {
	v := cast(^View_Content_Widgets)data
	for w in v.widgets do widget_set_anchors(w, w.affinity, w.primary_anchor.model_position, w.secondary_anchor.model_position)
	return true
}

@(private = "file")
find :: proc(v: ^View_Content_Widgets, id: string) -> int {
	for w, i in v.widgets do if w.id == id do return i
	return -1
}

// The widget, its id and its node must stay alive until it is removed.
view_content_widgets_add_widget :: proc(v: ^View_Content_Widgets, widget: ^Content_Widget) {
	w := widget_create(v.ctx, v.view_dom_node, widget)
	if i := find(v, w.id); i >= 0 {
		free(v.widgets[i])
		v.widgets[i] = w
	} else {
		append(&v.widgets, w)
	}
	dom.append_child(v.overflowing_content_widgets_dom_node if w.allow_editor_overflow else v.dom_node, w.dom_node)
	ec.view_event_handler_set_should_render(&v.handler)
}

// Anchors are model positions. `preference` is borrowed until the next call.
view_content_widgets_set_widget_position :: proc(
	v: ^View_Content_Widgets,
	widget: ^Content_Widget,
	primary_anchor, secondary_anchor: Maybe(ec.Position),
	preference: []Content_Widget_Position_Preference,
	affinity: Maybe(ec.Position_Affinity),
) {
	i := find(v, widget.get_id(widget.data))
	if i < 0 do return
	w := v.widgets[i]
	widget_set_anchors(w, affinity, primary_anchor, secondary_anchor)
	w.preference = preference
	// If the widget would like to be visible, it is displayed even if it might be outside the viewport, so that it can be measured.
	wants_to_be_visible := !w.use_display_none && w.primary_anchor.view_position != nil && len(preference) > 0
	dom.style_set(w.dom_node, .Display, "block" if wants_to_be_visible else "none")
	w.cached_size = nil
	if !w.use_display_none do ec.view_event_handler_set_should_render(&v.handler)
}

// Detaches the node of the widget.
view_content_widgets_remove_widget :: proc(v: ^View_Content_Widgets, widget: ^Content_Widget) {
	i := find(v, widget.get_id(widget.data))
	if i < 0 do return
	widget_detach(v.widgets[i])
	free(v.widgets[i])
	ordered_remove(&v.widgets, i)
	ec.view_event_handler_set_should_render(&v.handler)
}

view_content_widgets_should_suppress_mouse_down_on_widget :: proc(v: ^View_Content_Widgets, widget_id: string) -> bool {
	i := find(v, widget_id)
	return i >= 0 && v.widgets[i].suppress_mouse_down
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Position_Pair :: struct {
	model_position: Maybe(ec.Position),
	view_position:  Maybe(ec.Position),
}

@(private = "file")
Anchor_Coordinate :: struct {
	top, left, height: f64,
}

@(private = "file")
Box_Layout_Result :: struct {
	fits_above, fits_below:     bool,
	above_top, below_top, left: f64,
}

@(private = "file")
Off_Viewport_Render_Data :: struct {
	preserve_focus: bool,
}

@(private = "file")
In_Viewport_Render_Data :: struct {
	coordinate: Content_Widget_Rendered_Coordinate,
	position:   Content_Widget_Position_Preference,
}

@(private = "file")
Render_Data :: union {
	Off_Viewport_Render_Data,
	In_Viewport_Render_Data,
}

@(private = "file")
Widget :: struct {
	ctx:                    ^ec.View_Context,
	view_dom_node:          ^dom.Element,
	actual:                 ^Content_Widget,
	dom_node:               ^dom.Element, // belongs to `actual`
	id:                     string, // borrowed from `actual`
	allow_editor_overflow:  bool,
	suppress_mouse_down:    bool,
	use_display_none:       bool,
	fixed_overflow_widgets: bool,
	is_visible:             bool,
	content_width:          f64,
	content_left:           f64,
	max_width:              f64,
	primary_anchor:         Position_Pair,
	secondary_anchor:       Position_Pair,
	affinity:               Maybe(ec.Position_Affinity),
	preference:             []Content_Widget_Position_Preference,
	cached_size:            Maybe(ec.Dimension), // nil: measure
	render_data:            Render_Data,
}

@(private = "file")
widget_create :: proc(ctx: ^ec.View_Context, view_dom_node: ^dom.Element, actual: ^Content_Widget) -> ^Widget {
	options := ctx.configuration.options
	w := new(Widget)
	w.ctx, w.view_dom_node, w.actual = ctx, view_dom_node, actual
	w.dom_node = actual.get_dom_node(actual.data)
	w.id = actual.get_id(actual.data)
	w.allow_editor_overflow = actual.allow_editor_overflow && options.allow_overflow
	w.suppress_mouse_down = actual.suppress_mouse_down
	w.use_display_none = actual.use_display_none
	w.fixed_overflow_widgets = options.fixed_overflow_widgets
	widget_read_layout(w)

	dom.style_set(w.dom_node, .Position, "fixed" if w.fixed_overflow_widgets && w.allow_editor_overflow else "absolute")
	dom.style_set(w.dom_node, .Display, "none")
	dom.style_set(w.dom_node, .Visibility, "hidden")
	dom.set_attribute(w.dom_node, "widgetId", w.id)
	dom.style_set_px(w.dom_node, .Max_Width, w.max_width)
	return w
}

@(private = "file")
widget_detach :: proc(w: ^Widget) {
	if w.dom_node.parent != nil do dom.remove(w.dom_node)
	dom.remove_attribute(w.dom_node, "monaco-visible-content-widget")
}

@(private = "file")
widget_read_layout :: proc(w: ^Widget) {
	layout := &w.ctx.configuration.options.layout_info
	w.content_left = f64(layout.content_left)
	w.content_width = f64(layout.content_width)
	if w.allow_editor_overflow {
		// A wider widget cannot keep the padding on both sides of the window, see layout_horizontal_segment_in_page
		w.max_width = max(0, w.view_dom_node.doc.width - 2 * OVERFLOWING_WIDGET_WINDOW_PADDING)
	} else {
		w.max_width = w.content_width
	}
}

@(private = "file")
widget_set_anchors :: proc(w: ^Widget, affinity: Maybe(ec.Position_Affinity), primary_anchor, secondary_anchor: Maybe(ec.Position)) {
	get_valid_position_pair :: proc(position: Maybe(ec.Position), vm: ^ec.View_Model, affinity: Maybe(ec.Position_Affinity)) -> Position_Pair {
		p, ok := position.?
		if !ok do return {}
		// Do not trust that widgets give a valid position
		valid := ec.text_model_validate_position(vm.model, p)
		c := vm.coordinates_converter
		if !c.model_position_is_visible(c.data, valid) do return {p, nil}
		return {p, c.convert_model_position_to_view_position(c.data, valid, affinity.? or_else .None)}
	}
	w.affinity = affinity
	w.primary_anchor = get_valid_position_pair(primary_anchor, w.ctx.view_model, affinity)
	w.secondary_anchor = get_valid_position_pair(secondary_anchor, w.ctx.view_model, affinity)
}

@(private = "file")
layout_box_in_viewport :: proc(anchor: Anchor_Coordinate, size: ec.Dimension, ctx: ^Rendering_Context) -> Box_Layout_Result {
	// The visible box is split by the current line into the box above the line and the box under it
	under_line_top := anchor.top + anchor.height
	left := anchor.left
	if left + size.width > ctx.scroll_left + ctx.viewport_width do left = ctx.scroll_left + ctx.viewport_width - size.width
	if left < ctx.scroll_left do left = ctx.scroll_left
	return {
		fits_above = anchor.top >= size.height,
		above_top = anchor.top - size.height,
		fits_below = ctx.viewport_height - under_line_top >= size.height,
		below_top = under_line_top,
		left = left,
	}
}

@(private = "file")
layout_horizontal_segment_in_page :: proc(window_width: f64, node: ui.Dom_Node_Page_Position, relative_left, width: f64) -> (left, absolute_left: f64) {
	// Initially, the limits are defined as the dom node limits
	min_limit := max(OVERFLOWING_WIDGET_WINDOW_PADDING, node.left - width)
	max_limit := min(node.left + node.width + width, window_width - OVERFLOWING_WIDGET_WINDOW_PADDING)

	left = relative_left
	absolute_left = node.left + left
	if absolute_left + width > max_limit {
		delta := absolute_left - (max_limit - width)
		absolute_left -= delta
		left -= delta
	}
	if absolute_left < min_limit {
		delta := absolute_left - min_limit
		absolute_left -= delta
		left -= delta
	}
	return
}

@(private = "file")
layout_box_in_page :: proc(w: ^Widget, anchor: Anchor_Coordinate, size: ec.Dimension, ctx: ^Rendering_Context) -> Box_Layout_Result {
	above_top := anchor.top - size.height
	below_top := anchor.top + anchor.height

	node := ui.get_dom_node_page_position(w.view_dom_node)
	absolute_above_top := node.top + above_top
	absolute_below_top := node.top + below_top

	window_size := ui.get_client_area(w.view_dom_node.doc.body)
	left, absolute_left := layout_horizontal_segment_in_page(window_size.width, node, anchor.left - ctx.scroll_left + w.content_left, size.width)

	fits_above := absolute_above_top >= TOP_PADDING
	fits_below := absolute_below_top + size.height <= window_size.height - BOTTOM_PADDING
	if w.fixed_overflow_widgets do return {fits_above, fits_below, max(absolute_above_top, TOP_PADDING), absolute_below_top, absolute_left}
	return {fits_above, fits_below, above_top, below_top, left}
}

@(private = "file")
get_anchor_coordinate :: proc(w: ^Widget, ctx: ^Rendering_Context, position: ec.Position) -> Maybe(Anchor_Coordinate) {
	horizontal_position, ok := rendering_context_visible_range_for_position(ctx, position).?
	if !ok do return nil
	// Left-align widgets that should appear :before content
	left := horizontal_position.left
	if position.column == 1 && w.affinity == .Left_Of_Injected_Text do left = 0
	return Anchor_Coordinate {
		top = rendering_context_get_vertical_offset_for_line_number(ctx, position.line_number) - ctx.scroll_top,
		left = left,
		height = rendering_context_get_line_height_for_line_number(ctx, position.line_number),
	}
}

// The widget must touch the primary anchor. It should touch the secondary anchor if possible.
@(private = "file")
reduce_anchor_coordinates :: proc(w: ^Widget, primary: Anchor_Coordinate, secondary: Maybe(Anchor_Coordinate), width: f64) -> Anchor_Coordinate {
	s, ok := secondary.?
	if !ok do return primary
	full_width := w.ctx.configuration.options.font_info.typical_fullwidth_character_width
	left := s.left
	if left < primary.left do left = max(left, primary.left - width + full_width)
	else do left = min(left, primary.left + width - full_width)
	return {primary.top, left, primary.height}
}

@(private = "file")
widget_prepare_render :: proc(w: ^Widget, ctx: ^Rendering_Context) -> Render_Data {
	if len(w.preference) == 0 do return nil

	primary, secondary: Maybe(Anchor_Coordinate)
	if p, ok := w.primary_anchor.view_position.?; ok {
		primary = get_anchor_coordinate(w, ctx, p)
		if s, has := w.secondary_anchor.view_position.?; has && s.line_number == p.line_number do secondary = get_anchor_coordinate(w, ctx, s)
	}
	primary_anchor, has_primary := primary.?
	if !has_primary {
		active := dom.active_element(w.dom_node.doc)
		return Off_Viewport_Render_Data{preserve_focus = active != nil && dom.contains(w.dom_node, active)}
	}

	size, is_cached := w.cached_size.?
	if !is_cached {
		preferred: Maybe(ec.Dimension)
		if w.actual.before_render != nil do preferred = w.actual.before_render(w.actual.data)
		if dimension, ok := preferred.?; ok {
			size = dimension
		} else {
			rect := dom.get_bounding_client_rect(w.dom_node)
			size = {math.floor(rect.w + 0.5), math.floor(rect.h + 0.5)}
		}
		w.cached_size = size
	}

	anchor := reduce_anchor_coordinates(w, primary_anchor, secondary, size.width)
	placement := layout_box_in_page(w, anchor, size, ctx) if w.allow_editor_overflow else layout_box_in_viewport(anchor, size, ctx)

	// Do two passes, first for perfect fit, second picks first option
	for pass in 1 ..= 2 {
		for preference in w.preference {
			switch preference {
			case .Above:
				if pass == 2 || placement.fits_above do return In_Viewport_Render_Data{{placement.above_top, placement.left}, .Above}
			case .Below:
				if pass == 2 || placement.fits_below do return In_Viewport_Render_Data{{placement.below_top, placement.left}, .Below}
			case .Exact:
				return In_Viewport_Render_Data{{anchor.top, anchor.left + (w.content_left if w.allow_editor_overflow else 0)}, .Exact}
			}
		}
	}
	return nil
}

// If the widget is in the viewport, its maximal width must be right before it is measured.
@(private = "file")
widget_on_before_render :: proc(w: ^Widget, viewport_data: ^ec.Viewport_Data) {
	p, ok := w.primary_anchor.view_position.?
	if !ok || w.preference == nil do return
	if p.line_number < viewport_data.start_line_number || p.line_number > viewport_data.end_line_number do return
	dom.style_set_px(w.dom_node, .Max_Width, w.max_width)
}

@(private = "file")
widget_render :: proc(w: ^Widget, ctx: ^Restricted_Rendering_Context) {
	r, in_viewport := w.render_data.(In_Viewport_Render_Data)
	if !in_viewport {
		if w.is_visible {
			dom.remove_attribute(w.dom_node, "monaco-visible-content-widget")
			w.is_visible = false
			if off, ok := w.render_data.(Off_Viewport_Render_Data); ok && off.preserve_focus {
				// The widget wants to be shown, but it is outside of the viewport and it has the focus, which we need to preserve
				dom.style_set_px(w.dom_node, .Top, -1000)
			} else {
				dom.style_set(w.dom_node, .Visibility, "hidden")
			}
		}
		if w.actual.after_render != nil do w.actual.after_render(w.actual.data, nil, nil)
		return
	}

	top := r.coordinate.top
	if !w.allow_editor_overflow do top += ctx.scroll_top - ctx.big_numbers_delta
	dom.style_set_px(w.dom_node, .Top, top)
	dom.style_set_px(w.dom_node, .Left, r.coordinate.left)
	if !w.is_visible {
		dom.style_set(w.dom_node, .Visibility, "inherit")
		dom.set_attribute(w.dom_node, "monaco-visible-content-widget", "true")
		w.is_visible = true
	}
	if w.actual.after_render != nil do w.actual.after_render(w.actual.data, r.position, r.coordinate)
}
