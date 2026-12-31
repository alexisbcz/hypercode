// Ported from vscode/src/vs/base/browser/dom.ts (MIT)
// Only what package `dom` does not offer (docs/DOM.md). A window is its ^dom.Document. Names that would be too general for this
// package get the prefix `dom_`: size -> dom_size, position -> dom_position, show, hide, animate, set_visibility.
package base_ui

import "base:runtime"
import "core:math"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:dom"

// Widgets outlive the procedure that creates them and are changed from timers and events, whatever the context there.
@(private)
ui_heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// Gives up a node taken with dom.node_retain: detaches it and frees it if nobody else holds it. Clears the pointer.
// A widget retains its root node, so that it may be destroyed before or after its container.
@(private)
ui_release_node :: proc(n: ^^dom.Node) {
	node := n^
	n^ = nil
	if node == nil do return
	if node.parent != nil do dom.remove(node)
	dom.node_release(node)
}

// ---- windows ----

Registered_Code_Window :: struct {
	doc:         ^dom.Document,
	disposables: base.Disposable_Store, // ends with the window
}

@(private = "file")
Windows :: struct {
	list:                      [dynamic]^Registered_Code_Window,
	last_focused:              ^dom.Document,
	on_did_register_window:    base.Emitter(^Registered_Code_Window),
	on_will_unregister_window: base.Emitter(^dom.Document),
	on_did_unregister_window:  base.Emitter(^dom.Document),
}
@(private = "file")
windows: Windows

// Call it right after creating the document of a window: installs the CSS of all widgets and tracks the focus. The first window is
// the main window. Calling it again has no effect. Pair it with unregister_window before document_destroy.
register_window :: proc(doc: ^dom.Document) {
	if get_registered_window(doc) != nil do return
	context.allocator = ui_heap()
	if windows.list.allocator.procedure == nil do windows.list.allocator = ui_heap()
	w := new(Registered_Code_Window)
	w.doc = doc
	w.disposables.items.allocator = ui_heap()
	install_global_stylesheets(doc)
	append(&windows.list, w)
	base.store_add(&w.disposables, dom.add_listener(doc.window, .Focus, doc, proc(data: rawptr, _: ^dom.Event) {
		windows.last_focused = cast(^dom.Document)data
	}))
	if dom.has_focus(doc) do windows.last_focused = doc
	base.fire(&windows.on_did_register_window, w)
}

unregister_window :: proc(doc: ^dom.Document) {
	for w, i in windows.list do if w.doc == doc {
		base.fire(&windows.on_will_unregister_window, doc)
		ordered_remove(&windows.list, i)
		if windows.last_focused == doc do windows.last_focused = nil
		frame_queues_forget(doc)
		base.store_destroy(&w.disposables)
		base.fire(&windows.on_did_unregister_window, doc)
		free(w, ui_heap())
		return
	}
}

get_registered_window :: proc(doc: ^dom.Document) -> ^Registered_Code_Window {
	for w in windows.list do if w.doc == doc do return w
	return nil
}

// Borrowed.
get_windows :: proc() -> []^Registered_Code_Window {return windows.list[:]}
get_windows_count :: proc() -> int {return len(windows.list)}
has_window :: proc(doc: ^dom.Document) -> bool {return get_registered_window(doc) != nil}

on_did_register_window :: proc() -> base.Event(^Registered_Code_Window) {
	context.allocator = ui_heap()
	return base.emitter_event(&windows.on_did_register_window)
}
on_will_unregister_window :: proc() -> base.Event(^dom.Document) {
	context.allocator = ui_heap()
	return base.emitter_event(&windows.on_will_unregister_window)
}
on_did_unregister_window :: proc() -> base.Event(^dom.Document) {
	context.allocator = ui_heap()
	return base.emitter_event(&windows.on_did_unregister_window)
}

get_main_document :: proc() -> ^dom.Document {return windows.list[0].doc if len(windows.list) > 0 else nil}

// The document with focus, otherwise the main window's; nil without windows.
get_active_document :: proc() -> ^dom.Document {
	if len(windows.list) <= 1 do return get_main_document()
	// Several can report focus, such as a panel on macOS and its parent: the one focused last is the active one.
	if windows.last_focused != nil && dom.has_focus(windows.last_focused) do return windows.last_focused
	for w in windows.list do if dom.has_focus(w.doc) do return w.doc
	return get_main_document()
}

is_active_document :: proc(element: ^dom.Element) -> bool {return element.doc == get_active_document()}

