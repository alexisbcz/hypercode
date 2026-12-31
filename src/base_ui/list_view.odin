// Ported from vscode/src/vs/base/browser/ui/list/listView.ts (MIT)
// The virtual scrolling engine under List: only the rows in the viewport exist, and rows are recycled. Scrolling does not allocate
// here once the rows exist.
package base_ui

import "core:fmt"
import "core:log"
import "core:math"
import "core:slice"
import "core:strconv"
import "hc:base"
import "hc:dom"

@(private)
List_Item :: struct {
	element:                   rawptr,
	renderer:                  int,
	row:                       ^List_Row,
	size:                      f64,
	width:                     Maybe(f64),
	last_dynamic_height_width: Maybe(f64),
	has_dynamic_height:        bool,
	drop_target:               bool,
	stale:                     bool, // the row may be at a wrong place in the DOM
	checked:                   ^base.Value_With_Change_Event(Check_Box_Accessible_State),
	checked_disposable:        base.Disposable,
}

// Unset values take the default in the comment.
List_View_Options_Update :: struct {
	smooth_scrolling:               Maybe(bool), // false
	horizontal_scrolling:           Maybe(bool), // false; not together with support_dynamic_heights
	scroll_by_page:                 Maybe(bool), // false
	mouse_wheel_scroll_sensitivity: Maybe(f64), // 1
	fast_scroll_sensitivity:        Maybe(f64), // 5
	padding_top:                    Maybe(f64), // 0
	padding_bottom:                 Maybe(f64), // 0
}

List_View_Options :: struct {
	using update:                 List_View_Options_Update,
	dnd:                          Maybe(List_Drag_And_Drop),
	get_drag_elements_data:       rawptr,
	get_drag_elements:            proc(data: rawptr, element: rawptr) -> []rawptr, // default: only the element
	use_shadows:                  Maybe(bool), // true
	vertical_scroll_mode:         base.Scrollbar_Visibility, // zero = Auto
	set_row_line_height:          Maybe(bool), // true
	set_row_height:               Maybe(bool), // true
	support_dynamic_heights:      bool,
	mouse_support:                Maybe(bool), // true
	user_selection:               bool, // text can be selected across rows; not together with dnd
	accessibility:                List_View_Accessibility_Provider,
	transform_optimization:       Maybe(bool), // true
	always_consume_mouse_wheel:   Maybe(bool), // true
	initial_width, initial_height: Maybe(f64),
	scroll_to_active_element:     bool,
}

// On the heap; the fields are read-only for users. Callbacks must not destroy the view.
List_View :: struct {
	dom_id:                       string, // unique; also a class of dom_node
	dom_node:                     ^dom.Element, // retained
	rows_container:               ^dom.Element,
	scrollable_element:           ^Scrollable_Element,
	scrollable:                   base.Scrollable,
	virtual_delegate:             List_Virtual_Delegate,
	renderers:                    []List_Renderer,
	items:                        [dynamic]^List_Item,
	dead_items:                   [dynamic]^List_Item, // freed when no operation runs
	busy:                         int,
	splicing:                     bool,
	range_map:                    List_Range_Map,
	cache:                        List_Row_Cache,
	last_render_top:              f64,
	last_render_height:           f64,
	render_width:                 f64,
	content_height_with_rows:     f64, // _scrollHeight
	scroll_width:                 Maybe(f64),
	update_dimensions:            base.Disposable,
	update_width_timer:           base.Timeout_Timer,
	horizontal_scrolling:         bool,
	set_row_line_height:          bool,
	set_row_height:               bool,
	support_dynamic_heights:      bool,
	scroll_to_active_element:     bool,
	scroll_anchor_at_bottom:      bool,
	padding_bottom:               f64,
	accessibility:                List_View_Accessibility_Provider,
	active_element:               ^dom.Element, // only compared
	dom_id_index:                 int, // the row that has a DOM id, -1 = none
	disposables:                  base.Disposable_Store,
	// drag and drop
	dnd:                          Maybe(List_Drag_And_Drop),
	get_drag_elements_data:       rawptr,
	get_drag_elements:            proc(data: rawptr, element: rawptr) -> []rawptr,
	can_drop:                     bool,
	has_drag_data:                bool,
	drag_feedback:                [dynamic]int, // sorted; valid with has_drag_feedback
	drag_feedback_rows:           [dynamic]^List_Item, // rows with the feedback class
	has_drag_feedback:            bool,
	drag_feedback_position:       List_Drag_Over_Effect_Position, // as requested
	drag_feedback_class:          string,
	drag_feedback_entire_list:    bool,
	drag_leave_timer:             base.Timeout_Timer,
	drag_over_animation:          base.Disposable,
	drag_over_stop_timer:         base.Timeout_Timer,
	drag_over_view_top:           f64,
	drag_over_mouse_y:            f64,
	// text selection
	selection_change:             base.Disposable, // while there is a selection
	selection_mouse_move:         base.Disposable, // while the mouse extends it
	selection_mouse_up:           base.Disposable,
	selection_bounds:             Maybe(List_Span), // both ends inclusive
	is_full_selection_rendered:   bool,
	full_selection_timer:         base.Timeout_Timer,
	// events; scrolling: list_view_on_did_scroll
	on_did_change_content_height: base.Emitter(f64),
	on_did_change_content_width:  base.Emitter(f64),
	last_content_height:          Maybe(f64),
	last_content_width:           Maybe(f64),
	on_mouse_click:               base.Emitter(List_Mouse_Event),
	on_mouse_dbl_click:           base.Emitter(List_Mouse_Event),
	on_mouse_middle_click:        base.Emitter(List_Mouse_Event),
	on_mouse_up:                  base.Emitter(List_Mouse_Event),
	on_mouse_down:                base.Emitter(List_Mouse_Event),
	on_mouse_over:                base.Emitter(List_Mouse_Event),
	on_mouse_move:                base.Emitter(List_Mouse_Event),
	on_mouse_out:                 base.Emitter(List_Mouse_Event),
	on_context_menu:              base.Emitter(List_Mouse_Event),
}

// The elements that are dragged now, by whichever list. StaticDND upstream.
@(private = "file")
Static_Drag :: struct {
	source:   ^List_View, // nil = no list drags
	elements: []rawptr, // owned
	own:      Elements_Drag_And_Drop_Data, // what the source list sees
	external: Elements_Drag_And_Drop_Data, // what other lists see
}
@(private = "file")
static_drag: Static_Drag

@(private = "file")
instance_count: int

@(private = "file")
Atoms :: struct {
	data_index, data_last_element, data_parity, aria_setsize, aria_posinset, role, aria_checked, draggable: dom.Atom,
}
@(private = "file")
atoms: Atoms

