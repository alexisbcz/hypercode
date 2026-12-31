// Ported from vscode/src/vs/editor/contrib/hover/browser/{contentHoverWidget,resizableContentWidget}.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:math"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

CONTENT_HOVER_WIDGET_ID :: "editor.contrib.resizableContentHoverWidget"

@(private = "file")
HORIZONTAL_SCROLLING_BY :: 30

// Resizing changes the size of the hovers that follow.
@(private = "file")
last_dimensions: ui.Dimension

@(private)
Content_Hover_Widget :: struct {
	editor:              ^eb.Code_Editor,
	widget:              eb.Content_Widget,
	resizable_node:      ^ui.Resizable_Element,
	is_resizing:         bool,
	rendered_hover:      ^Rendered_Content_Hover, // borrowed from the wrapper; nil = hidden
	position_preference: Maybe(eb.Content_Widget_Position_Preference),
	preferences:         [1]eb.Content_Widget_Position_Preference,
	minimum_size:        ui.Dimension,
	content_width:       Maybe(f64),
	hover:               ^ui.Hover_Widget,
	hover_visible_key:   platform.Context_Key,
	hover_focused_key:   platform.Context_Key,
	scoped_keys:         ^platform.Context_Key_Service,
	focus_tracker:       ui.Focus_Tracker,
	store:               base.Disposable_Store,
	data:                rawptr,
	on_did_resize:       proc(data: rawptr),
	on_contents_changed: proc(data: rawptr),
}

@(private)
content_hover_widget_create :: proc(editor: ^eb.Code_Editor, data: rawptr, on_did_resize, on_contents_changed: proc(data: rawptr)) -> ^Content_Hover_Widget {
	w := p2_new(Content_Hover_Widget)
	w.editor, w.data, w.on_did_resize, w.on_contents_changed = editor, data, on_did_resize, on_contents_changed
	w.minimum_size = {150, f64(eb.code_editor_get_options(editor).line_height) + 8}

	doc := p2_doc(editor)
	w.resizable_node = ui.resizable_element_create(doc)
	node := w.resizable_node.dom_node
	dom.set_class_name(node, "monaco-resizable-hover")
	dom.style_set(node, .Position, "absolute")
	dom.style_set(node, .Z_Index, "50")
	w.resizable_node.min_size = w.minimum_size
	ui.resizable_element_layout(w.resizable_node, w.minimum_size.height, w.minimum_size.width)
	ui.resizable_element_enable_sashes(w.resizable_node, true, true, true, true)
	p2_listen(&w.store, &w.resizable_node.on_did_resize, w, proc(data: rawptr, e: ui.Resize_Event) {
		self := cast(^Content_Hover_Widget)data
		resize(self, e.dimension)
		if e.done do self.is_resizing = false
	})
	p2_listen(&w.store, &w.resizable_node.on_did_will_resize, w, proc(data: rawptr, _: struct{}) {
		(^Content_Hover_Widget)(data).is_resizing = true
	})

	w.hover = ui.hover_widget_create(doc, true)
	// Overflow widgets can be hosted outside of the editor's element
	w.scoped_keys = platform.context_key_service_create_scoped(editor.context_key_service, node)
	w.hover_visible_key = platform.raw_context_key_bind_to(ec.EDITOR_CONTEXT_HOVER_VISIBLE, editor.context_key_service)
	w.hover_focused_key = platform.raw_context_key_bind_to(ec.EDITOR_CONTEXT_HOVER_FOCUSED, editor.context_key_service)
	dom.append_child(node, w.hover.container_dom_node)

	p2_listen(&w.store, &editor.on_did_layout_change, w, proc(data: rawptr, _: ec.Editor_Layout_Info) {
		self := cast(^Content_Hover_Widget)data
		if self.rendered_hover != nil do update_max_dimensions(self)
	})
	p2_listen(&w.store, &editor.on_did_change_configuration, w, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Font_Info] do update_font(cast(^Content_Hover_Widget)data)
	})
	ui.focus_tracker_init(&w.focus_tracker, node)
	p2_listen(&w.store, &w.focus_tracker.on_did_focus, w, proc(data: rawptr, _: struct{}) {
		platform.context_key_set((^Content_Hover_Widget)(data).hover_focused_key, true)
	})
	p2_listen(&w.store, &w.focus_tracker.on_did_blur, w, proc(data: rawptr, _: struct{}) {
		platform.context_key_set((^Content_Hover_Widget)(data).hover_focused_key, false)
	})
	content_hover_widget_set_rendered_hover(w, nil)

	w.widget = {
		data = w,
		allow_editor_overflow = true,
		get_id = proc(data: rawptr) -> string {return CONTENT_HOVER_WIDGET_ID},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (^Content_Hover_Widget)(data).resizable_node.dom_node},
		get_position = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			self := cast(^Content_Hover_Widget)data
			r := self.rendered_hover
			if r == nil do return nil
			self.preferences[0] = self.position_preference.? or_else .Above
			return eb.Content_Widget_Position {
				position           = r.show_at_position,
				secondary_position = r.show_at_secondary_position,
				position_affinity  = ec.Position_Affinity.Left_Of_Injected_Text if r.should_appear_before_content else nil,
				preference         = self.preferences[:],
			}
		},
	}
	eb.code_editor_add_content_widget(editor, &w.widget)
	return w
}

