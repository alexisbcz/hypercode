// Ported from vscode/src/vs/base/browser/ui/sash/{sash.ts,sash.css} (MIT)
// The usually invisible line between two components, dragged to resize them. Without touch support.
package base_ui

import "core:strings"
import "hc:base"
import "hc:dom"

SASH_CSS :: `
:root {
	--vscode-sash-size: 4px;
	--vscode-sash-hover-size: 4px;
}

.monaco-sash {
	position: absolute;
	z-index: 35;
	touch-action: none;
}

.monaco-sash.disabled {
	pointer-events: none;
}

.monaco-sash.mac.vertical {
	cursor: col-resize;
}

.monaco-sash.vertical.minimum {
	cursor: e-resize;
}

.monaco-sash.vertical.maximum {
	cursor: w-resize;
}

.monaco-sash.mac.horizontal {
	cursor: row-resize;
}

.monaco-sash.horizontal.minimum {
	cursor: s-resize;
}

.monaco-sash.horizontal.maximum {
	cursor: n-resize;
}

.monaco-sash.disabled {
	cursor: default !important;
	pointer-events: none !important;
}

.monaco-sash.vertical {
	cursor: ew-resize;
	top: 0;
	width: var(--vscode-sash-size);
	height: 100%;
}

.monaco-sash.horizontal {
	cursor: ns-resize;
	left: 0;
	width: 100%;
	height: var(--vscode-sash-size);
}

.monaco-sash:not(.disabled) > .orthogonal-drag-handle {
	content: " ";
	height: calc(var(--vscode-sash-size) * 2);
	width: calc(var(--vscode-sash-size) * 2);
	z-index: 100;
	display: block;
	cursor: all-scroll;
	position: absolute;
}

.monaco-sash.horizontal.orthogonal-edge-north:not(.disabled)
	> .orthogonal-drag-handle.start,
.monaco-sash.horizontal.orthogonal-edge-south:not(.disabled)
	> .orthogonal-drag-handle.end {
	cursor: nwse-resize;
}

.monaco-sash.horizontal.orthogonal-edge-north:not(.disabled)
	> .orthogonal-drag-handle.end,
.monaco-sash.horizontal.orthogonal-edge-south:not(.disabled)
	> .orthogonal-drag-handle.start {
	cursor: nesw-resize;
}

.monaco-sash.vertical > .orthogonal-drag-handle.start {
	left: calc(var(--vscode-sash-size) * -0.5);
	top: calc(var(--vscode-sash-size) * -1);
}
.monaco-sash.vertical > .orthogonal-drag-handle.end {
	left: calc(var(--vscode-sash-size) * -0.5);
	bottom: calc(var(--vscode-sash-size) * -1);
}
.monaco-sash.horizontal > .orthogonal-drag-handle.start {
	top: calc(var(--vscode-sash-size) * -0.5);
	left: calc(var(--vscode-sash-size) * -1);
}
.monaco-sash.horizontal > .orthogonal-drag-handle.end {
	top: calc(var(--vscode-sash-size) * -0.5);
	right: calc(var(--vscode-sash-size) * -1);
}

.monaco-sash:before {
	content: '';
	pointer-events: none;
	position: absolute;
	width: 100%;
	height: 100%;
	background: transparent;
}

.monaco-enable-motion .monaco-sash:before {
	transition: background-color 0.1s ease-out;
}

.monaco-sash.hover:before,
.monaco-sash.active:before {
	background: var(--vscode-sash-hoverBorder);
}

.monaco-sash.vertical:before {
	width: var(--vscode-sash-hover-size);
	left: calc(50% - (var(--vscode-sash-hover-size) / 2));
}

.monaco-sash.horizontal:before {
	height: var(--vscode-sash-hover-size);
	top: calc(50% - (var(--vscode-sash-hover-size) / 2));
}

.pointer-events-disabled {
	pointer-events: none !important;
}

`

@(init, private = "file")
register :: proc "contextless" () {register_widget_css("sash", SASH_CSS)}

Orientation :: enum u8 {
	Vertical,
	Horizontal,
}

Sash_State :: enum u8 {
	Disabled,
	At_Minimum, // can only move down or to the right; changes the mouse cursor
	At_Maximum, // can only move up or to the left
	Enabled,
}

