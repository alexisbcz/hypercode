// Ported from vscode/src/vs/base/browser/dom.ts (MIT): idioms shared by this package.
package platform_ui

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// Everything here outlives the procedure that creates it and is changed from timers and events, whatever the context there.
@(private)
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private)
make_new :: proc($T: typeid) -> ^T {return new(T, heap())}

@(private)
clone :: proc(s: string) -> string {return strings.clone(s, heap())}

@(private)
drop :: proc(s: string) {delete(s, heap())}

// Replaces an owned string.
@(private)
assign :: proc(dst: ^string, s: string) {
	old := dst^
	dst^ = clone(s)
	drop(old)
}

@(private)
clone_strings :: proc(list: []string) -> []string {
	out := make([]string, len(list), heap())
	for s, i in list do out[i] = clone(s)
	return out
}

@(private)
drop_strings :: proc(list: []string) {
	for s in list do drop(s)
	delete(list, heap())
}

// Frees after the running callbacks have returned.
@(private)
free_later :: proc(p: rawptr) {
	base.set_timeout(0, p, proc(data: rawptr) {free(data, heap())})
}

// An action must outlive its run, which ends in a microtask.
@(private)
destroy_action_later :: proc(action: ^base.Action) {
	base.set_timeout(0, action, proc(data: rawptr) {platform.menu_action_destroy((^base.Action)(data))})
}

// Gives up a node taken with dom.node_retain: detaches it and frees it if nobody else holds it. Clears the pointer.
@(private)
release_node :: proc(n: ^^dom.Node) {
	node := n^
	n^ = nil
	if node == nil do return
	if node.parent != nil do dom.remove(node)
	dom.node_release(node)
}

@(private)
add_class :: proc(el: ^dom.Element, names: string) {
	if names != "" do dom.add_class(el, names)
}

// Sets the property, or removes it when the value is empty.
@(private)
set_style :: proc(el: ^dom.Element, prop: dom.Prop, value: string) {
	if value == "" do dom.style_remove(el, prop)
	else do dom.style_set(el, prop, value)
}

// Sets the attribute, or removes it when the value is empty.
@(private)
set_attr :: proc(el: ^dom.Element, name, value: string) {
	if value == "" do dom.remove_attribute(el, name)
	else do dom.set_attribute(el, name, value)
}

@(private)
set_tab_index :: proc(el: ^dom.Element, index: int) {
	dom.set_attribute(el, "tabindex", fmt.tprint(index))
}

@(private)
utf16 :: proc(s: string) -> string16 {return base.string_to_utf16(s, context.temp_allocator)}

@(private)
utf8 :: proc(s: string16) -> string {return base.utf16_to_string(s, context.temp_allocator)}

@(private)
append_text :: proc(parent: ^dom.Node, text: string) {
	if text != "" do dom.append_child(parent, dom.create_text_utf8(parent.doc, text))
}

@(private)
append_icon :: proc(parent: ^dom.Node, icon: base.Theme_Icon) -> ^dom.Element {
	return dom.append_child(parent, base_ui.render_icon(parent.doc, icon))
}

// A copy for callbacks that hand out a pointer, in the temp allocator.
@(private)
lookup_keybinding :: proc(s: ^platform.Services, command_id: string, ctx: ^platform.Context_Key_Service = nil) -> ^base.Resolved_Keybinding {
	if s == nil || s.keybindings == nil do return nil
	return keybinding_pointer(platform.keybinding_service_lookup_keybinding(s.keybindings, command_id, ctx))
}

@(private)
keybinding_pointer :: proc(k: Maybe(base.Resolved_Keybinding)) -> ^base.Resolved_Keybinding {
	value, ok := k.?
	if !ok do return nil
	return new_clone(value, context.temp_allocator)
}

@(private)
is_motion_reduced :: proc(s: ^platform.Services) -> bool {
	a := s.accessibility
	return a != nil && a.is_motion_reduced != nil && a.is_motion_reduced(a.data)
}

@(private)
is_screen_reader_optimized :: proc(s: ^platform.Services) -> bool {
	a := s.accessibility
	return a != nil && a.is_screen_reader_optimized != nil && a.is_screen_reader_optimized(a.data)
}

@(private)
notify_error :: proc(s: ^platform.Services, err: base.Error) {
	info, ok := err.?
	if !ok || base.is_cancellation_error(err) do return
	if s != nil && s.notification != nil do platform.notification_service_error(s.notification, info)
	else do base.on_unexpected_error(err)
}

@(private)
resolved_keybinding_label :: proc(k: Maybe(base.Resolved_Keybinding)) -> string { // temp; "" = none
	r := k.? or_else {}
	if r.get_label == nil do return ""
	return r.get_label(r.data, context.temp_allocator).? or_else ""
}

@(private)
resolved_keybinding_aria_label :: proc(k: Maybe(base.Resolved_Keybinding)) -> string { // temp; "" = none
	r := k.? or_else {}
	if r.get_aria_label == nil do return ""
	return r.get_aria_label(r.data, context.temp_allocator).? or_else ""
}

@(private)
key_is :: proc(e: ^base_ui.Standard_Keyboard_Event, code: base.Key_Code, mods: u32 = 0) -> bool {
	return base_ui.standard_keyboard_event_equals(e, u32(code) | mods)
}

// Milliseconds
@(private)
date_now :: proc() -> f64 {return f64(time.to_unix_nanoseconds(time.now()) / 1_000_000)}
