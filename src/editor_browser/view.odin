// Ported from vscode/src/vs/editor/browser/view.ts (MIT)
//
// Dropped: every GPU renderer (viewGpuContext, viewLinesGpu, editorViewGpu, rulersGpu, gpuMark) and with it the replacement of the
// renderer while the view lives.
//
// The view needs this from the files of the parts. `create` allocates on the heap and embeds View_Part or Dynamic_View_Overlay as
// `using part` or `using overlay`; the view destroys with view_part_destroy, except where noted.
//
//	view_lines.odin          View_Lines (a View_Part that is not in the list of parts)
//	  view_lines_create(ctx, lines_content: ^dom.Element) -> ^View_Lines
//	  view_lines_get_dom_node(v) -> ^dom.Element
//	  view_lines_render_text(v, viewport_data: ^ec.Viewport_Data)
//	  view_lines_visible_range_for_position(v, position: ec.Position) -> Maybe(Horizontal_Position)
//	  view_lines_lines_visible_ranges_for_range(v, range: ec.Range, include_new_lines: bool, allocator) -> []Line_Visible_Ranges
//	  view_lines_get_line_width(v, line_number: int) -> f64
//	  view_lines_reset_line_width_caches(v)
//	  view_lines_get_position_from_dom_info(v, span_node: ^dom.Node, offset: int) -> Maybe(ec.Position)
//	view_overlays.odin       View_Overlays; content_view_overlays_create(ctx), margin_view_overlays_create(ctx) -> ^View_Overlays
//	  view_overlays_get_dom_node(v), view_overlays_add_dynamic_overlay(v, overlay: ^Dynamic_View_Overlay): destroys the overlays
//	Overlays: current_line_highlight_overlay_create(ctx), current_line_margin_highlight_overlay_create(ctx),
//	  selections_overlay_create(ctx), indent_guides_overlay_create(ctx), decorations_overlay_create(ctx), whitespace_overlay_create(ctx),
//	  word_wrap_indicator_overlay_create(ctx), margin_view_line_decorations_overlay_create(ctx),
//	  lines_decorations_overlay_create(ctx), line_numbers_overlay_create(ctx)
//	Editor_Scrollbar         editor_scrollbar_create(ctx, lines_content, view_dom_node, overflow_guard_dom_node: ^dom.Element)
//	  editor_scrollbar_get_dom_node, _get_overview_ruler_layout_info -> ui.Overview_Ruler_Layout_Info,
//	  _delegate_vertical_scrollbar_pointer_down(s, e: ^dom.Event), _delegate_scroll_from_mouse_wheel_event(s, e: ^ui.Standard_Wheel_Event)
//	View_Zones               view_zones_create(ctx); fields dom_node, margin_dom_node
//	  view_zones_change_view_zones(v, data: rawptr, callback: View_Zone_Change_Callback) -> bool
//	  view_zones_should_suppress_mouse_down_on_view_zone(v, id: string) -> bool
//	Glyph_Margin_Widgets     glyph_margin_widgets_create(ctx); fields dom_node, widgets
//	  glyph_margin_widgets_get_widgets(g) -> []^Glyph_Margin_Widget_Data (field `preference`; temporary or borrowed memory)
//	  _add_widget(g, w), _set_widget_position(g, w, position: Glyph_Margin_Widget_Position) -> bool, _remove_widget(g, w)
//	Margin                   margin_create(ctx), margin_get_dom_node
//	Content_Widgets          view_content_widgets_create(ctx, view_dom_node) -> ^View_Content_Widgets
//	  fields dom_node, overflowing_content_widgets_dom_node
//	  _add_widget(v, w), _remove_widget(v, w), _should_suppress_mouse_down_on_widget(v, id) -> bool
//	  _set_widget_position(v, w, primary_anchor, secondary_anchor: Maybe(ec.Position), preference: []Content_Widget_Position_Preference,
//	  affinity: Maybe(ec.Position_Affinity))
//	Overlay_Widgets          view_overlay_widgets_create(ctx, view_dom_node) -> ^View_Overlay_Widgets
//	  view_overlay_widgets_get_dom_node(v), field overflowing_overlay_widgets_dom_node
//	  _add_widget(v, w), _remove_widget(v, w), _set_widget_position(v, w, position: Maybe(Overlay_Widget_Position)) -> bool
//	Decorations_Overview_Ruler  decorations_overview_ruler_create(ctx), _get_dom_node
//	Overview_Ruler           overview_ruler_create(ctx, css_class_name: string), _destroy, _get_dom_node, _set_zones, _set_layout.
//	                         A View_Event_Handler, not a part; it belongs to whoever asked for it
//	Scroll_Decoration_View_Part  scroll_decoration_view_part_create(ctx), _get_dom_node
//	View_Cursors             view_cursors_create(ctx), _get_dom_node, view_cursors_get_last_render_data(v) -> []View_Cursor_Render_Data
//	Rulers, Block_Decorations  rulers_create(ctx), block_decorations_create(ctx); field dom_node
//	Minimap                  minimap_create(ctx), minimap_get_dom_node
//	Edit_Context             see edit_context.odin
//	Pointer_Handler          pointer_handler_create(ctx, view_controller, helper: Pointer_Handler_Helper) -> ^Pointer_Handler, _destroy,
//	                         pointer_handler_get_target_at_client_point(p, client_x, client_y: f64) -> Maybe(Mouse_Target)
//
// Every part destroys its own nodes in `destroy`; the view calls them in an order in which these still exist, and destroys lines_content,
// overflow_guard and its root afterwards. Nodes of widgets and view zones are detached first and stay with their owners.
package editor_browser