Orthogonal_Edge :: enum u8 {
	None,
	North,
	South,
	East,
	West,
}

// IVerticalSashLayoutProvider and IHorizontalSashLayoutProvider. For a vertical sash: left, top and height; for a horizontal one: top,
// left and width. `get_start` and `get_length` are optional: then the sash is as long as its container.
Sash_Layout_Provider :: struct {
	data:         rawptr,
	get_position: proc(data: rawptr, sash: ^Sash) -> f64,
	get_start:    proc(data: rawptr, sash: ^Sash) -> f64,
	get_length:   proc(data: rawptr, sash: ^Sash) -> f64,
}

Sash_Event :: struct {
	start_x, current_x, start_y, current_y: f64,
	alt_key:                                bool, // when the drag started
}

Boundary_Sashes :: struct {
	top, right, bottom, left: ^Sash,
}

Sash_Options :: struct {
	orientation:           Orientation,
	size:                  Maybe(f64), // across; default: the global size
	// Perpendicular sashes at the start (left, top) and at the end, for dragging both from the corner. Borrowed: they must outlive
	// this sash or be unset before.
	orthogonal_start_sash: ^Sash,
	orthogonal_end_sash:   ^Sash,
	orthogonal_edge:       Orthogonal_Edge, // a hint for the mouse cursor at the corners
}

@(private = "file")
global_size: f64 = 4
@(private = "file")
on_did_change_global_size: base.Emitter(f64)
@(private = "file")
global_hover_delay: f64 = 300

set_global_sash_size :: proc(size: f64) {
	global_size = size
	base.fire(&on_did_change_global_size, size)
}
// In milliseconds.
set_global_hover_delay :: proc(delay: f64) {global_hover_delay = delay}

@(private = "file")
Class_Lease :: struct {
	name:              string, // owned
	count:             int,
	remove_on_release: bool,
}

// At one end of the sash.
@(private = "file")
Orthogonal :: struct {
	owner:       ^Sash,
	sash:        ^Sash,
	enablement:  base.Disposable,
	drag_handle: ^dom.Element, // nil while `sash` is disabled
}

// On the heap. Listeners of on_did_start must not destroy it.
Sash :: struct {
	el:                       ^dom.Element, // retained
	layout_provider:          Sash_Layout_Provider,
	orientation:              Orientation,
	size:                     f64,
	hover_timer:              base.Timeout_Timer,
	state:                    Sash_State, // set it with sash_set_state
	class_name_leases:        [dynamic]Class_Lease,
	orthogonal_start:         Orthogonal, // set with sash_set_orthogonal_start_sash
	orthogonal_end:           Orthogonal,
	linked_sash:              ^Sash, // gets the same drags, hovers and resets; for 2x2 grids. Borrowed.
	disposables:              base.Disposable_Store,
	// the running drag
	is_dragging:              bool,
	is_multisash_resize:      bool,
	start_x, start_y:         f64,
	alt_key:                  bool,
	drag_move, drag_up:       base.Disposable,
	cursor_sheet:             ^dom.Sheet,
	drag_owner:               ^Sash, // the sash under the pointer, if this one only takes part
	drag_participants:        [dynamic]^Sash,
	on_did_enablement_change: base.Emitter(Sash_State),
	on_did_start:             base.Emitter(Sash_Event),
	on_did_change:            base.Emitter(Sash_Event),
	on_did_reset:             base.Emitter(struct{}), // double click
	on_did_end:               base.Emitter(struct{}),
}

