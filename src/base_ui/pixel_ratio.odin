// Ported from vscode/src/vs/base/browser/pixelRatio.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

// One per window, owned by the registry; ends with unregister_window.
Pixel_Ratio_Monitor :: struct {
	doc:           ^dom.Document,
	value:         f64, // device pixels per point
	on_did_change: base.Emitter(f64),
}

@(private = "file")
monitors: [dynamic]^Pixel_Ratio_Monitor

// PixelRatio.getInstance(window). The window must be registered.
pixel_ratio_get_instance :: proc(doc: ^dom.Document) -> ^Pixel_Ratio_Monitor {
	for m in monitors do if m.doc == doc do return m
	w := get_registered_window(doc)
	assert(w != nil, "register_window was not called")
	context.allocator = ui_heap()
	if monitors.allocator.procedure == nil do monitors.allocator = ui_heap()
	m := new(Pixel_Ratio_Monitor)
	m.doc, m.value = doc, doc.scale
	append(&monitors, m)
	base.store_add(&w.disposables, dom.add_listener(doc.window, .Resize, m, proc(data: rawptr, _: ^dom.Event) {
		self := cast(^Pixel_Ratio_Monitor)data
		if self.doc.scale == self.value do return
		self.value = self.doc.scale
		base.fire(&self.on_did_change, self.value)
	}))
	base.store_add(&w.disposables, base.to_disposable(m, proc(data: rawptr) {
		self := cast(^Pixel_Ratio_Monitor)data
		for other, i in monitors do if other == self {
			unordered_remove(&monitors, i)
			break
		}
		base.emitter_destroy(&self.on_did_change)
		free(self, ui_heap())
	}))
	return m
}
