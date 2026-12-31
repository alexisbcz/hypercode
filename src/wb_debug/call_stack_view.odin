// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/callStackView.ts (MIT).
// The view "Call Stack": sessions, their threads and the stack frames of those that stand still. Levels with a single entry are left out.
package wb_debug

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dap"
import "hc:dom"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

@(private)
CALL_STACK_VIEW :: "workbench.debug.callStackView"

@(private = "file")
Item_Kind :: enum u8 {
	Session,
	Thread,
	Frame,
	Hidden, // several frames of no interest
	More, // frames that are not loaded
	Problem,
}

@(private = "file")
Item :: struct {
	kind:        Item_Kind,
	object:      Handle, // the first frame of Hidden, the thread of More and Problem
	count:       int,
}

@(private)
Call_Stack_View :: struct {
	d:       ^Debug,
	view:    ^wb.View,
	host:    ^dom.Element, // retained
	tree:    ^Debug_Tree,
	items:   [dynamic]Item,
	shown:   map[string]struct{}, // groups of hidden frames that the user opened; owned
	timer:   base.Timer,
	visible: bool,
	stale:   bool,
	focus:   base_ui.Focus_Tracker,
	store:   base.Disposable_Store,
}

@(private)
call_stack_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	d := debug_of(w)
	v := wb.sh_new(Call_Stack_View)
	v.d, v.view, v.stale = d, view, true
	v.items.allocator, v.shown.allocator, v.store.items.allocator = heap(), heap(), heap()
	d.views.call_stack = v
	v.host = wb.sh_element(w.doc, "debug-pane")
	dom.append_child(view.body, v.host)
	v.tree = debug_tree_create(w, v.host, {
		label = "Debug Call Stack",
		data = v, fill = fill, tooltip = tooltip, actions = actions, on_action = on_action, on_activate = on_activate, on_menu = on_menu,
		icon = proc(data: rawptr, node: int) -> trees.Remapped_Icon {
			v := (^Call_Stack_View)(data)
			return {codicon = "bug"} if v.items[v.tree.nodes[node].item].kind == .Session else {}
		},
		on_toggle = proc(data: rawptr, _: int, open: bool) {if open do schedule((^Call_Stack_View)(data), 0)},
	})
	base_ui.focus_tracker_init(&v.focus, v.host)
	base.store_add(&v.store, base.subscribe(&v.focus.on_did_focus, v, proc(data: rawptr, _: struct{}) {put((^Call_Stack_View)(data).d, .Call_Stack_Focused, true)}))
	base.store_add(&v.store, base.subscribe(&v.focus.on_did_blur, v, proc(data: rawptr, _: struct{}) {put((^Call_Stack_View)(data).d, .Call_Stack_Focused, false)}))
	put(d, .Call_Stack_Focused, false)
	base.store_add(&v.store, base.subscribe(&d.on_did_change, v, proc(data: rawptr, c: Change) {
		v := (^Call_Stack_View)(data)
		if c.kinds & {.Call_Stack, .Sessions, .State} != {} do schedule(v, 50)
		else if .Focus in c.kinds do schedule(v, 0)
	}))
	return {data = v, focus = proc(data: rawptr) {debug_tree_focus((^Call_Stack_View)(data).tree)}, set_visible = set_visible, destroy = destroy}
}

@(private = "file")
destroy :: proc(data: rawptr) {
	v := (^Call_Stack_View)(data)
	v.d.views.call_stack = nil
	wb.sh_clear_timer(&v.timer)
	base.store_destroy(&v.store)
	base_ui.focus_tracker_destroy(&v.focus)
	debug_tree_destroy(v.tree)
	delete(v.items)
	for key in v.shown do wb.sh_drop(key)
	delete(v.shown)
	wb.sh_release(cast(^^dom.Node)&v.host)
	wb.sh_free_later(v)
}

@(private = "file")
set_visible :: proc(data: rawptr, visible: bool) {
	v := (^Call_Stack_View)(data)
	v.visible = visible
	if visible && v.stale do refresh(v)
}