sash_create :: proc(container: ^dom.Element, layout_provider: Sash_Layout_Provider, options: Sash_Options) -> ^Sash {
	context.allocator = ui_heap()
	s := new(Sash)
	s.disposables.items.allocator, s.class_name_leases.allocator, s.drag_participants.allocator = ui_heap(), ui_heap(), ui_heap()
	s.layout_provider, s.orientation, s.state = layout_provider, options.orientation, .Enabled
	s.orthogonal_start.owner, s.orthogonal_end.owner = s, s
	s.el = dom.node_retain(append_emmet(container, ".monaco-sash"))
	switch options.orthogonal_edge {
	case .None:
	case .North: dom.add_class(s.el, "orthogonal-edge-north")
	case .South: dom.add_class(s.el, "orthogonal-edge-south")
	case .East: dom.add_class(s.el, "orthogonal-edge-east")
	case .West: dom.add_class(s.el, "orthogonal-edge-west")
	}
	if base.IS_MACINTOSH do dom.add_class(s.el, "mac")

	add :: proc(s: ^Sash, type: dom.Event_Type, call: proc(data: rawptr, e: ^dom.Event)) {
		base.store_add(&s.disposables, dom.add_listener(s.el, type, s, call))
	}
	add(s, .Mouse_Down, proc(data: rawptr, e: ^dom.Event) {
		start: Pointer_Start
		start.owner = cast(^Sash)data
		on_pointer_start(start.owner, e, &start)
	})
	add(s, .Dblclick, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Sash)data
		if orthogonal := get_orthogonal_sash(self, e); orthogonal != nil do base.fire(&orthogonal.on_did_reset, struct{}{})
		if self.linked_sash != nil do base.fire(&self.linked_sash.on_did_reset, struct{}{})
		base.fire(&self.on_did_reset, struct{}{})
	})
	add(s, .Mouse_Enter, proc(data: rawptr, _: ^dom.Event) {on_mouse_enter(cast(^Sash)data)})
	add(s, .Mouse_Leave, proc(data: rawptr, _: ^dom.Event) {on_mouse_leave(cast(^Sash)data)})

	if size, ok := options.size.?; ok {
		s.size = size
		dom.style_set_px(s.el, .Width if s.orientation == .Vertical else .Height, size)
	} else {
		s.size = global_size
		base.store_add(&s.disposables, base.subscribe(&on_did_change_global_size, s, proc(data: rawptr, size: f64) {
			self := cast(^Sash)data
			self.size = size
			sash_layout(self)
		}))
	}
	sash_set_orthogonal_start_sash(s, options.orthogonal_start_sash)
	sash_set_orthogonal_end_sash(s, options.orthogonal_end_sash)
	dom.add_class(s.el, "horizontal" if s.orientation == .Horizontal else "vertical")
	sash_layout(s)
	return s
}

sash_destroy :: proc(s: ^Sash) {
	clear_drag(s)
	base.timeout_timer_destroy(&s.hover_timer)
	base.store_destroy(&s.disposables)
	set_orthogonal(&s.orthogonal_start, nil, "")
	set_orthogonal(&s.orthogonal_end, nil, "")
	base.emitter_destroy(&s.on_did_enablement_change)
	base.emitter_destroy(&s.on_did_start)
	base.emitter_destroy(&s.on_did_change)
	base.emitter_destroy(&s.on_did_reset)
	base.emitter_destroy(&s.on_did_end)
	for lease in s.class_name_leases do delete(lease.name, ui_heap())
	delete(s.class_name_leases)
	delete(s.drag_participants)
	ui_release_node(cast(^^dom.Node)&s.el)
	free(s, ui_heap())
}

sash_set_state :: proc(s: ^Sash, state: Sash_State) {
	if s.state == state do return
	dom.toggle_class(s.el, "disabled", state == .Disabled)
	dom.toggle_class(s.el, "minimum", state == .At_Minimum)
	dom.toggle_class(s.el, "maximum", state == .At_Maximum)
	s.state = state
	if s.is_dragging && !s.is_multisash_resize do update_cursor(s)
	base.fire(&s.on_did_enablement_change, state)
}

// Adds a CSS class for the lifetime of the returned disposable. Dispose it before the sash is destroyed.
sash_add_class :: proc(s: ^Sash, class_name: string) -> base.Disposable {
	Release :: struct {
		sash: ^Sash,
		name: string,
	}
	found := false
	for &lease in s.class_name_leases do if lease.name == class_name {
		lease.count += 1
		found = true
	}
	if !found {
		append(&s.class_name_leases, Class_Lease{strings.clone(class_name, ui_heap()), 1, !dom.has_class(s.el, class_name)})
		dom.add_class(s.el, class_name)
	}
	release := new(Release, ui_heap())
	release^ = {s, strings.clone(class_name, ui_heap())}
	return base.to_disposable(release, proc(data: rawptr) {
		r := cast(^Release)data
		for &lease, i in r.sash.class_name_leases do if lease.name == r.name {
			lease.count -= 1
			if lease.count == 0 {
				if lease.remove_on_release do dom.remove_class(r.sash.el, r.name)
				delete(lease.name, ui_heap())
				ordered_remove(&r.sash.class_name_leases, i)
			}
			break
		}
		delete(r.name, ui_heap())
		free(r, ui_heap())
	})
}