// The focused element, looking into shadow trees. `doc` nil: the active document.
get_active_element :: proc(doc: ^dom.Document = nil) -> ^dom.Element {
	d := doc if doc != nil else get_active_document()
	return nil if d == nil else dom.active_element(d)
}
is_active_element :: proc(element: ^dom.Element) -> bool {return element != nil && get_active_element() == element}
is_ancestor_of_active_element :: proc(ancestor: ^dom.Element) -> bool {return is_ancestor(get_active_element(), ancestor)}

// testAncestor.contains(testChild); false for nil.
is_ancestor :: proc(test_child, test_ancestor: ^dom.Node) -> bool {
	return test_child != nil && test_ancestor != nil && dom.contains(test_ancestor, test_child)
}

// ---- listeners ----

@(private = "file")
Standard_Listener :: struct {
	data:     rawptr,
	mouse:    proc(data: rawptr, e: ^Standard_Mouse_Event),
	keyboard: proc(data: rawptr, e: ^Standard_Keyboard_Event),
	listener: base.Disposable,
}

@(private = "file")
standard_listener_dispose :: proc(data: rawptr) {
	l := cast(^Standard_Listener)data
	base.dispose(&l.listener)
	free(l, ui_heap())
}

add_standard_disposable_mouse_listener :: proc(
	node: ^dom.Node,
	type: dom.Event_Type,
	data: rawptr,
	handler: proc(data: rawptr, e: ^Standard_Mouse_Event),
	capture := false,
) -> base.Disposable {
	l := new(Standard_Listener, ui_heap())
	l.data, l.mouse = data, handler
	l.listener = dom.add_listener(node, type, l, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Standard_Listener)data
		event := standard_mouse_event(e)
		self.mouse(self.data, &event)
	}, {capture = capture})
	return base.to_disposable(l, standard_listener_dispose)
}

add_standard_disposable_key_listener :: proc(
	node: ^dom.Node,
	type: dom.Event_Type,
	data: rawptr,
	handler: proc(data: rawptr, e: ^Standard_Keyboard_Event),
	capture := false,
) -> base.Disposable {
	l := new(Standard_Listener, ui_heap())
	l.data, l.keyboard = data, handler
	l.listener = dom.add_listener(node, type, l, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Standard_Listener)data
		event := standard_keyboard_event(e)
		self.keyboard(self.data, &event)
	}, {capture = capture})
	return base.to_disposable(l, standard_listener_dispose)
}

add_standard_disposable_listener :: proc {
	add_standard_disposable_mouse_listener,
	add_standard_disposable_key_listener,
}

// EventHelper.stop(e, cancelBubble)
event_helper_stop :: proc(e: ^dom.Event, cancel_bubble := false) {
	dom.prevent_default(e)
	if cancel_bubble do dom.stop_propagation(e)
}

// ---- animation frames ----

@(private = "file")
Frame_Item :: struct {
	id:       u64,
	data:     rawptr,
	runner:   proc(data: rawptr),
	priority: int,
}

// The arrays keep their memory, so scheduling does not allocate once they are warm.
@(private = "file")
Frame_Queues :: struct {
	doc:           ^dom.Document, // nil once the window is gone
	next, current: [dynamic]Frame_Item,
	requested:     bool,
	in_runner:     bool,
}
@(private = "file")
frame_queues: [dynamic]^Frame_Queues
@(private = "file")
last_frame_item: u64

@(private = "file")
frame_queues_of :: proc(doc: ^dom.Document) -> ^Frame_Queues {
	for q in frame_queues do if q.doc == doc do return q
	if frame_queues.allocator.procedure == nil do frame_queues.allocator = ui_heap()
	q := new(Frame_Queues, ui_heap())
	q.doc = doc
	q.next.allocator, q.current.allocator = ui_heap(), ui_heap()
	append(&frame_queues, q)
	return q
}

@(private = "file")
frame_queues_free :: proc(q: ^Frame_Queues) {
	delete(q.next)
	delete(q.current)
	free(q, ui_heap())
}

@(private = "file")
frame_queues_forget :: proc(doc: ^dom.Document) {
	for q, i in frame_queues do if q.doc == doc {
		unordered_remove(&frame_queues, i)
		clear(&q.next)
		clear(&q.current)
		q.doc = nil
		if !q.in_runner do frame_queues_free(q) // otherwise the runner frees it
		return
	}
}

@(private = "file")
frame_item_dispose :: proc(data: rawptr, id: u64) {
	for q in frame_queues {
		for item, i in q.next do if item.id == id {
			ordered_remove(&q.next, i)
			return
		}
		for item, i in q.current do if item.id == id {
			ordered_remove(&q.current, i)
			return
		}
	}
}