import "base:runtime"
import "core:slice"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

Content_Widget_Data :: struct {
	widget:   ^Content_Widget,
	position: Maybe(Content_Widget_Position),
}

Overlay_Widget_Data :: struct {
	widget:   ^Overlay_Widget,
	position: Maybe(Overlay_Widget_Position),
}

Glyph_Margin_Widget_Registration :: struct { // `IGlyphMarginWidgetData`
	widget:   ^Glyph_Margin_Widget,
	position: Glyph_Margin_Widget_Position,
}

View :: struct {
	using handler:                         ec.View_Event_Handler,
	ctx:                                   ec.View_Context, // `_context`; the parts borrow it
	widget_focus_tracker:                  Code_Editor_Widget_Focus_Tracker,
	selections:                            [dynamic]ec.Selection,

	view_lines:                            ^View_Lines,
	// These are parts, but the view must do some calls on them.
	scrollbar:                             ^Editor_Scrollbar,
	view_zones:                            ^View_Zones,
	content_widgets:                       ^View_Content_Widgets,
	overlay_widgets:                       ^View_Overlay_Widgets,
	glyph_margin_widgets:                  ^Glyph_Margin_Widgets,
	margin:                                ^Margin,
	view_cursors:                          ^View_Cursors,
	view_parts:                            [dynamic]^View_Part, // owned
	view_controller:                       View_Controller,

	edit_context_enabled:                  bool,
	accessibility_support:                 platform.Accessibility_Support,
	edit_context:                          ^Edit_Context,
	edit_context_clipboard_listeners:      base.Disposable_Store,
	pointer_handler:                       ^Pointer_Handler,

	// Relayed from the edit context
	on_will_copy:                          base.Emitter(^Clipboard_Copy_Event),
	on_will_cut:                           base.Emitter(^Clipboard_Copy_Event),
	on_will_paste:                         base.Emitter(^Clipboard_Paste_Event),

	lines_content:                         ^dom.Element,
	dom_node:                              ^dom.Element,
	overflow_guard_container:              ^dom.Element,

	should_recompute_glyph_margin_lanes:   bool,
	render_animation_frame:                base.Disposable, // zero = nothing scheduled
	owner_id:                              string, // borrowed
	is_disposed:                           bool,
	store:                                 base.Disposable_Store,
	allocator:                             runtime.Allocator,
}

// What the pointer handler may ask of the view. Positions are view positions.
Pointer_Handler_Helper :: struct {
	view:                   ^View,
	view_dom_node:          ^dom.Element,
	margin_dom_node:        ^dom.Element,
	lines_content_dom_node: ^dom.Element,
	view_lines_dom_node:    ^dom.Element,
}

Pointer_Handler_Last_Render_Data :: struct {
	last_view_cursors_render_data: []View_Cursor_Render_Data, // borrowed until the next frame
	last_textarea_position:        Maybe(ec.Position),
}

pointer_handler_helper_focus_text_area :: proc(h: Pointer_Handler_Helper) {view_focus(h.view)}

pointer_handler_helper_dispatch_text_area_event :: proc(h: Pointer_Handler_Helper, name: string, detail: rawptr = nil) {
	dom.dispatch_custom(h.view.edit_context.dom_node, name, detail)
}

pointer_handler_helper_get_last_render_data :: proc(h: Pointer_Handler_Helper) -> Pointer_Handler_Last_Render_Data {
	return {view_cursors_get_last_render_data(h.view.view_cursors), h.view.edit_context.get_last_render_data(h.view.edit_context.data)}
}

pointer_handler_helper_render_now :: proc(h: Pointer_Handler_Helper) {view_render(h.view, true, false)}

pointer_handler_helper_should_suppress_mouse_down_on_view_zone :: proc(h: Pointer_Handler_Helper, view_zone_id: string) -> bool {
	return view_zones_should_suppress_mouse_down_on_view_zone(h.view.view_zones, view_zone_id)
}

pointer_handler_helper_should_suppress_mouse_down_on_widget :: proc(h: Pointer_Handler_Helper, widget_id: string) -> bool {
	return view_content_widgets_should_suppress_mouse_down_on_widget(h.view.content_widgets, widget_id)
}

// Decodes a position from a rendered node.
pointer_handler_helper_get_position_from_dom_info :: proc(h: Pointer_Handler_Helper, span_node: ^dom.Node, offset: int) -> Maybe(ec.Position) {
	flush_accumulated_and_render_now(h.view)
	return view_lines_get_position_from_dom_info(h.view.view_lines, span_node, offset)
}

pointer_handler_helper_visible_range_for_position :: proc(h: Pointer_Handler_Helper, line_number, column: int) -> Maybe(Horizontal_Position) {
	flush_accumulated_and_render_now(h.view)
	return view_lines_visible_range_for_position(h.view.view_lines, {line_number, column})
}

pointer_handler_helper_get_line_width :: proc(h: Pointer_Handler_Helper, line_number: int) -> f64 {
	flush_accumulated_and_render_now(h.view)
	return view_lines_get_line_width(h.view.view_lines, line_number)
}

