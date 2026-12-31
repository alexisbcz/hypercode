// Ported from vscode/src/vs/base/browser/ui/widget.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

// Embed with `using` or as a field. The zero value is ready to use; widget_destroy removes the listeners.
Widget :: struct {
	store: base.Disposable_Store,
}

widget_destroy :: proc(w: ^Widget) {base.store_destroy(&w.store)}

widget_register :: proc(w: ^Widget, d: base.Disposable) {
	if w.store.items.allocator.procedure == nil do w.store.items.allocator = ui_heap()
	base.store_add(&w.store, d)
}

@(private = "file")
Mouse_Handler :: proc(data: rawptr, e: ^Standard_Mouse_Event)
@(private = "file")
Key_Handler :: proc(data: rawptr, e: ^Standard_Keyboard_Event)
@(private = "file")
Event_Handler :: proc(data: rawptr, e: ^dom.Event)

widget_onclick :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Mouse_Handler) {
	widget_register(w, add_standard_disposable_mouse_listener(node, .Click, data, listener))
}
widget_onmousedown :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Mouse_Handler) {
	widget_register(w, add_standard_disposable_mouse_listener(node, .Mouse_Down, data, listener))
}
widget_onmouseover :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Mouse_Handler) {
	widget_register(w, add_standard_disposable_mouse_listener(node, .Mouse_Over, data, listener))
}
widget_onmouseleave :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Mouse_Handler) {
	widget_register(w, add_standard_disposable_mouse_listener(node, .Mouse_Leave, data, listener))
}
widget_onkeydown :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Key_Handler) {
	widget_register(w, add_standard_disposable_key_listener(node, .Key_Down, data, listener))
}
widget_onkeyup :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Key_Handler) {
	widget_register(w, add_standard_disposable_key_listener(node, .Key_Up, data, listener))
}
widget_oninput :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Event_Handler) {
	widget_register(w, dom.add_listener(node, .Input, data, listener))
}
widget_onblur :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Event_Handler) {
	widget_register(w, dom.add_listener(node, .Blur, data, listener))
}
widget_onfocus :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Event_Handler) {
	widget_register(w, dom.add_listener(node, .Focus, data, listener))
}
widget_onchange :: proc(w: ^Widget, node: ^dom.Node, data: rawptr, listener: Event_Handler) {
	widget_register(w, dom.add_listener(node, .Change, data, listener))
}
