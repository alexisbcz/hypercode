// Events: types, listeners, capture and bubble dispatch through shadow trees, and queued events.
package dom

import "core:slice"
import "hc:base"
import "hc:gfx"

Event_Type :: enum u8 {
	Custom, // see Event.custom
	Click, Dblclick, Auxclick, Contextmenu,
	Mouse_Down, Mouse_Up, Mouse_Move, Mouse_Over, Mouse_Out, Mouse_Enter, Mouse_Leave,
	Pointer_Down, Pointer_Up, Pointer_Move, Pointer_Over, Pointer_Out, Pointer_Enter, Pointer_Leave, Pointer_Cancel,
	Got_Pointer_Capture, Lost_Pointer_Capture,
	Wheel, Scroll,
	Key_Down, Key_Up, Before_Input, Input, Change, Select, Selection_Change,
	Composition_Start, Composition_Update, Composition_End,
	Focus, Blur, Focusin, Focusout,
	Copy, Cut, Paste,
	Drag_Start, Drag, Drag_Enter, Drag_Over, Drag_Leave, Drop, Drag_End,
	Transition_Run, Transition_Start, Transition_End, Transition_Cancel,
	Animation_Start, Animation_Iteration, Animation_End, Animation_Cancel,
	Resize, Media_Change, Slot_Change, Toggle,
	Visibility_Change, // on doc.root, bubbles to doc.window; read doc.hidden
}

Phase :: enum u8 { None, Capture, Target, Bubble }

// One struct for every event; the fields that a type does not use are zero. Borrowed: valid during the callback only.
Event :: struct {
	type:            Event_Type,
	custom:          Atom,
	phase:           Phase,
	bubbles, cancelable, composed: bool, // filled from the type unless `init` is set
	init:            bool,
	default_prevented: bool,
	stopped, stopped_now: bool,
	target:          ^Node, // retargeted for the listener's tree
	current_target:  ^Node,
	related_target:  ^Node,
	time:            f64, // like performance.now()
	trusted:         bool, // from the user
	// keyboard and modifiers
	mods:            gfx.Modifiers,
	ctrl_key, shift_key, alt_key, meta_key: bool,
	key, code:       string,
	key_unmodified, key_shifted: string,
	repeat:          bool,
	is_composing:    bool,
	// mouse and pointer
	client_x, client_y: f64,
	movement_x, movement_y: f64,
	button:          int, // 0 left, 1 middle, 2 right, 3 back, 4 forward
	buttons:         int, // bit 0 left, 1 right, 2 middle, 3 back, 4 forward
	detail:          int, // click count
	pointer_id:      int,
	delta_x, delta_y: f64, // pixels
	precise, momentum: bool, // wheel: trackpad, inertia
	// text
	input_type:      string, // "insertText", "deleteContentBackward", ...
	data:            string16,
	selection_start, selection_length: int, // inside `data` while composing
	transfer:        ^Data_Transfer, // clipboard and drag events
	// transitions and animations
	prop:            Prop,
	animation_name:  Atom,
	elapsed_time:    f64, // seconds
	user:            rawptr, // CustomEvent.detail
	path:            []^Node, // composedPath(), innermost first
	real_target:     ^Node,
}

Listener_Options :: struct { capture, once, passive: bool }

@(private)
Listener_Entry :: struct {
	id:      u64,
	data:    rawptr,
	call:    proc(data: rawptr, e: ^Event),
	custom:  Atom,
	type:    Event_Type,
	options: Listener_Options,
}

@(private)
Queued_Event :: struct { node: ^Node, e: Event }

// node.addEventListener. `data` is passed to the callback and not owned. Dispose the result to remove the listener;
// listeners also end with their node. Use doc.window for window-level listeners and doc.root for document-level ones.
add_listener :: proc(n: ^Node, type: Event_Type, data: rawptr, call: proc(data: rawptr, e: ^Event), options := Listener_Options{}) -> base.Disposable {
	return listen(n, Listener_Entry{type = type, data = data, call = call, options = options})
}

// Listener for an application-defined event name.
add_custom_listener :: proc(n: ^Node, name: string, data: rawptr, call: proc(data: rawptr, e: ^Event), options := Listener_Options{}) -> base.Disposable {
	return listen(n, Listener_Entry{type = .Custom, custom = atom(name), data = data, call = call, options = options})
}