list_view_create :: proc(container: ^dom.Element, virtual_delegate: List_Virtual_Delegate, renderers: []List_Renderer, options: List_View_Options) -> ^List_View {
	context.allocator = ui_heap()
	horizontal := options.horizontal_scrolling.? or_else false
	assert(!(horizontal && options.support_dynamic_heights), "Horizontal scrolling and dynamic heights not supported simultaneously")
	assert(!(options.user_selection && options.dnd != nil), "DND and user selection cannot be used simultaneously")
	if atoms.data_index == {} {
		atoms = {
			dom.atom("data-index"), dom.atom("data-last-element"), dom.atom("data-parity"), dom.atom("aria-setsize"),
			dom.atom("aria-posinset"), dom.atom("role"), dom.atom("aria-checked"), dom.atom("draggable"),
		}
	}
	doc := container.doc
	v := new(List_View)
	v.disposables.items.allocator = ui_heap()
	v.items.allocator, v.dead_items.allocator = ui_heap(), ui_heap()
	v.drag_feedback.allocator, v.drag_feedback_rows.allocator = ui_heap(), ui_heap()
	v.virtual_delegate = virtual_delegate
	v.renderers = slice.clone(renderers)
	list_range_map_init(&v.range_map, options.padding_top.? or_else 0)
	list_row_cache_init(&v.cache, v.renderers)
	v.dom_id_index = -1

	instance_count += 1
	v.dom_id = fmt.aprintf("list_id_%d", instance_count)
	v.dom_node = dom.node_retain(dom.create_element(doc, "div"))
	dom.set_class_name(v.dom_node, "monaco-list")
	dom.add_class(v.dom_node, v.dom_id)
	dom.set_attribute(v.dom_node, "tabindex", "0")
	dom.toggle_class(v.dom_node, "mouse-support", options.mouse_support.? or_else true)
	v.horizontal_scrolling = horizontal
	dom.toggle_class(v.dom_node, "horizontal-scrolling", horizontal)
	v.padding_bottom = options.padding_bottom.? or_else 0
	v.accessibility = options.accessibility

	v.rows_container = dom.create_element(doc, "div")
	dom.set_class_name(v.rows_container, "monaco-list-rows")
	if options.transform_optimization.? or_else true {
		dom.style_set(v.rows_container, .Transform, "translate3d(0px, 0px, 0px)")
		dom.style_set(v.rows_container, .Overflow, "hidden")
		dom.style_set(v.rows_container, .Contain, "strict")
	}

	base.scrollable_init(&v.scrollable, {
		force_integer_values             = true,
		smooth_scroll_duration           = 125 if options.smooth_scrolling.? or_else false else 0,
		data                             = doc,
		schedule_at_next_animation_frame = scrollable_frame_scheduler,
	})
	v.scrollable_element = smooth_scrollable_element_create(v.rows_container, {
		always_consume_mouse_wheel     = options.always_consume_mouse_wheel.? or_else true,
		horizontal                     = .Auto,
		vertical                       = options.vertical_scroll_mode,
		use_shadows                    = options.use_shadows,
		mouse_wheel_scroll_sensitivity = options.mouse_wheel_scroll_sensitivity,
		fast_scroll_sensitivity        = options.fast_scroll_sensitivity,
		scroll_by_page                 = options.scroll_by_page.? or_else false,
	}, &v.scrollable)
	dom.append_child(v.dom_node, v.scrollable_element.dom_node)
	dom.append_child(container, v.dom_node)

	add :: proc(v: ^List_View, d: base.Disposable) {base.store_add(&v.disposables, d)}
	add(v, base.subscribe(&v.scrollable_element.on_scroll, v, on_scroll))
	v.scroll_to_active_element = options.scroll_to_active_element
	add(v, dom.add_listener(v.scrollable_element.dom_node, .Scroll, v, proc(data: rawptr, e: ^dom.Event) {
		// Make sure the active element is scrolled into view
		self := cast(^List_View)data
		value := dom.scroll_top(e.target)
		if value == 0 do return
		dom.set_scroll_top(e.target, 0)
		if self.scroll_to_active_element do list_view_set_scroll_top(self, list_view_get_scroll_top(self) + value)
	}))

	for type in ([?]dom.Event_Type{.Drag_Start, .Drag_Over, .Drop, .Drag_Leave, .Drag_End}) {
		add(v, dom.add_listener(v.rows_container if type == .Drag_Start else v.dom_node, type, v, on_drag_event))
	}
	for type in ([?]dom.Event_Type{.Click, .Dblclick, .Auxclick, .Mouse_Up, .Mouse_Down, .Mouse_Over, .Mouse_Move, .Mouse_Out, .Contextmenu}) {
		add(v, dom.add_listener(v.dom_node, type, v, on_mouse_event))
	}
	if options.user_selection {
		add(v, dom.add_listener(v.dom_node, .Mouse_Down, v, on_potential_selection_start))
		add(v, dom.add_listener(v.dom_node, .Copy, v, proc(data: rawptr, _: ^dom.Event) {
			// The text is copied from the DOM right after this event, so every selected row must exist until then.
			render_selection_for_clipboard(cast(^List_View)data)
		}))
	}

	v.set_row_line_height = options.set_row_line_height.? or_else true
	v.set_row_height = options.set_row_height.? or_else true
	v.support_dynamic_heights = options.support_dynamic_heights
	v.dnd, v.get_drag_elements, v.get_drag_elements_data = options.dnd, options.get_drag_elements, options.get_drag_elements_data

	list_view_layout(v, options.initial_height, options.initial_width)
	if options.scroll_to_active_element {
		add(v, dom.add_listener(container, .Focus, v, proc(data: rawptr, e: ^dom.Event) {
			self := cast(^List_View)data
			element := get_active_element()
			if element == nil || element == self.active_element do return
			self.active_element = element
			// The scroll event on the list only fires when scrolling down.
			// If the active element is above the viewport, we need to scroll up.
			top_offset := dom.get_bounding_client_rect(element).y - dom.get_bounding_client_rect(e.current_target).y
			if top_offset < 0 do list_view_set_scroll_top(self, list_view_get_scroll_top(self) + top_offset)
		}, {capture = true}))
	}
	return v
}

list_view_destroy :: proc(v: ^List_View) {
	assert(v.busy == 0, "A list was destroyed by one of its own callbacks")
	selection_clear(v)
	if static_drag.source == v do static_drag_clear()
	for item in v.items {
		base.dispose(&item.checked_disposable)
		if item.row != nil {
			r := v.renderers[item.renderer]
			if r.dispose_element != nil do r.dispose_element(r.data, item.element, -1, item.row.template_data, {})
			list_row_dispose(&v.cache, item.row)
		}
		free(item, ui_heap())
	}
	for item in v.dead_items do free(item, ui_heap())
	delete(v.items)
	delete(v.dead_items)
	base.dispose(&v.drag_over_animation)
	base.dispose(&v.update_dimensions)
	for timer in ([?]^base.Timeout_Timer{&v.drag_leave_timer, &v.drag_over_stop_timer, &v.full_selection_timer, &v.update_width_timer}) {
		base.timeout_timer_destroy(timer)
	}
	base.store_destroy(&v.disposables)
	if dnd, ok := v.dnd.?; ok && dnd.destroy != nil do dnd.destroy(dnd.data)
	list_row_cache_destroy(&v.cache)
	scrollable_element_destroy(v.scrollable_element)
	base.scrollable_destroy(&v.scrollable)
	list_range_map_destroy(&v.range_map)
	delete(v.drag_feedback)
	delete(v.drag_feedback_rows)
	base.emitter_destroy(&v.on_did_change_content_height)
	base.emitter_destroy(&v.on_did_change_content_width)
	for e in ([?]^base.Emitter(List_Mouse_Event){
		&v.on_mouse_click, &v.on_mouse_dbl_click, &v.on_mouse_middle_click, &v.on_mouse_up, &v.on_mouse_down,
		&v.on_mouse_over, &v.on_mouse_move, &v.on_mouse_out, &v.on_context_menu,
	}) {
		base.emitter_destroy(e)
	}
	ui_release_node(cast(^^dom.Node)&v.dom_node)
	delete(v.renderers, ui_heap())
	delete(v.dom_id, ui_heap())
	free(v, ui_heap())
}

// onDidScroll and onWillScroll. Subscribe with base.subscribe.
list_view_on_did_scroll :: proc(v: ^List_View) -> ^base.Emitter(base.Scroll_Event) {return &v.scrollable_element.on_scroll}
list_view_on_will_scroll :: proc(v: ^List_View) -> ^base.Emitter(base.Scroll_Event) {return &v.scrollable_element.on_will_scroll}

// ---- helpers ----

@(private = "file")
enter :: proc(v: ^List_View) {v.busy += 1}

@(private = "file")
leave :: proc(v: ^List_View) {
	v.busy -= 1
	if v.busy > 0 do return
	for item in v.dead_items do free(item, ui_heap())
	clear(&v.dead_items)
}

@(private = "file")
set_int :: proc(el: ^dom.Element, name: dom.Atom, value: int) {
	buffer: [32]u8
	dom.set_attribute_atom(el, name, strconv.write_int(buffer[:], i64(value), 10))
}

@(private = "file")
fire_content_height :: proc(v: ^List_View) {
	if !base.emitter_has_listeners(&v.on_did_change_content_height) || v.last_content_height == v.range_map.size do return
	v.last_content_height = v.range_map.size
	base.fire(&v.on_did_change_content_height, v.range_map.size)
}

@(private = "file")
fire_content_width :: proc(v: ^List_View, width: f64) {
	if !base.emitter_has_listeners(&v.on_did_change_content_width) || v.last_content_width == width do return
	v.last_content_width = width
	base.fire(&v.on_did_change_content_width, width)
}

@(private = "file")
get_render_range :: proc(v: ^List_View, render_top, render_height: f64) -> List_Span {
	start := list_range_map_index_at(&v.range_map, render_top)
	// Clamp so a collapsed viewport (render_height <= 0) cannot produce an inverted range.
	r := List_Span{start, max(start, list_range_map_index_after(&v.range_map, render_top + render_height - 1))}
	// A negative position has no index.
	r.start = max(r.start, 0)
	r.end = max(r.end, r.start)
	return r
}

@(private = "file")
last_render_range :: proc(v: ^List_View) -> List_Span {return get_render_range(v, v.last_render_top, v.last_render_height)}

// ---- options ----

@(private = "file")
set_horizontal_scrolling :: proc(v: ^List_View, value: bool) {
	if value == v.horizontal_scrolling do return
	assert(!(value && v.support_dynamic_heights), "Horizontal scrolling and dynamic heights not supported simultaneously")
	v.horizontal_scrolling = value
	dom.toggle_class(v.dom_node, "horizontal-scrolling", value)
	if value {
		measure_item_widths(v, v.items[:])
		update_scroll_width(v)
		scrollable_element_set_scroll_dimensions(v.scrollable_element, {width = get_content_width(v.dom_node)})
		dom.style_set_px(v.rows_container, .Width, max(v.scroll_width.? or_else 0, v.render_width))
	} else {
		base.timeout_timer_cancel(&v.update_width_timer)
		scrollable_element_set_scroll_dimensions(v.scrollable_element, {width = v.render_width, scroll_width = v.render_width})
		dom.style_remove(v.rows_container, .Width)
		dom.style_set_property(v.dom_node, "--list-scroll-right-offset", "")
		dom.style_set_property(v.dom_node, "--list-scroll-left-offset", "")
	}
}