@(private = "file")
run_frame :: proc(data: rawptr, _: f64) {
	// The window may be gone: `data` is only compared.
	q: ^Frame_Queues
	for f in frame_queues do if rawptr(f) == data do q = f
	if q == nil do return
	q.requested = false
	q.current, q.next = q.next, q.current
	clear(&q.next)
	q.in_runner = true
	for len(q.current) > 0 {
		top := 0
		for item, i in q.current do if item.priority > q.current[top].priority do top = i
		item := q.current[top]
		ordered_remove(&q.current, top)
		item.runner(item.data)
	}
	q.in_runner = false
	if q.doc == nil do frame_queues_free(q)
}

// Runs `runner` once in the next frame; higher priorities first. Dispose to cancel.
schedule_at_next_animation_frame :: proc(doc: ^dom.Document, data: rawptr, runner: proc(data: rawptr), priority := 0) -> base.Disposable {
	q := frame_queues_of(doc)
	last_frame_item += 1
	append(&q.next, Frame_Item{last_frame_item, data, runner, priority})
	if !q.requested {
		q.requested = true
		dom.request_animation_frame(doc, q, run_frame)
	}
	return {nil, last_frame_item, frame_item_dispose}
}

// Inside a frame callback, `runner` still runs in this frame.
run_at_this_or_schedule_at_next_animation_frame :: proc(doc: ^dom.Document, data: rawptr, runner: proc(data: rawptr), priority := 0) -> base.Disposable {
	q := frame_queues_of(doc)
	if !q.in_runner do return schedule_at_next_animation_frame(doc, data, runner, priority)
	last_frame_item += 1
	append(&q.current, Frame_Item{last_frame_item, data, runner, priority})
	return {nil, last_frame_item, frame_item_dispose}
}

// measure() and modify()
dom_measure :: proc(doc: ^dom.Document, data: rawptr, callback: proc(data: rawptr)) -> base.Disposable {
	return schedule_at_next_animation_frame(doc, data, callback, 10000) // must be early
}
dom_modify :: proc(doc: ^dom.Document, data: rawptr, callback: proc(data: rawptr)) -> base.Disposable {
	return schedule_at_next_animation_frame(doc, data, callback, -10000) // must be late
}

// For base.Scrollable_Options.schedule_at_next_animation_frame, with the document as `data`.
scrollable_frame_scheduler :: proc(data: rawptr, callback_data: rawptr, callback: proc(data: rawptr)) -> base.Disposable {
	return schedule_at_next_animation_frame(cast(^dom.Document)data, callback_data, callback)
}

@(private = "file")
Frame_Loop :: struct {
	doc:  ^dom.Document,
	data: rawptr,
	fn:   proc(data: rawptr),
	step: base.Disposable,
	id:   u64,
}

// animate(window, fn): calls `fn` in every frame until the result is disposed.
dom_animate :: proc(doc: ^dom.Document, data: rawptr, fn: proc(data: rawptr)) -> base.Disposable {
	step :: proc(data: rawptr) {
		self := cast(^Frame_Loop)data
		// Scheduled before the call: `fn` may dispose the loop.
		self.step = schedule_at_next_animation_frame(self.doc, self, step)
		self.fn(self.data)
	}
	l := new(Frame_Loop, ui_heap())
	l.doc, l.data, l.fn = doc, data, fn
	l.step = schedule_at_next_animation_frame(doc, l, step)
	return base.to_disposable(l, proc(data: rawptr) {
		self := cast(^Frame_Loop)data
		base.dispose(&self.step)
		free(self, ui_heap())
	})
}

// Joins several schedule() calls into one callback at the next frame, or in this one while frame callbacks run.
// Must not move while it is scheduled.
Animation_Frame_Scheduler :: struct {
	node:           ^dom.Node,
	data:           rawptr,
	runner:         proc(data: rawptr),
	pending_runner: base.Disposable,
}

animation_frame_scheduler_init :: proc(s: ^Animation_Frame_Scheduler, node: ^dom.Node, data: rawptr, runner: proc(data: rawptr)) {
	s^ = {node = node, data = data, runner = runner}
}
animation_frame_scheduler_destroy :: proc(s: ^Animation_Frame_Scheduler) {base.dispose(&s.pending_runner)}
animation_frame_scheduler_cancel :: proc(s: ^Animation_Frame_Scheduler) {base.dispose(&s.pending_runner)}
animation_frame_scheduler_is_scheduled :: proc(s: ^Animation_Frame_Scheduler) -> bool {return s.pending_runner.dispose != nil}
animation_frame_scheduler_schedule :: proc(s: ^Animation_Frame_Scheduler) {
	if animation_frame_scheduler_is_scheduled(s) do return
	s.pending_runner = run_at_this_or_schedule_at_next_animation_frame(s.node.doc, s, proc(data: rawptr) {
		self := cast(^Animation_Frame_Scheduler)data
		self.pending_runner = {}
		self.runner(self.data)
	})
}

