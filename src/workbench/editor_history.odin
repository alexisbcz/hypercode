// Where the user was: positions for going back and forward, the last edit, and the editors that were closed.
// Behaviour follows vscode/src/vs/workbench/services/history/browser/historyService.ts (MIT). Entries are texts from the serializers, so
// that history keeps no documents alive and survives the window.
package workbench

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
Entry :: struct {
	group:     int,
	type_id:   string, // owned
	text:      string, // owned; of the serializer
	resource:  Maybe(base.Uri), // owned
	selection: Maybe(platform.Text_Editor_Selection),
}

Closed_Editor :: struct {
	using entry: Entry,
	index:       int,
	sticky:      bool,
}

Editor_History :: struct {
	s:          ^Editors,
	stack:      [dynamic]Entry, // the oldest first
	index:      int, // the present one; -1 = none
	last_index: int, // for "Go Last"
	edits:      [dynamic]Entry, // where text changed, the newest last
	navigating: bool,
	editor:     ^eb.Code_Editor, // whose edits are recorded
	listeners:  base.Disposable_Store,
}

@(private = "file")
LIMIT :: 50
@(private = "file")
NEARBY_LINES :: 10
@(private = "file")
CLOSED_LIMIT :: 20
@(private = "file")
CLOSED_KEY :: "editorpart.closedEditors"

@(private = "file")
entry_free :: proc(e: Entry) {
	sh_drop(e.type_id)
	sh_drop(e.text)
	if uri, ok := e.resource.?; ok do base.uri_destroy(uri, sh_heap())
}

@(private)
closed_editor_free :: proc(c: Closed_Editor) {entry_free(c.entry)}

@(private = "file")
entry_of :: proc(g: ^Editor_Group, input: ^Editor_Input) -> (e: Entry, ok: bool) {
	serializer := get_editor_serializer(input.type_id)
	if serializer == nil do return
	text := serializer.serialize(serializer.data, g.area.w, input, context.temp_allocator) or_return
	e = {group = g.id, type_id = sh_clone(input.type_id), text = sh_clone(text)}
	if uri, has := input.resource.?; has do e.resource = base.uri_clone(uri, sh_heap())
	return e, true
}

@(private = "file")
input_of :: proc(s: ^Editors, e: Entry) -> ^Editor_Input {
	serializer := get_editor_serializer(e.type_id)
	return serializer.deserialize(serializer.data, s.w, e.text) if serializer != nil else nil
}

@(private = "file")
same_editor :: proc(a, b: Entry) -> bool {return a.type_id == b.type_id && a.text == b.text}

@(private = "file")
nearby :: proc(a, b: Entry) -> bool {
	if !same_editor(a, b) || a.group != b.group do return false
	x, has_x := a.selection.?
	y, has_y := b.selection.?
	if !has_x || !has_y do return true
	return abs(x.start_line_number - y.start_line_number) < NEARBY_LINES
}

@(private)
history_init :: proc(h: ^Editor_History, s: ^Editors) {
	h.s, h.index, h.last_index = s, -1, -1
	h.stack.allocator, h.edits.allocator, h.listeners.items.allocator = sh_heap(), sh_heap(), sh_heap()
}

@(private)
history_destroy :: proc(h: ^Editor_History) {
	base.store_destroy(&h.listeners)
	for e in h.stack do entry_free(e)
	for e in h.edits do entry_free(e)
	delete(h.stack)
	delete(h.edits)
}

// Another editor is ready in the active group.
@(private)
history_editor_shown :: proc(h: ^Editor_History, g: ^Editor_Group) {
	editor := group_code_editor(g)
	if editor != h.editor {
		base.store_clear(&h.listeners)
		h.editor = editor
		if editor != nil {
			base.store_add(&h.listeners, base.subscribe(&editor.on_did_change_model_content, h, proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
				if !e.is_flush do record_edit(cast(^Editor_History)data)
			}))
			base.store_add(&h.listeners, base.subscribe(&editor.on_did_dispose, h, proc(data: rawptr, _: struct{}) {(cast(^Editor_History)data).editor = nil}))
		}
	}
	record(h, g, true)
}