@(private)
content_hover_widget_destroy :: proc(w: ^Content_Hover_Widget) {
	platform.context_key_reset(w.hover_visible_key)
	platform.context_key_reset(w.hover_focused_key)
	base.store_destroy(&w.store)
	ui.focus_tracker_destroy(&w.focus_tracker)
	eb.code_editor_remove_content_widget(w.editor, &w.widget)
	ui.hover_widget_destroy(w.hover)
	ui.resizable_element_destroy(w.resizable_node)
	platform.context_key_service_destroy(w.scoped_keys)
	p2_free_later(w)
}

@(private)
content_hover_widget_get_dom_node :: proc(w: ^Content_Hover_Widget) -> ^dom.Element {return w.resizable_node.dom_node}

@(private)
content_hover_widget_is_visible :: proc(w: ^Content_Hover_Widget) -> bool {return platform.context_key_get_bool(w.hover_visible_key)}

@(private)
content_hover_widget_is_focused :: proc(w: ^Content_Hover_Widget) -> bool {return platform.context_key_get_bool(w.hover_focused_key)}

// ---- sizes ----

// A length in pixels, or a keyword.
@(private = "file")
Css_Size :: union #no_nil {
	f64,
	string,
}

@(private = "file")
set_size :: proc(el: ^dom.Element, prop: dom.Prop, size: Css_Size) {
	switch v in size {
	case f64: if !math.is_inf(v) do dom.style_set_px(el, prop, v) // no valid CSS otherwise, so nothing changes
	case string: dom.style_set(el, prop, v)
	}
}

@(private = "file")
set_hover_widget_dimensions :: proc(w: ^Content_Hover_Widget, width, height: Css_Size) {
	for el in ([3]^dom.Element{w.hover.container_dom_node, ui.scrollable_element_get_dom_node(w.hover.scrollbar), w.hover.contents_dom_node}) {
		set_size(el, .Width, width)
		set_size(el, .Height, height)
	}
	layout_content_widget(w)
}

@(private = "file")
set_hover_widget_max_dimensions :: proc(w: ^Content_Hover_Widget, width, height: Css_Size) {
	for el in ([3]^dom.Element{w.hover.contents_dom_node, ui.scrollable_element_get_dom_node(w.hover.scrollbar), w.hover.container_dom_node}) {
		set_size(el, .Max_Width, width)
		set_size(el, .Max_Height, height)
	}
	switch v in width {
	case f64: dom.style_set_property(w.hover.container_dom_node, "--vscode-hover-maxWidth", "none" if math.is_inf(v) else fmt.tprintf("%vpx", v))
	case string: dom.style_set_property(w.hover.container_dom_node, "--vscode-hover-maxWidth", v)
	}
	layout_content_widget(w)
}

@(private = "file")
resize :: proc(w: ^Content_Hover_Widget, size: ui.Dimension) {
	last_dimensions = size
	set_hover_widget_max_dimensions(w, "none", "none")
	set_hover_widget_dimensions(w, size.width, size.height)
	ui.resizable_element_layout(w.resizable_node, size.height, size.width)
	// How large it can get
	width := find_maximum_rendering_width(w).? or_else math.INF_F64
	height := find_maximum_rendering_height(w).? or_else math.INF_F64
	w.resizable_node.max_size = {width, height}
	set_hover_widget_max_dimensions(w, width, height)
	ui.dom_scrollable_element_scan_dom_node(w.hover.scrollbar)
	eb.code_editor_layout_content_widget(w.editor, &w.widget)
	w.on_did_resize(w.data)
}

