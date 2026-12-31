// Accessibility on systems without a bridge yet: nobody asks, nobody listens. See accessibility.odin.
#+build !darwin
package gfx

window_set_accessible_source :: proc(w: ^Window, source: Accessible_Source) {}
window_accessible_event :: proc(w: ^Window, id: Accessible_Id, event: Accessible_Event) {}
window_accessible_gone :: proc(w: ^Window, id: Accessible_Id) {}
window_announce :: proc(w: ^Window, text: string, assertive: bool) {}
screen_reader_is_running :: proc() -> bool { return false }
screen_reader_subscribe :: proc(data: rawptr, call: proc(data: rawptr, running: bool)) {}
screen_reader_unsubscribe :: proc(data: rawptr) {}