// ---- position and size ----

Dimension :: struct {
	width, height: f64,
}

get_client_area :: proc(element: ^dom.Element) -> Dimension {
	if element == element.doc.body do return {element.doc.width, element.doc.height}
	return {dom.client_width(element), dom.client_height(element)}
}

// Relative to the body.
get_top_left_offset :: proc(element: ^dom.Element) -> (left, top: f64) {
	doc := element.doc
	offset_parent := dom.offset_parent(element)
	left, top = dom.offset_left(element), dom.offset_top(element)
	for n := element.parent; n != nil && n != doc.body && n != doc.html; n = n.parent {
		if n.kind != .Element do continue
		top -= dom.scroll_top(n)
		left -= dom.scroll_left(n) if dom.computed_style(n).direction != .Rtl else -dom.scroll_left(n)
		if n == offset_parent {
			border := dom.used_border(n)
			left += border[3] + dom.offset_left(n)
			top += border[0] + dom.offset_top(n)
			offset_parent = dom.offset_parent(n)
		}
	}
	return
}

// Relative to the window.
Dom_Node_Page_Position :: struct {
	left, top, width, height: f64,
}
get_dom_node_page_position :: proc(node: ^dom.Element) -> Dom_Node_Page_Position {
	b := dom.get_bounding_client_rect(node)
	return {b.x, b.y, b.w, b.h}
}

dom_size :: proc(element: ^dom.Element, width: Maybe(f64) = nil, height: Maybe(f64) = nil) {
	if w, ok := width.?; ok do dom.style_set_px(element, .Width, w)
	if h, ok := height.?; ok do dom.style_set_px(element, .Height, h)
}

dom_position :: proc(element: ^dom.Element, top: f64, right: Maybe(f64) = nil, bottom: Maybe(f64) = nil, left: Maybe(f64) = nil, position := "absolute") {
	dom.style_set_px(element, .Top, top)
	if v, ok := right.?; ok do dom.style_set_px(element, .Right, v)
	if v, ok := bottom.?; ok do dom.style_set_px(element, .Bottom, v)
	if v, ok := left.?; ok do dom.style_set_px(element, .Left, v)
	dom.style_set(element, .Position, position)
}

Device_Pixel_Rounding :: enum u8 {
	Nearest,
	Start,       // up or to the left
	End,         // down or to the right
	Nearest_End, // the far edge lands on the nearest device pixel
	None,
}

// Moves an element positioned with inline pixel insets so that its border box starts on a whole device pixel. `left` is adjusted
// when it is a pixel value, otherwise `right`; the same for `top` and `bottom`.
align_to_device_pixels :: proc(element: ^dom.Element, horizontal := Device_Pixel_Rounding.Nearest, vertical := Device_Pixel_Rounding.Nearest) {
	ratio := element.doc.scale
	r := dom.get_bounding_client_rect(element)
	align_inset(element, .Left, .Right, get_device_pixel_alignment_offset(r.x, ratio, horizontal, r.w))
	align_inset(element, .Top, .Bottom, get_device_pixel_alignment_offset(r.y, ratio, vertical, r.h))
}

// How far to move a client position so that it lands on a whole device pixel.
get_device_pixel_alignment_offset :: proc(
	position, device_pixel_ratio: f64,
	rounding := Device_Pixel_Rounding.Nearest,
	size: f64 = 0,
	end: Maybe(f64) = nil,
) -> f64 {
	if rounding == .None do return 0
	js_round :: proc(x: f64) -> f64 {return math.floor(x + 0.5)}
	tolerance := max(device_pixel_ratio, 1) / 64 * 1.05
	device := position * device_pixel_ratio
	if rounding == .Nearest_End && end == nil && abs(js_round(device) - device) <= tolerance do return 0
	target: f64
	switch rounding {
	case .Start: target = math.floor(device + tolerance)
	case .End: target = math.ceil(device - tolerance)
	case .Nearest_End: target = js_round((end.? or_else position + size) * device_pixel_ratio) - js_round(size * device_pixel_ratio)
	case .Nearest, .None: target = js_round(device)
	}
	return 0 if abs(target - device) <= tolerance else (target - device) / device_pixel_ratio
}

@(private = "file")
align_inset :: proc(element: ^dom.Element, start, end: dom.Prop, offset: f64) {
	if offset == 0 do return
	if v, ok := inline_px(element, start); ok {
		dom.style_set_px(element, start, v + offset)
	} else if w, has_end := inline_px(element, end); has_end {
		dom.style_set_px(element, end, w - offset)
	}
}