@(private = "file")
schedule :: proc(v: ^Call_Stack_View, ms: f64) {
	if !v.visible {
		v.stale = true
		return
	}
	if v.timer != {} do return
	v.timer = base.set_timeout(ms, v, proc(data: rawptr) {
		v := (^Call_Stack_View)(data)
		v.timer = {}
		refresh(v)
	})
}

@(private = "file")
Rows :: struct {
	v:     ^Call_Stack_View,
	nodes: [dynamic]Tree_Node,
	items: [dynamic]Item,
	focus: int, // the node of the focused frame, -1
}

@(private = "file")
add :: proc(r: ^Rows, id: string, parent: int, item: Item, expandable := false, open := false) -> int {
	append(&r.nodes, Tree_Node{id = id, parent = parent, item = len(r.items), expandable = expandable, open = open})
	append(&r.items, item)
	return len(r.nodes) - 1
}

@(private = "file")
add_frames :: proc(r: ^Rows, t: ^Thread, parent: int) {
	d := r.v.d
	if t.stopped && len(t.frames) == 0 && !t.reached_end && t.details.frames_error == "" do thread_load_more(t)
	id := fmt.tprintf("%s:%d", t.session.id, t.id)
	for i := 0; i < len(t.frames); i += 1 {
		f := t.frames[i]
		if frame_is_deemphasized(f) && i + 1 < len(t.frames) && frame_is_deemphasized(t.frames[i + 1]) {
			group := fmt.tprintf("%s:%d:hidden:%d", id, t.details.serial, i)
			if group not_in r.v.shown {
				n := 1
				for i + n < len(t.frames) && frame_is_deemphasized(t.frames[i + n]) do n += 1
				has_focus := false
				for other in t.frames[i:i + n] do if other.handle == d.frame do has_focus = true
				if !has_focus {
					add(r, group, parent, {.Hidden, f.handle, n})
					i += n - 1
					continue
				}
			}
		}
		at := add(r, fmt.tprintf("%s:%d", id, f.index), parent, {kind = .Frame, object = f.handle})
		if f.handle == d.frame do r.focus = at
	}
	if t.details.frames_error != "" do add(r, fmt.tprintf("%s:error", id), parent, {kind = .Problem, object = t.handle})
	else if t.stopped && len(t.frames) > 0 && !t.reached_end do add(r, fmt.tprintf("%s:more", id), parent, {kind = .More, object = t.handle})
}

@(private = "file")
add_thread :: proc(r: ^Rows, t: ^Thread, parent: int) {
	at := add(r, fmt.tprintf("%s:%d", t.session.id, t.id), parent, {kind = .Thread, object = t.handle}, t.stopped, t.handle == r.v.d.thread)
	if t.handle == r.v.d.thread && r.focus < 0 do r.focus = at
	if t.stopped && debug_tree_would_open(r.v.tree, r.nodes[at]) do add_frames(r, t, at)
}

@(private = "file")
add_threads :: proc(r: ^Rows, s: ^Session, parent: int) {
	if len(s.threads) == 1 && (parent >= 0 || s.threads[0].stopped) do add_frames(r, s.threads[0], parent)
	else do for t in s.threads do add_thread(r, t, parent)
}

@(private = "file")
add_session :: proc(r: ^Rows, s: ^Session, live: []^Session, parent, depth: int) {
	if depth > 16 do return
	children := make([dynamic]^Session, context.temp_allocator)
	for other in live do if other.parent == s.handle do append(&children, other)
	if len(children) == 1 && children[0].compact && len(s.threads) == 0 {
		// A session that only exists for its child
		add_session(r, children[0], live, parent, depth + 1)
		return
	}
	has := len(children) > 0 || len(s.threads) > 1 || (len(s.threads) == 1 && s.threads[0].stopped)
	at := add(r, s.id, parent, {kind = .Session, object = s.handle}, has, true)
	if s.handle == r.v.d.session && r.focus < 0 do r.focus = at
	if !has || !debug_tree_would_open(r.v.tree, r.nodes[at]) do return
	for c in children do add_session(r, c, live, at, depth + 1)
	add_threads(r, s, at)
}