@(private = "file")
find_maximum_rendering_height :: proc(w: ^Content_Hover_Widget) -> Maybe(f64) {
	if w.rendered_hover == nil do return nil
	position := w.rendered_hover.show_at_position
	available, ok := available_vertical_space_below(w, position).?
	if w.position_preference == .Above do available, ok = available_vertical_space_above(w, position).?
	if !ok || available == 0 do return nil
	count, height := 0, 0.0
	for el := dom.first_element(w.hover.contents_dom_node); el != nil; el = dom.next_element(el) {
		count += 1
		height += dom.client_height(el)
	}
	return min(available, height + f64(count - 1))
}

// Disables wrapping to find out whether the text overflows, then enables it again.
@(private = "file")
is_hover_text_overflowing :: proc(w: ^Content_Hover_Widget) -> bool {
	container := w.hover.container_dom_node
	dom.style_set_property(container, "--vscode-hover-whiteSpace", "nowrap")
	dom.style_set_property(container, "--vscode-hover-sourceWhiteSpace", "nowrap")
	overflowing := false
	for el := dom.first_element(w.hover.contents_dom_node); el != nil && !overflowing; el = dom.next_element(el) {
		overflowing = dom.scroll_width(el) > dom.client_width(el)
	}
	dom.style_remove_property(container, "--vscode-hover-whiteSpace")
	dom.style_remove_property(container, "--vscode-hover-sourceWhiteSpace")
	return overflowing
}

@(private = "file")
find_maximum_rendering_width :: proc(w: ^Content_Hover_Widget) -> Maybe(f64) {
	if !eb.code_editor_has_model(w.editor) do return nil
	container := w.hover.container_dom_node
	if is_hover_text_overflowing(w) || dom.client_width(container) < (w.content_width.? or_else 0) {
		HORIZONTAL_PADDING :: 14
		return ui.get_client_area(container.doc.body).width - HORIZONTAL_PADDING
	}
	return dom.client_width(container)
}

@(private = "file")
available_vertical_space_above :: proc(w: ^Content_Hover_Widget, position: ec.Position) -> Maybe(f64) {
	TOP_HEIGHT :: 30
	node := eb.code_editor_get_dom_node(w.editor)
	if node == nil do return nil
	line, ok := eb.code_editor_get_scrolled_visible_position(w.editor, position).?
	if !ok do return nil
	return ui.get_dom_node_page_position(node).top + line.top - TOP_HEIGHT
}

@(private = "file")
available_vertical_space_below :: proc(w: ^Content_Hover_Widget, position: ec.Position) -> Maybe(f64) {
	BOTTOM_HEIGHT :: 24
	node := eb.code_editor_get_dom_node(w.editor)
	if node == nil do return nil
	line, ok := eb.code_editor_get_scrolled_visible_position(w.editor, position).?
	if !ok do return nil
	bottom := ui.get_dom_node_page_position(node).top + line.top + line.height
	return ui.get_client_area(node.doc.body).height - bottom - BOTTOM_HEIGHT
}

@(private = "file")
find_position_preference :: proc(w: ^Content_Hover_Widget, widget_height: f64, show_at_position: ec.Position) -> eb.Content_Widget_Position_Preference {
	max_below := min(available_vertical_space_below(w, show_at_position).? or_else math.INF_F64, widget_height)
	max_above := min(available_vertical_space_above(w, show_at_position).? or_else math.INF_F64, widget_height)
	height := min(max(max_above, max_below), widget_height)
	result: eb.Content_Widget_Position_Preference
	if eb.code_editor_get_options(w.editor).hover.above do result = .Above if height <= max_above else .Below
	else do result = .Below if height <= max_below else .Above
	if result == .Above do ui.resizable_element_enable_sashes(w.resizable_node, true, true, false, false)
	else do ui.resizable_element_enable_sashes(w.resizable_node, false, true, true, false)
	return result
}