// An inline style value in pixels.
@(private)
inline_px :: proc(element: ^dom.Element, prop: dom.Prop) -> (value: f64, ok: bool) {
	text := dom.style_get(element, prop)
	if !strings.has_suffix(text, "px") do return
	return strconv.parse_f64(text[:len(text) - 2])
}

// With margins.
get_total_width :: proc(element: ^dom.Element) -> f64 {
	m := dom.used_margin(element)
	return dom.offset_width(element) + m[1] + m[3]
}
get_total_height :: proc(element: ^dom.Element) -> f64 {
	m := dom.used_margin(element)
	return dom.offset_height(element) + m[0] + m[2]
}

// Without borders and padding.
get_content_width :: proc(element: ^dom.Element) -> f64 {
	b, p := dom.used_border(element), dom.used_padding(element)
	return dom.offset_width(element) - b[1] - b[3] - p[1] - p[3]
}
get_content_height :: proc(element: ^dom.Element) -> f64 {
	b, p := dom.used_border(element), dom.used_padding(element)
	return dom.offset_height(element) - b[0] - b[2] - p[0] - p[2]
}

// A size that is a whole number of device pixels, at least one.
compute_screen_aware_size :: proc(doc: ^dom.Document, css_px: f64) -> f64 {
	return max(1, math.floor(doc.scale * css_px)) / doc.scale
}

// ---- tree ----

// The nearest element, starting at `node`, that has all classes of `class` ("a b"). Stops after `stop_at_node` or `stop_at_class`.
find_parent_with_class :: proc(node: ^dom.Node, class: string, stop_at_class := "", stop_at_node: ^dom.Node = nil) -> ^dom.Element {
	for n := node; n != nil && n.kind == .Element; n = n.parent {
		all := true
		rest := class
		for name in strings.split_iterator(&rest, " ") do if name != "" && !dom.has_class(n, name) do all = false
		if all do return n
		if stop_at_class != "" && dom.has_class(n, stop_at_class) || stop_at_node == n do return nil
	}
	return nil
}
has_parent_with_class :: proc(node: ^dom.Node, class: string, stop_at_class := "", stop_at_node: ^dom.Node = nil) -> bool {
	return find_parent_with_class(node, class, stop_at_class, stop_at_node) != nil
}

is_shadow_root :: proc(n: ^dom.Node) -> bool {return n != nil && n.kind == .Shadow_Root}
is_in_shadow_dom :: proc(n: ^dom.Node) -> bool {return get_shadow_root(n) != nil}
get_shadow_root :: proc(n: ^dom.Node) -> ^dom.Node {
	root := dom.root_node(n)
	return root if is_shadow_root(root) else nil
}

is_html_element :: proc(n: ^dom.Node) -> bool {return n != nil && n.kind == .Element && !is_svg_element(n)}
is_svg_element :: proc(n: ^dom.Node) -> bool {
	for e := n; e != nil && e.kind == .Element; e = e.parent {
		switch dom.atom_string(e.tag) {
		case "svg": return true
		case "foreignObject": return e != n ? false : true
		}
	}
	return false
}

// An input, a textarea, or an element that takes typed text itself.
is_editable_element :: proc(element: ^dom.Element) -> bool {
	switch dom.atom_string(element.tag) {
	case "input", "textarea": return true
	}
	value, ok := dom.get_attribute(element, "contenteditable")
	return ok && value != "false"
}

// Owned by the caller.
save_parents_scroll_top :: proc(node: ^dom.Element, allocator := context.allocator) -> []f64 {
	r := make([dynamic]f64, allocator)
	for n := node; n != nil && n.kind == .Element; n = n.parent do append(&r, dom.scroll_top(n))
	return r[:]
}
restore_parents_scroll_top :: proc(node: ^dom.Element, state: []f64) {
	i := 0
	for n := node; n != nil && n.kind == .Element && i < len(state); n = n.parent {
		if dom.scroll_top(n) != state[i] do dom.set_scroll_top(n, state[i])
		i += 1
	}
}

dom_show :: proc(elements: ..^dom.Element) {
	for element in elements {
		dom.style_remove(element, .Display)
		dom.remove_attribute(element, "aria-hidden")
	}
}
dom_hide :: proc(elements: ..^dom.Element) {
	for element in elements {
		dom.style_set(element, .Display, "none")
		dom.set_attribute(element, "aria-hidden", "true")
	}
}
dom_set_visibility :: proc(visible: bool, elements: ..^dom.Element) {
	if visible do dom_show(..elements)
	else do dom_hide(..elements)
}