// What the edit context may ask of the view.
Visible_Range_Provider :: struct {
	view: ^View,
}

visible_range_provider_visible_range_for_position :: proc(p: Visible_Range_Provider, position: ec.Position) -> Maybe(Horizontal_Position) {
	flush_accumulated_and_render_now(p.view)
	return view_lines_visible_range_for_position(p.view.view_lines, position)
}

visible_range_provider_lines_visible_ranges_for_range :: proc(
	p: Visible_Range_Provider,
	range: ec.Range,
	include_new_lines: bool,
	allocator := context.temp_allocator,
) -> []Line_Visible_Ranges {
	flush_accumulated_and_render_now(p.view)
	return view_lines_lines_visible_ranges_for_range(p.view.view_lines, range, include_new_lines, allocator)
}

// The CSS class of a kind of theme, `getThemeTypeSelector`.
theme_type_class_name :: proc(type: platform.Color_Scheme) -> string {
	switch platform.get_theme_type_selector(type) {
	case .Vs: return "vs"
	case .Vs_Dark: return "vs-dark"
	case .Hc_Black: return "hc-black"
	case .Hc_Light: return "hc-light"
	}
	return "vs"
}

// ---------------------------------------------------------------------------------------------------------------------

View_Options :: struct {
	editor_container:          ^dom.Element,
	owner_id:                  string,
	command_delegate:          Command_Delegate,
	configuration:             ^ec.Editor_Configuration,
	color_theme:               ^platform.Color_Theme,
	model:                     ^ec.View_Model,
	user_input_events:         ^View_User_Input_Events,
	overflow_widgets_dom_node: ^dom.Element, // may be nil
}