list_view_update_options :: proc(v: ^List_View, options: List_View_Options_Update) {
	if padding, ok := options.padding_bottom.?; ok {
		v.padding_bottom = padding
		scrollable_element_set_scroll_dimensions(v.scrollable_element, {scroll_height = list_view_scroll_height(v)})
	}
	if smooth, ok := options.smooth_scrolling.?; ok do base.scrollable_set_smooth_scroll_duration(&v.scrollable, 125 if smooth else 0)
	if horizontal, ok := options.horizontal_scrolling.?; ok do set_horizontal_scrolling(v, horizontal)
	if options.scroll_by_page != nil || options.mouse_wheel_scroll_sensitivity != nil || options.fast_scroll_sensitivity != nil {
		scrollable_element_update_options(v.scrollable_element, {
			scroll_by_page                 = options.scroll_by_page,
			mouse_wheel_scroll_sensitivity = options.mouse_wheel_scroll_sensitivity,
			fast_scroll_sensitivity        = options.fast_scroll_sensitivity,
		})
	}
	if padding, ok := options.padding_top.?; ok && padding != v.range_map.padding_top {
		// trigger a rerender
		previous := last_render_range(v)
		offset := padding - v.range_map.padding_top
		list_range_map_set_padding_top(&v.range_map, padding)
		render(v, previous, max(0, v.last_render_top + offset), v.last_render_height, nil, nil, true)
		list_view_set_scroll_top(v, v.last_render_top)
		eventually_update_scroll_dimensions(v)
		if v.support_dynamic_heights do rerender(v, v.last_render_top, v.last_render_height)
	}
}

list_view_delegate_scroll_from_mouse_wheel_event :: proc(v: ^List_View, e: ^dom.Event) {
	scrollable_element_delegate_scroll_from_mouse_wheel_event(v.scrollable_element, e)
}
list_view_delegate_vertical_scrollbar_pointer_down :: proc(v: ^List_View, e: ^dom.Event) {
	scrollable_element_delegate_vertical_scrollbar_pointer_down(v.scrollable_element, e)
}

// ---- model ----

// `size` nil: measure the row again. The row at `anchor_index` does not move if it is visible (-1 = none).
list_view_update_element_height :: proc(v: ^List_View, index: int, size: Maybe(f64), anchor_index := -1) {
	if index < 0 || index >= len(v.items) do return
	enter(v)
	defer leave(v)
	original_size := v.items[index].size
	new_size, given := size.?
	if !given {
		if !v.support_dynamic_heights {
			log.warn("Dynamic heights not supported")
			return
		}
		v.items[index].last_dynamic_height_width = nil
		new_size = original_size + probe_dynamic_height(v, index)
	}
	if original_size == new_size do return

	previous := last_render_range(v)
	height_diff := 0.0
	// do not scroll the viewport if the resized element is out of it, or if the anchor in the viewport is below the element
	if index < previous.start || anchor_index > index && anchor_index < previous.end do height_diff = new_size - original_size

	list_range_map_set_size(&v.range_map, index, new_size)
	v.items[index].size = new_size

	if v.scroll_anchor_at_bottom {
		eventually_update_scroll_dimensions(v)
		flush_scroll_height(v)
	}
	render_top := get_bottom_scroll_top(v, v.last_render_height) if v.scroll_anchor_at_bottom else max(0, v.last_render_top + height_diff)
	render(v, previous, render_top, v.last_render_height, nil, nil, true)
	list_view_set_scroll_top(v, v.last_render_top)
	eventually_update_scroll_dimensions(v)
	if v.support_dynamic_heights do rerender(v, v.last_render_top, v.last_render_height)
	else do fire_content_height(v) // otherwise fired in rerender
}

// Replaces `delete_count` elements at `start`. `deleted`, if given, receives the old elements. Not from inside another splice.
list_view_splice :: proc(v: ^List_View, start, delete_count: int, elements: []rawptr, deleted: ^[dynamic]rawptr = nil) {
	assert(!v.splicing, "Can't run recursive splices.")
	enter(v)
	defer leave(v)
	v.splicing = true
	do_splice(v, start, min(delete_count, len(v.items) - start), elements, deleted)
	v.splicing = false
	fire_content_height(v)
}

@(private = "file")
find_renderer :: proc(v: ^List_View, template_id: string) -> int {
	for r, i in v.renderers do if r.template_id == template_id do return i
	fmt.panicf("No renderer found for template id %s", template_id)
}

@(private = "file")
do_splice :: proc(v: ^List_View, start, delete_count: int, elements: []rawptr, deleted: ^[dynamic]rawptr) {
	splice_selection_bounds(v, start, delete_count, len(elements))
	drag_feedback_splice(v, start, delete_count)

	previous_render_range := last_render_range(v)
	remove_range := list_span_intersect(previous_render_range, {start, start + delete_count})

	// try to reuse rows, avoid removing them from DOM
	reusable := make([dynamic]^List_Row, context.temp_allocator) // from the last to the first
	for i := remove_range.end - 1; i >= remove_range.start; i -= 1 {
		item := v.items[i]
		base.dispose(&item.checked_disposable)
		if item.row != nil {
			r := v.renderers[item.renderer]
			if r.dispose_element != nil do r.dispose_element(r.data, item.element, i, item.row.template_data, {height = item.size})
			append(&reusable, item.row)
		}
		item.row = nil
		item.stale = true
	}

	previous_rest_range := List_Span{start + delete_count, len(v.items)}
	previous_rendered_rest_range := list_span_intersect(previous_rest_range, previous_render_range)
	previous_unrendered_rest_ranges := list_span_complement(previous_rest_range, previous_render_range)

	inserted := make([]^List_Item, len(elements), context.temp_allocator)
	d := &v.virtual_delegate
	for element, i in elements {
		item := new(List_Item, ui_heap())
		item.element = element
		item.renderer = find_renderer(v, d.get_template_id(d.data, element))
		item.size = d.get_height(d.data, element)
		item.has_dynamic_height = d.has_dynamic_height != nil && d.has_dynamic_height(d.data, element)
		inserted[i] = item
	}

	replaces_all := start == 0 && delete_count >= len(v.items)
	for item in v.items[start:][:delete_count] {
		if deleted != nil do append(deleted, item.element)
		append(&v.dead_items, item)
	}
	if replaces_all do list_range_map_clear(&v.range_map)
	Sizes :: struct {
		items: []^List_Item,
	}
	sizes := Sizes{inserted}
	list_range_map_splice(&v.range_map, start, 0 if replaces_all else delete_count, len(inserted), &sizes, proc(data: rawptr, i: int) -> f64 {
		return (cast(^Sizes)data).items[i].size
	})
	old_length, new_length := len(v.items), len(v.items) - delete_count + len(inserted)
	if new_length > old_length do resize(&v.items, new_length)
	copy(v.items[start + len(inserted):], v.items[start + delete_count:old_length])
	if new_length < old_length do resize(&v.items, new_length)
	copy(v.items[start:], inserted)

	delta := len(elements) - delete_count
	// Content that replaces every row while anchored at the bottom has no rows to keep in place: render it at its
	// bottom position directly, instead of rendering rows at the stale position only to discard them when re-anchoring.
	render_top := v.last_render_top
	if v.support_dynamic_heights && v.scroll_anchor_at_bottom && replaces_all do render_top = get_bottom_scroll_top(v, v.last_render_height)
	render_top_changed := render_top != v.last_render_top
	render_range := get_render_range(v, render_top, v.last_render_height)
	rendered_rest_range := list_span_shift(previous_rendered_rest_range, delta)
	update_range := list_span_intersect(render_range, rendered_rest_range)

	if render_top_changed {
		dom.style_set_px(v.rows_container, .Top, -render_top)
		v.last_render_top = render_top
	}
	for i in update_range.start ..< update_range.end do if v.items[i].row != nil do update_item_in_dom(v, v.items[i], i)
	update_selection_edges_in_dom(v)

	for r in list_span_complement(rendered_rest_range, render_range) do for i in r.start ..< r.end do remove_item_from_dom(v, i)

	insert_ranges := [3]List_Span {
		list_span_shift(previous_unrendered_rest_ranges[1], delta),
		list_span_shift(previous_unrendered_rest_ranges[0], delta),
		{start, start + len(elements)},
	}
	inserted_items := make([dynamic]^List_Item, context.temp_allocator)
	insert: for insert_range in insert_ranges {
		r := list_span_intersect(render_range, insert_range)
		for i := r.end - 1; i >= r.start; i -= 1 {
			// A retained selection edge can enter the render range with its row already in place.
			if is_selection_edge(v, i) do continue
			item := v.items[i]
			row: ^List_Row
			for candidate, j in reusable do if candidate.renderer == item.renderer {
				row = candidate
				ordered_remove(&reusable, j)
				break
			}
			insert_item_in_dom(v, i, row)
			// Rendering recycled this row, invalidating the remaining insertion ranges.
			if item.row == nil do break insert
			append(&inserted_items, item)
		}
	}
	#reverse for row in reusable do list_row_cache_release(&v.cache, row)

	if v.horizontal_scrolling && len(inserted_items) > 0 {
		measure_item_widths(v, inserted_items[:])
		eventually_update_scroll_width(v)
	}
	eventually_update_scroll_dimensions(v)
	if v.support_dynamic_heights do rerender(v, render_top if render_top_changed else list_view_get_scroll_top(v), list_view_render_height(v))
}