sash_set_orthogonal_start_sash :: proc(s, sash: ^Sash) {set_orthogonal(&s.orthogonal_start, sash, ".orthogonal-drag-handle.start")}
sash_set_orthogonal_end_sash :: proc(s, sash: ^Sash) {set_orthogonal(&s.orthogonal_end, sash, ".orthogonal-drag-handle.end")}

@(private = "file")
set_orthogonal :: proc(o: ^Orthogonal, sash: ^Sash, handle: string) {
	if o.sash == sash do return
	remove_drag_handle(o)
	base.dispose(&o.enablement)
	o.sash = sash
	if sash == nil do return
	o.enablement = base.subscribe(&sash.on_did_enablement_change, o, proc(data: rawptr, _: Sash_State) {
		self := cast(^Orthogonal)data
		update_drag_handle(self, ".orthogonal-drag-handle.start" if self == &self.owner.orthogonal_start else ".orthogonal-drag-handle.end")
	})
	update_drag_handle(o, handle)
}

@(private = "file")
remove_drag_handle :: proc(o: ^Orthogonal) {
	if o.drag_handle != nil do dom.destroy(o.drag_handle)
	o.drag_handle = nil
}

@(private = "file")
update_drag_handle :: proc(o: ^Orthogonal, description: string) {
	remove_drag_handle(o)
	if o.sash.state == .Disabled do return
	o.drag_handle = append_emmet(o.owner.el, description)
	dom.add_listener(o.drag_handle, .Mouse_Enter, o.sash, proc(data: rawptr, _: ^dom.Event) {on_mouse_enter(cast(^Sash)data)})
	dom.add_listener(o.drag_handle, .Mouse_Leave, o.sash, proc(data: rawptr, _: ^dom.Event) {on_mouse_leave(cast(^Sash)data)})
}

@(private = "file")
get_orthogonal_sash :: proc(s: ^Sash, e: ^dom.Event) -> ^Sash {
	if e.target == nil || e.target.kind != .Element || !dom.has_class(e.target, "orthogonal-drag-handle") do return nil
	return s.orthogonal_start.sash if dom.has_class(e.target, "start") else s.orthogonal_end.sash
}

// Shared by all sashes that one press starts.
@(private = "file")
Pointer_Start :: struct {
	owner:                       ^Sash,
	orthogonal_done, linked_done: bool,
}

@(private = "file")
on_pointer_start :: proc(s: ^Sash, e: ^dom.Event, start: ^Pointer_Start) {
	dom.prevent_default(e)
	is_multisash_resize := false
	if !start.orthogonal_done {
		if orthogonal := get_orthogonal_sash(s, e); orthogonal != nil {
			is_multisash_resize = true
			start.orthogonal_done = true
			on_pointer_start(orthogonal, e, start)
		}
	}
	if s.linked_sash != nil && !start.linked_done {
		start.linked_done = true
		on_pointer_start(s.linked_sash, e, start)
	}
	if s.state == .Disabled do return

	clear_drag(s) // a drag that never ended
	s.is_dragging, s.is_multisash_resize = true, is_multisash_resize
	s.start_x, s.start_y, s.alt_key = e.client_x, e.client_y, e.alt_key
	// Orthogonal and linked sashes join this drag, so the sash that owns it ends their drags
	if s != start.owner {
		s.drag_owner = start.owner
		append(&start.owner.drag_participants, s)
	}
	dom.add_class(s.el, "active")
	base.fire(&s.on_did_start, Sash_Event{s.start_x, s.start_x, s.start_y, s.start_y, s.alt_key})

	// fix https://github.com/microsoft/vscode/issues/21675
	s.cursor_sheet = create_style_sheet(s.el)
	update_cursor(s)
	window := s.el.doc.window
	s.drag_move = dom.add_listener(window, .Mouse_Move, s, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Sash)data
		dom.prevent_default(e)
		base.fire(&self.on_did_change, Sash_Event{self.start_x, e.client_x, self.start_y, e.client_y, self.alt_key})
	})
	s.drag_up = dom.add_listener(window, .Mouse_Up, s, proc(data: rawptr, e: ^dom.Event) {
		dom.prevent_default(e)
		end_drag(cast(^Sash)data)
	})
}