// Everything in the options is borrowed. The caller inserts `dom_node` into the container; it belongs to the view.
view_create :: proc(o: View_Options, allocator := context.allocator) -> ^View {
	context.allocator = allocator
	v := new(View)
	v.allocator = allocator
	v.owner_id = o.owner_id
	doc := o.editor_container.doc

	v.ctx = ec.view_context_create(o.configuration, o.color_theme, o.model)
	focus_tracker_init(&v.widget_focus_tracker, o.editor_container, o.overflow_widgets_dom_node)
	base.store_add(&v.store, base.subscribe(&v.widget_focus_tracker.on_change, v, proc(data: rawptr, _: struct{}) {
		self := cast(^View)data
		ec.view_model_set_has_widget_focus(self.ctx.view_model, code_editor_widget_focus_tracker_has_focus(&self.widget_focus_tracker))
	}))
	append(&v.selections, ec.selection_create(1, 1, 1, 1))

	v.overflow_guard_container = dom.create_element(doc, "div")
	part_fingerprints_write(v.overflow_guard_container, .Overflow_Guard)
	dom.set_class_name(v.overflow_guard_container, "overflow-guard")

	v.view_controller = {o.configuration, o.model, o.user_input_events, o.command_delegate}

	// The view is the first event handler, in order to update the layout before the parts look at it
	ec.view_event_handler_init(&v.handler, v)
	v.handle_events = proc(data: rawptr, events: []ec.View_Event) {
		self := cast(^View)data
		ec.view_event_handler_dispatch(&self.handler, events)
		schedule_render(self)
	}
	v.on_configuration_changed = on_configuration_changed
	v.on_cursor_state_changed = proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
		self := cast(^View)data
		clear(&self.selections)
		append(&self.selections, ..e.selections)
		return false
	}
	v.on_decorations_changed = proc(data: rawptr, e: ec.View_Decorations_Changed_Event) -> bool {
		if e.affects_glyph_margin do (cast(^View)data).should_recompute_glyph_margin_lanes = true
		return false
	}
	v.on_focus_changed = proc(data: rawptr, _: ec.View_Focus_Changed_Event) -> bool {
		update_class_name(cast(^View)data)
		return false
	}
	v.on_theme_changed = proc(data: rawptr, e: ec.View_Theme_Changed_Event) -> bool {
		self := cast(^View)data
		ec.editor_theme_update(&self.ctx.theme, e.theme.value)
		update_class_name(self)
		return false
	}
	ec.view_context_add_event_handler(&v.ctx, &v.handler)

	// Keyboard handler
	options := v.ctx.configuration.options
	v.edit_context_enabled = options.effective_edit_context
	v.accessibility_support = options.accessibility_support
	instantiate_edit_context(v)
	append(&v.view_parts, &v.edit_context.part)

	// These two nodes are needed up front: the scrollbar and the widgets refer to them
	v.lines_content = dom.create_element(doc, "div")
	dom.set_class_name(v.lines_content, "lines-content monaco-editor-background")
	update_cursor_shape(v)
	dom.style_set(v.lines_content, .Position, "absolute")

	v.dom_node = dom.create_element(doc, "div")
	update_class_name(v)
	dom.set_attribute(v.dom_node, "role", "code") // for screen readers

	v.scrollbar = editor_scrollbar_create(&v.ctx, v.lines_content, v.dom_node, v.overflow_guard_container)
	append(&v.view_parts, &v.scrollbar.part)

	v.view_lines = view_lines_create(&v.ctx, v.lines_content)

	v.view_zones = view_zones_create(&v.ctx)
	append(&v.view_parts, &v.view_zones.part)

	v.glyph_margin_widgets = glyph_margin_widgets_create(&v.ctx)
	append(&v.view_parts, &v.glyph_margin_widgets.part)

	v.margin = margin_create(&v.ctx)
	margin_node := margin_get_dom_node(v.margin)
	append(&v.view_parts, &v.margin.part)

	v.content_widgets = view_content_widgets_create(&v.ctx, v.dom_node)
	append(&v.view_parts, &v.content_widgets.part)

	v.overlay_widgets = view_overlay_widgets_create(&v.ctx, v.dom_node)
	append(&v.view_parts, &v.overlay_widgets.part)

	// Decorations overview ruler, scroll decoration
	decorations_overview_ruler := decorations_overview_ruler_create(&v.ctx)
	scroll_decoration := scroll_decoration_view_part_create(&v.ctx)
	append(&v.view_parts, &decorations_overview_ruler.part, &scroll_decoration.part)

	content_view_overlays := content_view_overlays_create(&v.ctx)
	view_overlays_add_dynamic_overlay(content_view_overlays, &current_line_highlight_overlay_create(&v.ctx).overlay)
	view_overlays_add_dynamic_overlay(content_view_overlays, &selections_overlay_create(&v.ctx).overlay)
	view_overlays_add_dynamic_overlay(content_view_overlays, &indent_guides_overlay_create(&v.ctx).overlay)
	view_overlays_add_dynamic_overlay(content_view_overlays, &decorations_overlay_create(&v.ctx).overlay)
	view_overlays_add_dynamic_overlay(content_view_overlays, &whitespace_overlay_create(&v.ctx).overlay)
	view_overlays_add_dynamic_overlay(content_view_overlays, &word_wrap_indicator_overlay_create(&v.ctx).overlay)

	margin_view_overlays := margin_view_overlays_create(&v.ctx)
	view_overlays_add_dynamic_overlay(margin_view_overlays, &current_line_margin_highlight_overlay_create(&v.ctx).overlay)
	view_overlays_add_dynamic_overlay(margin_view_overlays, &margin_view_line_decorations_overlay_create(&v.ctx).overlay)
	view_overlays_add_dynamic_overlay(margin_view_overlays, &lines_decorations_overlay_create(&v.ctx).overlay)
	view_overlays_add_dynamic_overlay(margin_view_overlays, &line_numbers_overlay_create(&v.ctx).overlay)

	v.view_cursors = view_cursors_create(&v.ctx, o.editor_container.doc)
	rulers := rulers_create(&v.ctx)
	block_outline := block_decorations_create(&v.ctx)
	minimap := minimap_create(&v.ctx)
	append(&v.view_parts, &content_view_overlays.part, &margin_view_overlays.part, &v.view_cursors.part, &rulers.part, &block_outline.part, &minimap.part)

	// -------------- Wire dom nodes up

	overview_ruler_data := editor_scrollbar_get_overview_ruler_layout_info(v.scrollbar)
	dom.insert_before(overview_ruler_data.parent, decorations_overview_ruler_get_dom_node(decorations_overview_ruler), overview_ruler_data.insert_before)

	dom.append_children(
		v.lines_content,
		view_overlays_get_dom_node(content_view_overlays),
		rulers.dom_node,
		v.view_zones.dom_node,
		view_lines_get_dom_node(v.view_lines),
		v.content_widgets.dom_node,
		view_cursors_get_dom_node(v.view_cursors),
	)
	dom.append_children(margin_node, v.view_zones.margin_dom_node, view_overlays_get_dom_node(margin_view_overlays), v.glyph_margin_widgets.dom_node)
	dom.append_children(
		v.overflow_guard_container,
		margin_node,
		editor_scrollbar_get_dom_node(v.scrollbar),
		scroll_decoration_view_part_get_dom_node(scroll_decoration),
		view_overlay_widgets_get_dom_node(v.overlay_widgets),
		minimap_get_dom_node(minimap),
		block_outline.dom_node,
	)
	dom.append_child(v.dom_node, v.overflow_guard_container)

	overflow_parent := o.overflow_widgets_dom_node if o.overflow_widgets_dom_node != nil else v.dom_node
	dom.append_children(overflow_parent, v.content_widgets.overflowing_content_widgets_dom_node, v.overlay_widgets.overflowing_overlay_widgets_dom_node)

	apply_layout(v)

	v.pointer_handler = pointer_handler_create(&v.ctx, &v.view_controller, Pointer_Handler_Helper {
		view = v,
		view_dom_node = v.dom_node,
		margin_dom_node = margin_node,
		lines_content_dom_node = v.lines_content,
		view_lines_dom_node = view_lines_get_dom_node(v.view_lines),
	})
	return v
}

view_destroy :: proc(v: ^View) {
	if v == nil do return
	v.is_disposed = true
	base.dispose(&v.render_animation_frame)
	coordinator_forget(v)
	base.store_destroy(&v.edit_context_clipboard_listeners)
	pointer_handler_destroy(v.pointer_handler)
	base.store_destroy(&v.store)
	ec.view_context_remove_event_handler(&v.ctx, &v.handler)

	// Take apart what is nested, so that each part can destroy its own nodes
	dom.remove(v.lines_content)
	dom.remove(v.view_zones.margin_dom_node)
	dom.remove(v.glyph_margin_widgets.dom_node)
	view_part_destroy(&v.view_lines.part)
	#reverse for part in v.view_parts do view_part_destroy(part)
	dom.destroy(v.lines_content)
	dom.destroy(v.dom_node) // with overflow_guard_container

	focus_tracker_destroy(&v.widget_focus_tracker)
	base.emitter_destroy(&v.on_will_copy)
	base.emitter_destroy(&v.on_will_cut)
	base.emitter_destroy(&v.on_will_paste)
	delete(v.view_parts)
	delete(v.selections)
	free(v, v.allocator)
}