// ---- scroll dimensions ----

@(private = "file")
eventually_update_scroll_dimensions :: proc(v: ^List_View) {
	v.content_height_with_rows = v.range_map.size
	dom.style_set_px(v.rows_container, .Height, v.content_height_with_rows)
	if v.update_dimensions.dispose != nil do return
	v.update_dimensions = schedule_at_next_animation_frame(v.dom_node.doc, v, proc(data: rawptr) {
		self := cast(^List_View)data
		scrollable_element_set_scroll_dimensions(self.scrollable_element, {scroll_height = list_view_scroll_height(self)})
		update_scroll_width(self)
		self.update_dimensions = {}
	})
}

@(private = "file")
eventually_update_scroll_width :: proc(v: ^List_View) {
	if !v.horizontal_scrolling {
		base.timeout_timer_cancel(&v.update_width_timer)
		return
	}
	base.timeout_timer_cancel_and_set(&v.update_width_timer, v, proc(data: rawptr) {update_scroll_width(cast(^List_View)data)}, 50)
}

@(private = "file")
update_scroll_width :: proc(v: ^List_View) {
	if !v.horizontal_scrolling do return
	width := 0.0
	for item in v.items do width = max(width, item.width.? or_else 0)
	v.scroll_width = width
	scrollable_element_set_scroll_dimensions(v.scrollable_element, {scroll_width = 0 if width == 0 else width + 10})
	fire_content_width(v, width)
}

list_view_update_width :: proc(v: ^List_View, index: int) {
	scroll_width, known := v.scroll_width.?
	if !v.horizontal_scrolling || !known do return
	measure_item_widths(v, v.items[index:][:1])
	if width, ok := v.items[index].width.?; ok && width > scroll_width {
		v.scroll_width = width
		scrollable_element_set_scroll_dimensions(v.scrollable_element, {scroll_width = width + 10})
		fire_content_width(v, width)
	}
}

// Measures the dynamic heights again.
list_view_rerender :: proc(v: ^List_View) {
	if !v.support_dynamic_heights do return
	for item in v.items do item.last_dynamic_height_width = nil
	rerender(v, v.last_render_top, v.last_render_height)
}

// Keeps the viewport at the bottom while row heights are updated or measured inside `fn`.
list_view_with_scroll_anchor_at_bottom :: proc(v: ^List_View, data: rawptr, fn: proc(data: rawptr)) {
	previous := v.scroll_anchor_at_bottom
	v.scroll_anchor_at_bottom = true
	fn(data)
	v.scroll_anchor_at_bottom = previous
}

// The scroll position that aligns the bottom of the content, including bottom padding, with the bottom of the viewport.
@(private = "file")
get_bottom_scroll_top :: proc(v: ^List_View, render_height: f64) -> f64 {
	return max(0, v.range_map.size + v.padding_bottom + (10 if v.horizontal_scrolling else 0) - render_height)
}

list_view_length :: proc(v: ^List_View) -> int {return len(v.items)}
list_view_content_height :: proc(v: ^List_View) -> f64 {return v.range_map.size}
list_view_content_width :: proc(v: ^List_View) -> f64 {return v.scroll_width.? or_else 0}
list_view_render_height :: proc(v: ^List_View) -> f64 {return scrollable_element_get_scroll_dimensions(v.scrollable_element).height}
list_view_scroll_height :: proc(v: ^List_View) -> f64 {
	return v.content_height_with_rows + (10 if v.horizontal_scrolling else 0) + v.padding_bottom
}

list_view_first_visible_index :: proc(v: ^List_View) -> int {return last_render_range(v).start}
list_view_first_mostly_visible_index :: proc(v: ^List_View) -> int {
	first := list_view_first_visible_index(v)
	top, next_top := list_view_element_top(v, first), list_view_element_top(v, first + 1)
	if next_top != -1 && (next_top - top) / 2 + top < list_view_get_scroll_top(v) do return first + 1
	return first
}
list_view_last_visible_index :: proc(v: ^List_View) -> int {return last_render_range(v).end - 1}

list_view_element :: proc(v: ^List_View, index: int) -> rawptr {return v.items[index].element}
list_view_index_of :: proc(v: ^List_View, element: rawptr) -> int {
	for item, i in v.items do if item.element == element do return i
	return -1
}
// nil when the row is not rendered.
list_view_dom_element :: proc(v: ^List_View, index: int) -> ^dom.Element {
	row := v.items[index].row
	return row.dom_node if row != nil else nil
}
list_view_element_height :: proc(v: ^List_View, index: int) -> f64 {return v.items[index].size}
list_view_element_top :: proc(v: ^List_View, index: int) -> f64 {return list_range_map_position_at(&v.range_map, index)}
list_view_index_at :: proc(v: ^List_View, position: f64) -> int {return list_range_map_index_at(&v.range_map, position)}
list_view_index_after :: proc(v: ^List_View, position: f64) -> int {return list_range_map_index_after(&v.range_map, position)}

// In the temp allocator. Only the row of list_view_set_dom_id_index carries its id: ids are interned forever, so giving one to
// every row would leak while scrolling.
list_view_get_element_dom_id :: proc(v: ^List_View, index: int) -> string {return fmt.tprintf("%s_%d", v.dom_id, index)}

list_view_set_dom_id_index :: proc(v: ^List_View, index: int) {
	if v.dom_id_index != index && v.dom_id_index >= 0 && v.dom_id_index < len(v.items) {
		if row := v.items[v.dom_id_index].row; row != nil do set_dom_id(v, row, -1)
	}
	v.dom_id_index = index
	if index >= 0 && index < len(v.items) && v.items[index].row != nil do set_dom_id(v, v.items[index].row, index)
}

@(private = "file")
set_dom_id :: proc(v: ^List_View, row: ^List_Row, index: int) {
	if index < 0 && !row.has_dom_id do return
	row.has_dom_id = index >= 0
	dom.set_id(row.dom_node, list_view_get_element_dom_id(v, index) if index >= 0 else "")
}

// `height` nil: the height of the DOM node. `width` nil: unchanged.
list_view_layout :: proc(v: ^List_View, height: Maybe(f64) = nil, width: Maybe(f64) = nil) {
	dimensions := base.New_Scroll_Dimensions{height = height.? or_else get_content_height(v.dom_node)}
	if v.update_dimensions.dispose != nil {
		base.dispose(&v.update_dimensions)
		dimensions.scroll_height = list_view_scroll_height(v)
	}
	scrollable_element_set_scroll_dimensions(v.scrollable_element, dimensions)
	if w, ok := width.?; ok {
		v.render_width = w
		if v.support_dynamic_heights do rerender(v, list_view_get_scroll_top(v), list_view_render_height(v))
	}
	if v.horizontal_scrolling {
		scrollable_element_set_scroll_dimensions(v.scrollable_element, {width = width.? or_else get_content_width(v.dom_node)})
		left := list_view_get_scroll_left(v)
		set_right_offset(v, scrollable_element_get_scroll_dimensions(v.scrollable_element).scroll_width, left)
	}
}

@(private = "file")
set_right_offset :: proc(v: ^List_View, scroll_width, left: f64) {
	offset := max(max(0, scroll_width - left - v.render_width) - 12, 0)
	dom.style_set_property(v.dom_node, "--list-scroll-right-offset", fmt.tprintf("%vpx", offset))
}

// ---- render ----