// $('tag#id.class1.class2', attrs): `tag` defaults to div. Detached, owned by the caller.
emmet :: proc(doc: ^dom.Document, description: string, attributes: ..[2]string) -> ^dom.Element {
	end := strings.index_any(description, "#.")
	tag := description if end < 0 else description[:end]
	rest := "" if end < 0 else description[end:]
	element := dom.create_element(doc, tag if tag != "" else "div")
	if strings.has_prefix(rest, "#") {
		dot := strings.index_byte(rest, '.')
		dom.set_id(element, rest[1:] if dot < 0 else rest[1:dot])
		rest = "" if dot < 0 else rest[dot:]
	}
	if rest != "" {
		classes, _ := strings.replace_all(rest[1:], ".", " ", context.temp_allocator)
		dom.set_class_name(element, classes)
	}
	for a in attributes do dom.set_attribute(element, a[0], a[1])
	return element
}

// append(parent, $(description, attrs))
append_emmet :: proc(parent: ^dom.Node, description: string, attributes: ..[2]string) -> ^dom.Element {
	return dom.append_child(parent, emmet(parent.doc, description, ..attributes))
}

// ---- focus ----

// Fires when the focus enters or leaves `element` and its descendants. Must not move after focus_tracker_init.
Focus_Tracker :: struct {
	element:                  ^dom.Node, // borrowed; doc.window tracks the whole window
	has_focus, loosing_focus: bool,
	timeout:                  base.Timer,
	on_did_focus:             base.Emitter(struct{}),
	on_did_blur:              base.Emitter(struct{}),
	store:                    base.Disposable_Store,
}

@(private = "file")
focus_tracker_has_focus_within :: proc(element: ^dom.Node) -> bool {
	if element.kind == .Window do return dom.active_element(element.doc) != nil && dom.has_focus(element.doc)
	return is_ancestor(dom.active_element_in(dom.root_node(element)), element)
}

@(private = "file")
focus_tracker_on_focus :: proc(t: ^Focus_Tracker) {
	t.loosing_focus = false
	if t.has_focus do return
	t.has_focus = true
	base.fire(&t.on_did_focus, struct{}{})
}

@(private = "file")
focus_tracker_on_blur :: proc(t: ^Focus_Tracker) {
	if !t.has_focus do return
	t.loosing_focus = true
	base.clear_timeout(t.timeout)
	t.timeout = base.set_timeout(0, t, proc(data: rawptr) {
		self := cast(^Focus_Tracker)data
		self.timeout = 0
		if !self.loosing_focus do return
		self.loosing_focus, self.has_focus = false, false
		base.fire(&self.on_did_blur, struct{}{})
	})
}

// trackFocus(element)
focus_tracker_init :: proc(t: ^Focus_Tracker, element: ^dom.Node) {
	context.allocator = ui_heap()
	t^ = {element = element, has_focus = focus_tracker_has_focus_within(element)}
	t.store.items.allocator = ui_heap()
	base.store_add(&t.store, dom.add_listener(element, .Focus, t, proc(data: rawptr, _: ^dom.Event) {
		focus_tracker_on_focus(cast(^Focus_Tracker)data)
	}, {capture = true}))
	base.store_add(&t.store, dom.add_listener(element, .Blur, t, proc(data: rawptr, _: ^dom.Event) {
		focus_tracker_on_blur(cast(^Focus_Tracker)data)
	}, {capture = true}))
	if element.kind == .Window do return
	refresh := proc(data: rawptr, _: ^dom.Event) {focus_tracker_refresh_state(cast(^Focus_Tracker)data)}
	base.store_add(&t.store, dom.add_listener(element, .Focusin, t, refresh))
	base.store_add(&t.store, dom.add_listener(element, .Focusout, t, refresh))
}

focus_tracker_refresh_state :: proc(t: ^Focus_Tracker) {
	if focus_tracker_has_focus_within(t.element) == t.has_focus do return
	if t.has_focus do focus_tracker_on_blur(t)
	else do focus_tracker_on_focus(t)
}

focus_tracker_destroy :: proc(t: ^Focus_Tracker) {
	base.clear_timeout(t.timeout)
	base.store_destroy(&t.store)
	base.emitter_destroy(&t.on_did_focus)
	base.emitter_destroy(&t.on_did_blur)
}

// ---- modifier keys ----

Modifier_Key :: enum u8 {
	None,
	Alt,
	Ctrl,
	Shift,
	Meta,
}

Modifier_Key_Status :: struct {
	using keys:        base.Modifiers,
	last_key_pressed:  Modifier_Key,
	last_key_released: Modifier_Key,
	event:             ^dom.Event, // only during the notification; nil after a reset
}

