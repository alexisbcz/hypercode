// Ported from vscode/src/vs/base/browser/ui/scrollbar/{abstractScrollbar,horizontalScrollbar,verticalScrollbar}.ts (MIT)
// One type for both directions: `vertical` tells them apart. Both are parts of a Scrollable_Element.
package base_ui

import "core:math"
import "hc:base"
import "hc:dom"

// The orthogonal distance to the slider at which dragging "resets". This implements "snapping"
@(private = "file")
POINTER_DRAG_RESET_DISTANCE :: 140

// Must not move after init.
Scrollbar :: struct {
	widget:                  Widget,
	vertical:                bool,
	host:                    ^Scrollable_Element,
	scrollable:              ^base.Scrollable,
	scroll_by_page:          bool,
	lazy_render:             bool,
	visibility:              base.Scrollbar_Visibility,
	state:                   Scrollbar_State,
	visibility_controller:   Scrollbar_Visibility_Controller,
	pointer_move_monitor:    Global_Pointer_Move_Monitor,
	dom_node:                ^dom.Element, // owned by the scrollable element's node
	slider:                  ^dom.Element,
	should_render:           bool,
	arrows:                  [2]^Scrollbar_Arrow, // before, after; nil without arrows
	// of the running drag
	initial_position:        f64,
	initial_orthogonal:      f64,
	initial_state:           Scrollbar_State,
}

@(private = "file")
round_down_half :: proc(outer, inner: f64) -> f64 {return math.floor((outer - inner) / 2)}

@(private)
scrollbar_init :: proc(s: ^Scrollbar, doc: ^dom.Document, vertical: bool, scrollable: ^base.Scrollable, o: ^Scrollable_Element_Resolved_Options, host: ^Scrollable_Element) {
	dimensions := base.scrollable_get_scroll_dimensions(scrollable)
	position := base.scrollable_get_current_scroll_position(scrollable)
	horizontal_size := 0 if o.horizontal == .Hidden else o.horizontal_scrollbar_size
	vertical_size := 0 if o.vertical == .Hidden else o.vertical_scrollbar_size
	s^ = {vertical = vertical, host = host, scrollable = scrollable, scroll_by_page = o.scroll_by_page, lazy_render = o.lazy_render, should_render = true}
	has_arrows := o.vertical_has_arrows if vertical else o.horizontal_has_arrows
	arrow_size := o.arrow_size if has_arrows else 0
	if vertical {
		s.visibility = o.vertical
		// give priority to vertical scroll bar over horizontal and let it scroll all the way to the bottom
		s.state = scrollbar_state_create(arrow_size, vertical_size, 0, dimensions.height, dimensions.scroll_height, position.scroll_top)
		scrollbar_visibility_controller_init(&s.visibility_controller, o.vertical, "visible scrollbar vertical", "invisible scrollbar vertical", "invisible scrollbar vertical fade")
	} else {
		s.visibility = o.horizontal
		s.state = scrollbar_state_create(arrow_size, horizontal_size, vertical_size, dimensions.width, dimensions.scroll_width, position.scroll_left)
		scrollbar_visibility_controller_init(&s.visibility_controller, o.horizontal, "visible scrollbar horizontal", "invisible scrollbar horizontal", "invisible scrollbar horizontal fade")
	}
	scrollbar_visibility_controller_set_is_needed(&s.visibility_controller, s.state.computed_is_needed)
	s.dom_node = dom.create_element(doc, "div")
	dom.set_attribute(s.dom_node, "role", "presentation")
	dom.set_attribute(s.dom_node, "aria-hidden", "true")
	scrollbar_visibility_controller_set_dom_node(&s.visibility_controller, s.dom_node)
	dom.style_set(s.dom_node, .Position, "absolute")
	widget_register(&s.widget, dom.add_listener(s.dom_node, .Pointer_Down, s, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Scrollbar)data
		if e.target == self.dom_node do on_pointer_down(self, e)
	}))

	if has_arrows {
		scrollbar_size := o.vertical_scrollbar_size if vertical else o.horizontal_scrollbar_size
		along, across := (o.arrow_size - ARROW_IMG_SIZE) / 2, (scrollbar_size - ARROW_IMG_SIZE) / 2
		before, after := Scrollbar_Arrow_Options{data = s, class_name = "scra"}, Scrollbar_Arrow_Options{data = s, class_name = "scra"}
		if vertical {
			before.icon, before.top, before.left = base.CODICON_SCROLLBAR_BUTTON_UP, along, across
			after.icon, after.bottom, after.left = base.CODICON_SCROLLBAR_BUTTON_DOWN, along, across
			before.bg_width, before.bg_height = scrollbar_size, o.arrow_size
		} else {
			before.icon, before.top, before.left = base.CODICON_SCROLLBAR_BUTTON_LEFT, across, along
			after.icon, after.top, after.right = base.CODICON_SCROLLBAR_BUTTON_RIGHT, across, along
			before.bg_width, before.bg_height = o.arrow_size, scrollbar_size
		}
		after.bg_width, after.bg_height = before.bg_width, before.bg_height
		before.on_activate = proc(data: rawptr) {scroll_by_arrow(cast(^Scrollbar)data, 1)}
		after.on_activate = proc(data: rawptr) {scroll_by_arrow(cast(^Scrollbar)data, -1)}
		for options, i in ([2]Scrollbar_Arrow_Options{before, after}) {
			arrow := new(Scrollbar_Arrow, ui_heap())
			scrollbar_arrow_init(arrow, doc, options)
			dom.append_children(s.dom_node, arrow.bg_dom_node, arrow.dom_node)
			s.arrows[i] = arrow
		}
	}

	s.slider = emmet(doc, ".slider")
	dom.style_set(s.slider, .Position, "absolute")
	if vertical {
		dom_position(s.slider, 0, left = round_down_half(o.vertical_scrollbar_size, o.vertical_slider_size))
		dom.style_set_px(s.slider, .Width, o.vertical_slider_size)
	} else {
		dom_position(s.slider, round_down_half(o.horizontal_scrollbar_size, o.horizontal_slider_size), left = 0)
		dom.style_set_px(s.slider, .Height, o.horizontal_slider_size)
	}
	fast_dom_node_set_layer_hinting({s.slider}, true)
	dom.style_set(s.slider, .Contain, "strict")
	dom.append_child(s.dom_node, s.slider)
	widget_register(&s.widget, dom.add_listener(s.slider, .Pointer_Down, s, proc(data: rawptr, e: ^dom.Event) {
		if e.button != 0 do return
		dom.prevent_default(e)
		slider_pointer_down(cast(^Scrollbar)data, e)
	}))
	widget_onclick(&s.widget, s.slider, s, proc(data: rawptr, e: ^Standard_Mouse_Event) {
		if e.left_button do standard_mouse_event_stop_propagation(e)
	})
}