@(private = "file")
render :: proc(
	v: ^List_View,
	previous_render_range: List_Span,
	render_top, render_height: f64,
	render_left, scroll_width: Maybe(f64),
	update_items_in_dom := false,
	from_scroll := false,
) {
	enter(v)
	defer leave(v)
	render_range := get_render_range(v, render_top, render_height)
	to_insert := list_span_complement(render_range, previous_render_range)
	to_remove := list_span_complement(previous_render_range, render_range)

	if update_items_in_dom {
		r := list_span_intersect(previous_render_range, render_range)
		for i in r.start ..< r.end do if v.items[i].row != nil do update_item_in_dom(v, v.items[i], i)
		update_selection_edges_in_dom(v)
	}

	inserted_items := make([dynamic]^List_Item, context.temp_allocator) // only for horizontal scrolling
	insert_rows :: proc(v: ^List_View, to_insert: [2]List_Span, inserted_items: ^[dynamic]^List_Item) {
		#reverse for r in to_insert {
			for i := min(r.end, len(v.items)) - 1; i >= r.start; i -= 1 {
				// Dynamic height changes can move an already-rendered row outside previous_render_range.
				if i >= len(v.items) do continue // rendering removed elements
				if v.items[i].row != nil {
					update_item_in_dom(v, v.items[i], i)
					continue
				}
				item := v.items[i]
				insert_item_in_dom(v, i)
				if v.horizontal_scrolling do append(inserted_items, item)
			}
		}
	}
	// Measuring new rows can reveal a row that the estimated scroll position would otherwise recycle.
	insert_before_remove := false
	if v.support_dynamic_heights {
		for r in to_insert do for i in r.start ..< r.end do if should_probe_dynamic_height(v, v.items[i]) do insert_before_remove = true
	}

	list_row_cache_begin(&v.cache)
	if insert_before_remove do insert_rows(v, to_insert, &inserted_items)
	for r in to_remove do for i in r.start ..< min(r.end, len(v.items)) do remove_item_from_dom(v, i, from_scroll)
	if !insert_before_remove do insert_rows(v, to_insert, &inserted_items)
	list_row_cache_end(&v.cache)

	if v.horizontal_scrolling && len(inserted_items) > 0 {
		measure_item_widths(v, inserted_items[:])
		eventually_update_scroll_width(v)
	}
	if left, ok := render_left.?; ok do dom.style_set_px(v.rows_container, .Left, -left)
	dom.style_set_px(v.rows_container, .Top, -render_top)
	if width, ok := scroll_width.?; ok && v.horizontal_scrolling {
		left := render_left.? or_else 0
		dom.style_set_px(v.rows_container, .Width, max(width, v.render_width))
		set_right_offset(v, width, left)
		dom.style_set_property(v.dom_node, "--list-scroll-left-offset", fmt.tprintf("%vpx", left))
	}
	v.last_render_top, v.last_render_height = render_top, render_height
}

@(private = "file")
checked_text := [Check_Box_Accessible_State]string {
	.Unchecked = "false",
	.Checked   = "true",
	.Mixed     = "mixed",
}

@(private = "file")
insert_item_in_dom :: proc(v: ^List_View, index: int, row: ^List_Row = nil, already_rendered := false) {
	item := v.items[index]
	if item.row == nil {
		if row != nil {
			item.row = row
			item.stale = true
		} else {
			allocated, is_stale := list_row_cache_alloc(&v.cache, v.dom_node.doc, item.renderer)
			item.row = allocated
			item.stale |= is_stale
		}
	}
	node := item.row.dom_node
	a := &v.accessibility
	role := a.get_role(a.data, item.element) if a.get_role != nil else ""
	dom.set_attribute_atom(node, atoms.role, role if role != "" else "listitem")

	base.dispose(&item.checked_disposable)
	checked := a.is_checked(a.data, item.element) if a.is_checked != nil else nil
	switch c in checked {
	case Check_Box_Accessible_State:
		dom.set_attribute_atom(node, atoms.aria_checked, checked_text[c])
	case ^base.Value_With_Change_Event(Check_Box_Accessible_State):
		dom.set_attribute_atom(node, atoms.aria_checked, checked_text[c.value])
		item.checked = c
		item.checked_disposable = base.subscribe(&c.on_did_change, item, proc(data: rawptr, _: struct{}) {
			self := cast(^List_Item)data
			if self.row != nil do dom.set_attribute_atom(self.row.dom_node, atoms.aria_checked, checked_text[self.checked.value])
		})
	case:
		if a.is_checked != nil do dom.remove_attribute(node, "aria-checked")
	}

	if item.stale || node.parent == nil {
		reference := get_next_rendered_node(v, index)
		if node.parent != v.rows_container || dom.next_element(node) != reference do dom.insert_before(v.rows_container, node, reference)
		item.stale = false
	}
	update_item_in_dom(v, item, index)

	if !already_rendered {
		r := v.renderers[item.renderer]
		r.render_element(r.data, item.element, index, item.row.template_data, {height = item.size})
	}
	// Rendering can synchronously recycle the row, for example when the viewport collapses.
	if item.row == nil do return

	draggable: i8 = 0
	if dnd, ok := v.dnd.?; ok {
		_, can_drag := dnd.get_drag_uri(dnd.data, item.element)
		draggable = 1 if can_drag else 0
	}
	if item.row.draggable != draggable {
		item.row.draggable = draggable
		dom.set_attribute_atom(node, atoms.draggable, "true" if draggable == 1 else "false")
	}
}

// Looks past unrendered rows to a retained selection edge, because the selection follows the order of the DOM.
@(private = "file")
get_next_rendered_node :: proc(v: ^List_View, index: int) -> ^dom.Element {
	if index + 1 < len(v.items) && v.items[index + 1].row != nil do return v.items[index + 1].row.dom_node
	if bounds, ok := v.selection_bounds.?; ok {
		for edge in ([2]int{bounds.start, bounds.end}) do if edge > index {
			return v.items[edge].row.dom_node if v.items[edge].row != nil else nil
		}
	}
	return nil
}

@(private = "file")
measure_item_widths :: proc(v: ^List_View, items: []^List_Item) {
	for item in items do if item.row != nil do dom.style_set(item.row.dom_node, .Width, "fit-content")
	for item in items do if item.row != nil {
		padding := dom.used_padding(item.row.dom_node)
		item.width = get_content_width(item.row.dom_node) + padding[1] + padding[3]
	}
	for item in items do if item.row != nil do dom.style_remove(item.row.dom_node, .Width)
}

@(private = "file")
update_item_in_dom :: proc(v: ^List_View, item: ^List_Item, index: int) {
	row := item.row
	node := row.dom_node
	dom.style_set_px(node, .Top, list_view_element_top(v, index))
	if v.set_row_height do dom.style_set_px(node, .Height, item.size)
	if v.set_row_line_height do dom.style_set_px(node, .Line_Height, item.size)

	if row.index != index {
		row.index = index
		set_int(node, atoms.data_index, index)
		dom.set_attribute_atom(node, atoms.data_parity, "even" if index % 2 == 0 else "odd")
	}
	is_last: i8 = 1 if index == len(v.items) - 1 else 0
	if row.is_last != is_last {
		row.is_last = is_last
		dom.set_attribute_atom(node, atoms.data_last_element, "true" if is_last == 1 else "false")
	}
	a := &v.accessibility
	set_size := a.get_set_size(a.data, item.element, index, len(v.items)) if a.get_set_size != nil else len(v.items)
	if row.set_size != set_size {
		row.set_size = set_size
		set_int(node, atoms.aria_setsize, set_size)
	}
	pos_in_set := a.get_pos_in_set(a.data, item.element, index) if a.get_pos_in_set != nil else index + 1
	if row.pos_in_set != pos_in_set {
		row.pos_in_set = pos_in_set
		set_int(node, atoms.aria_posinset, pos_in_set)
	}
	set_dom_id(v, row, index if index == v.dom_id_index else -1)
	dom.toggle_class(node, "drop-target", item.drop_target)
}

@(private = "file")
remove_item_from_dom :: proc(v: ^List_View, index: int, from_scroll := false) {
	// The selection is anchored to these rows and would be lost with them.
	if is_selection_edge(v, index) do return
	item := v.items[index]
	base.dispose(&item.checked_disposable)
	if row := item.row; row != nil {
		r := v.renderers[item.renderer]
		if r.dispose_element != nil do r.dispose_element(r.data, item.element, index, row.template_data, {item.size, from_scroll})
		item.row = nil
		list_row_cache_release(&v.cache, row)
	}
	if v.horizontal_scrolling do eventually_update_scroll_width(v)
}

list_view_get_scroll_top :: proc(v: ^List_View) -> f64 {return scrollable_element_get_scroll_position(v.scrollable_element).scroll_top}
list_view_get_scroll_left :: proc(v: ^List_View) -> f64 {return scrollable_element_get_scroll_position(v.scrollable_element).scroll_left}

list_view_set_scroll_top :: proc(v: ^List_View, scroll_top: f64, reuse_animation := false) {
	flush_scroll_height(v)
	scrollable_element_set_scroll_position(v.scrollable_element, {scroll_top = scroll_top}, reuse_animation)
}

@(private = "file")
flush_scroll_height :: proc(v: ^List_View) {
	if v.update_dimensions.dispose == nil do return
	base.dispose(&v.update_dimensions)
	scrollable_element_set_scroll_dimensions(v.scrollable_element, {scroll_height = list_view_scroll_height(v)})
}

list_view_set_scroll_left :: proc(v: ^List_View, scroll_left: f64) {
	if v.update_dimensions.dispose != nil {
		base.dispose(&v.update_dimensions)
		scrollable_element_set_scroll_dimensions(v.scrollable_element, {scroll_width = v.scroll_width})
	}
	scrollable_element_set_scroll_position(v.scrollable_element, {scroll_left = scroll_left})
}

@(private = "file")
on_scroll :: proc(data: rawptr, e: base.Scroll_Event) {
	v := cast(^List_View)data
	// An anchored list with dynamic heights re-anchors to its bottom right after rendering (see `rerender`), and applying a
	// deferred scroll height reports the stale scroll position: render the bottom directly instead of rows it would discard.
	render_top := get_bottom_scroll_top(v, e.height) if v.support_dynamic_heights && v.scroll_anchor_at_bottom else e.scroll_top
	render(v, last_render_range(v), render_top, e.height, e.scroll_left, e.scroll_width, false, true)
	if v.support_dynamic_heights do rerender(v, render_top, e.height, e.in_smooth_scrolling)
}

