// Ported from vscode/src/vs/base/browser/dnd.ts and ui/dnd/dnd.ts (MIT)
package base_ui

import "hc:base"
import "hc:dom"

// DataTransfers
DATA_TRANSFERS_RESOURCES :: "ResourceURLs"
DATA_TRANSFERS_DOWNLOAD_URL :: "DownloadURL"
DATA_TRANSFERS_FILES :: "Files"
DATA_TRANSFERS_TEXT :: base.MIMES_TEXT
DATA_TRANSFERS_INTERNAL_URI_LIST :: "application/vnd.code.uri-list"

// Calls back when a drag stays over the container for 800ms. Must not move after init.
Delayed_Drag_Handler :: struct {
	data:     rawptr,
	callback: proc(data: rawptr),
	timeout:  base.Timer,
	store:    base.Disposable_Store,
}

delayed_drag_handler_init :: proc(h: ^Delayed_Drag_Handler, container: ^dom.Element, data: rawptr, callback: proc(data: rawptr)) {
	h^ = {data = data, callback = callback}
	h.store.items.allocator = ui_heap()
	base.store_add(&h.store, dom.add_listener(container, .Drag_Over, h, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Delayed_Drag_Handler)data
		dom.prevent_default(e) // needed so that the drop event fires
		if self.timeout != 0 do return
		self.timeout = base.set_timeout(800, self, proc(data: rawptr) {
			self := cast(^Delayed_Drag_Handler)data
			self.timeout = 0
			self.callback(self.data)
		})
	}))
	for type in ([?]dom.Event_Type{.Drag_Leave, .Drop, .Drag_End}) {
		base.store_add(&h.store, dom.add_listener(container, type, h, proc(data: rawptr, _: ^dom.Event) {
			delayed_drag_handler_clear(cast(^Delayed_Drag_Handler)data)
		}))
	}
}

@(private = "file")
delayed_drag_handler_clear :: proc(h: ^Delayed_Drag_Handler) {
	base.clear_timeout(h.timeout)
	h.timeout = 0
}

delayed_drag_handler_destroy :: proc(h: ^Delayed_Drag_Handler) {
	base.store_destroy(&h.store)
	delayed_drag_handler_clear(h)
}

// IDragAndDropData. What `get_data` returns depends on the source of the drag. `kind` replaces upstream's instanceof tests.
Drag_And_Drop_Data_Kind :: enum u8 {
	Other,
	Elements,          // ^Elements_Drag_And_Drop_Data, from this list
	External_Elements, // ^Elements_Drag_And_Drop_Data, from another list
	Native,            // ^Native_Drag_And_Drop_Data, from another application
}
Drag_And_Drop_Data :: struct {
	kind:     Drag_And_Drop_Data_Kind,
	data:     rawptr,
	update:   proc(data: rawptr, transfer: ^dom.Data_Transfer), // optional
	get_data: proc(data: rawptr) -> rawptr,
}

// Upstream draws a small element as the drag image; the drag session of `dom` shows the label.
apply_drag_image :: proc(e: ^dom.Event, label: string) {
	if e.transfer == nil do return
	dom.transfer_set_drag_label(e.transfer, base.string_to_utf16(label, context.temp_allocator))
}