@(private = "file")
layout_content_widget :: proc(w: ^Content_Hover_Widget) {
	eb.code_editor_layout_content_widget(w.editor, &w.widget)
	ui.hover_widget_on_contents_changed(w.hover)
}

@(private = "file")
update_max_dimensions :: proc(w: ^Content_Hover_Widget) {
	layout := eb.code_editor_get_layout_info(w.editor)
	height := max(f64(layout.height) / 4, 250, last_dimensions.height)
	width := max(f64(layout.width) * 0.66, 750, last_dimensions.width)
	w.resizable_node.max_size = {width, height}
	set_hover_widget_max_dimensions(w, width, height)
}

@(private = "file")
update_minimum_width :: proc(w: ^Content_Hover_Widget) {
	// Avoids that the hover is artificially large: the content width is the limit of the minimum width
	width := w.minimum_size.width
	if content_width, ok := w.content_width.?; ok do width = min(width, content_width)
	w.resizable_node.min_size = {width, w.minimum_size.height}
}

// Combines the new minimum with the previous one.
@(private)
content_hover_widget_set_minimum_dimensions :: proc(w: ^Content_Hover_Widget, dimensions: ui.Dimension) {
	w.minimum_size = {max(w.minimum_size.width, dimensions.width), max(w.minimum_size.height, dimensions.height)}
	update_minimum_width(w)
}

@(private)
content_hover_widget_handle_contents_changed :: proc(w: ^Content_Hover_Widget) {
	// Remove the constraints and render normally, otherwise the initial size of the contents is smaller than it should be
	layout := eb.code_editor_get_layout_info(w.editor)
	ui.resizable_element_layout(w.resizable_node, f64(layout.height), f64(layout.width))
	set_hover_widget_dimensions(w, "auto", "auto")
	update_max_dimensions(w)

	contents := w.hover.contents_dom_node
	height := ui.get_total_height(contents)
	width := ui.get_total_width(contents) + 2
	ui.resizable_element_layout(w.resizable_node, height, width)
	set_hover_widget_dimensions(w, width, height)

	height = ui.get_total_height(contents)
	width = ui.get_total_width(contents)
	w.content_width = width
	update_minimum_width(w)
	ui.resizable_element_layout(w.resizable_node, height, width)

	if w.rendered_hover != nil {
		w.position_preference = find_position_preference(w, ui.get_total_height(w.hover.container_dom_node), w.rendered_hover.show_at_position)
	}
	layout_content_widget(w)
	w.on_contents_changed(w.data)
}

// ---- showing ----

// Whether the mouse moves towards the hover, or has not moved away from it by more than 4 pixels.
@(private)
content_hover_widget_is_mouse_getting_closer :: proc(w: ^Content_Hover_Widget, posx, posy: f64) -> bool {
	r := w.rendered_hover
	if r == nil do return false
	start_x, has_x := r.initial_mouse_pos_x.?
	start_y, has_y := r.initial_mouse_pos_y.?
	if !has_x || !has_y {
		r.initial_mouse_pos_x, r.initial_mouse_pos_y = posx, posy
		return false
	}
	distance_to :: proc(x, y: f64, rect: ui.Dom_Node_Page_Position) -> f64 {
		dx := max(abs(x - (rect.left + rect.width / 2)) - rect.width / 2, 0)
		dy := max(abs(y - (rect.top + rect.height / 2)) - rect.height / 2, 0)
		return math.sqrt(dx * dx + dy * dy)
	}
	rect := ui.get_dom_node_page_position(content_hover_widget_get_dom_node(w))
	closest := r.closest_mouse_distance.? or_else distance_to(start_x, start_y, rect)
	r.closest_mouse_distance = closest
	distance := distance_to(posx, posy, rect)
	if distance > closest + 4 do return false // getting farther away
	r.closest_mouse_distance = min(closest, distance)
	return true
}

@(private)
content_hover_widget_set_rendered_hover :: proc(w: ^Content_Hover_Widget, r: ^Rendered_Content_Hover) {
	w.rendered_hover = r
	platform.context_key_set(w.hover_visible_key, r != nil)
	dom.toggle_class(w.hover.container_dom_node, "hidden", r == nil)
}