@(private = "file")
refresh :: proc(v: ^Call_Stack_View) {
	v.stale = false
	d := v.d
	r := Rows{v = v, focus = -1}
	r.nodes.allocator, r.items.allocator = context.temp_allocator, context.temp_allocator
	live := live_sessions(d)
	message := ""
	if len(live) == 1 {
		s := live[0]
		add_threads(&r, s, -1)
		if len(s.threads) <= 1 {
			message = "Running"
			if len(s.threads) == 1 do message = thread_state_label(s.threads[0])
			if session_state(s) == .Initializing do message = ""
		}
	} else {
		for s in live {
			parent := get_session(s.parent)
			if parent == nil || parent.ended do add_session(&r, s, live, -1, 0)
		}
	}
	clear(&v.items)
	append(&v.items, ..r.items[:])
	debug_tree_set(v.tree, r.nodes[:])
	debug_tree_refresh(v.tree)
	debug_tree_reveal(v.tree, r.focus, true)
	wb.view_set_description(v.view, one_line(message, 200))
	if len(v.shown) > 1000 {
		for key in v.shown do wb.sh_drop(key)
		clear(&v.shown)
	}
}

// ---- Rows

@(private = "file")
session_stop_text :: proc(s: ^Session) -> (text: string, exception: bool) {
	for t in s.threads do if t.stopped do return thread_state_label(t), t.details.reason == "exception"
	if session_state(s) == .Initializing do return "Starting", false
	return "Running", false
}

@(private = "file")
fill :: proc(data: rawptr, node: int, content: ^dom.Element) {
	v := (^Call_Stack_View)(data)
	item := v.items[v.tree.nodes[node].item]
	row := wb.sh_append(content, "debug-row")
	text :: proc(row: ^dom.Element, class, text: string) -> ^dom.Element {
		el := wb.sh_append(row, class, "span")
		dom.set_text_utf8(el, one_line(text, 500))
		return el
	}
	switch item.kind {
	case .Session:
		s := get_session(item.object)
		if s == nil do return
		text(row, "debug-row-name", session_label(s))
		state, exception := session_stop_text(s)
		if el := text(row, "debug-row-state", state); exception do dom.add_class(el, "exception")
	case .Thread:
		t := get_thread(item.object)
		if t == nil do return
		text(row, "debug-row-name", t.name)
		if el := text(row, "debug-row-state", thread_state_label(t)); t.details.reason == "exception" && t.stopped do dom.add_class(el, "exception")
	case .Frame:
		f := get_frame(item.object)
		if f == nil do return
		text(row, "debug-row-name", f.name)
		if f.hint == .Label {
			dom.add_class(row, "label")
			return
		}
		if !frame_source_available(f) || frame_is_deemphasized(f) do dom.add_class(row, "subtle")
		if f.source == nil do return
		text(row, "debug-row-detail", source_name(f.source))
		if f.range.start_line_number > 0 {
			place := fmt.tprint(f.range.start_line_number)
			if f.range.start_column > 0 do place = fmt.tprintf("%d:%d", f.range.start_line_number, f.range.start_column)
			text(row, "debug-row-place", place)
		}
	case .Hidden:
		dom.add_class(row, "more")
		f := get_frame(item.object)
		origin := f.source.raw.origin if f != nil && f.source != nil else ""
		same := origin != ""
		if same do for other in f.thread.frames[f.index:min(f.index + item.count, len(f.thread.frames))] do if other.source == nil || other.source.raw.origin != origin do same = false
		text(row, "debug-row-name", fmt.tprintf("Show %d More: %s", item.count, origin) if same else fmt.tprintf("Show %d More Stack Frames", item.count))
	case .More:
		dom.add_class(row, "more")
		text(row, "debug-row-name", "Load More Stack Frames")
	case .Problem:
		dom.add_class(row, "error")
		if t := get_thread(item.object); t != nil do text(row, "debug-row-name", t.details.frames_error)
	}
}