@(private = "file")
instantiate_edit_context :: proc(v: ^View) {
	v.edit_context = edit_context_create(v.owner_id, &v.ctx, v.overflow_guard_container, &v.view_controller, Visible_Range_Provider{v})
	s := &v.edit_context_clipboard_listeners
	base.store_clear(s)
	base.store_add(s, base.subscribe(&v.edit_context.on_will_copy, v, proc(data: rawptr, e: ^Clipboard_Copy_Event) {base.fire(&(cast(^View)data).on_will_copy, e)}))
	base.store_add(s, base.subscribe(&v.edit_context.on_will_cut, v, proc(data: rawptr, e: ^Clipboard_Copy_Event) {base.fire(&(cast(^View)data).on_will_cut, e)}))
	base.store_add(s, base.subscribe(&v.edit_context.on_will_paste, v, proc(data: rawptr, e: ^Clipboard_Paste_Event) {base.fire(&(cast(^View)data).on_will_paste, e)}))
}

@(private = "file")
update_edit_context :: proc(v: ^View) {
	options := v.ctx.configuration.options
	if v.edit_context_enabled == options.effective_edit_context && v.accessibility_support == options.accessibility_support do return
	v.edit_context_enabled = options.effective_edit_context
	v.accessibility_support = options.accessibility_support
	was_focused := v.edit_context.is_focused(v.edit_context.data)
	index, found := slice.linear_search(v.view_parts[:], &v.edit_context.part)
	base.store_clear(&v.edit_context_clipboard_listeners)
	view_part_destroy(&v.edit_context.part)
	instantiate_edit_context(v)
	if was_focused do v.edit_context.focus(v.edit_context.data)
	if found do v.view_parts[index] = &v.edit_context.part
}

@(private = "file")
compute_glyph_margin_lanes :: proc(v: ^View) -> ^ec.Glyph_Margin_Lanes_Model {
	Glyph :: struct {
		range:   ec.Range,
		lane:    ec.Glyph_Margin_Lane,
		persist: bool,
	}
	model := v.ctx.view_model.model
	lane_model := &v.ctx.view_model.glyph_lanes
	glyphs := make([dynamic]Glyph, context.temp_allocator)
	max_line_number := 0

	for decoration in ec.text_model_get_all_margin_decorations(model, allocator = context.temp_allocator) {
		glyph := Glyph{decoration.range, .Center, false}
		if margin, ok := decoration.options.glyph_margin.?; ok {
			if margin.position != {} do glyph.lane = margin.position
			glyph.persist = margin.persist_lane
		}
		max_line_number = max(max_line_number, decoration.range.end_line_number)
		append(&glyphs, glyph)
	}
	for widget in glyph_margin_widgets_get_widgets(v.glyph_margin_widgets) {
		range := ec.text_model_validate_range(model, widget.preference.range)
		max_line_number = max(max_line_number, range.end_line_number)
		append(&glyphs, Glyph{range, widget.preference.lane, false})
	}
	slice.stable_sort_by(glyphs[:], proc(a, b: Glyph) -> bool {return ec.range_compare_ranges_using_starts(a.range, b.range) < 0})

	ec.glyph_margin_lanes_model_reset(lane_model, max_line_number)
	for g in glyphs do ec.glyph_margin_lanes_model_push(lane_model, g.lane, g.range, g.persist)
	return lane_model
}

@(private = "file")
apply_layout :: proc(v: ^View) {
	layout_info := &v.ctx.configuration.options.layout_info
	dom.style_set_px(v.dom_node, .Width, f64(layout_info.width))
	dom.style_set_px(v.dom_node, .Height, f64(layout_info.height))
	dom.style_set_px(v.overflow_guard_container, .Width, f64(layout_info.width))
	dom.style_set_px(v.overflow_guard_container, .Height, f64(layout_info.height))
	dom.style_set_px(v.lines_content, .Width, 16777216)
	dom.style_set_px(v.lines_content, .Height, 16777216)
}

@(private = "file")
update_class_name :: proc(v: ^View) {
	focused := " focused" if v.edit_context.is_focused(v.edit_context.data) else ""
	name := strings.concatenate(
		{v.ctx.configuration.options.editor_class_name, " ", theme_type_class_name(ec.editor_theme_type(&v.ctx.theme)), focused},
		context.temp_allocator,
	)
	dom.set_class_name(v.dom_node, name)
}

@(private = "file")
update_cursor_shape :: proc(v: ^View) {
	dom.toggle_class(v.lines_content, "cursor-rounded-style", v.ctx.configuration.options.cursor_shape == .Rounded)
}

@(private = "file")
on_configuration_changed :: proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
	v := cast(^View)data
	if ec.view_configuration_changed_event_has_changed(e, .Cursor_Shape) do update_cursor_shape(v)
	update_class_name(v)
	update_edit_context(v)
	apply_layout(v)
	return false
}