@(private = "file")
update_font :: proc(w: ^Content_Hover_Widget) {
	font := eb.code_editor_get_options(w.editor).font_info
	contents := w.hover.contents_dom_node
	dom.style_set_px(contents, .Font_Size, f64(font.font_size))
	dom.style_set_number(contents, .Line_Height, f64(font.line_height) / f64(font.font_size))
	for node in dom.get_elements_by_class(contents, "code") do eb.code_editor_apply_font_info(w.editor, node)
}

@(private)
content_hover_widget_show :: proc(w: ^Content_Hover_Widget, r: ^Rendered_Content_Hover) {
	if !eb.code_editor_has_model(w.editor) do return
	content_hover_widget_set_rendered_hover(w, r)
	update_font(w)
	contents, container := w.hover.contents_dom_node, w.hover.container_dom_node
	dom.style_remove(contents, .Padding_Bottom)
	dom.clear_children(contents)
	dom.append_child(contents, r.fragment)
	content_hover_widget_handle_contents_changed(w)
	// Force a synchronous render of the editor, such that the widget does not really render with left = 0
	eb.code_editor_render(w.editor)
	if w.rendered_hover != r do return // hidden by a listener

	w.position_preference = find_position_preference(w, ui.get_total_height(container), r.show_at_position)
	// See https://github.com/microsoft/vscode/issues/140339: a second layout after force rendering the editor
	content_hover_widget_handle_contents_changed(w)
	if r.should_focus do dom.focus(container)
	w.on_did_resize(w.data)

	// The aria label overrides the contents, so it has them too
	services := w.editor.services
	if dom.active_element(container.doc) != container || services.accessibility == nil do return
	hint := ui.get_hover_accessible_view_hint(
		platform.configuration_service_get_bool(services.configuration, "accessibility.verbosity.hover") && services.accessibility.is_screen_reader_optimized(services.accessibility.data),
		p2_keybinding_label(services, "editor.action.accessibleView", aria = true),
		context.temp_allocator,
	)
	if hint != "" {
		text := p2_utf8(dom.text_content(contents, context.temp_allocator))
		dom.set_attribute(contents, "aria-label", fmt.tprintf("%s, %s", text, hint))
	}
}

@(private)
content_hover_widget_hide :: proc(w: ^Content_Hover_Widget) {
	r := w.rendered_hover
	if r == nil do return
	stole_focus := r.should_focus || content_hover_widget_is_focused(w)
	content_hover_widget_set_rendered_hover(w, nil)
	w.resizable_node.max_size = {math.INF_F64, math.INF_F64}
	ui.resizable_element_clear_sash_hover_state(w.resizable_node)
	platform.context_key_set(w.hover_focused_key, false)
	eb.code_editor_layout_content_widget(w.editor, &w.widget)
	if stole_focus do eb.code_editor_focus(w.editor)
}

@(private)
content_hover_widget_focus :: proc(w: ^Content_Hover_Widget) {dom.focus(w.hover.container_dom_node)}

@(private)
Hover_Scroll :: enum u8 {
	Up,
	Down,
	Left,
	Right,
	Page_Up,
	Page_Down,
	Top,
	Bottom,
}

@(private)
content_hover_widget_scroll :: proc(w: ^Content_Hover_Widget, to: Hover_Scroll) {
	s := w.hover.scrollbar
	position := ui.scrollable_element_get_scroll_position(s)
	dimensions := ui.scrollable_element_get_scroll_dimensions(s)
	line_height := f64(eb.code_editor_get_options(w.editor).font_info.line_height)
	target: base.New_Scroll_Position
	switch to {
	case .Up: target.scroll_top = position.scroll_top - line_height
	case .Down: target.scroll_top = position.scroll_top + line_height
	case .Left: target.scroll_left = position.scroll_left - HORIZONTAL_SCROLLING_BY
	case .Right: target.scroll_left = position.scroll_left + HORIZONTAL_SCROLLING_BY
	case .Page_Up: target.scroll_top = position.scroll_top - dimensions.height
	case .Page_Down: target.scroll_top = position.scroll_top + dimensions.height
	case .Top: target.scroll_top = 0
	case .Bottom: target.scroll_top = dimensions.scroll_height
	}
	ui.scrollable_element_set_scroll_position(s, target)
}