@(private = "file")
tooltip :: proc(data: rawptr, node: int) -> string {
	v := (^Call_Stack_View)(data)
	item := v.items[v.tree.nodes[node].item]
	#partial switch item.kind {
	case .Session: if s := get_session(item.object); s != nil {
			state, _ := session_stop_text(s)
			for t in s.threads do if t.stopped && t.details.text != "" do state = t.details.text
			return clipped(fmt.tprintf("%s: %s", session_label(s), state), 1000)
		}
	case .Thread: if t := get_thread(item.object); t != nil do return clipped(t.name, 1000)
	case .Frame: if f := get_frame(item.object); f != nil {
			if f.source == nil do return clipped(f.name, 1000)
			path := base.uri_fs_path(f.source.uri, context.temp_allocator) if f.source.uri.scheme == "file" else f.source.uri.path
			return clipped(fmt.tprintf("%s\n%s", path, f.source.raw.origin) if f.source.raw.origin != "" else path, 1000)
		}
	case .Problem: if t := get_thread(item.object); t != nil do return clipped(t.details.frames_error, 1000)
	}
	return ""
}

@(private = "file")
run_actions :: proc(out: ^[dynamic]trees.Row_Action, s: ^Session, stopped, can_step_out: bool) {
	if s.no_debug do return
	if stopped do append(out, trees.Row_Action{id = CONTINUE, label = "Continue", icon = {codicon = "debug-continue"}})
	else do append(out, trees.Row_Action{id = PAUSE, label = "Pause", icon = {codicon = "debug-pause"}})
	append(out, trees.Row_Action{id = STEP_OVER, label = "Step Over", icon = {codicon = "debug-step-over"}, disabled = !stopped})
	append(out, trees.Row_Action{id = STEP_INTO, label = "Step Into", icon = {codicon = "debug-step-into"}, disabled = !stopped})
	append(out, trees.Row_Action{id = STEP_OUT, label = "Step Out", icon = {codicon = "debug-step-out"}, disabled = !stopped || !can_step_out})
}

@(private = "file")
many_frames :: proc(t: ^Thread) -> bool {return len(t.frames) > 1 || maybe_int(t.details.total_frames) > 1 || len(t.frames) == 0}

@(private = "file")
actions :: proc(data: rawptr, node: int) -> []trees.Row_Action {
	v := (^Call_Stack_View)(data)
	item := v.items[v.tree.nodes[node].item]
	out := make([dynamic]trees.Row_Action, context.temp_allocator)
	#partial switch item.kind {
	case .Session:
		s := get_session(item.object)
		if s == nil || s.ended do return nil
		if len(s.threads) == 1 do run_actions(&out, s, s.threads[0].stopped, many_frames(s.threads[0]))
		append(&out, trees.Row_Action{id = RESTART, label = "Restart", icon = {codicon = "debug-restart"}})
		if s.is_attach do append(&out, trees.Row_Action{id = DISCONNECT, label = "Disconnect", icon = {codicon = "debug-disconnect"}})
		else do append(&out, trees.Row_Action{id = STOP, label = "Stop", icon = {codicon = "debug-stop"}})
	case .Thread:
		if t := get_thread(item.object); t != nil do run_actions(&out, t.session, t.stopped, many_frames(t))
	case .Frame:
		if f := get_frame(item.object); f != nil && f.can_restart && f.thread.session.caps.supports_restart_frame && !frame_is_deemphasized(f) {
			append(&out, trees.Row_Action{id = RESTART_FRAME, label = "Restart Frame", icon = {codicon = "debug-restart-frame"}})
		}
	}
	return out[:]
}

@(private = "file")
on_action :: proc(data: rawptr, node: int, action: string) {
	v := (^Call_Stack_View)(data)
	d := v.d
	d.target = v.items[v.tree.nodes[node].item].object
	wb.run_command_by_id(d.w, action)
	d.target = 0
}