@(private = "file")
listen :: proc(n: ^Node, entry: Listener_Entry) -> base.Disposable {
	d := n.doc
	d.next_listener += 1
	e := entry
	e.id = d.next_listener
	append(&rare_get(n).listeners, e)
	d.listeners[e.id] = n
	return {d, e.id, proc(data: rawptr, id: u64) {
		doc := (^Document)(data)
		node, ok := doc.listeners[id]
		if !ok do return
		delete_key(&doc.listeners, id)
		for l, i in node.rare.listeners do if l.id == id {
			ordered_remove(&node.rare.listeners, i)
			return
		}
	}}
}

prevent_default :: proc(e: ^Event) {if e.cancelable do e.default_prevented = true}
stop_propagation :: proc(e: ^Event) {e.stopped = true}
stop_immediate_propagation :: proc(e: ^Event) {e.stopped, e.stopped_now = true, true}

@(private = "file")
type_flags :: proc(t: Event_Type) -> (bubbles, cancelable, composed: bool) {
	#partial switch t {
	case .Mouse_Enter, .Mouse_Leave, .Pointer_Enter, .Pointer_Leave: return false, false, false
	case .Focus, .Blur: return false, false, true
	case .Focusin, .Focusout: return true, false, true
	case .Scroll, .Resize, .Media_Change, .Selection_Change, .Toggle: return false, false, false
	case .Slot_Change, .Change, .Select, .Visibility_Change: return true, false, false
	case .Input, .Composition_Update, .Composition_End, .Got_Pointer_Capture, .Lost_Pointer_Capture, .Pointer_Cancel: return true, false, true
	case .Transition_Run, .Transition_Start, .Transition_End, .Transition_Cancel, .Animation_Start, .Animation_Iteration, .Animation_End, .Animation_Cancel:
		return true, false, false
	case .Drag_Leave, .Drag_End: return true, false, true
	case .Custom: return false, false, false
	}
	return true, true, true
}

// The next node of an event path: through slots and shadow roots.
@(private)
path_parent :: proc(n: ^Node) -> ^Node {
	if n.kind == .Shadow_Root do return n.rare.host
	if n.rare != nil && n.rare.slot != nil do return n.rare.slot
	return n.parent
}

// What `target` looks like from the tree of `from`.
@(private = "file")
retarget :: proc(target, from: ^Node) -> ^Node {
	t := target
	for t != nil {
		root := root_node(t)
		if root.kind != .Shadow_Root do return t
		if from.kind != .Window && contains_composed(root, from) do return t
		t = root.rare.host
	}
	return t
}

// node.dispatchEvent(event). Returns false when the default was prevented.
dispatch :: proc(n: ^Node, e: ^Event) -> bool {
	d := n.doc
	if .Destroyed in n.flags do return true
	if !e.init do e.bubbles, e.cancelable, e.composed = type_flags(e.type)
	if e.time == 0 do e.time = now_ms(d)
	e.ctrl_key, e.shift_key, e.alt_key, e.meta_key = .Ctrl in e.mods, .Shift in e.mods, .Alt in e.mods, .Meta in e.mods
	d.busy += 1
	defer {
		d.busy -= 1
		graveyard_sweep(d)
	}
	path := make([dynamic]^Node, 0, 32, context.temp_allocator)
	root := root_node(n)
	for p := n; p != nil; p = path_parent(p) {
		append(&path, p)
		if p.kind == .Shadow_Root && !e.composed && p == root do break
		if p.kind == .Document {
			append(&path, d.window)
			break
		}
	}
	e.path = path[:]
	e.real_target = n
	related := e.related_target
	invoke :: proc(e: ^Event, n, related: ^Node, phase: Phase) {
		if .Destroyed in n.flags || n.rare == nil || len(n.rare.listeners) == 0 do return
		d := n.doc
		e.phase = phase
		e.current_target = n
		e.target = retarget(e.real_target, n)
		e.related_target = related == nil ? nil : retarget(related, n)
		list := slice.clone(n.rare.listeners[:], context.temp_allocator)
		for l in list {
			if l.type != e.type || l.custom != e.custom do continue
			if phase == .Capture && !l.options.capture || phase == .Bubble && l.options.capture do continue
			if l.id not_in d.listeners do continue // removed by an earlier listener
			if l.options.once {
				remove_listener(d, l.id)
			}
			prevented := e.default_prevented
			l.call(l.data, e)
			if l.options.passive do e.default_prevented = prevented
			if e.stopped_now do return
		}
	}
	// At the target, capturing listeners run first.
	for i := len(path) - 1; i > 0 && !e.stopped; i -= 1 {
		// A host is a target too, seen from outside of its shadow tree.
		invoke(e, path[i], related, .Capture)
	}
	if !e.stopped do invoke_target(e, path[0], related, invoke)
	for i := 1; i < len(path) && !e.stopped; i += 1 {
		if !e.bubbles && !(path[i].rare != nil && path[i].rare.shadow != nil && retarget(n, path[i]) == path[i]) do continue
		invoke(e, path[i], related, .Bubble)
	}
	e.phase = .None
	e.current_target = nil
	e.target = retarget(n, d.root)
	return !e.default_prevented
}