@(private)
history_selection_changed :: proc(h: ^Editor_History, g: ^Editor_Group) {record(h, g, false)}

@(private = "file")
current :: proc(g: ^Editor_Group) -> (e: Entry, ok: bool) {
	if g.active == nil || g.pane == nil || g.token != nil do return
	e = entry_of(g, g.active.input) or_return
	if g.pane.get_selection != nil do e.selection = g.pane.get_selection(g.pane)
	return e, true
}

@(private = "file")
record :: proc(h: ^Editor_History, g: ^Editor_Group, other_editor: bool) {
	if h.s.restoring do return
	e, ok := current(g)
	if !ok do return
	if h.navigating {
		// The place where going back or forward ended is the one of the stack
		if h.index >= 0 && same_editor(h.stack[h.index], e) do h.stack[h.index].selection = e.selection
		entry_free(e)
		return
	}
	if h.index >= 0 && nearby(h.stack[h.index], e) {
		entry_free(h.stack[h.index])
		h.stack[h.index] = e
		return
	}
	for len(h.stack) > h.index + 1 do entry_free(pop(&h.stack))
	h.last_index = h.index
	append(&h.stack, e)
	h.index = len(h.stack) - 1
	if len(h.stack) > LIMIT {
		entry_free(h.stack[0])
		ordered_remove(&h.stack, 0)
		h.index -= 1
		h.last_index = max(h.last_index - 1, -1)
	}
	update_keys(h)
}

@(private = "file")
record_edit :: proc(h: ^Editor_History) {
	e, ok := current(h.s.active)
	if !ok do return
	if n := len(h.edits); n > 0 && nearby(h.edits[n - 1], e) {
		entry_free(h.edits[n - 1])
		h.edits[n - 1] = e
		return
	}
	append(&h.edits, e)
	if len(h.edits) > LIMIT {
		entry_free(h.edits[0])
		ordered_remove(&h.edits, 0)
	}
	update_keys(h)
}

@(private = "file")
update_keys :: proc(h: ^Editor_History) {
	keys := h.s.w.services.context_keys
	set_context(keys, "canNavigateBack", h.index > 0)
	set_context(keys, "canNavigateForward", h.index >= 0 && h.index < len(h.stack) - 1)
	set_context(keys, "canNavigateToLastEditLocation", len(h.edits) > 0)
	set_context(keys, "canReopenClosedEditor", len(h.s.closed) > 0)
}

// ---------------------------------------------------------------------------------------------------------------------
// Going there

@(private = "file")
open_entry :: proc(h: ^Editor_History, e: Entry) -> bool {
	s := h.s
	input := input_of(s, e)
	if input == nil do return false
	defer editor_input_release(input)
	g := area_group_by_id(s, e.group)
	if g == nil do g = s.active
	Wait :: struct {window: int}
	h.navigating = true
	p := group_open(g, input, {selection = e.selection, activation = .Activate, selection_reveal_type = .Center_If_Outside_Viewport, source = .User})
	defer base.promise_release(p)
	wait := new_clone(Wait{s.w.id}, sh_heap())
	_ = sh_then(p, wait, proc(data: rawptr, _: ^Editor_Pane, _: base.Error) {
		if s := editors_in((cast(^Wait)data).window); s != nil do s.history.navigating = false
	}, proc(data: rawptr) {free(data, sh_heap())})
	return true
}

history_go :: proc(s: ^Editors, delta: int) {
	h := &s.history
	for {
		next := h.index + delta
		if next < 0 || next >= len(h.stack) do break
		h.last_index = h.index
		h.index = next
		if open_entry(h, h.stack[next]) do break
		// Gone: forget it
		entry_free(h.stack[next])
		ordered_remove(&h.stack, next)
		h.index = h.last_index if delta > 0 else h.last_index - 1
	}
	update_keys(h)
}

