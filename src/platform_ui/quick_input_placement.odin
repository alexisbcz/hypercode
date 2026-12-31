// Ported from vscode/src/vs/platform/quickinput/browser/quickInputController.ts (MIT)
// Where the quick input is: next to an anchor, docked, or where the user has dragged it, with the width the user gave it.
package platform_ui

import "core:math"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

@(private = "file")
VIEW_STATE_STORAGE_KEY :: "workbench.quickInput.viewState"
@(private = "file")
MAX_WIDTH :: 600
@(private = "file")
MIN_CUSTOM_WIDTH :: 300 // for the user
@(private = "file")
SNAP_THRESHOLD :: 20
@(private = "file")
SNAP_LINE_RATIO :: 0.25

@(private)
Quick_Input_Placement :: struct {
	// What the user has changed
	top, left:         Maybe(f64), // parts of the size of the container; `left` is the horizontal center
	width:             Maybe(f64), // px
	enabled:           bool, // can be dragged
	free_alignment:    Quick_Input_Alignment, // when it is neither anchored nor docked
	context_key:       platform.Context_Key,
	controls_on_left:  bool, // the window controls that we draw
	controls_on_right: bool,
	drag_offset:       [2]f64,
	is_moving:         bool,
	drag_listeners:    base.Disposable_Store,
	// The anchor of the visible input
	anchor:            ^dom.Element, // retained
	anchor_rect:       base.Layout_Rect, // while it was connected
	anchor_observer:   ^dom.Resize_Observer,
}

// How far the input box is from the edges of the widget, to lay it over the anchor
@(private)
Quick_Overlay_Correction :: struct {
	anchor:                          base.Layout_Rect,
	left, right, top, bottom, width: f64,
}

@(private)
quick_placement_init :: proc(s: ^Quick_Input_Service) {
	p := &s.placement
	p.enabled = true
	p.drag_listeners.items.allocator = heap()
	p.context_key = platform.raw_context_key_bind_to(QUICK_INPUT_ALIGNMENT_CONTEXT, s.services.context_keys)
	custom := platform.get_window_controls_style(s.services.configuration) == .Custom
	p.controls_on_left, p.controls_on_right = custom && base.IS_MACINTOSH, custom && !base.IS_MACINTOSH

	stored := platform.storage_service_get_object(s.services.storage, VIEW_STATE_STORAGE_KEY, .Application, context.temp_allocator)
	if object, ok := stored.(^base.Js_Object); ok && object != nil {
		number :: proc(o: ^base.Js_Object, key: string) -> Maybe(f64) {
			value, ok := base.js_object_get(o, key).(f64)
			return value if ok else nil
		}
		p.top, p.left, p.width = number(object, "top"), number(object, "left"), number(object, "width")
	}
	if p.top != nil && p.left != nil do set_alignment_state(s, .Custom)

	base.store_add(&s.store, base.subscribe(&s.services.layout.on_did_layout_container, s, proc(data: rawptr, e: platform.Container_Layout_Event) {
		s := (^Quick_Input_Service)(data)
		if s.ui != nil && (^dom.Element)(e.container) == s.ui.container.parent do keep_in_container(s, e.dimension)
	}))
}

@(private)
quick_placement_destroy :: proc(s: ^Quick_Input_Service) {
	quick_release_anchor(s)
	base.store_destroy(&s.placement.drag_listeners)
}

@(private = "file")
save_view_state :: proc(s: ^Quick_Input_Service) {
	l := s.services.layout
	if l.active_container(l.data) != l.main_container(l.data) do return
	p := &s.placement
	if p.top == nil && p.left == nil && p.width == nil {
		platform.storage_service_remove(s.services.storage, VIEW_STATE_STORAGE_KEY, .Application)
		return
	}
	object := base.js_object_create(context.temp_allocator)
	if v, ok := p.top.?; ok do base.js_object_set(object, "top", v)
	if v, ok := p.left.?; ok do base.js_object_set(object, "left", v)
	if v, ok := p.width.?; ok do base.js_object_set(object, "width", v)
	platform.storage_service_store(s.services.storage, VIEW_STATE_STORAGE_KEY, object, .Application, .Machine)
}