// ---------------------------------------------------------------------------------------------------------------------
// Rendering

@(private = "file")
schedule_render :: proc(v: ^View) {
	assert(!v.is_disposed)
	if v.render_animation_frame.dispose == nil do v.render_animation_frame = coordinator_schedule(v)
}

@(private = "file")
Rendering_Data :: struct {
	viewport_data: ^ec.Viewport_Data, // nil: nothing to render
	parts:         []^View_Part,
	ctx:           ^Rendering_Context,
}

@(private = "file")
flush_accumulated_and_render_now :: proc(v: ^View) {
	data: Rendering_Data
	prepare_render_text(v, &data)
	if data.viewport_data == nil do return
	render_text(v, &data)
	for part in data.parts do if part.prepare_render != nil do part.prepare_render(part.data, data.ctx)
	render_parts(&data)
}

@(private = "file")
get_view_parts_to_render :: proc(v: ^View) -> []^View_Part {
	result := make([dynamic]^View_Part, 0, len(v.view_parts), context.temp_allocator)
	for part in v.view_parts do if part.needs_render do append(&result, part)
	return result[:]
}

@(private = "file")
prepare_render_text :: proc(v: ^View, data: ^Rendering_Data) {
	if v.should_recompute_glyph_margin_lanes {
		v.should_recompute_glyph_margin_lanes = false
		model := compute_glyph_margin_lanes(v)
		v.ctx.configuration.set_glyph_margin_decoration_lane_count(v.ctx.configuration.data, model.required_lanes)
	}
	if !dom.is_connected(v.dom_node) do return
	if !v.view_lines.needs_render && len(get_view_parts_to_render(v)) == 0 do return // Nothing to render

	partial := ec.view_layout_get_lines_viewport_data(v.ctx.view_layout, context.temp_allocator)
	ec.view_model_set_viewport(v.ctx.view_model, partial.start_line_number, partial.end_line_number, partial.centered_line_number)

	data.viewport_data = new_clone(
		ec.viewport_data_create(
			slice.clone(v.selections[:], context.temp_allocator),
			partial,
			ec.view_layout_get_whitespace_viewport_data(v.ctx.view_layout, context.temp_allocator),
			v.ctx.view_model,
		),
		context.temp_allocator,
	)
	for part in v.view_parts do if part.needs_render && part.on_before_render != nil do part.on_before_render(part.data, data.viewport_data)
}

@(private = "file")
render_text :: proc(v: ^View, data: ^Rendering_Data) {
	if v.view_lines.needs_render {
		view_lines_render_text(v.view_lines, data.viewport_data)
		ec.view_event_handler_on_did_render(&v.view_lines.handler)
	}
	// Rendering the lines might cause scroll events, so collect the parts again
	data.parts = get_view_parts_to_render(v)
	data.ctx = new_clone(rendering_context_create(v.ctx.view_layout, data.viewport_data, v.view_lines), context.temp_allocator)
}

@(private = "file")
render_parts :: proc(data: ^Rendering_Data) {
	for part in data.parts {
		if part.render != nil do part.render(part.data, data.ctx)
		ec.view_event_handler_on_did_render(&part.handler)
	}
}

// `EditorRenderingCoordinator`: all editors that render in a frame first write their text, then measure, then write the rest, so that
// they share one layout.
@(private = "file")
Frame_Runner :: struct {
	doc:   ^dom.Document,
	frame: base.Disposable,
}

@(private = "file")
Rendering_Coordinator :: struct {
	views:   [dynamic]^View, // that wait for a frame
	running: []^View, // that are rendered now; nil once destroyed
	runners: [dynamic]Frame_Runner,
}

@(private = "file")
coordinator: Rendering_Coordinator

@(private = "file")
coordinator_schedule :: proc(v: ^View) -> base.Disposable {
	c := &coordinator
	if c.views.allocator.procedure == nil {
		c.views.allocator = runtime.heap_allocator()
		c.runners.allocator = runtime.heap_allocator()
	}
	append(&c.views, v)
	doc := v.dom_node.doc
	has_runner := false
	for r in c.runners do if r.doc == doc do has_runner = true
	if !has_runner {
		append(&c.runners, Frame_Runner{doc = doc})
		frame := ui.run_at_this_or_schedule_at_next_animation_frame(doc, doc, proc(data: rawptr) {
			for r, i in coordinator.runners do if rawptr(r.doc) == data {
				unordered_remove(&coordinator.runners, i)
				break
			}
			on_render_scheduled()
		}, 100)
		for &r in c.runners do if r.doc == doc do r.frame = frame
	}
	return {v, 0, proc(data: rawptr, _: u64) {
		co := &coordinator
		i, found := slice.linear_search(co.views[:], cast(^View)data)
		if !found do return
		ordered_remove(&co.views, i)
		if len(co.views) == 0 {
			// Nothing is left to coordinate
			for &r in co.runners do base.dispose(&r.frame)
			clear(&co.runners)
		}
	}}
}

@(private = "file")
coordinator_forget :: proc(v: ^View) {
	for &r in coordinator.running do if r == v do r = nil
}

