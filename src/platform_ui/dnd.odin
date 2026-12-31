// Ported from vscode/src/vs/platform/dnd/browser/dnd.ts (MIT)
// Connects the drag events of `dom` with the formats of `platform`.
package platform_ui

import "hc:base_ui"
import "hc:dom"
import "hc:platform"

// The data of a drop, for platform.extract_editors_drop_data and the other extract_* procedures. Borrowed during the event.
get_drag_data :: proc(e: ^dom.Event) -> platform.Drag_Data {
	if e.transfer == nil do return {get_data = proc(_: rawptr, _: string) -> string {return ""}}
	return {
		data = e.transfer,
		get_data = proc(data: rawptr, format: string) -> string {return dom.transfer_get_data((^dom.Data_Transfer)(data), format)},
		paths = dom.transfer_files(e.transfer),
	}
}

// containsDragType
event_contains_drag_type :: proc(e: ^dom.Event, drag_types_to_find: ..string) -> bool {
	if e.transfer == nil do return false
	formats := make([dynamic]string, context.temp_allocator)
	for item in e.transfer.items do append(&formats, item.format)
	if dom.transfer_has(e.transfer, base_ui.DATA_TRANSFERS_FILES) do append(&formats, base_ui.DATA_TRANSFERS_FILES)
	return platform.contains_drag_type(formats[:], ..drag_types_to_find)
}

fill_in_editors_drag_data :: proc(inputs: []platform.Dragged_Resource_Editor_Input, e: ^dom.Event) {
	if e.transfer != nil do dom.transfer_set_data(e.transfer, platform.CODE_DATA_TRANSFER_EDITORS, platform.editors_to_drag_data(inputs, context.temp_allocator))
}

fill_in_symbols_drag_data :: proc(symbols: []platform.Document_Symbol_Transfer_Data, e: ^dom.Event) {
	if e.transfer != nil do dom.transfer_set_data(e.transfer, platform.CODE_DATA_TRANSFER_SYMBOLS, platform.symbols_to_drag_data(symbols, context.temp_allocator))
}

fill_in_markers_drag_data :: proc(markers: []platform.Marker_Transfer_Data, e: ^dom.Event) {
	if e.transfer != nil do dom.transfer_set_data(e.transfer, platform.CODE_DATA_TRANSFER_MARKERS, platform.markers_to_drag_data(markers, context.temp_allocator))
}

// Adds the formats of the registered contributions to a drag of resources.
fill_in_contributed_drag_data :: proc(resources: []platform.Resource_Stat, e: ^dom.Event) {
	if e.transfer == nil do return
	for c in platform.get_drag_and_drop_contributions() do if c.set_data != nil {
		c.set_data(c.data, resources, e.transfer, proc(drag: rawptr, format, value: string) {
			dom.transfer_set_data((^dom.Data_Transfer)(drag), format, value)
		})
	}
}