// A singleton over all registered windows; see modifier_key_emitter_get_instance.
Modifier_Key_Emitter :: struct {
	key_status: Modifier_Key_Status,
	on_change:  base.Emitter(Modifier_Key_Status),
	windows:    base.Disposable,
	listeners:  [dynamic]Window_Listener,
}
@(private = "file")
Window_Listener :: struct {
	doc:      ^dom.Document, // may be gone: its listeners are then gone too
	listener: base.Disposable,
}
@(private = "file")
modifier_key_emitter: ^Modifier_Key_Emitter

modifier_key_emitter_get_instance :: proc() -> ^Modifier_Key_Emitter {
	if modifier_key_emitter != nil do return modifier_key_emitter
	context.allocator = ui_heap()
	m := new(Modifier_Key_Emitter)
	modifier_key_emitter = m
	m.listeners.allocator = ui_heap()
	register :: proc(data: rawptr, w: ^Registered_Code_Window) {
		m := cast(^Modifier_Key_Emitter)data
		add :: proc(m: ^Modifier_Key_Emitter, w: ^Registered_Code_Window, d: base.Disposable) {
			append(&m.listeners, Window_Listener{w.doc, d})
		}
		add(m, w, dom.add_listener(w.doc.window, .Key_Down, m, modifier_key_down, {capture = true}))
		add(m, w, dom.add_listener(w.doc.window, .Key_Up, m, modifier_key_up, {capture = true}))
		forget := proc(data: rawptr, e: ^dom.Event) {
			if e.type != .Mouse_Move || e.buttons != 0 do (cast(^Modifier_Key_Emitter)data).key_status.last_key_pressed = .None
		}
		for type in ([?]dom.Event_Type{.Mouse_Down, .Mouse_Up, .Mouse_Move}) {
			add(m, w, dom.add_listener(w.doc.body, type, m, forget, {capture = true}))
		}
		add(m, w, dom.add_listener(w.doc.window, .Blur, m, proc(data: rawptr, _: ^dom.Event) {
			modifier_key_emitter_reset_key_status(cast(^Modifier_Key_Emitter)data)
		}))
	}
	for w in get_windows() do register(m, w)
	m.windows = base.event_subscribe(on_did_register_window(), m, register)
	return m
}

// Not while a listener of the emitter runs.
modifier_key_emitter_dispose_instance :: proc() {
	m := modifier_key_emitter
	if m == nil do return
	modifier_key_emitter = nil
	base.dispose(&m.windows)
	for &l in m.listeners do if has_window(l.doc) do base.dispose(&l.listener)
	delete(m.listeners)
	base.emitter_destroy(&m.on_change)
	free(m, ui_heap())
}

modifier_key_emitter_is_modifier_pressed :: proc(m: ^Modifier_Key_Emitter) -> bool {
	k := m.key_status.keys
	return has_modifier_keys(k.ctrl_key, k.shift_key, k.alt_key, k.meta_key)
}

modifier_key_emitter_reset_key_status :: proc(m: ^Modifier_Key_Emitter) {
	m.key_status = {}
	base.fire(&m.on_change, m.key_status)
}

@(private = "file")
modifier_fire :: proc(m: ^Modifier_Key_Emitter, e: ^dom.Event) {
	status := m.key_status
	status.event = e
	base.fire(&m.on_change, status)
}

@(private = "file")
modifier_key_down :: proc(data: rawptr, e: ^dom.Event) {
	m := cast(^Modifier_Key_Emitter)data
	if e.default_prevented do return
	is_alt := e.key == "Alt"
	if is_alt && e.repeat do return // #112347
	s := &m.key_status
	switch {
	case e.alt_key && !s.alt_key: s.last_key_pressed = .Alt
	case e.ctrl_key && !s.ctrl_key: s.last_key_pressed = .Ctrl
	case e.meta_key && !s.meta_key: s.last_key_pressed = .Meta
	case e.shift_key && !s.shift_key: s.last_key_pressed = .Shift
	case !is_alt: s.last_key_pressed = .None
	case: return
	}
	s.keys = {ctrl_key = e.ctrl_key, shift_key = e.shift_key, alt_key = e.alt_key, meta_key = e.meta_key}
	if s.last_key_pressed != .None do modifier_fire(m, e)
}

