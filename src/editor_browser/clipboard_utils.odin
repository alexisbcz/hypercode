// Ported from vscode/src/vs/editor/browser/controller/editContext/clipboardUtils.ts (MIT)
package editor_browser

import "base:runtime"
import "core:strings"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"

// Private clipboard format that carries Clipboard_Stored_Metadata as JSON.
CLIPBOARD_METADATA_FORMAT :: "vscode-editor-data"

// Set while the command "copy with syntax highlighting" runs.
copy_options_force_copy_with_syntax_highlighting: bool

// For commands that write to the clipboard themselves. Both results are in temporary memory; the metadata is remembered.
generate_data_to_copy_and_store_in_memory :: proc(view_model: ^ec.View_Model) -> (data_to_copy: Clipboard_Data_To_Copy, metadata: Clipboard_Stored_Metadata) {
	data_to_copy = generate_data_to_copy(view_model)
	metadata = metadata_of(data_to_copy)
	in_memory_clipboard_metadata_set(data_to_copy.text, metadata)
	return
}

@(private = "file")
generate_data_to_copy :: proc(view_model: ^ec.View_Model) -> (data: Clipboard_Data_To_Copy) {
	temp := context.temp_allocator
	options := ec.view_model_get_editor_options(view_model)
	states := ec.view_model_get_cursor_states(view_model, temp)
	ranges := make([]ec.Range, len(states), temp)
	for state, i in states do ranges[i] = state.model_state.selection.range

	plain := ec.view_model_get_plain_text_to_copy(view_model, ranges, options.empty_selection_clipboard, base.IS_WINDOWS, temp)
	data.source_ranges = plain.source_ranges
	data.is_from_empty_selection = options.empty_selection_clipboard && len(ranges) == 1 && ec.range_is_empty(ranges[0])
	data.is_block = ec.view_model_get_cursor_column_select_data(view_model).is_real
	size := len(plain.source_text)
	if len(plain.source_text) == 1 {
		data.text = plain.source_text[0]
		size = len(data.text)
	} else if len(plain.source_text) > 1 {
		data.multicursor_text = plain.source_text
		data.text = base.text_join_utf16(plain.source_text, ec.text_model_get_eol(view_model.model), temp)
	}
	if copy_options_force_copy_with_syntax_highlighting || options.copy_with_syntax_highlighting && size < 65536 {
		if rich, ok := ec.view_model_get_rich_text_to_copy(view_model, ranges, options.empty_selection_clipboard, temp); ok {
			data.html, data.mode = rich.html, rich.mode
		}
	}
	return
}