// ---- mouse events ----

@(private = "file")
index_from_event_target :: proc(v: ^List_View, target: ^dom.Node) -> int {
	root := v.scrollable_element.dom_node
	if target == nil || !dom.contains(root, target) do return -1
	for n := target; n != nil && n != v.rows_container && n != root; n = n.parent {
		if n.kind != .Element do continue
		if text, ok := dom.get_attribute_atom(n, atoms.data_index); ok && text != "" {
			if index, is_int := strconv.parse_int(text, 10); is_int && index >= 0 && index < len(v.items) do return index
		}
	}
	return -1
}

@(private = "file")
on_mouse_event :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^List_View)data
	emitter: ^base.Emitter(List_Mouse_Event)
	#partial switch e.type {
	case .Click: emitter = &v.on_mouse_click
	case .Dblclick: emitter = &v.on_mouse_dbl_click
	case .Auxclick: if e.button == 1 do emitter = &v.on_mouse_middle_click
	case .Mouse_Up: emitter = &v.on_mouse_up
	case .Mouse_Down: emitter = &v.on_mouse_down
	case .Mouse_Over: emitter = &v.on_mouse_over
	case .Mouse_Move: emitter = &v.on_mouse_move
	case .Mouse_Out: emitter = &v.on_mouse_out
	case .Contextmenu: emitter = &v.on_context_menu
	}
	if emitter == nil || !base.emitter_has_listeners(emitter) do return
	index := index_from_event_target(v, e.target)
	base.fire(emitter, List_Mouse_Event{e, v.items[index].element if index >= 0 else nil, index})
}

// ---- drag and drop ----

@(private = "file")
static_drag_clear :: proc() {
	delete(static_drag.elements, ui_heap())
	static_drag = {}
}

// Dragstart is handled once on the container of the rows, not on every row.
@(private = "file")
on_drag_event :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^List_View)data
	index := index_from_event_target(v, e.target)
	element := v.items[index].element if index >= 0 else nil
	#partial switch e.type {
	case .Drag_Start: on_drag_start(v, index, element, e)
	case .Drag_Over: on_drag_over(v, index, element, e)
	case .Drag_Leave: on_drag_leave(v, index, element, e)
	case .Drop: on_drop(v, index, element, e)
	case .Drag_End:
		v.can_drop = false
		end_drag(v)
		static_drag_clear()
		if dnd, ok := v.dnd.?; ok && dnd.on_drag_end != nil do dnd.on_drag_end(dnd.data, e)
	}
}

@(private = "file")
end_drag :: proc(v: ^List_View) {
	teardown_scroll_top_animation(v)
	clear_drag_over_feedback(v)
	dom.remove_class(v.dom_node, "dragging")
	v.has_drag_data = false
}

@(private = "file")
on_drag_start :: proc(v: ^List_View, index: int, element: rawptr, e: ^dom.Event) {
	dnd, ok := v.dnd.?
	if !ok || index < 0 || e.transfer == nil do return
	uri, can_drag := dnd.get_drag_uri(dnd.data, element)
	if !can_drag do return
	one := [1]rawptr{element}
	elements := one[:]
	if v.get_drag_elements != nil do elements = v.get_drag_elements(v.get_drag_elements_data, element)

	e.transfer.effect_allowed = {.Copy, .Move}
	dom.transfer_set_data(e.transfer, DATA_TRANSFERS_TEXT, uri)
	label, has_label := "", false
	if dnd.get_drag_label != nil do label, has_label = dnd.get_drag_label(dnd.data, elements, e)
	apply_drag_image(e, label if has_label else fmt.tprint(len(elements)))

	dom.add_class(v.dom_node, "dragging")
	copied := slice.clone(elements, ui_heap())
	static_drag_clear()
	static_drag = {source = v, elements = copied, own = {elements = copied}, external = {elements = copied}}
	v.has_drag_data = true
	if dnd.on_drag_start != nil {
		drag := current_drag_data(v, e)
		dnd.on_drag_start(dnd.data, &drag, e)
	}
}

@(private = "file")
current_drag_data :: proc(v: ^List_View, e: ^dom.Event) -> Drag_And_Drop_Data {
	get_data :: proc(data: rawptr) -> rawptr {return data}
	if static_drag.source == v do return {kind = .Elements, data = &static_drag.own, get_data = get_data}
	if static_drag.source != nil do return {kind = .External_Elements, data = &static_drag.external, get_data = get_data}
	native := new(Native_Drag_And_Drop_Data, context.temp_allocator)
	types := make([]string, len(e.transfer.items), context.temp_allocator)
	for item, i in e.transfer.items do types[i] = item.format
	native^ = {types, dom.transfer_files(e.transfer)}
	return {kind = .Native, data = native, get_data = get_data}
}

@(private = "file")
get_target_sector :: proc(v: ^List_View, index: int, e: ^dom.Event) -> List_View_Target_Sector {
	if index < 0 do return .None
	_, y := dom.event_offset(e)
	return List_View_Target_Sector(clamp(int(math.floor(y / v.items[index].size / 0.25)), 0, 3))
}

@(private = "file")
on_drag_over :: proc(v: ^List_View, index: int, element: rawptr, e: ^dom.Event) {
	dom.prevent_default(e) // needed so that the drop event fires
	base.timeout_timer_cancel(&v.drag_leave_timer)
	setup_scroll_top_animation(v, e)
	if e.transfer == nil do return
	v.has_drag_data = true

	reaction: List_Drag_Over_Reaction
	if dnd, ok := v.dnd.?; ok {
		drag := current_drag_data(v, e)
		reaction = dnd.on_drag_over(dnd.data, &drag, element, index, get_target_sector(v, index, e), e)
	}
	v.can_drop = reaction.accept
	if !v.can_drop {
		remove_drag_feedback(v)
		return
	}
	e.transfer.drop_effect = .Copy if reaction.effect == .Copy else .Move

	// sanitize feedback list
	feedback := make([dynamic]int, context.temp_allocator)
	one := [1]int{index}
	for i in reaction.feedback if reaction.feedback != nil else one[:] {
		if i >= -1 && i < len(v.items) && !slice.contains(feedback[:], i) do append(&feedback, i)
	}
	slice.sort(feedback[:])
	if len(feedback) > 0 && feedback[0] == -1 do resize(&feedback, 1)

	if v.has_drag_feedback && slice.equal(v.drag_feedback[:], feedback[:]) && v.drag_feedback_position == reaction.position do return
	remove_drag_feedback(v)
	v.has_drag_feedback = true
	v.drag_feedback_position = reaction.position
	append(&v.drag_feedback, ..feedback[:])

	position := reaction.position
	v.drag_feedback_entire_list = len(feedback) > 0 && feedback[0] == -1
	if !v.drag_feedback_entire_list {
		assert(len(feedback) <= 1 || position == .Over, "Can't use multiple feedbacks with position different than 'over'")
		// Make sure there is no flicker when moving between two items
		// Always use the before feedback if possible
		if position == .After && len(feedback) == 1 && feedback[0] < len(v.items) - 1 {
			feedback[0] += 1
			position = .Before
		}
	}
	switch position {
	case .Over: v.drag_feedback_class = "drop-target"
	case .Before: v.drag_feedback_class = "drop-target-before"
	case .After: v.drag_feedback_class = "drop-target-after"
	}
	if v.drag_feedback_entire_list {
		dom.add_class(v.dom_node, v.drag_feedback_class)
		dom.add_class(v.rows_container, v.drag_feedback_class)
		return
	}
	for i in feedback {
		item := v.items[i]
		item.drop_target = true
		append(&v.drag_feedback_rows, item)
		if item.row != nil do dom.add_class(item.row.dom_node, v.drag_feedback_class)
	}
}

@(private = "file")
remove_drag_feedback :: proc(v: ^List_View) {
	if !v.has_drag_feedback do return
	v.has_drag_feedback = false
	if v.drag_feedback_entire_list {
		dom.remove_class(v.dom_node, v.drag_feedback_class)
		dom.remove_class(v.rows_container, v.drag_feedback_class)
	}
	for item in v.drag_feedback_rows {
		item.drop_target = false
		if item.row != nil do dom.remove_class(item.row.dom_node, v.drag_feedback_class)
	}
	clear(&v.drag_feedback)
	clear(&v.drag_feedback_rows)
}

// Deleted items are freed, so the feedback must not refer to them.
@(private = "file")
drag_feedback_splice :: proc(v: ^List_View, start, delete_count: int) {
	for item in v.items[start:][:delete_count] do if item.drop_target {
		remove_drag_feedback(v)
		return
	}
}

@(private = "file")
on_drag_leave :: proc(v: ^List_View, index: int, element: rawptr, e: ^dom.Event) {
	base.timeout_timer_cancel_and_set(&v.drag_leave_timer, v, proc(data: rawptr) {clear_drag_over_feedback(cast(^List_View)data)}, 100)
	dnd, ok := v.dnd.?
	if !ok || !v.has_drag_data || dnd.on_drag_leave == nil || e.transfer == nil do return
	drag := current_drag_data(v, e)
	dnd.on_drag_leave(dnd.data, &drag, element, index, e)
}