@(private = "file")
update_cursor :: proc(s: ^Sash) {
	if s.cursor_sheet == nil do return
	cursor: string
	switch {
	case s.is_multisash_resize: cursor = "* { cursor: all-scroll !important; }"
	case s.orientation == .Horizontal && s.state == .At_Minimum: cursor = "* { cursor: s-resize !important; }"
	case s.orientation == .Horizontal && s.state == .At_Maximum: cursor = "* { cursor: n-resize !important; }"
	case s.orientation == .Horizontal: cursor = "* { cursor: row-resize !important; }" when base.IS_MACINTOSH else "* { cursor: ns-resize !important; }"
	case s.state == .At_Minimum: cursor = "* { cursor: e-resize !important; }"
	case s.state == .At_Maximum: cursor = "* { cursor: w-resize !important; }"
	case: cursor = "* { cursor: col-resize !important; }" when base.IS_MACINTOSH else "* { cursor: ew-resize !important; }"
	}
	dom.sheet_set_text(s.cursor_sheet, cursor)
}

@(private = "file")
end_drag :: proc(s: ^Sash) {
	if !s.is_dragging do return
	dom.remove_class(s.el, "active")
	clear_drag(s)
	base.fire(&s.on_did_end, struct{}{}) // last: a listener may destroy the sash
}

@(private = "file")
clear_drag :: proc(s: ^Sash) {
	if !s.is_dragging do return
	s.is_dragging = false
	base.dispose(&s.drag_move)
	base.dispose(&s.drag_up)
	if s.cursor_sheet != nil do destroy_style_sheet(s.cursor_sheet)
	s.cursor_sheet = nil
	if s.drag_owner != nil {
		for p, i in s.drag_owner.drag_participants do if p == s {
			ordered_remove(&s.drag_owner.drag_participants, i)
			break
		}
		s.drag_owner = nil
	}
	// When this sash is destroyed mid-drag, the others would otherwise never end
	for len(s.drag_participants) > 0 {
		participant := s.drag_participants[0]
		ordered_remove(&s.drag_participants, 0)
		participant.drag_owner = nil
		end_drag(participant)
	}
}

@(private = "file")
on_mouse_enter :: proc(s: ^Sash, from_linked_sash := false) {
	if dom.has_class(s.el, "active") {
		base.timeout_timer_cancel(&s.hover_timer)
		dom.add_class(s.el, "hover")
	} else {
		base.timeout_timer_cancel_and_set(&s.hover_timer, s, proc(data: rawptr) {
			dom.add_class((cast(^Sash)data).el, "hover")
		}, global_hover_delay)
	}
	if !from_linked_sash && s.linked_sash != nil do on_mouse_enter(s.linked_sash, true)
}

@(private = "file")
on_mouse_leave :: proc(s: ^Sash, from_linked_sash := false) {
	base.timeout_timer_cancel(&s.hover_timer)
	dom.remove_class(s.el, "hover")
	if !from_linked_sash && s.linked_sash != nil do on_mouse_leave(s.linked_sash, true)
}

// Stops the hover effect, for when a parent component is hidden under the pointer.
sash_clear_sash_hover_state :: proc(s: ^Sash) {on_mouse_leave(s)}

// Positions the sash with its layout provider.
sash_layout :: proc(s: ^Sash) {
	p := &s.layout_provider
	vertical := s.orientation == .Vertical
	dom.style_set_px(s.el, .Left if vertical else .Top, p.get_position(p.data, s) - s.size / 2)
	if p.get_start != nil do dom.style_set_px(s.el, .Top if vertical else .Left, p.get_start(p.data, s))
	if p.get_length != nil do dom.style_set_px(s.el, .Height if vertical else .Width, p.get_length(p.data, s))
}