// Between the last two places.
history_go_last :: proc(s: ^Editors) {
	h := &s.history
	if h.last_index < 0 || h.last_index >= len(h.stack) {
		history_go(s, -1)
		return
	}
	h.index, h.last_index = h.last_index, h.index
	_ = open_entry(h, h.stack[h.index])
	update_keys(h)
}

history_go_to_last_edit :: proc(s: ^Editors) {
	h := &s.history
	if len(h.edits) == 0 do return
	// The position itself goes on the stack, so that "Go Back" returns from there
	e := h.edits[len(h.edits) - 1]
	if input := input_of(s, e); input != nil {
		g := area_group_by_id(s, e.group)
		base.promise_release(group_open(g if g != nil else s.active, input, {selection = e.selection, activation = .Activate}))
		editor_input_release(input)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Closed editors

@(private)
closed_editors_push :: proc(g: ^Editor_Group, e: ^Open_Editor) {
	s := g.area
	if s.destroyed || s.restoring do return
	if f := text_file_of_input(e.input); f != nil && f.kind == .Untitled do return // nothing is left of it
	entry, ok := entry_of(g, e.input)
	if !ok do return
	if g.active == e && g.pane != nil && g.token == nil && g.pane.get_selection != nil do entry.selection = g.pane.get_selection(g.pane)
	for old, i in s.closed do if same_editor(old.entry, entry) {
		closed_editor_free(old)
		ordered_remove(&s.closed, i)
		break
	}
	append(&s.closed, Closed_Editor{entry, group_index_of(g, e), group_is_sticky(g, e)})
	if len(s.closed) > CLOSED_LIMIT {
		closed_editor_free(s.closed[0])
		ordered_remove(&s.closed, 0)
	}
	update_keys(&s.history)
}

reopen_closed_editor :: proc(s: ^Editors) {
	defer update_keys(&s.history)
	for len(s.closed) > 0 {
		c := pop(&s.closed)
		defer closed_editor_free(c)
		input := input_of(s, c.entry)
		if input == nil do continue
		defer editor_input_release(input)
		g := area_group_by_id(s, c.group)
		if g == nil do g = s.active
		if group_find(g, input) != nil do continue // open again already
		// A file that is gone must not leave an error behind
		base.promise_release(group_open(g, input, {pinned = true, sticky = c.sticky, index = min(c.index, len(g.list)), selection = c.selection, ignore_error = true, activation = .Activate}))
		return
	}
}

clear_editor_history :: proc(s: ^Editors) {
	h := &s.history
	for e in h.stack do entry_free(e)
	for e in h.edits do entry_free(e)
	for c in s.closed do closed_editor_free(c)
	clear(&h.stack)
	clear(&h.edits)
	clear(&s.closed)
	h.index, h.last_index = -1, -1
	update_keys(h)
}

@(private)
history_save :: proc(h: ^Editor_History) {
	a := context.temp_allocator
	list := base.js_array_create(a)
	for c in h.s.closed {
		o := base.js_object_create(a)
		base.js_object_set(o, "type", base.js_string(c.type_id, a))
		base.js_object_set(o, "value", base.js_string(c.text, a))
		base.js_object_set(o, "group", f64(c.group))
		base.js_object_set(o, "index", f64(c.index))
		if c.sticky do base.js_object_set(o, "sticky", true)
		append(&list.items, o)
	}
	platform.storage_service_store(h.s.w.services.storage, CLOSED_KEY, list, .Workspace, .Machine)
}

@(private)
history_restore :: proc(h: ^Editor_History) {
	list, ok := platform.storage_service_get_object(h.s.w.services.storage, CLOSED_KEY, .Workspace, context.temp_allocator).(^base.Js_Array)
	if ok do for item in list.items {
		o := item.(^base.Js_Object) or_continue
		type_id := sh_text(base.js_object_get(o, "type"))
		if get_editor_serializer(type_id) == nil do continue
		append(&h.s.closed, Closed_Editor{{group = int(sh_json_number(o, "group")), type_id = sh_clone(type_id), text = sh_clone(sh_text(base.js_object_get(o, "value")))}, int(sh_json_number(o, "index")), sh_json_bool(o, "sticky")})
	}
	update_keys(h)
}