// #region Anchors

@(private)
quick_retain_anchor :: proc(s: ^Quick_Input_Service) {
	quick_release_anchor(s)
	element, ok := s.current.anchor.(^dom.Element)
	if !ok || element == nil do return
	s.placement.anchor = dom.node_retain(element)
	s.placement.anchor_rect = base_ui.get_anchor_rect(element)
	s.placement.anchor_observer = dom.resize_observer_create(element.doc, s, proc(data: rawptr, _: []dom.Resize_Entry) {
		s := (^Quick_Input_Service)(data)
		if s.ui != nil do s.ui.overlay_correction = nil
		quick_update_layout(s)
	})
	dom.resize_observe(s.placement.anchor_observer, element)
}

@(private)
quick_release_anchor :: proc(s: ^Quick_Input_Service) {
	p := &s.placement
	if p.anchor == nil do return
	dom.resize_observer_destroy(p.anchor_observer)
	dom.node_release(p.anchor)
	p.anchor, p.anchor_observer = nil, nil
}

// #endregion

// #region Layout

@(private = "file")
Box_Style :: struct { // nil = auto
	top, right, bottom, left: Maybe(f64),
	width:                    f64,
}

@(private = "file")
apply_box :: proc(el: ^dom.Element, b: Box_Style) {
	set :: proc(el: ^dom.Element, prop: dom.Prop, value: Maybe(f64)) {
		if v, ok := value.?; ok do dom.style_set_px(el, prop, v)
		else do dom.style_set(el, prop, "auto")
	}
	set(el, .Top, b.top)
	set(el, .Right, b.right)
	set(el, .Bottom, b.bottom)
	set(el, .Left, b.left)
	dom.style_set_px(el, .Width, b.width)
}

@(private)
quick_update_layout :: proc(s: ^Quick_Input_Service) {
	ui := s.ui
	if ui == nil || s.current == nil do return
	container := ui.container
	list_height := s.dimension.height * 0.4
	box := Box_Style{width = min(s.dimension.width * 0.62, MAX_WIDTH)} // the golden cut

	if s.options.dock_to_bottom {
		list_height = s.dimension.height * 0.6
		apply_box(container, {left = 0, right = 0, bottom = 0, width = s.dimension.width})
		if s.current.type == .Quick_Widget {
			dom.style_set_px(ui.widget, .Max_Height, list_height)
			dom.style_set(ui.widget, .Overflow_Y, "auto")
		}
	} else if s.current.anchor != nil {
		VERTICAL_PADDING :: 6 + 26 + 16 // for the input box
		host_box := dom.get_bounding_client_rect(get_layout_container(s.services, ui.doc))
		host := base.Layout_Rect{host_box.y, host_box.x, host_box.w, host_box.h}
		anchor := base_ui.get_anchor_rect(s.current.anchor)
		if s.placement.anchor != nil {
			// A virtualized row may have replaced the anchor while the input is open.
			if dom.is_connected(s.placement.anchor) do s.placement.anchor_rect = anchor
			else do anchor = s.placement.anchor_rect
		}
		overlay := s.current.anchor_position == .Overlay
		full_anchor := anchor
		position := base.Anchor_Position.Above
		ratio, max_height, gap: f64 = 0.2, 200, 4
		if overlay {
			dom.style_set_px(ui.filter.input_box.element, .Height, anchor.height)
			box.width = anchor.width
			ratio, gap = 0.4, 0
			anchor.height = 0
			max_height = min(400, host.top + host.height - anchor.top - VERTICAL_PADDING)
			position = .Below
		} else {
			box.width = 380
			if s.current.anchor_position == .Below do position = .Below
		}
		list_height = min(s.dimension.height * ratio, max_height) if s.dimension != {} else max_height
		result := base.layout2d(host, {box.width, math.floor(list_height) + VERTICAL_PADDING + gap}, anchor, {anchor_position = position})
		if result.anchor_alignment == .Right do box.right = result.right
		else do box.left = result.left
		if result.anchor_position == .Above do box.bottom = result.bottom + gap
		else do box.top = result.top + gap
		apply_box(container, box)
		if overlay do align_overlay_input(ui, box, full_anchor)
	} else {
		top, center := free_position(s)
		left := center - box.width / 2
		if width, ok := s.placement.width.?; ok do left, box.width = fit_width(s, width)
		box.top, box.left = top, math.round(left)
		apply_box(container, box)
	}
	base_ui.input_box_layout(ui.filter.input_box)
	quick_list_layout(ui.list, list_height)
}