@(private = "file")
on_activate :: proc(data: rawptr, node: int, event: trees.Activation_Event) {
	v := (^Call_Stack_View)(data)
	d := v.d
	item := v.items[v.tree.nodes[node].item]
	o := Focus_Options{
		explicit = true, preserve_focus = event.kind == .Click, pinned = event.kind != .Click, to_side = event.meta_key || event.ctrl_key || event.alt_key,
	}
	#partial switch item.kind {
	case .Frame: if f := get_frame(item.object); f != nil do focus(d, f, f.thread, f.thread.session, o)
	case .Thread: if t := get_thread(item.object); t != nil do focus(d, nil, t, t.session, {explicit = true, preserve_focus = true})
	case .Session: if s := get_session(item.object); s != nil do focus(d, nil, nil, s, {explicit = true, preserve_focus = true})
	case .Hidden:
		id := v.tree.nodes[node].id
		if id not_in v.shown do v.shown[wb.sh_clone(id)] = {}
		schedule(v, 0)
	case .More: if t := get_thread(item.object); t != nil do thread_load_more(t)
	}
}

@(private = "file")
on_menu :: proc(data: rawptr, node: int, anchor: base_ui.Context_Menu_Anchor) {
	v := (^Call_Stack_View)(data)
	d := v.d
	item := v.items[v.tree.nodes[node].item]
	d.target = item.object
	#partial switch item.kind {
	case .Session:
		s := get_session(item.object)
		if s == nil do return
		put(d, .Call_Stack_Item_Type, "session")
		put(d, .Call_Stack_Session_Is_Attach, s.is_attach)
		put(d, .Call_Stack_Session_In_Stop_All, s.compound != nil && s.compound.stop_all)
		put(d, .Call_Stack_Session_Can_Disconnect, s.is_attach || s.caps.support_terminate_debuggee)
		put(d, .Call_Stack_Item_Stopped, session_state(s) == .Stopped)
		put(d, .Call_Stack_One_Thread, len(s.threads) == 1)
	case .Thread:
		t := get_thread(item.object)
		if t == nil do return
		put(d, .Call_Stack_Item_Type, "thread")
		put(d, .Call_Stack_Item_Stopped, t.stopped)
	case .Frame:
		f := get_frame(item.object)
		if f == nil do return
		put(d, .Call_Stack_Item_Type, "stackFrame")
		put(d, .Frame_Supports_Restart, f.can_restart)
	case:
		d.target = 0
		debug_tree_close_menu(v.tree)
		return
	}
	wb.popup_menu_show(d.w, {menu = platform.MENU_DEBUG_CALL_STACK_CONTEXT, context_keys = v.view.context_keys, anchor = anchor, data = to_data(d.handle), on_hide = proc(data: rawptr) {
		base.set_timeout(100, data, proc(data: rawptr) {
			d := get_debug(to_handle(data))
			if d == nil do return
			d.target = 0
			if d.views.call_stack != nil do debug_tree_close_menu(d.views.call_stack.tree)
			update_keys(d)
		})
	}})
}

// What a command that came from a row works with; the focus of the window otherwise.
@(private)
target_of :: proc(d: ^Debug) -> (s: ^Session, t: ^Thread, f: ^Frame) {
	if f = get_frame(d.target); f != nil do return f.thread.session, f.thread, f
	if t = get_thread(d.target); t != nil do return t.session, t, thread_top_frame(t)
	if s = get_session(d.target); s != nil {
		for other in s.threads do if other.stopped && t == nil do t = other
		if t == nil && len(s.threads) > 0 do t = s.threads[0]
		return
	}
	return focused_session(d), focused_thread(d), focused_frame(d)
}

// The call stack as text, for the clipboard.
@(private)
call_stack_text :: proc(d: ^Debug, t: ^Thread) -> string {
	b := strings.builder_make(context.temp_allocator)
	for f in t.frames {
		strings.write_string(&b, frame_label(d, f))
		strings.write_byte(&b, '\n')
	}
	return strings.trim_suffix(strings.to_string(b), "\n")
}

@(private)
frame_restart :: proc(f: ^Frame) {
	s := f.thread.session
	ask(s, dap.RESTART_FRAME, dap.Restart_Frame_Arguments{frame_id = f.id}, to_data(s.handle), proc(data: rawptr, _: ^struct{}, err: base.Error) {
		if s := get_session(to_handle(data)); s != nil && err != nil do wb.sh_report(s.d.w, err)
	})
}

@(private)
call_stack_collapse :: proc(v: ^Call_Stack_View) {debug_tree_set_all_open(v.tree, false)}
