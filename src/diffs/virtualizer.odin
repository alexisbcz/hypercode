// Ported from pierre/packages/diffs/src/components/Virtualizer.ts and utils/{isUserScrollInput,revealHorizontally}.ts (Apache-2.0)
// Renders the visible lines of files and diffs that a host lays out itself inside one scrolling element. Code_View does the
// same for a list of items it lays out on its own.
package diffs

import "base:runtime"
import "hc:base"
import "hc:dom"

// Completes the type first: otherwise Odin dev-2026-09 may reject Virtualized_Instance as a map key, depending on the import order.
#assert(size_of(Virtualizer) > 0)

// A component whose rows a Virtualizer or a Code_View drives.
Virtualized_Instance :: union {
	^Virtualized_File,
	^Virtualized_File_Diff,
}

// What drives a virtualized component; exactly one of the two.
Virtualizer_Host :: struct {
	simple:   ^Virtualizer,
	advanced: ^Code_View,
}

// A pending request to scroll a vertical span, such as a line, into view.
Span_Scroll_Request :: struct {
	data:         rawptr,
	// Read again after every render pass, since anchor fixes move it. ok = false cancels the request.
	resolve_span: proc(data: rawptr) -> (top, height: f64, ok: bool),
	align:        Scroll_Align,
	done:         Scroll_Done,
	free_data:    proc(data: rawptr), // called once, after `done`; may be nil
}

// Told once how a line scroll ended. The zero value is allowed.
Scroll_Done :: struct {
	data: rawptr,
	call: proc(data: rawptr, result: Scroll_Request_Result),
}

@(private = "file")
Scroll_Anchor :: struct {
	file_element: ^dom.Element,
	use_bottom:   bool, // the whole file is above the viewport
	file_offset:  f64,
	line_index:   string, // data-line-index, temp memory; "" = none
	line_offset:  Maybe(f64),
}

DEFAULT_OVERSCROLL_SIZE :: 1000.0

@(private = "file", rodata)
INTERSECTION_THRESHOLDS := [?]f64{0, 0.000001, 0.99999, 1}

Virtualizer_Config :: struct {
	overscroll_size:              f64, // extra pixels rendered above and below the viewport
	intersection_observer_margin: f64, // how far outside the viewport a file still counts as visible
}

DEFAULT_VIRTUALIZER_CONFIG :: Virtualizer_Config{DEFAULT_OVERSCROLL_SIZE, DEFAULT_OVERSCROLL_SIZE * 4}

Virtualizer :: struct {
	config:                  Virtualizer_Config,
	root:                    ^dom.Element, // the scrolling element, retained
	content_container:       ^dom.Element, // retained
	intersection_observer:   rawptr, // of dom, which does not export the types
	resize_observer:         rawptr,
	listeners:               [dynamic]base.Disposable,
	scroll_top:              f64,
	height:                  f64,
	scroll_height:           f64,
	window_specs:            Virtual_Window_Specs,
	observers:               base.Js_Map(^dom.Element, Virtualized_Instance),
	visible_instances:       base.Js_Map(^dom.Element, Virtualized_Instance),
	connect_queue:           base.Js_Map(^dom.Element, Virtualized_Instance),
	instances_changed:       base.Js_Set(Virtualized_Instance),
	// Instances painted outside a virtualizer pass that still need their heights measured.
	reconcile_queue:         base.Js_Set(Virtualized_Instance),
	visible_instances_dirty: bool,
	scroll_dirty:            bool,
	height_dirty:            bool,
	scroll_height_dirty:     bool,
	rendered_observers:      int,
	span_scroll_request:     Maybe(Span_Scroll_Request),
}