@(private = "file")
on_drop :: proc(v: ^List_View, index: int, element: rawptr, e: ^dom.Event) {
	if !v.can_drop do return
	had_data := v.has_drag_data
	end_drag(v)
	if dnd, ok := v.dnd.?; ok && had_data && e.transfer != nil {
		dom.prevent_default(e)
		drag := current_drag_data(v, e)
		sector := get_target_sector(v, index, e)
		// Taken out of the global first: `drop` may start something new. Freed after the callback.
		dropped := static_drag
		static_drag = {}
		if drag.kind == .Elements do drag.data = &dropped.own
		if drag.kind == .External_Elements do drag.data = &dropped.external
		dnd.drop(dnd.data, &drag, element, index, sector, e)
		delete(dropped.elements, ui_heap())
		return
	}
	static_drag_clear()
}

@(private = "file")
clear_drag_over_feedback :: proc(v: ^List_View) {remove_drag_feedback(v)}

// Scrolls while the pointer drags near the top or bottom edge.
@(private = "file")
setup_scroll_top_animation :: proc(v: ^List_View, e: ^dom.Event) {
	if v.drag_over_animation.dispose == nil {
		_, v.drag_over_view_top = get_top_left_offset(v.dom_node)
		v.drag_over_animation = dom_animate(v.dom_node.doc, v, proc(data: rawptr) {
			self := cast(^List_View)data
			diff := self.drag_over_mouse_y - self.drag_over_view_top
			upper_limit := list_view_render_height(self) - 35
			if diff < 35 {
				list_view_set_scroll_top(self, list_view_get_scroll_top(self) + max(-14, math.floor(0.3 * (diff - 35))))
			} else if diff > upper_limit {
				list_view_set_scroll_top(self, list_view_get_scroll_top(self) + min(14, math.floor(0.3 * (diff - upper_limit))))
			}
		})
	}
	base.timeout_timer_cancel_and_set(&v.drag_over_stop_timer, v, proc(data: rawptr) {
		base.dispose(&(cast(^List_View)data).drag_over_animation)
	}, 1000)
	v.drag_over_mouse_y = e.client_y
}

@(private = "file")
teardown_scroll_top_animation :: proc(v: ^List_View) {
	base.timeout_timer_cancel(&v.drag_over_stop_timer)
	base.dispose(&v.drag_over_animation)
}

// ---- text selection ----

@(private = "file")
is_selection_edge :: proc(v: ^List_View, index: int) -> bool {
	bounds, ok := v.selection_bounds.?
	return ok && (index == bounds.start || index == bounds.end)
}

@(private = "file")
is_visible :: proc(v: ^List_View, index: int) -> bool {
	r := last_render_range(v)
	return index >= r.start && index < r.end
}

@(private = "file")
selection_movement_clear :: proc(v: ^List_View) {
	base.dispose(&v.selection_mouse_move)
	base.dispose(&v.selection_mouse_up)
}

@(private = "file")
selection_clear :: proc(v: ^List_View) {
	if v.selection_change.dispose == nil do return
	base.dispose(&v.selection_change)
	selection_movement_clear(v)
	set_selection_bounds(v, nil)
}

@(private = "file")
on_potential_selection_start :: proc(data: rawptr, e: ^dom.Event) {
	v := cast(^List_View)data
	// Non-primary buttons (e.g. right-click for a context menu) don't change the selection,
	// so keep rendering the selected rows so actions like Copy can still read them (#268456)
	if e.button != 0 do return
	doc := v.dom_node.doc
	selection_movement_clear(v)
	extends := e.shift_key && v.selection_bounds != nil && !dom.selection_is_collapsed(doc)
	if !extends do selection_clear(v)

	v.selection_mouse_move = dom.add_listener(doc.window, .Mouse_Move, v, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^List_View)data
		if !dom.selection_is_collapsed(self.dom_node.doc) do setup_scroll_top_animation(self, e)
	})
	v.selection_mouse_up = dom.add_listener(doc.window, .Mouse_Up, v, proc(data: rawptr, _: ^dom.Event) {
		self := cast(^List_View)data
		selection_movement_clear(self)
		teardown_scroll_top_animation(self)
		if dom.selection_is_collapsed(self.dom_node.doc) do selection_clear(self)
		else if base.IS_LINUX do render_selection_for_clipboard(self)
	})
	if extends do return

	v.selection_change = dom.add_listener(doc.root, .Selection_Change, v, proc(data: rawptr, _: ^dom.Event) {
		self := cast(^List_View)data
		d := self.dom_node.doc
		// if the selection changed _after_ mouseup, it's from clearing the list or similar, so teardown
		if dom.selection_is_collapsed(d) {
			if self.selection_mouse_up.dispose == nil do selection_clear(self)
			return
		}
		start, end := index_of_list_node(self, d.selection.anchor.node), index_of_list_node(self, d.selection.focus.node)
		if start < 0 || end < 0 do return
		set_selection_bounds(self, List_Span{min(start, end), max(start, end)})
	})
}

@(private = "file")
index_of_list_node :: proc(v: ^List_View, node: ^dom.Node) -> int {
	if node == nil || !dom.contains(v.dom_node, node) do return -1
	return index_from_event_target(v, node)
}

// Keeps only the edge rows of a selection rendered offscreen, so scrolling away from it stays virtualized.
@(private = "file")
set_selection_bounds :: proc(v: ^List_View, bounds: Maybe(List_Span)) {
	set_full_selection_rendered(v, false)
	previous, had := v.selection_bounds.?
	v.selection_bounds = bounds
	if !had do return
	for index in ([2]int{previous.start, previous.end}) {
		if !is_visible(v, index) && v.items[index].row != nil do remove_item_from_dom(v, index)
	}
}

// Keeps the selection on the same rows when the list changes around it.
@(private = "file")
splice_selection_bounds :: proc(v: ^List_View, start, delete_count, insert_count: int) {
	bounds, ok := v.selection_bounds.?
	if !ok do return
	set_full_selection_rendered(v, false)
	delete_end := start + delete_count
	for edge in ([2]int{bounds.start, bounds.end}) do if edge >= start && edge < delete_end {
		selection_clear(v)
		return
	}
	if bounds.start >= delete_end do bounds.start += insert_count - delete_count
	if bounds.end >= delete_end do bounds.end += insert_count - delete_count
	v.selection_bounds = bounds
}

// Edge rows sit outside the render range, so its updates would otherwise leave them at stale positions.
@(private = "file")
update_selection_edges_in_dom :: proc(v: ^List_View) {
	bounds, ok := v.selection_bounds.?
	if !ok do return
	for index in ([2]int{bounds.start, bounds.end}) do if v.items[index].row != nil do update_item_in_dom(v, v.items[index], index)
}

// Toggles only the rows inside the selection, so an unselected gap to the viewport stays virtualized.
@(private = "file")
set_full_selection_rendered :: proc(v: ^List_View, rendered: bool) {
	bounds, ok := v.selection_bounds.?
	if !ok || rendered == v.is_full_selection_rendered do return
	enter(v)
	defer leave(v)
	v.is_full_selection_rendered = rendered
	// Walk backwards because each row is inserted before the one after it.
	for index := bounds.end - 1; index > bounds.start; index -= 1 {
		if is_visible(v, index) do continue
		if !rendered do remove_item_from_dom(v, index)
		else if v.items[index].row == nil do insert_item_in_dom(v, index)
	}
}

@(private = "file")
render_selection_for_clipboard :: proc(v: ^List_View) {
	base.timeout_timer_cancel_and_set(&v.full_selection_timer, v, proc(data: rawptr) {
		set_full_selection_rendered(cast(^List_View)data, false)
	}, 0)
	set_full_selection_rendered(v, true)
}

// Reads the selection with every row rendered, since rows that are not in the DOM have no text.
list_view_get_user_selection_text :: proc(v: ^List_View, allocator := context.allocator) -> string16 {
	set_full_selection_rendered(v, true)
	defer set_full_selection_rendered(v, false)
	return dom.selection_text(v.dom_node.doc, allocator)
}

// ---- dynamic heights ----

@(private = "file")
Measurement :: struct {
	item:          ^List_Item,
	index:         int,
	previous_size: f64,
	row:           ^List_Row,
}

@(private = "file")
find_measurement :: proc(measurements: []Measurement, index: int) -> int {
	for m, i in measurements do if m.index == index do return i
	return -1
}

@(private = "file")
dispose_measurements :: proc(v: ^List_View, measurements: ^[dynamic]Measurement) {
	for len(measurements) > 0 {
		m := measurements[0]
		ordered_remove(measurements, 0)
		r := v.renderers[m.row.renderer]
		if r.dispose_element != nil do r.dispose_element(r.data, m.item.element, m.index, m.row.template_data, {height = m.item.size})
		list_row_cache_release(&v.cache, m.row)
	}
}