@(private = "file")
scroll_by_arrow :: proc(s: ^Scrollbar, ticks: f64) {
	e := standard_wheel_event(nil, 0, ticks) if s.vertical else standard_wheel_event(nil, ticks, 0)
	scrollable_element_on_mouse_wheel(s.host, &e)
}

@(private)
scrollbar_destroy :: proc(s: ^Scrollbar) {
	widget_destroy(&s.widget)
	scrollbar_visibility_controller_destroy(&s.visibility_controller)
	global_pointer_move_monitor_destroy(&s.pointer_move_monitor)
	for arrow in s.arrows do if arrow != nil {
		scrollbar_arrow_destroy(arrow)
		free(arrow, ui_heap())
	}
}

@(private = "file")
state_changed :: proc(s: ^Scrollbar) {
	scrollbar_visibility_controller_set_is_needed(&s.visibility_controller, s.state.computed_is_needed)
	s.should_render = true
	if !s.lazy_render do scrollbar_render(s)
}

// Returns whether scrollbar_render has to be called.
@(private)
scrollbar_on_did_scroll :: proc(s: ^Scrollbar, e: base.Scroll_Event) -> bool {
	scroll_size, position, size := e.scroll_width, e.scroll_left, e.width
	if s.vertical do scroll_size, position, size = e.scroll_height, e.scroll_top, e.height
	if scrollbar_state_set_scroll_size(&s.state, scroll_size) do state_changed(s)
	if scrollbar_state_set_scroll_position(&s.state, position) do state_changed(s)
	if scrollbar_state_set_visible_size(&s.state, size) do state_changed(s)
	return s.should_render
}

@(private)
scrollbar_begin_reveal :: proc(s: ^Scrollbar) {scrollbar_visibility_controller_set_should_be_visible(&s.visibility_controller, true)}
@(private)
scrollbar_begin_hide :: proc(s: ^Scrollbar) {scrollbar_visibility_controller_set_should_be_visible(&s.visibility_controller, false)}

@(private)
scrollbar_render :: proc(s: ^Scrollbar) {
	if !s.should_render do return
	s.should_render = false
	large, small := s.state.computed_available_size, s.state.scrollbar_size
	slider_size, slider_position := s.state.computed_slider_size, s.state.arrow_size + s.state.computed_slider_position
	if s.vertical {
		dom.style_set_px(s.dom_node, .Width, small)
		dom.style_set_px(s.dom_node, .Height, large)
		dom.style_set_px(s.dom_node, .Right, 0)
		dom.style_set_px(s.dom_node, .Top, 0)
		dom.style_set_px(s.slider, .Height, slider_size)
		dom.style_set_px(s.slider, .Top, slider_position)
	} else {
		dom.style_set_px(s.dom_node, .Width, large)
		dom.style_set_px(s.dom_node, .Height, small)
		dom.style_set_px(s.dom_node, .Left, 0)
		dom.style_set_px(s.dom_node, .Bottom, 0)
		dom.style_set_px(s.slider, .Width, slider_size)
		dom.style_set_px(s.slider, .Left, slider_position)
	}
}

// ---- pointer ----

@(private = "file")
along :: proc(s: ^Scrollbar, e: ^dom.Event) -> f64 {return e.client_y if s.vertical else e.client_x}
@(private = "file")
across :: proc(s: ^Scrollbar, e: ^dom.Event) -> f64 {return e.client_x if s.vertical else e.client_y}