// Destroy it with virtualizer_destroy, after the components that use it.
virtualizer_create :: proc(config := DEFAULT_VIRTUALIZER_CONFIG) -> ^Virtualizer {
	a := runtime.heap_allocator()
	v := new(Virtualizer, a)
	v.config = config
	v.listeners.allocator = a
	base.js_map_init(&v.observers, a)
	base.js_map_init(&v.visible_instances, a)
	base.js_map_init(&v.connect_queue, a)
	base.js_set_init(&v.instances_changed, a)
	base.js_set_init(&v.reconcile_queue, a)
	virtualizer_mark_dom_dirty(v)
	return v
}

virtualizer_destroy :: proc(v: ^Virtualizer) {
	virtualizer_clean_up(v)
	delete(v.listeners)
	base.js_map_destroy(&v.observers)
	base.js_map_destroy(&v.visible_instances)
	base.js_map_destroy(&v.connect_queue)
	base.js_set_destroy(&v.instances_changed)
	base.js_set_destroy(&v.reconcile_queue)
	free(v, runtime.heap_allocator())
}

// Starts watching `root`, the scrolling element. `content_container` is its content, by default the first child.
virtualizer_setup :: proc(v: ^Virtualizer, root: ^dom.Element, content_container: ^dom.Element = nil) {
	if v.root != nil do return
	doc := root.doc
	v.root = dom.node_retain(root)
	v.resize_observer = dom.resize_observer_create(doc, v, handle_container_resize)
	margin := v.config.intersection_observer_margin
	v.intersection_observer = dom.intersection_observer_create(
		doc,
		{root = root, margin = {margin, 0, margin, 0}, thresholds = INTERSECTION_THRESHOLDS[:]},
		v,
		handle_intersection_change,
	)
	append(&v.listeners, dom.add_listener(root, .Scroll, v, handle_scroll, {passive = true}))
	dom.resize_observe(auto_cast v.resize_observer, root)
	content := content_container != nil ? content_container : dom.first_element(root)
	if content != nil {
		v.content_container = dom.node_retain(content)
		dom.resize_observe(auto_cast v.resize_observer, content)
	}
	append(&v.listeners, dom.add_listener(root, .Wheel, v, handle_user_scroll_input, {passive = true}))
	append(&v.listeners, dom.add_listener(root, .Pointer_Down, v, handle_user_scroll_input, {passive = true}))
	append(&v.listeners, dom.add_listener(root, .Key_Down, v, handle_user_scroll_input, {passive = true}))

	cursor: base.Js_Map_Cursor
	for container, instance in base.js_map_next(&v.connect_queue, &cursor) do virtualizer_connect(v, container, instance)
	base.js_map_clear(&v.connect_queue)
	virtualizer_mark_dom_dirty(v)
	queue_render(doc, v, compute_render_range_and_emit)
}

virtualizer_clean_up :: proc(v: ^Virtualizer) {
	dequeue_render(v, compute_render_range_and_emit)
	finish_span_scroll(v, .Cancelled)
	for &l in v.listeners do base.dispose(&l)
	clear(&v.listeners)
	dom.resize_observer_destroy(auto_cast v.resize_observer)
	dom.intersection_observer_destroy(auto_cast v.intersection_observer)
	v.resize_observer, v.intersection_observer = nil, nil
	if v.root != nil do dom.node_release(v.root)
	if v.content_container != nil do dom.node_release(v.content_container)
	v.root, v.content_container = nil, nil
	base.js_map_clear(&v.observers)
	base.js_map_clear(&v.visible_instances)
	base.js_map_clear(&v.connect_queue)
	base.js_set_clear(&v.instances_changed)
	base.js_set_clear(&v.reconcile_queue)
	v.visible_instances_dirty = false
	v.window_specs = {}
	v.scroll_top, v.height, v.scroll_height = 0, 0, 0
	virtualizer_mark_dom_dirty(v)
}

@(private = "file")
queue :: proc(v: ^Virtualizer) {
	if v.root != nil do queue_render(v.root.doc, v, compute_render_range_and_emit)
}

// An instance has to render again. `dom_dirty`: its layout changed too.
virtualizer_instance_changed :: proc(v: ^Virtualizer, instance: Virtualized_Instance, dom_dirty: bool) {
	base.js_set_add(&v.instances_changed, instance)
	if dom_dirty do virtualizer_mark_dom_dirty(v)
	queue(v)
}

