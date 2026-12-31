// Ported from vscode/src/vs/platform/contextkey/browser/contextKeyService.ts and
// vscode/src/vs/workbench/services/keybinding/browser/keybindingService.ts (MIT): the parts that talk to the DOM.
package platform_ui

import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// Lets the context key service find the scope of an element. Targets are ^dom.Node. Call once at startup.
install_context_key_target_hooks :: proc() {
	platform.set_context_key_target_hooks({
		parent_element = proc(target: rawptr) -> rawptr {return dom.parent_element((^dom.Node)(target))},
		get_attribute = proc(target: rawptr, name: string) -> (value: string, ok: bool) {
			node := (^dom.Node)(target)
			if node.kind != .Element do return
			return dom.get_attribute(node, name)
		},
		set_attribute = proc(target: rawptr, name, value: string) {dom.set_attribute((^dom.Node)(target), name, value)},
		remove_attribute = proc(target: rawptr, name: string) {dom.remove_attribute((^dom.Node)(target), name)},
	})
}

to_keyboard_event :: proc(e: ^base_ui.Standard_Keyboard_Event) -> platform.Keyboard_Event {
	return {
		modifiers     = {ctrl_key = e.ctrl_key, shift_key = e.shift_key, alt_key = e.alt_key, meta_key = e.meta_key},
		alt_graph_key = e.alt_graph_key,
		key_code      = e.key_code,
		code          = e.code,
	}
}

@(private = "file")
Window_Input :: struct {
	services:      ^platform.Services,
	doc:           ^dom.Document,
	focus_tracker: base_ui.Focus_Tracker,
	tracking:      bool,
	store:         base.Disposable_Store,
}

// Sends the keys of a window to the keybinding service and keeps the context key `inputFocus`. Call it after base_ui.register_window,
// before the listeners of the application; a key that no widget stopped reaches the keybindings last. Dispose the result before
// base_ui.unregister_window and before the services.
connect_window_input :: proc(services: ^platform.Services, doc: ^dom.Document) -> base.Disposable {
	w := make_new(Window_Input)
	w.services, w.doc = services, doc
	w.store.items.allocator = heap()

	base.store_add(&w.store, dom.add_listener(doc.window, .Focusin, w, proc(data: rawptr, _: ^dom.Event) {
		update_input_context_keys((^Window_Input)(data))
	}, {capture = true}))

	base.store_add(&w.store, dom.add_listener(doc.window, .Key_Down, w, proc(data: rawptr, e: ^dom.Event) {
		w := (^Window_Input)(data)
		target := e.real_target if e.real_target != nil else e.target
		// Text elements that take typing without being an editor or an input, which `inputFocus` misses, and AltGr.
		ends := e.key == "AltGraph" || is_foreign_content_editable(target)
		platform.keybinding_service_handle_key_down_capture(w.services.keybindings, ends)
	}, {capture = true}))
	base.store_add(&w.store, dom.add_listener(doc.window, .Key_Down, w, proc(data: rawptr, e: ^dom.Event) {
		w := (^Window_Input)(data)
		event := base_ui.standard_keyboard_event(e)
		if platform.keybinding_service_handle_key_down(w.services.keybindings, to_keyboard_event(&event), event.target, e.is_composing, e.default_prevented) {
			dom.prevent_default(e)
		}
	}))
	base.store_add(&w.store, dom.add_listener(doc.window, .Key_Up, w, proc(data: rawptr, e: ^dom.Event) {
		w := (^Window_Input)(data)
		event := base_ui.standard_keyboard_event(e)
		if platform.keybinding_service_handle_key_up(w.services.keybindings, to_keyboard_event(&event), event.target, e.is_composing) do dom.prevent_default(e)
	}))
	base.store_add(&w.store, dom.add_listener(doc.window, .Pointer_Down, w, proc(data: rawptr, _: ^dom.Event) {
		platform.keybinding_service_cancel_repeat((^Window_Input)(data).services.keybindings)
	}, {capture = true}))
	base.store_add(&w.store, dom.add_listener(doc.window, .Blur, w, proc(data: rawptr, e: ^dom.Event) {
		if e.target != nil && e.target.kind != .Window do return // of an element
		platform.keybinding_service_handle_blur((^Window_Input)(data).services.keybindings)
	}))
	return base.to_disposable(w, proc(data: rawptr) {
		w := (^Window_Input)(data)
		base.store_destroy(&w.store)
		stop_tracking(w)
		free_later(w)
	})
}

// Upstream excludes elements with an EditContext; here an editor's input area is marked with the class `native-edit-context` or
// `inputarea`.
@(private = "file")
is_foreign_content_editable :: proc(target: ^dom.Node) -> bool {
	if target == nil || target.kind != .Element do return false
	if dom.has_class(target, "native-edit-context") || dom.has_class(target, "inputarea") do return false
	el := dom.closest(target, "[contenteditable]")
	if el == nil do return false
	value := dom.get_attribute(el, "contenteditable")
	return value != "false"
}

@(private = "file")
stop_tracking :: proc(w: ^Window_Input) {
	if !w.tracking do return
	w.tracking = false
	base_ui.focus_tracker_destroy(&w.focus_tracker)
	w.focus_tracker = {}
}

@(private = "file")
active_element_is_input :: proc(doc: ^dom.Document) -> bool {
	active := dom.active_element(doc)
	return active != nil && base_ui.is_editable_element(active)
}

@(private = "file")
update_input_context_keys :: proc(w: ^Window_Input) {
	stop_tracking(w)
	is_input := active_element_is_input(w.doc)
	platform.context_key_service_set_input_focused(w.services.context_keys, is_input)
	if !is_input do return
	w.tracking = true
	base_ui.focus_tracker_init(&w.focus_tracker, dom.active_element(w.doc))
	base.store_add(&w.focus_tracker.store, base.subscribe(&w.focus_tracker.on_did_blur, w, proc(data: rawptr, _: struct{}) {
		w := (^Window_Input)(data)
		// The event comes from a timeout: another window may have the focus by now.
		if base_ui.get_active_document() != w.doc do return
		platform.context_key_service_set_input_focused(w.services.context_keys, active_element_is_input(w.doc))
	}))
}
