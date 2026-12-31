// Ported from vscode/src/vs/base/browser/browser.ts (MIT)
// Also DEFAULT_FONT_FAMILY of fonts.ts. The title bar area (window controls overlay) is in window_controls_overlay.odin.
package base_ui

import "hc:base"
import "hc:dom"

// The native host behaves like Chromium in Electron: use these where upstream asks for the user agent.
IS_FIREFOX :: false
IS_WEBKIT :: true
IS_CHROME :: true
IS_SAFARI :: false
IS_ELECTRON :: true

when ODIN_OS == .Windows {
	DEFAULT_FONT_FAMILY :: `"Segoe WPC", "Segoe UI", sans-serif`
} else when ODIN_OS == .Darwin {
	DEFAULT_FONT_FAMILY :: "-apple-system, BlinkMacSystemFont, sans-serif"
} else {
	DEFAULT_FONT_FAMILY :: `system-ui, "Ubuntu", "Droid Sans", sans-serif`
}

@(private = "file")
Window_Zoom :: struct {
	doc:                     ^dom.Document,
	zoom_level, zoom_factor: f64,
	fullscreen:              bool,
}

@(private = "file")
Window_Manager :: struct {
	windows:                  [dynamic]Window_Zoom,
	forget:                   base.Disposable,
	on_did_change_zoom_level: base.Emitter(^dom.Document),
	on_did_change_fullscreen: base.Emitter(^dom.Document),
}
@(private = "file")
manager: Window_Manager

@(private = "file")
zoom_of :: proc(doc: ^dom.Document) -> ^Window_Zoom {
	for &w in manager.windows do if w.doc == doc do return &w
	if manager.windows.allocator.procedure == nil {
		manager.windows.allocator = ui_heap()
		manager.forget = base.event_subscribe(on_did_unregister_window(), nil, proc(_: rawptr, doc: ^dom.Document) {
			for w, i in manager.windows do if w.doc == doc {
				unordered_remove(&manager.windows, i)
				return
			}
		})
	}
	append(&manager.windows, Window_Zoom{doc = doc, zoom_factor = 1})
	return &manager.windows[len(manager.windows) - 1]
}

// A zoom index, e.g. 1, 2, 3. This only records the level; the host changes the scale of the document.
set_zoom_level :: proc(zoom_level: f64, doc: ^dom.Document) {
	w := zoom_of(doc)
	if w.zoom_level == zoom_level do return
	w.zoom_level = zoom_level
	base.fire(&manager.on_did_change_zoom_level, doc)
}
get_zoom_level :: proc(doc: ^dom.Document) -> f64 {return zoom_of(doc).zoom_level}
on_did_change_zoom_level :: proc() -> base.Event(^dom.Document) {
	context.allocator = ui_heap()
	return base.emitter_event(&manager.on_did_change_zoom_level)
}

// The zoom scale for an index, e.g. 1, 1.2, 1.4
set_zoom_factor :: proc(zoom_factor: f64, doc: ^dom.Document) {zoom_of(doc).zoom_factor = zoom_factor}
get_zoom_factor :: proc(doc: ^dom.Document) -> f64 {return zoom_of(doc).zoom_factor}

set_fullscreen :: proc(fullscreen: bool, doc: ^dom.Document) {
	w := zoom_of(doc)
	if w.fullscreen == fullscreen do return
	w.fullscreen = fullscreen
	base.fire(&manager.on_did_change_fullscreen, doc)
}
is_fullscreen :: proc(doc: ^dom.Document) -> bool {return zoom_of(doc).fullscreen}
on_did_change_fullscreen :: proc() -> base.Event(^dom.Document) {
	context.allocator = ui_heap()
	return base.emitter_event(&manager.on_did_change_fullscreen)
}