// Content can land outside a virtualizer pass, such as a render call of the host or a finished highlight. Those renders
// queue themselves here so that their measured line heights are captured.
virtualizer_request_height_reconcile :: proc(v: ^Virtualizer, instance: Virtualized_Instance) {
	base.js_set_add(&v.reconcile_queue, instance)
	queue(v)
}

virtualizer_get_window_specs :: proc(v: ^Virtualizer) -> Virtual_Window_Specs {
	if v.window_specs == {} do v.window_specs = current_window(v)
	return v.window_specs
}

@(private = "file")
current_window :: proc(v: ^Virtualizer) -> Virtual_Window_Specs {
	return create_window_from_scroll_position(
		{scroll_top = virtualizer_get_scroll_top(v), height = get_height(v), scroll_height = get_scroll_height(v), overscroll_size = v.config.overscroll_size},
	)
}

virtualizer_is_instance_visible :: proc(v: ^Virtualizer, element_top, element_height: f64) -> bool {
	margin := v.config.intersection_observer_margin
	top := virtualizer_get_scroll_top(v) - margin
	bottom := virtualizer_get_scroll_top(v) + get_height(v) + margin
	return !(element_top < top - element_height || element_top > bottom)
}

// The y position of an element in the scrolled content.
virtualizer_get_offset_in_scroll_container :: proc(v: ^Virtualizer, element: ^dom.Element) -> f64 {
	return virtualizer_get_scroll_top(v) + relative_offset(element, v.root)
}

virtualizer_connect :: proc(v: ^Virtualizer, container: ^dom.Element, instance: Virtualized_Instance) {
	assert(!base.js_map_has(&v.observers, container), "Virtualizer: the instance is already connected")
	if v.intersection_observer == nil {
		base.js_map_set(&v.connect_queue, container, instance)
		return
	}
	dom.intersection_observe(auto_cast v.intersection_observer, container)
	base.js_map_set(&v.observers, container, instance)
	base.js_set_add(&v.instances_changed, instance)
	virtualizer_mark_dom_dirty(v)
	queue(v)
}

virtualizer_disconnect :: proc(v: ^Virtualizer, container: ^dom.Element) {
	base.js_map_delete(&v.connect_queue, container)
	instance, found := base.js_map_get(&v.observers, container)
	if !found do return
	dom.intersection_unobserve(auto_cast v.intersection_observer, container)
	base.js_map_delete(&v.observers, container)
	base.js_set_delete(&v.instances_changed, instance)
	base.js_set_delete(&v.reconcile_queue, instance)
	if base.js_map_has(&v.visible_instances, container) {
		base.js_map_delete(&v.visible_instances, container)
		v.visible_instances_dirty = true
	}
	virtualizer_mark_dom_dirty(v)
	queue(v)
}

virtualizer_mark_dom_dirty :: proc(v: ^Virtualizer) {
	v.scroll_dirty = true
	v.scroll_height_dirty = true
	v.height_dirty = true
}

// The scroll position, clamped so that a bounce does not count.
virtualizer_get_scroll_top :: proc(v: ^Virtualizer) -> f64 {
	if !v.scroll_dirty do return v.scroll_top
	v.scroll_dirty = false
	v.scroll_top = clamp_scroll_top(v, v.root == nil ? 0 : dom.scroll_top(v.root))
	return v.scroll_top
}

virtualizer_scroll_to :: proc(v: ^Virtualizer, top: f64) {
	replaced := v.span_scroll_request
	v.span_scroll_request = nil
	write_scroll_top(v, top)
	complete(replaced, .Cancelled)
}