// Handles a pointer event of another element as if it happened on the scrollbar.
scrollbar_delegate_pointer_down :: proc(s: ^Scrollbar, e: ^dom.Event) {
	b := dom.get_bounding_client_rect(s.dom_node)
	// Upstream uses the top of the node for both directions.
	slider_start := b.y + s.state.arrow_size + s.state.computed_slider_position
	pointer := along(s, e)
	if slider_start <= pointer && pointer <= slider_start + s.state.computed_slider_size {
		// Act as if it was a pointer down on the slider
		if e.button != 0 do return
		dom.prevent_default(e)
		slider_pointer_down(s, e)
	} else {
		// Act as if it was a pointer down on the scrollbar
		on_pointer_down(s, e)
	}
}

@(private = "file")
on_pointer_down :: proc(s: ^Scrollbar, e: ^dom.Event) {
	if e.button != 0 do return
	b := dom.get_bounding_client_rect(s.dom_node)
	offset := along(s, e) - (b.y if s.vertical else b.x)
	desired :=
		scrollbar_state_get_desired_scroll_position_from_offset_paged(&s.state, offset) if s.scroll_by_page else
		scrollbar_state_get_desired_scroll_position_from_offset(&s.state, offset)
	set_desired_scroll_position_now(s, desired)
	dom.prevent_default(e)
	slider_pointer_down(s, e)
}

@(private = "file")
slider_pointer_down :: proc(s: ^Scrollbar, e: ^dom.Event) {
	if e.target == nil || e.target.kind != .Element do return
	s.initial_position, s.initial_orthogonal, s.initial_state = along(s, e), across(s, e), s.state
	dom.add_class(s.slider, "active")
	global_pointer_move_monitor_start_monitoring(
		&s.pointer_move_monitor,
		e.target,
		e.buttons,
		s,
		proc(data: rawptr, e: ^dom.Event) {
			self := cast(^Scrollbar)data
			if base.IS_WINDOWS && abs(across(self, e) - self.initial_orthogonal) > POINTER_DRAG_RESET_DISTANCE {
				// The pointer has wandered away from the scrollbar => reset dragging
				set_desired_scroll_position_now(self, self.initial_state.scroll_position)
				return
			}
			delta := along(self, e) - self.initial_position
			set_desired_scroll_position_now(self, scrollbar_state_get_desired_scroll_position_from_delta(&self.initial_state, delta))
		},
		proc(data: rawptr, _: ^dom.Event) {
			self := cast(^Scrollbar)data
			dom.remove_class(self.slider, "active")
			scrollable_element_on_drag_end(self.host)
		},
	)
	scrollable_element_on_drag_start(s.host)
}

@(private = "file")
set_desired_scroll_position_now :: proc(s: ^Scrollbar, desired: f64) {
	position: base.New_Scroll_Position
	if s.vertical do position.scroll_top = desired
	else do position.scroll_left = desired
	base.scrollable_set_scroll_position_now(s.scrollable, position)
}

// ---- options ----

@(private)
scrollbar_update_options :: proc(s: ^Scrollbar, o: ^Scrollable_Element_Resolved_Options) {
	horizontal_size := 0 if o.horizontal == .Hidden else o.horizontal_scrollbar_size
	vertical_size := 0 if o.vertical == .Hidden else o.vertical_scrollbar_size
	s.visibility = o.vertical if s.vertical else o.horizontal
	size := vertical_size if s.vertical else horizontal_size
	dom.style_set_px(s.slider, .Width if s.vertical else .Height, size)
	scrollbar_state_set_scrollbar_size(&s.state, size)
	s.should_render = true
	if !s.lazy_render do scrollbar_render(s)
	scrollbar_state_set_opposite_scrollbar_size(&s.state, 0 if s.vertical else vertical_size)
	scrollbar_visibility_controller_set_visibility(&s.visibility_controller, s.visibility)
	s.scroll_by_page = o.scroll_by_page
}

scrollbar_is_needed :: proc(s: ^Scrollbar) -> bool {return s.state.computed_is_needed}

scrollbar_can_delegate_pointer_down :: proc(s: ^Scrollbar) -> bool {return s.visibility != .Hidden && scrollbar_is_needed(s)}

// A pointer event at the edge of the window next to a vertical scrollbar: hits the arrow at the same height, or the scrollbar.
scrollbar_delegate_edge_pointer_down :: proc(s: ^Scrollbar, e: ^dom.Event) {
	for arrow in s.arrows do if arrow != nil {
		b := dom.get_bounding_client_rect(arrow.bg_dom_node)
		if e.client_y >= b.y && e.client_y < b.y + b.h {
			scrollbar_arrow_delegate_pointer_down(arrow, e)
			return
		}
	}
	scrollbar_delegate_pointer_down(s, e)
}

scrollbar_set_edge_hover :: proc(s: ^Scrollbar, hovered: bool) {scrollable_element_on_edge_hover(s.host, hovered)}