@(private = "file")
modifier_key_up :: proc(data: rawptr, e: ^dom.Event) {
	m := cast(^Modifier_Key_Emitter)data
	if e.default_prevented do return
	s := &m.key_status
	switch {
	case !e.alt_key && s.alt_key: s.last_key_released = .Alt
	case !e.ctrl_key && s.ctrl_key: s.last_key_released = .Ctrl
	case !e.meta_key && s.meta_key: s.last_key_released = .Meta
	case !e.shift_key && s.shift_key: s.last_key_released = .Shift
	case: s.last_key_released = .None
	}
	if s.last_key_pressed != s.last_key_released do s.last_key_pressed = .None
	s.keys = {ctrl_key = e.ctrl_key, shift_key = e.shift_key, alt_key = e.alt_key, meta_key = e.meta_key}
	if s.last_key_released != .None do modifier_fire(m, e)
}

// ---- drag and drop ----

// `drag_duration` is in milliseconds. All callbacks are optional.
Drag_And_Drop_Observer_Callbacks :: struct {
	on_drag_enter: proc(data: rawptr, e: ^dom.Event),
	on_drag_leave: proc(data: rawptr, e: ^dom.Event),
	on_drop:       proc(data: rawptr, e: ^dom.Event),
	on_drag_end:   proc(data: rawptr, e: ^dom.Event),
	on_drag_start: proc(data: rawptr, e: ^dom.Event),
	on_drag:       proc(data: rawptr, e: ^dom.Event),
	on_drag_over:  proc(data: rawptr, e: ^dom.Event, drag_duration: f64),
}

// Hides the repeated enter and leave events that child elements cause. Must not move after init.
Drag_And_Drop_Observer :: struct {
	data:            rawptr,
	callbacks:       Drag_And_Drop_Observer_Callbacks,
	counter:         int,
	drag_start_time: f64,
	store:           base.Disposable_Store,
}

drag_and_drop_observer_init :: proc(o: ^Drag_And_Drop_Observer, element: ^dom.Element, data: rawptr, callbacks: Drag_And_Drop_Observer_Callbacks) {
	o^ = {data = data, callbacks = callbacks}
	o.store.items.allocator = ui_heap()
	for type in ([?]dom.Event_Type{.Drag_Start, .Drag, .Drag_Enter, .Drag_Over, .Drag_Leave, .Drag_End, .Drop}) {
		base.store_add(&o.store, dom.add_listener(element, type, o, proc(data: rawptr, e: ^dom.Event) {
			self := cast(^Drag_And_Drop_Observer)data
			c := self.callbacks
			call := proc(self: ^Drag_And_Drop_Observer, f: proc(data: rawptr, e: ^dom.Event), e: ^dom.Event) {if f != nil do f(self.data, e)}
			#partial switch e.type {
			case .Drag_Start: call(self, c.on_drag_start, e)
			case .Drag: call(self, c.on_drag, e)
			case .Drag_Enter:
				self.counter += 1
				self.drag_start_time = e.time
				call(self, c.on_drag_enter, e)
			case .Drag_Over:
				dom.prevent_default(e) // needed so that the drop event fires
				if c.on_drag_over != nil do c.on_drag_over(self.data, e, e.time - self.drag_start_time)
			case .Drag_Leave:
				self.counter -= 1
				if self.counter == 0 {
					self.drag_start_time = 0
					call(self, c.on_drag_leave, e)
				}
			case .Drag_End:
				drag_and_drop_observer_reset(self)
				call(self, c.on_drag_end, e)
			case .Drop:
				drag_and_drop_observer_reset(self)
				call(self, c.on_drop, e)
			}
		}))
	}
}

// Resets tracking when a nested drop target consumes the end of a drag.
drag_and_drop_observer_reset :: proc(o: ^Drag_And_Drop_Observer) {o.counter, o.drag_start_time = 0, 0}
drag_and_drop_observer_destroy :: proc(o: ^Drag_And_Drop_Observer) {base.store_destroy(&o.store)}

// ---- safe triangle ----

// The area between a point and an element, to keep a hover or submenu open while the pointer travels to it.
Safe_Triangle :: struct {
	origin_x, origin_y: f64,
	points:             [4][2]f64,
}

safe_triangle_create :: proc(origin_x, origin_y: f64, target: ^dom.Element) -> Safe_Triangle {
	b := dom.get_bounding_client_rect(target)
	l, t, r, d := math.trunc(b.x), math.trunc(b.y), math.trunc(b.x + b.w), math.trunc(b.y + b.h)
	return {origin_x, origin_y, {{l, t}, {r, t}, {l, d}, {r, d}}}
}

safe_triangle_contains :: proc(s: ^Safe_Triangle, x, y: f64) -> bool {
	for i in 0 ..< 4 {
		p, q := s.points[i], s.points[(i + 1) % 4]
		if base.is_point_within_triangle(x, y, s.origin_x, s.origin_y, p.x, p.y, q.x, q.y) do return true
	}
	return false
}