// Scrolls toward a span. .Nearest scrolls the least that brings it into view. `request.done` is told when the scrolling is
// done or cancelled: a newer request or scroll input of the user cancels it.
virtualizer_scroll_span_into_view :: proc(v: ^Virtualizer, request: Span_Scroll_Request) {
	replaced := v.span_scroll_request
	v.span_scroll_request = request
	v.scroll_dirty = true
	queue(v)
	complete(replaced, .Cancelled)
}

// Drops the pending span scroll. With `only`, only while that request is still the pending one.
virtualizer_cancel_scroll :: proc(v: ^Virtualizer, only: Maybe(Scroll_Done) = nil) {
	if done, limited := only.?; limited {
		request, pending := v.span_scroll_request.?
		if !pending || request.done != done do return
	}
	finish_span_scroll(v, .Cancelled)
}

@(private = "file")
complete :: proc(request: Maybe(Span_Scroll_Request), result: Scroll_Request_Result) {
	r, ok := request.?
	if !ok do return
	if r.done.call != nil do r.done.call(r.done.data, result)
	if r.free_data != nil do r.free_data(r.data)
}

@(private = "file")
finish_span_scroll :: proc(v: ^Virtualizer, result: Scroll_Request_Result) {
	request := v.span_scroll_request
	v.span_scroll_request = nil
	complete(request, result)
}

@(private = "file")
write_scroll_top :: proc(v: ^Virtualizer, top: f64) {
	if v.root == nil do return
	dom.set_scroll_top(v.root, clamp_scroll_top(v, top))
	v.scroll_dirty = true
	queue(v)
}

// Scrolls toward the pending span's aligned position, or settles once it is there (or can get no closer) and `can_settle`
// says this render is final.
@(private = "file")
advance_span_scroll :: proc(v: ^Virtualizer, can_settle: bool) {
	request, pending := v.span_scroll_request.?
	if !pending do return
	span_top, span_height, ok := request.resolve_span(request.data)
	if !ok {
		finish_span_scroll(v, .Cancelled)
		return
	}
	scroll_top, height := virtualizer_get_scroll_top(v), get_height(v)
	top := aligned_scroll_top(request.align, span_top, span_height, scroll_top, height)
	if abs(top - scroll_top) >= 1 {
		write_scroll_top(v, top)
		if abs(virtualizer_get_scroll_top(v) - scroll_top) >= 1 do return
	}
	if can_settle do finish_span_scroll(v, .Settled)
}

// The scroll position that shows a span with the given alignment.
@(private = "file")
aligned_scroll_top :: proc(align: Scroll_Align, span_top, span_height, scroll_top, height: f64) -> f64 {
	span_bottom, viewport_bottom := span_top + span_height, scroll_top + height
	switch align {
	case .Start: return span_top
	case .End: return span_bottom - height
	case .Center: return span_top - (height - span_height) / 2
	case .Nearest:
		// A span that covers the whole viewport counts as in view.
		if span_top < scroll_top && span_bottom < viewport_bottom do return span_top
		if span_top > scroll_top && span_bottom > viewport_bottom do return span_bottom - height
	}
	return scroll_top
}

@(private = "file")
clamp_scroll_top :: proc(v: ^Virtualizer, top: f64) -> f64 {
	return max(0, min(top, get_scroll_height(v) - get_height(v)))
}

@(private = "file")
get_scroll_height :: proc(v: ^Virtualizer) -> f64 {
	if v.scroll_height_dirty {
		v.scroll_height_dirty = false
		v.scroll_height = v.root == nil ? 0 : dom.scroll_height(v.root)
	}
	return v.scroll_height
}

@(private = "file")
get_height :: proc(v: ^Virtualizer) -> f64 {
	if v.height_dirty {
		v.height_dirty = false
		v.height = v.root == nil ? 0 : dom.client_height(v.root)
	}
	return v.height
}

// ---------------------------------------------------------------------------------------------------------------------
// Events