@(private = "file")
on_render_scheduled :: proc() {
	c := &coordinator
	views := slice.clone(c.views[:], context.temp_allocator)
	clear(&c.views)
	previous := c.running
	c.running = views
	defer c.running = previous

	datas := make([]Rendering_Data, len(views), context.temp_allocator)
	for v, i in views do if v != nil {
		prepare_render_text(v, &datas[i])
		if views[i] != nil do v.render_animation_frame = {}
	}
	for v, i in views do if v != nil && datas[i].viewport_data != nil do render_text(v, &datas[i])
	for v, i in views do if v != nil && datas[i].viewport_data != nil {
		for part in datas[i].parts {
			if views[i] == nil do break // a callback destroyed the editor
			if part.prepare_render != nil do part.prepare_render(part.data, datas[i].ctx)
		}
	}
	for v, i in views do if v != nil && datas[i].viewport_data != nil {
		for part in datas[i].parts {
			if part.render != nil do part.render(part.data, datas[i].ctx)
			if views[i] == nil do break
			ec.view_event_handler_on_did_render(&part.handler)
		}
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// For the editor widget

view_delegate_vertical_scrollbar_pointer_down :: proc(v: ^View, browser_event: ^dom.Event) {
	editor_scrollbar_delegate_vertical_scrollbar_pointer_down(v.scrollbar, browser_event)
}

view_delegate_scroll_from_mouse_wheel_event :: proc(v: ^View, browser_event: ^ui.Standard_Wheel_Event) {
	editor_scrollbar_delegate_scroll_from_mouse_wheel_event(v.scrollbar, browser_event)
}

view_restore_state :: proc(v: ^View, scroll_left, scroll_top: f64) {
	ec.view_layout_set_scroll_position(v.ctx.view_layout, {scroll_top = scroll_top, scroll_left = scroll_left}, .Immediate)
	ec.view_model_visible_lines_stabilized(v.ctx.view_model)
}

// -1 when the position is not rendered.
view_get_offset_for_column :: proc(v: ^View, model_line_number, model_column: int) -> f64 {
	model_position := ec.text_model_validate_position(v.ctx.view_model.model, {model_line_number, model_column})
	c := v.ctx.view_model.coordinates_converter
	view_position := c.convert_model_position_to_view_position(c.data, model_position)
	flush_accumulated_and_render_now(v)
	visible_range, ok := view_lines_visible_range_for_position(v.view_lines, view_position).?
	return visible_range.left if ok else -1
}

view_get_line_width :: proc(v: ^View, model_line_number: int) -> f64 {
	model := v.ctx.view_model.model
	c := v.ctx.view_model.coordinates_converter
	view_line := c.convert_model_position_to_view_position(c.data, {model_line_number, ec.text_model_get_line_max_column(model, model_line_number)}).line_number
	flush_accumulated_and_render_now(v)
	return view_lines_get_line_width(v.view_lines, view_line)
}

view_reset_line_width_caches :: proc(v: ^View) {view_lines_reset_line_width_caches(v.view_lines)}

// In model coordinates.
view_get_target_at_client_point :: proc(v: ^View, client_x, client_y: f64) -> Maybe(Mouse_Target) {
	target, ok := pointer_handler_get_target_at_client_point(v.pointer_handler, client_x, client_y).?
	if !ok do return nil
	return convert_view_to_model_mouse_target(target, v.ctx.view_model.coordinates_converter)
}

// Owned by the caller; destroy it before the view.
view_create_overview_ruler :: proc(v: ^View, css_class_name: string) -> ^Overview_Ruler {
	return overview_ruler_create(&v.ctx, css_class_name)
}

view_change :: proc(v: ^View, data: rawptr, callback: View_Zone_Change_Callback) {
	view_zones_change_view_zones(v.view_zones, data, callback)
	schedule_render(v)
}

view_render :: proc(v: ^View, now, everything: bool) {
	if everything {
		ec.view_event_handler_set_should_render(&v.view_lines.handler)
		for part in v.view_parts do ec.view_event_handler_set_should_render(&part.handler)
	}
	if now do flush_accumulated_and_render_now(v)
	else do schedule_render(v)
}

view_write_screen_reader_content :: proc(v: ^View, reason: string) {
	v.edit_context.write_screen_reader_content(v.edit_context.data, reason)
}

view_focus :: proc(v: ^View) {v.edit_context.focus(v.edit_context.data)}

view_is_focused :: proc(v: ^View) -> bool {return v.edit_context.is_focused(v.edit_context.data)}

view_is_widget_focused :: proc(v: ^View) -> bool {return code_editor_widget_focus_tracker_has_focus(&v.widget_focus_tracker)}

view_refresh_focus_state :: proc(v: ^View) {
	v.edit_context.refresh_focus_state(v.edit_context.data)
	t := &v.widget_focus_tracker
	ui.focus_tracker_refresh_state(&t.dom_focus_tracker)
	if t.has_overflow_tracker do ui.focus_tracker_refresh_state(&t.overflow_widgets_dom_node)
}

view_set_aria_options :: proc(v: ^View, options: Editor_Aria_Options) {
	v.edit_context.set_aria_options(v.edit_context.data, options)
}

view_add_content_widget :: proc(v: ^View, widget_data: Content_Widget_Data) {
	view_content_widgets_add_widget(v.content_widgets, widget_data.widget)
	view_layout_content_widget(v, widget_data)
	schedule_render(v)
}

view_layout_content_widget :: proc(v: ^View, widget_data: Content_Widget_Data) {
	p := widget_data.position.? or_else {}
	view_content_widgets_set_widget_position(v.content_widgets, widget_data.widget, p.position, p.secondary_position, p.preference, p.position_affinity)
	if v.content_widgets.needs_render do schedule_render(v)
}

view_remove_content_widget :: proc(v: ^View, widget: ^Content_Widget) {
	view_content_widgets_remove_widget(v.content_widgets, widget)
	schedule_render(v)
}

view_add_overlay_widget :: proc(v: ^View, widget_data: Overlay_Widget_Data) {
	view_overlay_widgets_add_widget(v.overlay_widgets, widget_data.widget)
	view_layout_overlay_widget(v, widget_data)
	schedule_render(v)
}

view_layout_overlay_widget :: proc(v: ^View, widget_data: Overlay_Widget_Data) {
	if view_overlay_widgets_set_widget_position(v.overlay_widgets, widget_data.widget, widget_data.position) do schedule_render(v)
}

view_remove_overlay_widget :: proc(v: ^View, widget: ^Overlay_Widget) {
	view_overlay_widgets_remove_widget(v.overlay_widgets, widget)
	schedule_render(v)
}

view_add_glyph_margin_widget :: proc(v: ^View, widget_data: Glyph_Margin_Widget_Registration) {
	glyph_margin_widgets_add_widget(v.glyph_margin_widgets, widget_data.widget)
	v.should_recompute_glyph_margin_lanes = true
	schedule_render(v)
}

view_layout_glyph_margin_widget :: proc(v: ^View, widget_data: Glyph_Margin_Widget_Registration) {
	if !glyph_margin_widgets_set_widget_position(v.glyph_margin_widgets, widget_data.widget, widget_data.position) do return
	v.should_recompute_glyph_margin_lanes = true
	schedule_render(v)
}

view_remove_glyph_margin_widget :: proc(v: ^View, widget: ^Glyph_Margin_Widget) {
	glyph_margin_widgets_remove_widget(v.glyph_margin_widgets, widget)
	v.should_recompute_glyph_margin_lanes = true
	schedule_render(v)
}

// ---------------------------------------------------------------------------------------------------------------------

// The focus is in the editor or in one of its overflowing widgets.
Code_Editor_Widget_Focus_Tracker :: struct {
	dom_focus_tracker:                     ui.Focus_Tracker,
	overflow_widgets_dom_node:             ui.Focus_Tracker,
	has_overflow_tracker:                  bool,
	has_dom_element_focus:                 bool,
	overflow_widgets_dom_node_has_focus:   bool,
	had_focus:                             Maybe(bool),
	on_change:                             base.Emitter(struct{}),
}

code_editor_widget_focus_tracker_has_focus :: proc(t: ^Code_Editor_Widget_Focus_Tracker) -> bool {return t.had_focus.? or_else false}

@(private = "file")
focus_tracker_init :: proc(t: ^Code_Editor_Widget_Focus_Tracker, dom_element, overflow_widgets_dom_node: ^dom.Element) {
	update :: proc(t: ^Code_Editor_Widget_Focus_Tracker) {
		focused := t.has_dom_element_focus || t.overflow_widgets_dom_node_has_focus
		if had, ok := t.had_focus.?; ok && had == focused do return
		t.had_focus = focused
		base.fire(&t.on_change, struct{}{})
	}
	ui.focus_tracker_init(&t.dom_focus_tracker, dom_element)
	base.store_add(&t.dom_focus_tracker.store, base.subscribe(&t.dom_focus_tracker.on_did_focus, t, proc(data: rawptr, _: struct{}) {
		self := cast(^Code_Editor_Widget_Focus_Tracker)data
		self.has_dom_element_focus = true
		update(self)
	}))
	base.store_add(&t.dom_focus_tracker.store, base.subscribe(&t.dom_focus_tracker.on_did_blur, t, proc(data: rawptr, _: struct{}) {
		self := cast(^Code_Editor_Widget_Focus_Tracker)data
		self.has_dom_element_focus = false
		update(self)
	}))
	if overflow_widgets_dom_node == nil do return
	t.has_overflow_tracker = true
	ui.focus_tracker_init(&t.overflow_widgets_dom_node, overflow_widgets_dom_node)
	base.store_add(&t.overflow_widgets_dom_node.store, base.subscribe(&t.overflow_widgets_dom_node.on_did_focus, t, proc(data: rawptr, _: struct{}) {
		self := cast(^Code_Editor_Widget_Focus_Tracker)data
		self.overflow_widgets_dom_node_has_focus = true
		update(self)
	}))
	base.store_add(&t.overflow_widgets_dom_node.store, base.subscribe(&t.overflow_widgets_dom_node.on_did_blur, t, proc(data: rawptr, _: struct{}) {
		self := cast(^Code_Editor_Widget_Focus_Tracker)data
		self.overflow_widgets_dom_node_has_focus = false
		update(self)
	}))
}

@(private = "file")
focus_tracker_destroy :: proc(t: ^Code_Editor_Widget_Focus_Tracker) {
	ui.focus_tracker_destroy(&t.dom_focus_tracker)
	if t.has_overflow_tracker do ui.focus_tracker_destroy(&t.overflow_widgets_dom_node)
	base.emitter_destroy(&t.on_change)
}