@(private = "file")
invoke_target :: proc(e: ^Event, n, related: ^Node, invoke: proc(e: ^Event, n, related: ^Node, phase: Phase)) {
	invoke(e, n, related, .Capture)
	if !e.stopped_now && !e.stopped do invoke(e, n, related, .Bubble)
}

@(private = "file")
remove_listener :: proc(d: ^Document, id: u64) {
	n, ok := d.listeners[id]
	if !ok do return
	delete_key(&d.listeners, id)
	for l, i in n.rare.listeners do if l.id == id {
		ordered_remove(&n.rare.listeners, i)
		return
	}
}

// new CustomEvent(name, {detail, bubbles, cancelable, composed}) + dispatchEvent.
dispatch_custom :: proc(n: ^Node, name: string, user: rawptr = nil, bubbles := false, cancelable := false, composed := false) -> bool {
	e := Event{type = .Custom, custom = atom(name), user = user, init = true, bubbles = bubbles, cancelable = cancelable, composed = composed}
	ok := dispatch(n, &e)
	checkpoint(n.doc)
	return ok
}

// el.click()
click :: proc(el: ^Element) {
	e := Event{type = .Click, detail = 1}
	if .Disabled in el.state do return
	if dispatch(el, &e) do click_default(el)
	checkpoint(el.doc)
}

// Delivers the event before the next frame, or after the running callback. Repeated scroll events are merged.
@(private)
queue_event :: proc(n: ^Node, type: Event_Type) {
	d := n.doc
	for q in d.event_queue do if q.node == n && q.e.type == type do return
	append(&d.event_queue, Queued_Event{n, Event{type = type, trusted = true}})
	request_frame(d)
}

@(private)
queue_full_event :: proc(n: ^Node, e: Event) {
	append(&n.doc.event_queue, Queued_Event{n, e})
	request_frame(n.doc)
}

@(private)
events_flush :: proc(d: ^Document) {
	for len(d.event_queue) > 0 {
		q := d.event_queue[0]
		ordered_remove(&d.event_queue, 0)
		if q.node == nil do continue
		dispatch(q.node, &q.e)
	}
}

// ---- helpers for listeners ----

// Position relative to the padding edge of the target: MouseEvent.offsetX / offsetY.
event_offset :: proc(e: ^Event) -> (x, y: f64) {
	t := e.target
	if t == nil || t.kind != .Element do return e.client_x, e.client_y
	inv, ok := matrix_invert(viewport_matrix(t))
	if !ok do return
	x, y = matrix_apply(inv, e.client_x, e.client_y)
	return x - t.bord[3], y - t.bord[0]
}

// KeyboardEvent.location: 1 left, 2 right, 3 numpad.
event_key_location :: proc(e: ^Event) -> int {
	c := e.code
	n := len(c)
	if n > 6 && c[:6] == "Numpad" do return 3
	switch c {
	case "ShiftLeft", "ControlLeft", "AltLeft", "MetaLeft": return 1
	case "ShiftRight", "ControlRight", "AltRight", "MetaRight": return 2
	}
	return 0
}