@(private = "file")
handle_container_resize :: proc(data: rawptr, entries: []dom.Resize_Entry) {
	v := (^Virtualizer)(data)
	if v.root == nil do return
	update := false
	for entry in entries {
		if entry.target == v.root {
			// Width changes must not schedule every file.
			if dom.client_height(v.root) != v.height {
				v.height_dirty = true
				update = true
			}
		} else if entry.target == v.content_container {
			v.scroll_height_dirty = true
			update = true
		}
	}
	if update do queue(v)
}

@(private = "file")
handle_scroll :: proc(data: rawptr, e: ^dom.Event) {
	v := (^Virtualizer)(data)
	if e.target != v.root do return
	v.scroll_dirty = true
	queue(v)
}

@(private = "file")
handle_user_scroll_input :: proc(data: rawptr, e: ^dom.Event) {
	if is_user_scroll_input(e) do virtualizer_cancel_scroll((^Virtualizer)(data))
}

// Whether an input event means the user takes over scrolling, so a pending programmatic scroll has to stop.
@(private)
is_user_scroll_input :: proc(e: ^dom.Event) -> bool {
	if e.default_prevented do return false
	if e.type != .Key_Down do return true
	switch e.key {
	case "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "PageUp", "PageDown", "Home", "End", " ": return true
	}
	return false
}

@(private = "file")
handle_intersection_change :: proc(data: rawptr, entries: []dom.Intersection_Entry) {
	v := (^Virtualizer)(data)
	v.scroll_dirty = true
	for entry in entries {
		instance, found := base.js_map_get(&v.observers, entry.target)
		if !found do continue // disconnected in the meantime
		visible := base.js_map_has(&v.visible_instances, entry.target)
		if entry.intersecting && !visible {
			virtualized_set_visibility(instance, true)
			base.js_map_set(&v.visible_instances, entry.target, instance)
			v.visible_instances_dirty = true
		} else if !entry.intersecting && visible {
			virtualized_set_visibility(instance, false)
			base.js_map_delete(&v.visible_instances, entry.target)
			v.visible_instances_dirty = true
		}
	}
	if v.visible_instances_dirty do queue(v)
}

// ---------------------------------------------------------------------------------------------------------------------
// The render loop

