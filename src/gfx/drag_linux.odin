// Files and text dropped on a window. SDL cannot start a drag: package dom then drags inside the window by itself.
package gfx

import "core:strings"
import sdl "vendor:sdl3"

@(private)
drop_clear :: proc(w: ^Window_Impl) {
	context.allocator = app.ctx.allocator
	for path in w.drop_paths do delete(path)
	clear(&w.drop_paths)
	clear(&w.drop_text)
	w.dropping = false
}

// What is dragged is only known when it is dropped. Until then the content sees a file without a name, which is right nearly always.
@(private)
drop_event :: proc(w: ^Window_Impl, e: ^sdl.DropEvent) {
	context.allocator = app.ctx.allocator
	UNKNOWN := []string{""}
	at := Vec2{e.x, e.y} * w.factor
	#partial switch e.type {
	case .DROP_BEGIN:
		drop_clear(w)
	case .DROP_POSITION:
		phase := Drag_Phase.Over if w.dropping else .Enter
		w.dropping, w.mouse = true, at
		window_dispatch(w, Drag_Event{phase = phase, pos = at, paths = UNKNOWN, mods = modifiers_now()})
	case .DROP_FILE:
		path := string(e.data)
		if strings.has_prefix(path, "file:") do path = path_of_url(path)
		if strings.has_prefix(path, "/") do append(&w.drop_paths, strings.clone(path))
		w.mouse = at
	case .DROP_TEXT:
		if len(w.drop_text) > 0 do append(&w.drop_text, '\n')
		append(&w.drop_text, ..transmute([]u16)utf16_of(string(e.data)))
		w.mouse = at
	case .DROP_COMPLETE:
		mods := modifiers_now()
		if w.dropping do window_dispatch(w, Drag_Event{phase = .Leave, pos = w.mouse, paths = UNKNOWN, mods = mods})
		w.dropping = false
		if len(w.drop_paths) > 0 || len(w.drop_text) > 0 {
			drop := Drag_Event{phase = .Enter, pos = w.mouse, paths = w.drop_paths[:], mods = mods}
			if len(w.drop_paths) == 0 do drop.text = string16(w.drop_text[:])
			if window_dispatch(w, drop) {
				drop.phase = .Drop
				window_dispatch(w, drop)
			} else {
				drop.phase = .Leave
				window_dispatch(w, drop)
			}
		}
		drop_clear(w)
	}
}

// False: there is no system drag session. The caller drags inside the window.
window_start_drag :: proc(w: ^Window, source: Drag_Source) -> bool { return false }
