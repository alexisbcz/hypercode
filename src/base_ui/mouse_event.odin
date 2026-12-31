// Ported from vscode/src/vs/base/browser/mouseEvent.ts (MIT)
package base_ui

import "core:time"
import "hc:dom"

// Date.now(): milliseconds since 1970.
@(private)
date_now :: proc() -> f64 {return f64(time.to_unix_nanoseconds(time.now()) / 1_000_000)}

// IMouseEvent, StandardMouseEvent and DragMouseEvent (use browser_event.transfer). A plain value; `browser_event` is borrowed for
// the duration of the callback.
Standard_Mouse_Event :: struct {
	browser_event:                             ^dom.Event,
	left_button, middle_button, right_button:  bool,
	buttons:                                   int,
	target:                                    ^dom.Element,
	detail:                                    int,
	posx, posy:                                f64, // in the window
	ctrl_key, shift_key, alt_key, meta_key:    bool,
	timestamp:                                 f64, // Date.now()
	default_prevented:                         bool,
}

standard_mouse_event :: proc(e: ^dom.Event) -> Standard_Mouse_Event {
	detail := e.detail if e.detail != 0 else 1
	if e.type == .Dblclick do detail = 2
	return {
		browser_event = e,
		left_button = e.button == 0,
		middle_button = e.button == 1,
		right_button = e.button == 2,
		buttons = e.buttons,
		target = e.target,
		detail = detail,
		posx = e.client_x,
		posy = e.client_y,
		ctrl_key = e.ctrl_key,
		shift_key = e.shift_key,
		alt_key = e.alt_key,
		meta_key = e.meta_key,
		timestamp = date_now(),
		default_prevented = e.default_prevented,
	}
}

standard_mouse_event_prevent_default :: proc(e: ^Standard_Mouse_Event) {
	if e.browser_event != nil do dom.prevent_default(e.browser_event)
}
standard_mouse_event_stop_propagation :: proc(e: ^Standard_Mouse_Event) {
	if e.browser_event != nil do dom.stop_propagation(e.browser_event)
}

// Deltas are in wheel ticks, positive towards the start of the content (the opposite sign of dom's delta_x, delta_y).
Standard_Wheel_Event :: struct {
	browser_event:    ^dom.Event, // nil for synthetic events
	delta_x, delta_y: f64,
	target:           ^dom.Node,
}

standard_wheel_event :: proc(e: ^dom.Event, delta_x: f64 = 0, delta_y: f64 = 0) -> Standard_Wheel_Event {
	if e == nil do return {nil, delta_x, delta_y, nil}
	return {e, -e.delta_x / 40, -e.delta_y / 40, e.target}
}

standard_wheel_event_prevent_default :: proc(e: ^Standard_Wheel_Event) {
	if e.browser_event != nil do dom.prevent_default(e.browser_event)
}
standard_wheel_event_stop_propagation :: proc(e: ^Standard_Wheel_Event) {
	if e.browser_event != nil do dom.stop_propagation(e.browser_event)
}