// Moves the widget so that its input covers the anchor.
@(private = "file")
align_overlay_input :: proc(ui: ^Quick_Input_Ui, box: Box_Style, anchor: base.Layout_Rect) {
	c, ok := ui.overlay_correction.?
	if !ok || c.anchor != anchor {
		base_ui.input_box_layout(ui.filter.input_box)
		input := dom.get_bounding_client_rect(ui.filter_container)
		c = {
			anchor = anchor,
			left = anchor.left - input.x,
			right = input.x + input.w - (anchor.left + anchor.width),
			top = anchor.top - input.y,
			bottom = input.y + input.h - (anchor.top + anchor.height),
			width = anchor.width - input.w,
		}
		ui.overlay_correction = c
	}
	b := box
	b.width += c.width
	if v, has := b.left.?; has do b.left = v + c.left
	if v, has := b.right.?; has do b.right = v + c.right
	if v, has := b.top.?; has do b.top = v + c.top
	if v, has := b.bottom.?; has do b.bottom = v + c.bottom
	apply_box(ui.container, b)
}

// The top and the horizontal center of an input that is neither docked nor anchored
@(private = "file")
free_position :: proc(s: ^Quick_Input_Service) -> (top, center: f64) {
	top = s.title_bar_offset
	if t, ok := s.placement.top.?; ok do top = math.round(s.dimension.height * t)
	return top, s.dimension.width * (s.placement.left.? or_else 0.5)
}

// The space of the window controls next to an input at `top`
@(private = "file")
window_controls_insets :: proc(s: ^Quick_Input_Service, top: f64) -> (left, right: f64) {
	l, p := s.services.layout, &s.placement
	if top >= l.active_container_offset(l.data).top do return 0, 0
	zoom := base_ui.get_zoom_factor(s.ui.doc)
	return 80 / zoom if p.controls_on_left else 0, 140 / zoom if p.controls_on_right else 0
}

// The room for an input that is neither docked nor anchored, without its border
@(private = "file")
free_bounds :: proc(s: ^Quick_Input_Service) -> (left, right: f64) {
	top, _ := free_position(s)
	inset_left, inset_right := window_controls_insets(s, top)
	border := dom.offset_width(s.ui.container) - dom.client_width(s.ui.container)
	return inset_left, max(inset_left, s.dimension.width - inset_right - border)
}

// The width comes first, down to a minimum and up to the room there is. The input stays centered where it is as far as that allows.
@(private = "file")
fit_width :: proc(s: ^Quick_Input_Service, wanted: f64) -> (left, width: f64) {
	bounds_left, bounds_right := free_bounds(s)
	room := bounds_right - bounds_left
	width = clamp(wanted, min(MIN_CUSTOM_WIDTH, room), room)
	_, center := free_position(s)
	return clamp(center - width / 2, bounds_left, bounds_right - width), width
}

// #endregion

// #region Dragging

// Moves the quick input and remembers the place. Without effect while it is anchored or docked. `custom` is for .Custom: the top and
// the horizontal center as parts of the container.
quick_input_service_set_alignment :: proc(s: ^Quick_Input_Service, alignment: Quick_Input_Alignment, custom := [2]f64{}) {
	if s.options.dock_to_bottom || s.current != nil && s.current.anchor != nil do return
	p := &s.placement
	if alignment == .Custom {
		p.top, p.left = custom[0], custom[1]
	} else {
		if s.ui == nil do return
		host, widget := s.ui.container.parent, s.ui.container
		if dom.client_width(host) == 0 || dom.client_height(host) == 0 do return
		top := snap_top(s) if alignment == .Top else snap_center_y(s)
		p.top = top / dom.client_height(host)
		p.left = (snap_center_x(s) + dom.client_width(widget) / 2) / dom.client_width(host)
	}
	quick_update_layout(s)
	save_view_state(s)
	set_alignment_state(s, alignment)
}