// With a new id, in temporary memory.
@(private = "file")
metadata_of :: proc(data: Clipboard_Data_To_Copy) -> Clipboard_Stored_Metadata {
	return {
		id                      = base.generate_uuid(context.temp_allocator),
		is_from_empty_selection = data.is_from_empty_selection,
		is_block                = data.is_block,
		multicursor_text        = data.multicursor_text,
		mode                    = data.mode,
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// `InMemoryClipboardMetadataManager`: every time we write to the clipboard, we record a bit of extra metadata here. Every time we
// read from the clipboard, if the text matches our last written text, we can fetch the previous metadata.

@(private = "file")
In_Memory_Clipboard_Metadata :: struct {
	last_copied_value: string16,
	data:              Clipboard_Stored_Metadata,
	has_value:         bool,
}

@(private = "file")
last_state: In_Memory_Clipboard_Metadata

@(private = "file")
last_state_clear :: proc() {
	context.allocator = runtime.heap_allocator()
	base.text_delete_utf16(last_state.last_copied_value)
	delete(last_state.data.id)
	delete(last_state.data.mode)
	for text in last_state.data.multicursor_text do base.text_delete_utf16(text)
	delete(last_state.data.multicursor_text)
	last_state = {}
}

// Copies its arguments.
in_memory_clipboard_metadata_set :: proc(last_copied_value: string16, data: Clipboard_Stored_Metadata) {
	context.allocator = runtime.heap_allocator()
	copied := In_Memory_Clipboard_Metadata {
		last_copied_value = base.text_clone_utf16(last_copied_value),
		data              = data,
		has_value         = true,
	}
	copied.data.id = strings.clone(data.id)
	copied.data.mode = strings.clone(data.mode)
	if data.multicursor_text != nil {
		copied.data.multicursor_text = make([]string16, len(data.multicursor_text))
		for text, i in data.multicursor_text do copied.data.multicursor_text[i] = base.text_clone_utf16(text)
	}
	last_state_clear()
	last_state = copied
}

// Borrowed until the next copy, or the next question about another text, which forgets it.
in_memory_clipboard_metadata_get :: proc(pasted_text: string16) -> Maybe(Clipboard_Stored_Metadata) {
	if last_state.has_value && last_state.last_copied_value == pasted_text do return last_state.data
	last_state_clear()
	return nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Transfer format

// In temporary memory.
clipboard_stored_metadata_to_json :: proc(m: Clipboard_Stored_Metadata) -> string {
	context.allocator = context.temp_allocator
	o := base.js_object_create()
	base.js_object_set(o, "version", f64(1))
	base.js_object_set(o, "id", base.js_string(m.id))
	base.js_object_set(o, "isFromEmptySelection", m.is_from_empty_selection)
	base.js_object_set(o, "isBlock", m.is_block)
	texts: base.Js_Value = base.Js_Null{}
	if m.multicursor_text != nil {
		list := base.js_array_create()
		for text in m.multicursor_text do append(&list.items, base.js_string(base.utf16_to_string(text)))
		texts = list
	}
	base.js_object_set(o, "multicursorText", texts)
	mode: base.Js_Value = base.Js_Null{}
	if m.mode != "" do mode = base.js_string(m.mode)
	base.js_object_set(o, "mode", mode)
	return base.js_value_stringify(o)
}

// Accepts what any application put there: anything unexpected is ignored. In temporary memory.
clipboard_stored_metadata_from_json :: proc(text: string) -> Maybe(Clipboard_Stored_Metadata) {
	if text == "" do return nil
	context.allocator = context.temp_allocator
	errors: [dynamic]base.Json_Parse_Error
	value := base.json_parse(text, &errors)
	if len(errors) > 0 do return nil
	o, is_object := value.(^base.Js_Object)
	if !is_object do return nil
	if version, ok := base.js_object_get(o, "version").(f64); !ok || version != 1 do return nil
	m: Clipboard_Stored_Metadata
	m.id, _ = base.js_object_get(o, "id").(string)
	m.is_from_empty_selection, _ = base.js_object_get(o, "isFromEmptySelection").(bool)
	m.is_block, _ = base.js_object_get(o, "isBlock").(bool)
	m.mode, _ = base.js_object_get(o, "mode").(string)
	if list, ok := base.js_object_get(o, "multicursorText").(^base.Js_Array); ok {
		texts := make([]string16, len(list.items))
		for item, i in list.items {
			s, is_string := item.(string)
			if !is_string do return m
			texts[i] = base.string_to_utf16(s)
		}
		m.multicursor_text = texts
	}
	return m
}

@(private = "file")
get_text_data :: proc(t: ^dom.Data_Transfer) -> (text: string16, metadata: Maybe(Clipboard_Stored_Metadata)) {
	text = dom.transfer_get_text(t)
	metadata = clipboard_stored_metadata_from_json(dom.transfer_get_data(t, CLIPBOARD_METADATA_FORMAT))
	if len(text) > 0 || metadata != nil do return
	// Files copied in a file manager come without text: paste their paths.
	if files := dom.transfer_files(t); len(files) > 0 {
		text = base.string_to_utf16(strings.join(files, "\n", context.temp_allocator), context.temp_allocator)
	}
	return
}

@(private = "file")
set_text_data :: proc(t: ^dom.Data_Transfer, data: ^Clipboard_Data_To_Copy, metadata: Clipboard_Stored_Metadata) {
	dom.transfer_set_text(t, data.text)
	if data.html != "" do dom.transfer_set_data(t, "text/html", data.html)
	dom.transfer_set_data(t, CLIPBOARD_METADATA_FORMAT, clipboard_stored_metadata_to_json(metadata))
}

// ---------------------------------------------------------------------------------------------------------------------
// Events. They are valid during the callback only. Read and write other formats with the `dom.transfer_*` procedures on
// `transfer`; `to_external_vs_data_transfer` turns it into a VS_Data_Transfer.


create_clipboard_copy_event :: proc(e: ^dom.Event, is_cut: bool, ctx: ^ec.View_Context) -> Clipboard_Copy_Event {
	data := generate_data_to_copy(ctx.view_model)
	return {
		is_cut = is_cut,
		transfer = e.transfer,
		data_to_copy = data,
		data = e,
		ensure_clipboard_gets_editor_data = proc(event: ^Clipboard_Copy_Event) {
			dom.prevent_default(cast(^dom.Event)event.data)
			metadata := metadata_of(event.data_to_copy)
			if event.transfer != nil do set_text_data(event.transfer, &event.data_to_copy, metadata)
			in_memory_clipboard_metadata_set(event.data_to_copy.text, metadata)
		},
	}
}

// The default processing is skipped.
clipboard_copy_event_set_handled :: proc(e: ^Clipboard_Copy_Event) {
	e.is_handled = true
	dom.prevent_default(cast(^dom.Event)e.data)
	dom.stop_immediate_propagation(cast(^dom.Event)e.data)
}

create_clipboard_paste_event :: proc(e: ^dom.Event) -> Clipboard_Paste_Event {
	r := Clipboard_Paste_Event{browser_event = e, transfer = e.transfer}
	if e.transfer != nil do r.text, r.metadata = get_text_data(e.transfer)
	if r.metadata == nil do r.metadata = in_memory_clipboard_metadata_get(r.text)
	return r
}

// The default processing is skipped.
clipboard_paste_event_set_handled :: proc(e: ^Clipboard_Paste_Event) {
	e.is_handled = true
	if e.browser_event == nil do return
	dom.prevent_default(e.browser_event)
	dom.stop_immediate_propagation(e.browser_event)
}
