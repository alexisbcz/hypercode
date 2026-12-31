// Ported from vscode/src/vs/base/browser/globalPointerMoveMonitor.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

// The zero value is ready to use. Must not move while it is monitoring.
Global_Pointer_Move_Monitor :: struct {
	hooks:                 base.Disposable_Store,
	element:               ^dom.Element, // only compared: it may be destroyed
	buttons:               int,
	data:                  rawptr,
	pointer_move_callback: proc(data: rawptr, e: ^dom.Event),
	on_stop_callback:      proc(data: rawptr, e: ^dom.Event), // `e` is nil when stop_monitoring got no event
}

global_pointer_move_monitor_destroy :: proc(m: ^Global_Pointer_Move_Monitor) {
	global_pointer_move_monitor_stop_monitoring(m, false)
	base.store_destroy(&m.hooks)
}

global_pointer_move_monitor_stop_monitoring :: proc(m: ^Global_Pointer_Move_Monitor, invoke_stop_callback: bool, e: ^dom.Event = nil) {
	if !global_pointer_move_monitor_is_monitoring(m) do return
	data, on_stop := m.data, m.on_stop_callback
	m.pointer_move_callback, m.on_stop_callback, m.data = nil, nil, nil
	base.store_clear(&m.hooks)
	if invoke_stop_callback && on_stop != nil do on_stop(data, e)
}

global_pointer_move_monitor_is_monitoring :: proc(m: ^Global_Pointer_Move_Monitor) -> bool {
	return m.pointer_move_callback != nil
}

global_pointer_move_monitor_start_monitoring :: proc(
	m: ^Global_Pointer_Move_Monitor,
	initial_element: ^dom.Element,
	initial_buttons: int,
	data: rawptr,
	pointer_move_callback: proc(data: rawptr, e: ^dom.Event),
	on_stop_callback: proc(data: rawptr, e: ^dom.Event),
) {
	assert(pointer_move_callback != nil)
	global_pointer_move_monitor_stop_monitoring(m, false)
	m.data, m.pointer_move_callback, m.on_stop_callback = data, pointer_move_callback, on_stop_callback

	m.element, m.buttons = initial_element, initial_buttons
	doc := initial_element.doc
	dom.set_pointer_capture(initial_element)
	if dom.has_pointer_capture(initial_element) do base.store_add(&m.hooks, {m, u64(uintptr(doc)), proc(data: rawptr, id: u64) {
		d := cast(^dom.Document)uintptr(id)
		if d.capture != nil && d.capture == (cast(^Global_Pointer_Move_Monitor)data).element do dom.release_pointer_capture(d.capture)
	}})
	// Captured events pass through the window too, and there the drag survives the destruction of the element.
	base.store_add(&m.hooks, dom.add_listener(doc.window, .Pointer_Move, m, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Global_Pointer_Move_Monitor)data
		if e.buttons != self.buttons {
			// Buttons state has changed in the meantime
			global_pointer_move_monitor_stop_monitoring(self, true, e)
			return
		}
		dom.prevent_default(e)
		self.pointer_move_callback(self.data, e)
	}, {capture = true}))
	base.store_add(&m.hooks, dom.add_listener(doc.window, .Pointer_Up, m, proc(data: rawptr, e: ^dom.Event) {
		global_pointer_move_monitor_stop_monitoring(cast(^Global_Pointer_Move_Monitor)data, true, e)
	}, {capture = true}))
}