@(private = "file")
set_alignment_state :: proc(s: ^Quick_Input_Service, alignment: Quick_Input_Alignment) {
	s.placement.free_alignment = alignment
	switch alignment {
	case .Top: platform.context_key_set(s.placement.context_key, "top")
	case .Center: platform.context_key_set(s.placement.context_key, "center")
	case .Custom: platform.context_key_set(s.placement.context_key, nil)
	}
	base.value_with_change_event_set(&s.alignment, alignment)
}

// Called when an input shows.
@(private)
quick_placement_set_enabled :: proc(s: ^Quick_Input_Service, enabled: bool) {
	s.placement.enabled = enabled
	dom.toggle_class(s.ui.container, "no-drag", !enabled)
	if enabled {
		l := s.services.layout
		keep_in_container(s, l.active_container_dimension(l.data))
	}
	base.value_with_change_event_set(&s.alignment, s.placement.free_alignment if enabled else .Custom)
}

@(private = "file")
keep_in_container :: proc(s: ^Quick_Input_Service, dimension: platform.Dimension) {
	p := &s.placement
	top, has_top := p.top.?
	left, has_left := p.left.?
	if !p.enabled || !has_top || !has_left || s.current == nil do return
	width := dom.get_bounding_client_rect(s.ui.container).w
	move_to(s, top * dimension.height, math.round(left * 100) / 100 * dimension.width - width / 2)
}

@(private = "file")
snap_top :: proc(s: ^Quick_Input_Service) -> f64 {
	l := s.services.layout
	return l.active_container_offset(l.data).quick_pick_top
}
@(private = "file")
snap_center_y :: proc(s: ^Quick_Input_Service) -> f64 {return math.round(dom.client_height(s.ui.container.parent) * SNAP_LINE_RATIO)}
@(private = "file")
snap_center_x :: proc(s: ^Quick_Input_Service) -> f64 {
	return math.round(dom.client_width(s.ui.container.parent) / 2) - math.round(dom.client_width(s.ui.container) / 2)
}

// Puts the top left corner there, inside the container and snapped to the lines.
@(private = "file")
move_to :: proc(s: ^Quick_Input_Service, wanted_top, wanted_left: f64) {
	host, widget := s.ui.container.parent, s.ui.container
	host_width, host_height := dom.client_width(host), dom.client_height(host)
	width := dom.client_width(widget)
	if host_width == 0 || host_height == 0 do return

	top := max(0, min(wanted_top, host_height - dom.client_height(widget)))
	inset_left, inset_right := window_controls_insets(s, top)
	left := max(inset_left, min(wanted_left, host_width - width - inset_right))
	at_top := abs(top - snap_top(s)) < SNAP_THRESHOLD
	if at_top do top = snap_top(s)
	at_center := abs(top - snap_center_y(s)) < SNAP_THRESHOLD
	if at_center do top = snap_center_y(s)
	left = max(0, min(left, host_width - width))
	at_middle := abs(left - snap_center_x(s)) < SNAP_THRESHOLD
	if at_middle do left = snap_center_x(s)

	s.placement.top, s.placement.left = top / host_height, (left + width / 2) / host_width
	quick_update_layout(s)
	set_alignment_state(s, .Top if at_middle && at_top else .Center if at_middle && at_center else .Custom)
}

// The title bar and the free space of the header
@(private = "file")
is_drag_area :: proc(ui: ^Quick_Input_Ui, target: ^dom.Node) -> bool {
	if target == ui.header do return true
	if !base_ui.is_ancestor(target, ui.title_bar) do return false
	for place in ([?]Quick_Button_Place{.Left, .Right}) {
		if base_ui.is_ancestor(target, base_ui.tool_bar_get_element(ui.tool_bars[place])) do return false
	}
	return true
}