@(private = "file")
compute_render_range_and_emit :: proc(data: rawptr, time: f64) {
	v := (^Virtualizer)(data)
	if v.root == nil do return
	wrapper_dirty := v.height_dirty || v.scroll_height_dirty
	instances_have_changed := base.js_set_len(&v.instances_changed) > 0

	// Instances that asked for an update render first with the existing window; a corrected render follows.
	if !instances_have_changed {
		window := current_window(v)
		if !wrapper_dirty && v.window_specs == window && v.rendered_observers == base.js_map_len(&v.observers) &&
		   !v.visible_instances_dirty && base.js_set_len(&v.reconcile_queue) == 0 {
			advance_span_scroll(v, true)
			return
		}
		v.window_specs = window
	}
	v.visible_instances_dirty = false
	v.rendered_observers = base.js_map_len(&v.observers)
	// While a span scroll is pending the anchor fix would undo the scroll it makes.
	anchor: Maybe(Scroll_Anchor)
	if v.span_scroll_request == nil do anchor = get_scroll_anchor(v, v.height)

	updated: base.Js_Set(Virtualized_Instance)
	base.js_set_init(&updated, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	source := wrapper_dirty ? &v.observers : &v.visible_instances
	for _, instance in base.js_map_next(source, &cursor) {
		if virtualized_on_render(instance, wrapper_dirty) do base.js_set_add(&updated, instance)
	}
	cursor = {}
	for instance in base.js_set_next(&v.instances_changed, &cursor) {
		if base.js_set_has(&updated, instance) do continue
		if virtualized_on_render(instance, wrapper_dirty) do base.js_set_add(&updated, instance)
	}

	scroll_fix(v, anchor)

	cursor = {}
	for instance in base.js_set_next(&updated, &cursor) {
		base.js_set_delete(&v.reconcile_queue, instance)
		virtualized_reconcile_heights(instance)
	}
	cursor = {}
	for instance in base.js_set_next(&v.reconcile_queue, &cursor) {
		if virtualized_reconcile_heights(instance) do instances_have_changed = true
	}
	base.js_set_clear(&v.reconcile_queue)
	instances_have_changed ||= base.js_set_len(&v.instances_changed) > 0
	// Before virtualizer_mark_dom_dirty, or its scroll reads would clear the flags the next pass needs.
	advance_span_scroll(v, !instances_have_changed && !wrapper_dirty)

	if instances_have_changed do virtualizer_mark_dom_dirty(v)
	if instances_have_changed || wrapper_dirty do queue(v)
	base.js_set_clear(&v.instances_changed)
}

@(private = "file")
relative_offset :: proc(element, root: ^dom.Element, bottom := false) -> f64 {
	port := root == nil ? 0 : dom.get_bounding_client_rect(root).y + dom.client_top(root)
	box := dom.get_bounding_client_rect(element)
	return box.y + (bottom ? box.h : 0) - port
}

// Puts the anchored line, or else file edge, back to where it was before the rows changed.
@(private = "file")
scroll_fix :: proc(v: ^Virtualizer, maybe_anchor: Maybe(Scroll_Anchor)) {
	anchor, ok := maybe_anchor.?
	if !ok do return
	offset := 0.0
	line_offset, has_line := anchor.line_offset.?
	if line := has_line ? find_line(anchor.file_element, anchor.line_index) : nil; line != nil {
		offset = relative_offset(line, v.root) - line_offset
	} else {
		offset = relative_offset(anchor.file_element, v.root, anchor.use_bottom) - anchor.file_offset
	}
	if offset == 0 do return
	dom.set_scroll_top(v.root, round_to_device_pixel(dom.scroll_top(v.root) + offset, v.root.doc.scale))
	virtualizer_mark_dom_dirty(v)
}

@(private = "file")
find_line :: proc(file_element: ^dom.Element, line_index: string) -> ^dom.Element {
	it := line_iterator(file_element)
	for line in line_iterator_next(&it) {
		if index, _ := dom.get_attribute(line, "data-line-index"); index == line_index do return line
	}
	return nil
}

// The line cells of a file on screen, in document order: every code column's content cells.
@(private)
Line_Iterator :: struct {
	code, row: ^dom.Element,
}

@(private)
line_iterator :: proc(file_element: ^dom.Element) -> Line_Iterator {
	root := dom.shadow_root(file_element)
	if root == nil do return {}
	for pre := dom.first_element(root); pre != nil; pre = dom.next_element(pre) {
		if !is_tag(pre, "pre") do continue
		it := Line_Iterator{code = dom.first_element(pre)}
		if it.code != nil do it.row = first_row(it.code)
		return it
	}
	return {}
}

@(private = "file")
first_row :: proc(code: ^dom.Element) -> ^dom.Element {
	content := dom.last_element(code)
	return content == nil ? nil : dom.first_element(content)
}

@(private)
line_iterator_next :: proc(it: ^Line_Iterator) -> (line: ^dom.Element, ok: bool) {
	for it.code != nil {
		for it.row != nil {
			line = it.row
			it.row = dom.next_element(it.row)
			if dom.has_attribute(line, "data-line") do return line, true
		}
		it.code = dom.next_element(it.code)
		if it.code != nil do it.row = first_row(it.code)
	}
	return nil, false
}

// The line, or else file, closest to the top of the viewport: what stays in place while the rows change.
@(private = "file")
get_scroll_anchor :: proc(v: ^Virtualizer, viewport_height: f64) -> Maybe(Scroll_Anchor) {
	best: Maybe(Scroll_Anchor)
	port := dom.get_bounding_client_rect(v.root).y + dom.client_top(v.root)
	cursor: base.Js_Map_Cursor
	for file_element in base.js_map_next(&v.visible_instances, &cursor) {
		box := dom.get_bounding_client_rect(file_element)
		file_top, file_bottom := box.y - port, box.y + box.h - port
		candidate := Scroll_Anchor{file_element = file_element, file_offset = file_top}
		if file_bottom <= 0 do candidate.file_offset, candidate.use_bottom = file_bottom, true

		// The first fully visible line.
		if file_bottom > 0 && file_top < viewport_height {
			it := line_iterator(file_element)
			for line in line_iterator_next(&it) {
				offset := dom.get_bounding_client_rect(line).y - port
				if offset < 0 do continue
				index, _ := dom.get_attribute(line, "data-line-index")
				candidate.line_index = base.text_clone(index, context.temp_allocator)
				candidate.line_offset = offset
				break
			}
		}

		current, has_best := best.?
		if !has_best {
			best = candidate
			continue
		}
		line_offset, has_line := candidate.line_offset.?
		best_line_offset, best_has_line := current.line_offset.?
		replace := false
		if has_line {
			replace = !best_has_line || line_offset < best_line_offset
		} else if !best_has_line {
			// Prefer files with their tops in view, then the closest file.
			if candidate.file_offset >= 0 do replace = current.file_offset < 0 || candidate.file_offset < current.file_offset
			else do replace = current.file_offset < 0 && candidate.file_offset > current.file_offset
		}
		if replace do best = candidate
	}
	return best
}

// Scrolls a match into view in its code column. false before layout, so that the caller can try again once it is mounted.
@(private)
reveal_horizontally :: proc(range: dom.Range, padding := 0.0) -> bool {
	element := range.start.node
	for element != nil && element.kind != .Element do element = element.parent
	if element == nil do return false
	code := dom.closest(element, "[data-code]")
	if code == nil || dom.client_width(code) == 0 do return false
	if dom.scroll_width(code) <= dom.client_width(code) do return true
	rect := dom.get_range_bounding_rect(range)
	viewport := dom.get_bounding_client_rect(code)
	left := viewport.x + dom.client_left(code)
	if gutter := dom.first_element(code); gutter != nil && dom.has_attribute(gutter, "data-gutter") {
		box := dom.get_bounding_client_rect(gutter)
		left = max(left, box.x + box.w)
	} else {
		left = max(left, viewport.x)
	}
	left += padding
	right := viewport.x + dom.client_left(code) + dom.client_width(code) - padding
	delta := rect.x < left || rect.w > right - left ? rect.x - left : max(0, rect.x + rect.w - right)
	dom.set_scroll_left(code, dom.scroll_left(code) + delta)
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// The instances

@(private)
virtualized_on_render :: proc(instance: Virtualized_Instance, dirty: bool) -> bool {
	switch i in instance {
	case ^Virtualized_File: return virtualized_file_on_render(i, dirty)
	case ^Virtualized_File_Diff: return virtualized_file_diff_on_render(i, dirty)
	}
	return false
}

@(private)
virtualized_reconcile_heights :: proc(instance: Virtualized_Instance) -> bool {
	switch i in instance {
	case ^Virtualized_File: return virtualized_file_reconcile_heights(i)
	case ^Virtualized_File_Diff: return virtualized_file_diff_reconcile_heights(i)
	}
	return false
}

@(private)
virtualized_set_visibility :: proc(instance: Virtualized_Instance, visible: bool) {
	switch i in instance {
	case ^Virtualized_File: virtualized_file_set_visibility(i, visible)
	case ^Virtualized_File_Diff: virtualized_file_diff_set_visibility(i, visible)
	}
}

@(private)
host_instance_changed :: proc(h: Virtualizer_Host, instance: Virtualized_Instance, dom_dirty: bool) {
	if h.simple != nil do virtualizer_instance_changed(h.simple, instance, dom_dirty)
	else do code_view_instance_changed(h.advanced, instance, dom_dirty)
}

@(private)
host_get_window_specs :: proc(h: Virtualizer_Host) -> Virtual_Window_Specs {
	return h.simple != nil ? virtualizer_get_window_specs(h.simple) : code_view_get_window_specs(h.advanced)
}