// Given a stable rendered state, checks every rendered element whether it needs to be probed for dynamic height. Adjusts scroll height
// and top if necessary.
@(private = "file")
rerender :: proc(v: ^List_View, render_top, render_height: f64, in_smooth_scrolling := false) {
	enter(v)
	defer leave(v)
	top := render_top
	previous_render_range := get_render_range(v, top, render_height)
	retained := make([dynamic]Measurement, context.temp_allocator) // measured rows that are not in the model yet
	defer dispose_measurements(v, &retained)
	anchor_at_bottom := v.scroll_anchor_at_bottom

	// Let's remember the second element's position, this helps in scrolling up
	// and preserving a linear upwards scroll movement
	Anchor :: struct {
		index:     int, // -1 = none
		top_delta: f64,
	}
	find_anchor :: proc(v: ^List_View, r: List_Span, top: f64) -> Anchor {
		if top == list_view_element_top(v, r.start) do return {r.start, 0}
		if r.end - r.start > 1 do return {r.start + 1, list_view_element_top(v, r.start + 1) - top}
		return {-1, 0}
	}
	anchor := find_anchor(v, previous_render_range, top)
	height_diff := 0.0

	for {
		render_range := get_render_range(v, top, render_height)
		did_change := false
		probed := slice.clone(v.items[render_range.start:render_range.end], context.temp_allocator)
		diffs := probe_dynamic_heights(v, render_range, &retained)
		model_did_change := len(v.items) < render_range.end
		if !model_did_change do for item, i in probed do if item != v.items[render_range.start + i] do model_did_change = true
		if model_did_change {
			for item, i in probed {
				if diffs[i] == 0 do continue
				current, found := slice.linear_search(v.items[:], item)
				if !found do continue
				list_range_map_set_size(&v.range_map, current, item.size)
				height_diff += diffs[i]
			}
			dispose_measurements(v, &retained)
			previous_render_range = get_render_range(v, top, render_height)
			anchor = find_anchor(v, previous_render_range, top)
			continue
		}

		for i in render_range.start ..< render_range.end {
			diff := diffs[i - render_range.start]
			if diff == 0 do continue
			list_range_map_set_size(&v.range_map, i, v.items[i].size)
			height_diff += diff
			did_change = true
		}
		if anchor_at_bottom {
			bottom := get_bottom_scroll_top(v, render_height)
			did_change |= bottom != top
			top = bottom
		}
		if did_change do continue

		if height_diff != 0 do eventually_update_scroll_dimensions(v)
		for r in list_span_complement(previous_render_range, render_range) {
			for i in r.start ..< min(r.end, len(v.items)) do if v.items[i].row != nil do remove_item_from_dom(v, i)
		}

		inserted_items := make([dynamic]^List_Item, context.temp_allocator)
		for i := render_range.end - 1; i >= render_range.start; i -= 1 {
			if i >= len(v.items) do continue
			item := v.items[i]
			if item.row != nil do continue
			m := find_measurement(retained[:], i)
			if m >= 0 && retained[m].item == item {
				row := retained[m].row
				ordered_remove(&retained, m)
				insert_item_in_dom(v, i, row, true)
			} else {
				insert_item_in_dom(v, i)
			}
			append(&inserted_items, item)
		}
		dispose_measurements(v, &retained)

		if v.horizontal_scrolling && len(inserted_items) > 0 {
			measure_item_widths(v, inserted_items[:])
			eventually_update_scroll_width(v)
		}
		for i in render_range.start ..< min(render_range.end, len(v.items)) do if v.items[i].row != nil do update_item_in_dom(v, v.items[i], i)
		update_selection_edges_in_dom(v)

		if anchor_at_bottom {
			// Position the rows rendered above at the bottom. Setting the scroll position emits no scroll event to do so when
			// it already is the bottom, e.g. when a replacement measures to the previous content height.
			if top != v.last_render_top {
				dom.style_set_px(v.rows_container, .Top, -top)
				v.last_render_top = top
			}
			list_view_set_scroll_top(v, top, in_smooth_scrolling)
		} else if anchor.index >= 0 {
			// To compute a destination scroll top, we need to take into account the current smooth scrolling
			// animation, and then reuse it with a new target (to avoid prolonging the scroll)
			// See https://github.com/microsoft/vscode/issues/104144, 104284 and 107704
			delta := base.scrollable_get_future_scroll_position(&v.scrollable).scroll_top - top
			list_view_set_scroll_top(v, list_view_element_top(v, anchor.index) - anchor.top_delta + delta, in_smooth_scrolling)
		}
		fire_content_height(v)
		return
	}
}

@(private = "file")
warn_empty :: proc(v: ^List_View, node: ^dom.Element) {
	if !dom.is_connected(node) {
		log.warn("Measuring item node that is not in DOM! Add List_View to the DOM before measuring row height!")
	} else {
		log.warn("Measured item node at 0px- ensure that List_View is not display:none before measuring row height!")
	}
}

@(private = "file")
measured :: proc(v: ^List_View, item: ^List_Item) {
	item.last_dynamic_height_width = v.render_width
	d := &v.virtual_delegate
	if item.size > 0 && d.set_dynamic_height != nil do d.set_dynamic_height(d.data, item.element, item.size)
}

@(private = "file")
probe_from_delegate :: proc(v: ^List_View, item: ^List_Item) -> (diff: f64, ok: bool) {
	d := &v.virtual_delegate
	if d.get_dynamic_height == nil do return
	new_size := d.get_dynamic_height(d.data, item.element).? or_return
	diff = new_size - item.size
	item.size = new_size
	measured(v, item)
	return diff, true
}

@(private = "file")
can_measure_rows :: proc(v: ^List_View) -> bool {return dom.is_connected(v.dom_node) && dom.has_box(v.dom_node)}

@(private = "file")
should_probe_dynamic_height :: proc(v: ^List_View, item: ^List_Item) -> bool {
	if !item.has_dynamic_height || item.last_dynamic_height_width == v.render_width do return false
	d := &v.virtual_delegate
	return d.has_dynamic_height == nil || d.has_dynamic_height(d.data, item.element)
}

// Puts a row for `item` at the end of the list, to measure it. The caller releases it.
@(private = "file")
render_for_measurement :: proc(v: ^List_View, item: ^List_Item, index: int, row: ^List_Row) {
	dom.style_remove(row.dom_node, .Height)
	set_int(row.dom_node, atoms.data_index, index)
	row.index = -1 // the other attributes are of an old index
	dom.append_child(v.rows_container, row.dom_node)
	r := v.renderers[item.renderer]
	r.render_element(r.data, item.element, index, row.template_data, {height = item.size})
}

@(private = "file")
probe_dynamic_height :: proc(v: ^List_View, index: int) -> f64 {
	item := v.items[index]
	if diff, ok := probe_from_delegate(v, item); ok do return diff
	if !should_probe_dynamic_height(v, item) || !can_measure_rows(v) do return 0
	size := item.size
	if item.row != nil {
		dom.style_remove(item.row.dom_node, .Height)
		item.size = dom.offset_height(item.row.dom_node)
		if item.size == 0 do warn_empty(v, item.row.dom_node)
		measured(v, item)
		return item.size - size
	}
	row, _ := list_row_cache_alloc(&v.cache, v.dom_node.doc, item.renderer)
	render_for_measurement(v, item, index, row)
	item.size = dom.offset_height(row.dom_node)
	r := v.renderers[item.renderer]
	if r.dispose_element != nil do r.dispose_element(r.data, item.element, index, row.template_data, {height = item.size})
	measured(v, item)
	list_row_cache_release(&v.cache, row)
	return item.size - size
}

// Renders all rows first and measures them afterwards, so that there is one layout. The result is in the temp allocator.
@(private = "file")
probe_dynamic_heights :: proc(v: ^List_View, r: List_Span, retained: ^[dynamic]Measurement) -> []f64 {
	diffs := make([]f64, r.end - r.start, context.temp_allocator)
	measurements := make([dynamic]Measurement, context.temp_allocator)
	can_measure: Maybe(bool)
	// Check the length each time: rendering may splice the list.
	for index := r.start; index < r.end && index < len(v.items); index += 1 {
		item := v.items[index]
		if diff, ok := probe_from_delegate(v, item); ok {
			diffs[index - r.start] = diff
			continue
		}
		if !should_probe_dynamic_height(v, item) || find_measurement(retained[:], index) >= 0 do continue
		if can_measure == nil do can_measure = can_measure_rows(v)
		if !can_measure.? do continue
		if item.row != nil {
			dom.style_remove(item.row.dom_node, .Height)
			append(&measurements, Measurement{item, index, item.size, item.row})
			continue
		}
		row, _ := list_row_cache_alloc(&v.cache, v.dom_node.doc, item.renderer)
		m := Measurement{item, index, item.size, row}
		append(retained, m)
		append(&measurements, m)
		render_for_measurement(v, item, index, row)
	}
	for m in measurements do m.item.size = dom.offset_height(m.row.dom_node)
	for m in measurements {
		if m.item.size == 0 do warn_empty(v, m.row.dom_node)
		measured(v, m.item)
		diffs[m.index - r.start] = m.item.size - m.previous_size
	}
	return diffs
}