@(private)
quick_placement_connect :: proc(ui: ^Quick_Input_Ui) {
	// A double click puts it back.
	base.store_add(&ui.store, dom.add_listener(ui.container, .Mouse_Up, ui, proc(data: rawptr, e: ^dom.Event) {
		ui := (^Quick_Input_Ui)(data)
		s := ui.service
		if !s.placement.enabled || e.detail != 2 || !is_drag_area(ui, e.target) do return
		s.placement.top, s.placement.left = nil, nil
		quick_update_layout(s)
		save_view_state(s)
		set_alignment_state(s, .Top)
	}))
	base.store_add(&ui.store, dom.add_listener(ui.container, .Mouse_Down, ui, proc(data: rawptr, e: ^dom.Event) {
		ui := (^Quick_Input_Ui)(data)
		s := ui.service
		p := &s.placement
		if !p.enabled || !is_drag_area(ui, e.target) do return
		box := dom.get_bounding_client_rect(ui.container)
		p.drag_offset, p.is_moving = {e.client_x - box.x, e.client_y - box.y}, false
		base.store_clear(&p.drag_listeners)
		base.store_add(&p.drag_listeners, dom.add_listener(ui.doc.window, .Mouse_Move, s, proc(data: rawptr, e: ^dom.Event) {
			s := (^Quick_Input_Service)(data)
			if s.current == nil do return
			dom.prevent_default(e)
			s.placement.is_moving = true
			move_to(s, e.client_y - s.placement.drag_offset.y, e.client_x - s.placement.drag_offset.x)
		}))
		base.store_add(&p.drag_listeners, dom.add_listener(ui.doc.window, .Mouse_Up, s, proc(data: rawptr, _: ^dom.Event) {
			s := (^Quick_Input_Service)(data)
			if s.placement.is_moving do save_view_state(s)
			s.placement.is_moving = false
			base.store_clear(&s.placement.drag_listeners)
		}))
	}))
	connect_resize_edge(ui, 0, "div.quick-input-resize-edge.left")
	connect_resize_edge(ui, 1, "div.quick-input-resize-edge.right")
}

// The left and right edges change the width: the other edge mirrors the dragged one. A double click brings back the default. CSS hides
// them where the input cannot be dragged.
@(private = "file")
connect_resize_edge :: proc(ui: ^Quick_Input_Ui, $SIDE: int, $EMMET: string) {
	// A strip without width that CSS pins to the edge, so that the sash needs no layout
	edge := base_ui.append_emmet(ui.container, EMMET)
	sash := base_ui.sash_create(edge, {get_position = proc(_: rawptr, _: ^base_ui.Sash) -> f64 {return 0}}, {orientation = .Vertical})
	ui.resize_sashes[SIDE] = sash
	base_ui.sash_layout(sash)
	base.subscribe(&sash.on_did_start, ui, proc(data: rawptr, _: base_ui.Sash_Event) {
		ui := (^Quick_Input_Ui)(data)
		left := dom.offset_left(ui.container)
		ui.resize_start = {left, left + dom.client_width(ui.container)}
	})
	base.subscribe(&sash.on_did_change, ui, proc(data: rawptr, e: base_ui.Sash_Event) {
		ui := (^Quick_Input_Ui)(data)
		s := ui.service
		if s.ui != ui || s.current == nil do return
		outwards := e.current_x - e.start_x
		if SIDE == 0 do outwards = -outwards
		left, right := free_bounds(s)
		width := math.round(clamp(ui.resize_start[1] + outwards, left, right) - clamp(ui.resize_start[0] - outwards, left, right))
		_, fitted := fit_width(s, width)
		s.placement.width = fitted
		quick_update_layout(s)
	})
	base.subscribe(&sash.on_did_end, ui, proc(data: rawptr, _: struct{}) {save_view_state((^Quick_Input_Ui)(data).service)})
	base.subscribe(&sash.on_did_reset, ui, proc(data: rawptr, _: struct{}) {
		s := (^Quick_Input_Ui)(data).service
		s.placement.width = nil
		quick_update_layout(s)
		// The default width may not fit where the input was moved to.
		l := s.services.layout
		if s.current != nil do keep_in_container(s, l.active_container_dimension(l.data))
		save_view_state(s)
	})
}

// #endregion
