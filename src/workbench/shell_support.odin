// Small helpers of the shell's files. All names start with `sh_` to stay out of the way of the other files of this package.
package workbench

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// Everything that outlives a callback comes from here, whatever the context there.
sh_heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

sh_new :: proc($T: typeid) -> ^T {return new(T, sh_heap())}

sh_clone :: proc(s: string) -> string {return strings.clone(s, sh_heap())}

sh_drop :: proc(s: string) {delete(s, sh_heap())}

// Replaces an owned string.
sh_assign :: proc(dst: ^string, s: string) {
	old := dst^
	dst^ = sh_clone(s)
	sh_drop(old)
}

// Frees after the running callbacks have returned.
sh_free_later :: proc(p: rawptr) {
	base.set_timeout(0, p, proc(data: rawptr) {free(data, sh_heap())})
}

// Appends an element with the given classes.
sh_append :: proc(parent: ^dom.Node, classes: string, tag := "div") -> ^dom.Element {
	el := dom.create_element(parent.doc, tag)
	if classes != "" do dom.set_class_name(el, classes)
	return dom.append_child(parent, el)
}

// An element that belongs to the caller as well as to its parent; end it with sh_release.
sh_element :: proc(doc: ^dom.Document, classes: string, tag := "div") -> ^dom.Element {
	el := dom.node_retain(dom.create_element(doc, tag))
	dom.set_class_name(el, classes)
	return el
}

// Detaches a retained node and frees it if nobody else holds it. Clears the pointer.
sh_release :: proc(n: ^^dom.Node) {
	node := n^
	n^ = nil
	if node == nil do return
	if node.parent != nil do dom.remove(node)
	dom.node_release(node)
}

sh_icon :: proc(parent: ^dom.Node, icon: base.Theme_Icon) -> ^dom.Element {
	return dom.append_child(parent, base_ui.render_icon(parent.doc, icon))
}

sh_show :: proc(el: ^dom.Element, visible: bool) {
	if visible do dom.style_remove(el, .Display)
	else do dom.style_set(el, .Display, "none")
}

sh_listen :: proc(store: ^base.Disposable_Store, el: ^dom.Node, type: dom.Event_Type, data: rawptr, call: proc(data: rawptr, e: ^dom.Event), capture := false) {
	base.store_add(store, dom.add_listener(el, type, data, call, {capture = capture}))
}

// For handlers of boolean settings and similar: whether a change of the settings touches one of the keys.
sh_affects :: proc(e: ^platform.Configuration_Change_Event, keys: ..string) -> bool {
	for key in keys do if platform.configuration_change_event_affects_configuration(e, key) do return true
	return false
}

sh_bool :: proc(w: ^Workbench, key: string, default := false) -> bool {
	return platform.configuration_service_get_bool(w.services.configuration, key, default)
}
sh_string :: proc(w: ^Workbench, key: string, default := "") -> string {
	return platform.configuration_service_get_string(w.services.configuration, key, default)
}
sh_number :: proc(w: ^Workbench, key: string, default: f64 = 0) -> f64 {
	return platform.configuration_service_get_number(w.services.configuration, key, default)
}

// Reports what nobody handled as a notification.
sh_report :: proc(w: ^Workbench, err: base.Error) {
	info, failed := err.?
	if !failed || base.is_cancellation_error(err) do return
	if w.services.notification != nil do platform.notification_service_error(w.services.notification, info)
	else do base.on_unexpected_error(err)
}

// "Open Folder (⌘O)", in the temp allocator.
sh_with_keybinding :: proc(w: ^Workbench, label, command_id: string) -> string {
	return platform.keybinding_service_append_keybinding(w.services.keybindings, label, command_id, allocator = context.temp_allocator)
}

sh_key :: proc(code: base.Key_Code, mods: u32 = 0) -> u32 {return u32(code) | mods}

sh_int :: proc(value: int) -> string {return fmt.tprint(value)}

// The value as a string, or "".
sh_text :: proc(v: base.Js_Value) -> string {return v.(string) or_else ""}

sh_json_bool :: proc(o: ^base.Js_Object, key: string, default := false) -> bool {return base.js_object_get(o, key).(bool) or_else default}
sh_json_number :: proc(o: ^base.Js_Object, key: string, default: f64 = 0) -> f64 {return base.js_object_get(o, key).(f64) or_else default}

// A string argument of a command.
sh_arg_string :: proc(args: []any, i: int) -> string {
	if i >= len(args) do return ""
	switch v in args[i] {
	case string: return v
	case base.Js_Value: return v.(string) or_else ""
	}
	return ""
}

sh_clear_timer :: proc(timer: ^base.Timer) {
	base.clear_timeout(timer^)
	timer^ = 0
}

@(private = "file")
interned: map[string]struct{}

// A copy that lives until the application ends, the same for equal strings. Only for a limited set, such as ids.
sh_intern :: proc(s: string) -> string {
	if interned == nil do interned = make(map[string]struct{}, sh_heap())
	for key in interned do if key == s do return key
	key := sh_clone(s)
	interned[key] = {}
	return key
}

@(private)
sh_intern_shutdown :: proc() {
	for key in interned do sh_drop(key)
	delete(interned)
	interned = nil
}

// base.promise_then, but `end` runs in any case: after `call`, or instead of it when the promise dies unsettled. For freeing `data`.
sh_then :: proc(p: ^base.Promise($T), data: rawptr, call: proc(data: rawptr, value: T, err: base.Error), end: proc(data: rawptr) = nil) -> base.Disposable {
	Then :: struct {
		data: rawptr,
		call: proc(data: rawptr, value: T, err: base.Error),
		end:  proc(data: rawptr),
	}
	t := sh_new(Then)
	t^ = {data, call, end}
	return base.promise_then(p, t, proc(data: rawptr, value: T, err: base.Error) {
		t := (^Then)(data)
		t.call(t.data, value, err)
		if t.end != nil do t.end(t.data)
		free(t, sh_heap())
	}, proc(data: rawptr) {
		t := (^Then)(data)
		if t.end != nil do t.end(t.data)
		free(t, sh_heap())
	})
}

// The same for base.promise_finally.
sh_finally :: proc(p: ^base.Promise_Header, data: rawptr, call: proc(data: rawptr), end: proc(data: rawptr) = nil) -> base.Disposable {
	Finally :: struct {
		data: rawptr,
		call: proc(data: rawptr),
		end:  proc(data: rawptr),
	}
	f := sh_new(Finally)
	f^ = {data, call, end}
	return base.promise_finally(p, f, proc(data: rawptr) {
		f := (^Finally)(data)
		f.call(f.data)
		if f.end != nil do f.end(f.data)
		free(f, sh_heap())
	}, proc(data: rawptr) {
		f := (^Finally)(data)
		if f.end != nil do f.end(f.data)
		free(f, sh_heap())
	})
}
