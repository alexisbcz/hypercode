// Ported from vscode/src/vs/editor/contrib/dropOrPasteInto/browser/{copyPasteController.ts,copyPasteContribution.ts} (MIT)
//
// Differences: when it is clear at once that only the provider for plain text applies, the editor goes on with its own paste, so a paste
// of text never waits. What upstream writes as `defaultPastePayload` is already in the editor's own clipboard metadata, which comes from
// the same copy; the format of this file has only the id and the types of the providers.
package editor_contrib

import "core:strings"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

COPY_PASTE_CONTROLLER_ID :: "editor.contrib.copyPasteActionController"
CHANGE_PASTE_TYPE_COMMAND_ID :: "editor.changePasteType"
PASTE_AS_COMMAND_ID :: "editor.action.pasteAs"
PASTE_AS_PREFERENCE_CONFIG :: "editor.pasteAs.preferences"

@(private = "file")
COPY_METADATA_MIME :: "application/vnd.code.copymetadata"

PASTE_WIDGET_VISIBLE := platform.Raw_Context_Key {
	key           = "pasteWidgetVisible",
	default_value = false,
	description   = "Whether the paste widget is showing",
}

// nil: no preference.
Paste_Preference :: union {
	base.Hierarchical_Kind, // `only`
	[]base.Hierarchical_Kind, // `preferences`
	string, // `providerId`, only used internally
}

Copy_Paste_Controller :: struct {
	editor:           ^eb.Code_Editor,
	current:          ^Paste_Operation,
	is_paste_as:      bool, // during copy_paste_controller_paste_as
	preferred:        Paste_Preference,
	progress_manager: Inline_Progress_Manager,
	widget_manager:   Post_Edit_Widget_Manager,
	store:            base.Disposable_Store,
}

@(private = "file")
configure_default_action: ^base.Action

@(private = "file")
alive_controllers: [dynamic]^Copy_Paste_Controller

// Offered below the edits. Borrowed forever; nil removes it.
copy_paste_controller_set_configure_default_action :: proc(action: ^base.Action) {configure_default_action = action}

copy_paste_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Copy_Paste_Controller {
	return cast(^Copy_Paste_Controller)eb.code_editor_get_contribution(editor, COPY_PASTE_CONTROLLER_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Copy_Paste_Controller, editing_heap())
	c.editor = editor
	alive_controllers.allocator = editing_heap()
	append(&alive_controllers, c)
	c.store.items.allocator = editing_heap()
	base.store_add(&c.store, base.subscribe(&editor.on_will_copy, c, handle_copy))
	base.store_add(&c.store, base.subscribe(&editor.on_will_cut, c, handle_copy))
	base.store_add(&c.store, base.subscribe(&editor.on_will_paste, c, handle_paste))
	inline_progress_manager_init(&c.progress_manager, "pasteIntoEditor", editor)
	post_edit_widget_manager_init(
		&c.widget_manager, "pasteIntoEditor", editor, PASTE_WIDGET_VISIBLE, CHANGE_PASTE_TYPE_COMMAND_ID, "Show paste options...",
		proc() -> ^base.Action {return configure_default_action},
		&c.progress_manager,
	)
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Copy_Paste_Controller)data
		for other, i in alive_controllers do if other == c {
			unordered_remove(&alive_controllers, i)
			break
		}
		cancel_current(c)
		base.store_destroy(&c.store)
		post_edit_widget_manager_destroy(&c.widget_manager)
		inline_progress_manager_destroy(&c.progress_manager)
		free(c, editing_heap())
	}}
}

copy_paste_controller_change_paste_type :: proc(c: ^Copy_Paste_Controller) {post_edit_widget_manager_try_show_selector(&c.widget_manager)}

copy_paste_controller_clear_widgets :: proc(c: ^Copy_Paste_Controller) {post_edit_widget_manager_clear(&c.widget_manager)}

// Lets the user choose how to paste, or takes the first edit that `preferred` allows. The preference is borrowed for the call.
// The result is the caller's reference, or nil.
copy_paste_controller_paste_as :: proc(c: ^Copy_Paste_Controller, preferred: Paste_Preference = nil) -> ^base.Promise(struct{}) {
	eb.code_editor_focus(c.editor)
	c.is_paste_as, c.preferred = true, preferred
	// The paste event arrives during the call
	running := platform.command_service_execute_command(c.editor.services.commands, "editor.action.clipboardPasteAction")
	c.is_paste_as, c.preferred = false, nil
	base.promise_release(running)
	return copy_paste_controller_finished_paste(c.editor)
}

// Resolves when the paste that runs is over: a reference for the caller. nil: there is none.
copy_paste_controller_finished_paste :: proc(editor: ^eb.Code_Editor) -> ^base.Promise(struct{}) {
	c := copy_paste_controller_get(editor)
	return base.promise_retain(c.current.promise) if c != nil && c.current != nil else nil
}

@(private = "file")
is_paste_as_enabled :: proc(c: ^Copy_Paste_Controller) -> bool {return eb.code_editor_get_options(c.editor).paste_as.enabled}

// ---------------------------------------------------------------------------------------------------------------------
// Copying: providers may prepare data, which is shared by all editors

@(private = "file")
Copy_Operation :: struct {
	refs:    int, // the global, the pastes that use it, the items made from it and each provider that still works
	handle:  string, // owned
	ranges:  []ec.Range, // owned
	input:   base.VS_Data_Transfer,
	entries: []Copy_Entry,
}

@(private = "file")
Copy_Entry :: struct {
	mime_types: []string, // owned
	cts:        ^base.Cancellation_Token_Source,
	promise:    ^base.Promise(^base.VS_Data_Transfer), // may be nil
}

@(private = "file")
current_copy: ^Copy_Operation

@(private = "file")
copy_operation_release :: proc(data: rawptr) {
	o := cast(^Copy_Operation)data
	o.refs -= 1
	if o.refs > 0 do return
	for entry in o.entries {
		if entry.promise != nil do base.promise_release(entry.promise)
		base.cancellation_token_source_destroy(entry.cts)
		for mime in entry.mime_types do delete(mime, editing_heap())
		delete(entry.mime_types, editing_heap())
	}
	delete(o.entries, editing_heap())
	delete(o.ranges, editing_heap())
	delete(o.handle, editing_heap())
	base.vs_data_transfer_destroy(&o.input)
	free(o, editing_heap())
}

@(private = "file")
handle_copy :: proc(data: rawptr, e: ^eb.Clipboard_Copy_Event) {
	c := cast(^Copy_Paste_Controller)data
	editor := c.editor
	model := eb.code_editor_get_model(editor)
	if !eb.code_editor_has_text_focus(editor) || !is_paste_as_enabled(c) || model == nil || e.transfer == nil do return

	features := platform.services_get(editor.services, ec.Language_Features_Service)
	providers := make([dynamic]^ec.Document_Paste_Edit_Provider, context.temp_allocator)
	for p in ec.language_feature_registry_ordered(&features.document_paste_edit_provider, model, allocator = context.temp_allocator) {
		if p.prepare_document_paste != nil do append(&providers, p)
	}
	if len(providers) == 0 do return

	// Save off a handle pointing to data that the editor maintains.
	o := new(Copy_Operation, editing_heap())
	o.refs = 1
	o.handle = base.generate_uuid(editing_heap())
	o.ranges = make([]ec.Range, len(e.data_to_copy.source_ranges), editing_heap())
	copy(o.ranges, e.data_to_copy.source_ranges)
	base.vs_data_transfer_init(&o.input, editing_heap())
	o.entries = make([]Copy_Entry, len(providers), editing_heap())

	json := base.js_object_create(context.temp_allocator)
	base.js_object_set(json, "id", base.js_string(o.handle, context.temp_allocator))
	types := base.js_array_create(context.temp_allocator)
	for p, i in providers {
		entry := &o.entries[i]
		entry.mime_types = make([]string, len(p.copy_mime_types), editing_heap())
		for mime, j in p.copy_mime_types {
			entry.mime_types[j] = strings.clone(mime, editing_heap())
			append(&types.items, base.js_string(mime, context.temp_allocator))
		}
	}
	base.js_object_set(json, "providerCopyMimeTypes", types)
	dom.transfer_set_data(e.transfer, COPY_METADATA_MIME, base.js_value_stringify(json, allocator = context.temp_allocator))

	previous := current_copy
	current_copy = o
	if previous != nil {
		for entry in previous.entries do base.cancellation_token_source_cancel(entry.cts)
		copy_operation_release(previous)
	}
	for p, i in providers {
		entry := &o.entries[i]
		entry.cts = base.cancellation_token_source_create()
		entry.promise = p.prepare_document_paste(p.data, model, o.ranges, &o.input, base.cancellation_token_source_token(entry.cts))
		if entry.promise == nil do continue
		o.refs += 1
		base.promise_then(entry.promise, o, proc(data: rawptr, _: ^base.VS_Data_Transfer, err: base.Error) {
			base.on_unexpected_error(err)
			copy_operation_release(data)
		}, copy_operation_release)
	}
}

// An item of the copy operation for another data transfer, which holds the operation.
@(private = "file")
Shared_Item :: struct {
	operation: ^Copy_Operation,
	item:      ^base.Data_Transfer_Item,
}

@(private = "file")
share_item :: proc(o: ^Copy_Operation, item: ^base.Data_Transfer_Item) -> ^base.Data_Transfer_Item {
	if text, ok := item.value.?; ok do return base.create_string_data_transfer_item(text, item.id, editing_heap())
	o.refs += 1
	shared := new_clone(Shared_Item{o, item}, editing_heap())
	destroy :: proc(data: rawptr) {
		copy_operation_release((cast(^Shared_Item)data).operation)
		free(data, editing_heap())
	}
	if file, ok := item.file.?; ok {
		return base.create_file_data_transfer_item(file.name, file.uri, shared, proc(data: rawptr) -> ^base.Promise([]u8) {
			file := (cast(^Shared_Item)data).item.file.?
			return file.read(file.data)
		}, item.id, destroy, editing_heap())
	}
	return base.create_lazy_string_data_transfer_item(shared, proc(data: rawptr) -> ^base.Promise(string) {
		return base.data_transfer_item_as_string((cast(^Shared_Item)data).item)
	}, item.id, destroy, editing_heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Pasting

// Lives until nothing refers to it any more. `is_finished` comes first: then only the references count.
@(private = "file")
Paste_Operation :: struct {
	refs:            int,
	is_finished:     bool,
	controller:      ^Copy_Paste_Controller, // nil when finished
	model:           ^ec.Text_Model,
	providers:       []^ec.Document_Paste_Edit_Provider, // owned; alive only while they are registered
	ranges:          []ec.Range, // owned: the selections
	data_transfer:   base.VS_Data_Transfer,
	copied:          ^Copy_Operation, // a reference, or nil
	pending_copies:  int,

	paste_on_new_line: bool,
	is_block:          bool,
	multicursor_text:  []string16, // owned; nil = none

	is_paste_as:     bool,
	preference:      Paste_Preference, // owned
	cts:             ^base.Cancellation_Token_Source,
	state:           ^Editor_State_Cancellation_Token_Source,
	on_cancel:       base.Disposable, // of the state
	on_abort:        base.Disposable, // of cts
	progress:        int,
	session:         ^Post_Edit_Session, // while the user picks
	promise:         ^base.Promise(struct{}),
}

@(private = "file")
preference_clone :: proc(p: Paste_Preference) -> Paste_Preference {
	switch v in p {
	case base.Hierarchical_Kind: return base.Hierarchical_Kind{strings.clone(v.value, editing_heap())}
	case string: return strings.clone(v, editing_heap())
	case []base.Hierarchical_Kind:
		kinds := make([]base.Hierarchical_Kind, len(v), editing_heap())
		for kind, i in v do kinds[i] = {strings.clone(kind.value, editing_heap())}
		return kinds
	}
	return nil
}

@(private = "file")
operation_release :: proc(data: rawptr) {
	op := cast(^Paste_Operation)data
	op.refs -= 1
	if op.refs > 0 do return
	switch v in op.preference {
	case base.Hierarchical_Kind: delete(v.value, editing_heap())
	case string: delete(v, editing_heap())
	case []base.Hierarchical_Kind:
		for kind in v do delete(kind.value, editing_heap())
		delete(v, editing_heap())
	}
	for text in op.multicursor_text do delete(text, editing_heap())
	delete(op.multicursor_text, editing_heap())
	delete(op.providers, editing_heap())
	delete(op.ranges, editing_heap())
	base.vs_data_transfer_destroy(&op.data_transfer)
	if op.copied != nil do copy_operation_release(op.copied)
	if op.session != nil do post_edit_session_release(op.session)
	base.cancellation_token_source_destroy(op.cts)
	base.promise_release(op.promise)
	free(op, editing_heap())
}

@(private = "file")
operation_finish :: proc(op: ^Paste_Operation) {
	if op.is_finished do return
	op.is_finished = true
	c := op.controller
	op.controller = nil
	if c.current == op do c.current = nil
	base.dispose(&op.on_cancel)
	base.dispose(&op.on_abort)
	editor_state_cancellation_token_source_destroy(op.state)
	op.state = nil
	inline_progress_manager_end(&c.progress_manager, op.progress)
	base.promise_resolve(op.promise, struct{}{})
	operation_release(op)
}

// Finishes it; the providers are told.
@(private = "file")
operation_cancel :: proc(op: ^Paste_Operation) {
	op.refs += 1
	defer operation_release(op)
	base.cancellation_token_source_cancel(op.cts)
	operation_finish(op)
}

@(private = "file")
cancel_current :: proc(c: ^Copy_Paste_Controller) {if c.current != nil do operation_cancel(c.current)}

@(private = "file")
Copy_Metadata :: struct {
	id:         string,
	mime_types: []string,
}

@(private = "file")
fetch_copy_metadata :: proc(e: ^eb.Clipboard_Paste_Event) -> (m: Copy_Metadata) {
	errors := make([dynamic]base.Json_Parse_Error, context.temp_allocator)
	text := dom.transfer_get_data(e.transfer, COPY_METADATA_MIME)
	if text == "" do return
	o, ok := base.json_parse(text, &errors, allocator = context.temp_allocator).(^base.Js_Object)
	if !ok || len(errors) > 0 do return
	m.id, _ = base.js_object_get(o, "id").(string)
	if list, is_list := base.js_object_get(o, "providerCopyMimeTypes").(^base.Js_Array); is_list {
		types := make([dynamic]string, context.temp_allocator)
		for item in list.items do if type, is_string := item.(string); is_string do append(&types, type)
		m.mime_types = types[:]
	}
	return
}

@(private = "file")
provider_matches_preference :: proc(p: ^ec.Document_Paste_Edit_Provider, preference: Paste_Preference) -> bool {
	if id, ok := preference.(string); ok do return p.id == id
	for kind in p.provided_paste_edit_kinds do if preference_contains(preference, kind) do return true
	return false
}

@(private = "file")
preference_contains :: proc(preference: Paste_Preference, kind: base.Hierarchical_Kind) -> bool {
	#partial switch v in preference {
	case base.Hierarchical_Kind: return base.hierarchical_kind_contains(v, kind)
	case []base.Hierarchical_Kind: for preferred in v do if base.hierarchical_kind_contains(preferred, kind) do return true
	}
	return false
}

@(private = "file")
is_supported :: proc(p: ^ec.Document_Paste_Edit_Provider, data_transfer: ^base.VS_Data_Transfer) -> bool {
	for mime in p.paste_mime_types do if base.vs_data_transfer_matches(data_transfer, mime) do return true
	return false
}

@(private = "file")
add_resources :: proc(c: ^Copy_Paste_Controller, data_transfer: ^base.VS_Data_Transfer) {
	// On Linux desktop a nonempty paste can come from PRIMARY, while Explorer resources are on CLIPBOARD.
	when base.IS_LINUX {
		if base.vs_data_transfer_size(data_transfer) > 0 do return
	} else {
		if base.vs_data_transfer_has(data_transfer, base.MIMES_URI_LIST) do return
	}
	resources := platform.clipboard_service_read_resources(c.editor.services.clipboard, context.temp_allocator)
	if len(resources) == 0 do return
	text := base.uri_list_create(resources, context.temp_allocator)
	base.vs_data_transfer_append(data_transfer, base.MIMES_URI_LIST, base.create_string_data_transfer_item(text, allocator = editing_heap()))
}

@(private = "file")
handle_paste :: proc(data: rawptr, e: ^eb.Clipboard_Paste_Event) {
	c := cast(^Copy_Paste_Controller)data
	editor := c.editor
	if !eb.code_editor_has_text_focus(editor) || e.transfer == nil do return
	if messages := message_controller_get(editor); messages != nil do message_controller_close_message(messages)
	cancel_current(c)

	model := eb.code_editor_get_model(editor)
	// Never enabled if the editor is readonly. Or feature disabled (but still enable if paste was explicitly requested)
	if model == nil || eb.code_editor_get_options(editor).read_only || !is_paste_as_enabled(c) && !c.is_paste_as do return
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)

	data_transfer := eb.to_external_vs_data_transfer(e.transfer, allocator = editing_heap())
	is_taken := false
	defer if !is_taken do base.vs_data_transfer_destroy(&data_transfer)
	base.vs_data_transfer_delete(&data_transfer, COPY_METADATA_MIME)

	metadata := fetch_copy_metadata(e)
	potential := make([dynamic]string, context.temp_allocator)
	cursor: base.Js_Map_Cursor
	for mime in base.js_map_next(&data_transfer.entries, &cursor) do append(&potential, mime)
	append(&potential, ..metadata.mime_types)
	append(&potential, base.MIMES_URI_LIST) // there may be resources in the clipboard

	features := platform.services_get(editor.services, ec.Language_Features_Service)
	providers := make([dynamic]^ec.Document_Paste_Edit_Provider, context.temp_allocator)
	for p in ec.language_feature_registry_ordered(&features.document_paste_edit_provider, model, allocator = context.temp_allocator) {
		// Filter out providers that don't match the requested paste types
		if c.is_paste_as && c.preferred != nil && !provider_matches_preference(p, c.preferred) do continue
		// And providers that don't handle any of mime types in the clipboard
		for mime in p.paste_mime_types do if base.matches_mime_type(mime, potential[:]) {
			append(&providers, p)
			break
		}
	}
	if len(providers) == 0 {
		if c.is_paste_as && c.preferred != nil {
			show_no_edit_message(editor, ec.range_get_start_position(selections[0].range), c.preferred)
			e.is_handled = true // Also prevent default paste from applying
		}
		return
	}

	uses_copy := metadata.id != "" && current_copy != nil && current_copy.handle == metadata.id
	if !c.is_paste_as && !uses_copy {
		// Nothing to wait for. The editor pastes plain text by itself.
		add_resources(c, &data_transfer)
		only_default := true
		for p in providers do only_default &&= is_default_text_paste_provider(p) || !is_supported(p, &data_transfer)
		if only_default do return
	}

	// Prevent the editor's default paste handler from running.
	// Note that after this point, we are fully responsible for handling paste.
	// If we can't provide a paste for any reason, we need to explicitly delegate pasting back to the editor.
	e.is_handled = true
	is_taken = true

	op := new(Paste_Operation, editing_heap())
	op.refs = 1
	op.controller, op.model, op.data_transfer = c, model, data_transfer
	op.promise = base.promise_create(struct{})
	op.providers = make([]^ec.Document_Paste_Edit_Provider, len(providers), editing_heap())
	copy(op.providers, providers[:])
	op.ranges = make([]ec.Range, len(selections), editing_heap())
	for s, i in selections do op.ranges[i] = s.range
	if m, ok := e.metadata.?; ok {
		op.paste_on_new_line, op.is_block = m.is_from_empty_selection, m.is_block
		if m.multicursor_text != nil {
			op.multicursor_text = make([]string16, len(m.multicursor_text), editing_heap())
			for text, i in m.multicursor_text do op.multicursor_text[i] = base.text_clone(text, editing_heap())
		}
	}
	op.is_paste_as = c.is_paste_as
	if c.is_paste_as do op.preference = preference_clone(c.preferred)
	op.cts = base.cancellation_token_source_create()
	token := base.cancellation_token_source_token(op.cts)
	op.state = editor_state_cancellation_token_source_create(editor, {.Value, .Selection}, nil, token)
	op.on_cancel = base.cancellation_token_on_cancellation_requested(editor_state_cancellation_token_source_token(op.state), op, proc(data: rawptr, _: struct{}) {
		operation_cancel(cast(^Paste_Operation)data)
	})
	c.current = op

	op.refs += 1
	defer operation_release(op)
	begin_progress(op)
	if uses_copy do merge_in_data_from_copy(op)
	else do after_merge(op)
}

@(private = "file")
begin_progress :: proc(op: ^Paste_Operation) {
	c := op.controller
	if !op.is_paste_as {
		op.progress = inline_progress_manager_begin(&c.progress_manager, ec.range_get_end_position(op.ranges[0]), "Running paste handlers. Click to cancel and do basic paste", op, proc(data: rawptr) {
			op := cast(^Paste_Operation)data
			op.refs += 1
			defer operation_release(op)
			editor := op.controller.editor
			operation_cancel(op)
			apply_default_paste(op, editor)
		})
		return
	}
	service := c.editor.services.progress
	if service == nil do return
	shown := service.with_progress(service.data, {location = .Window, title = "Running paste handlers"}, op, proc(data: rawptr, _: platform.Progress_Reporter) -> ^base.Promise(struct{}) {
		return base.promise_retain((cast(^Paste_Operation)data).promise)
	}, nil)
	if shown != nil do base.promise_release(shown)
}

@(private = "file")
merge_in_data_from_copy :: proc(op: ^Paste_Operation) {
	op.copied = current_copy
	op.copied.refs += 1
	op.pending_copies = 1
	for entry in op.copied.entries {
		if !is_wanted(op, entry) || entry.promise == nil do continue
		op.pending_copies += 1
		op.refs += 1
		base.promise_then(entry.promise, op, proc(data: rawptr, _: ^base.VS_Data_Transfer, _: base.Error) {copy_arrived(data)}, copy_arrived)
	}
	op.refs += 1
	copy_arrived(op)
}

// Only providers that have data we may care about
@(private = "file")
is_wanted :: proc(op: ^Paste_Operation, entry: Copy_Entry) -> bool {
	for p in op.providers do for mime in p.paste_mime_types do if base.matches_mime_type(mime, entry.mime_types) do return true
	return false
}

@(private = "file")
copy_arrived :: proc(data: rawptr) {
	op := cast(^Paste_Operation)data
	defer operation_release(op)
	op.pending_copies -= 1
	if op.pending_copies > 0 || op.is_finished do return
	// Values from higher priority providers should overwrite values from lower priority ones.
	#reverse for entry in op.copied.entries {
		if !is_wanted(op, entry) || entry.promise == nil || !base.promise_is_settled(entry.promise) || entry.promise.value == nil do continue
		cursor: base.Js_Map_Cursor
		for mime, items in base.js_map_next(&entry.promise.value.entries, &cursor) {
			for item in items do base.vs_data_transfer_replace(&op.data_transfer, mime, share_item(op.copied, item))
		}
	}
	after_merge(op)
}

@(private = "file")
is_registered :: proc(op: ^Paste_Operation, provider: ^ec.Document_Paste_Edit_Provider) -> bool {
	features := platform.services_get(op.controller.editor.services, ec.Language_Features_Service)
	for p in ec.language_feature_registry_ordered(&features.document_paste_edit_provider, op.model, allocator = context.temp_allocator) do if p == provider do return true
	return false
}

@(private = "file")
after_merge :: proc(op: ^Paste_Operation) {
	if op.is_paste_as || op.copied != nil do add_resources(op.controller, &op.data_transfer)

	// Filter out any providers the don't match the full data transfer we will send them.
	supported := make([dynamic]^ec.Document_Paste_Edit_Provider, context.temp_allocator)
	for p in op.providers do if is_registered(op, p) && is_supported(p, &op.data_transfer) do append(&supported, p)

	paste_context := ec.Document_Paste_Context{trigger_kind = .Paste_As if op.is_paste_as else .Automatic}
	if op.is_paste_as {
		if only, ok := op.preference.(base.Hierarchical_Kind); ok do paste_context.only = only
	} else if len(supported) == 0 || len(supported) == 1 && is_default_text_paste_provider(supported[0]) {
		default_paste_and_finish(op) // Only our default text provider is active
		return
	}
	op.refs += 1
	collector := post_edit_collector_create(len(supported), paste_context.only, op, after_edits)
	token := editor_state_cancellation_token_source_token(op.state)
	for p, i in supported {
		if op.is_finished do break
		if p.provide_document_paste_edits == nil do continue
		post_edit_collector_add_paste(collector, i, p, p.provide_document_paste_edits(p.data, op.model, op.ranges, &op.data_transfer, paste_context, token))
	}
	post_edit_collector_end(collector)
}

// Takes over the session.
@(private = "file")
after_edits :: proc(data: rawptr, session: ^Post_Edit_Session) {
	op := cast(^Paste_Operation)data
	defer operation_release(op)
	if op.is_finished {
		post_edit_session_release(session)
		return
	}
	if op.is_paste_as {
		pick_edit(op, session)
		return
	}
	// If the only edit returned is our default text edit, use the default paste handler
	if len(session.edits) == 0 || len(session.edits) == 1 && is_default_text_paste_provider(session.edits[0].provider) {
		post_edit_session_release(session)
		default_paste_and_finish(op)
		return
	}
	c := op.controller
	// Applying the paste changes editor state itself. The widget manager handles cancellation during resolve.
	base.dispose(&op.on_cancel)
	op.on_abort = base.cancellation_token_on_cancellation_requested(base.cancellation_token_source_token(op.cts), op, proc(data: rawptr, _: struct{}) {operation_finish(cast(^Paste_Operation)data)})
	can_show_widget := eb.code_editor_get_options(c.editor).paste_as.show_paste_selector == .After_Paste
	active := post_edit_get_initial_active_index(c.editor.services, PASTE_AS_PREFERENCE_CONFIG, op.model, session.edits)
	op.refs += 1
	post_edit_widget_manager_apply(&c.widget_manager, op.ranges, session, active, can_show_widget, base.cancellation_token_source_token(op.cts), op, proc(data: rawptr, _: bool) {
		op := cast(^Paste_Operation)data
		operation_finish(op)
		operation_release(op)
	})
}

@(private = "file")
default_paste_and_finish :: proc(op: ^Paste_Operation) {
	op.refs += 1
	defer operation_release(op)
	editor := op.controller.editor
	// It changes the editor state itself
	operation_finish(op)
	apply_default_paste(op, editor)
}

// `applyDefaultPasteHandler`. The operation is finished.
@(private = "file")
apply_default_paste :: proc(op: ^Paste_Operation, editor: ^eb.Code_Editor) {
	item := base.vs_data_transfer_get(&op.data_transfer, base.MIMES_TEXT)
	if item == nil do item = base.vs_data_transfer_get(&op.data_transfer, "text")
	if item == nil || eb.code_editor_get_model(editor) != op.model do return
	insert :: proc(op: ^Paste_Operation, editor: ^eb.Code_Editor, text: string) {
		eb.code_editor_paste(editor, "keyboard", {
			text              = base.string_to_utf16(text, context.temp_allocator),
			paste_on_new_line = op.paste_on_new_line,
			multicursor_text  = op.multicursor_text,
			is_block          = op.is_block,
		})
	}
	if text, ok := item.value.?; ok {
		insert(op, editor, text)
		return
	}
	// The text has to be fetched: only for data that a provider prepared
	Fetch :: struct {
		op:     ^Paste_Operation,
		editor: ^eb.Code_Editor,
		state:  Editor_State,
	}
	op.refs += 1
	f := new_clone(Fetch{op, editor, editor_state_create(editor, {.Value, .Selection})}, editing_heap())
	fetch_drop :: proc(data: rawptr) {
		f := cast(^Fetch)data
		operation_release(f.op)
		free(f, editing_heap())
	}
	reading := base.data_transfer_item_as_string(item)
	defer base.promise_release(reading)
	base.promise_then(reading, f, proc(data: rawptr, text: string, err: base.Error) {
		f := cast(^Fetch)data
		base.on_unexpected_error(err)
		if err == nil && is_alive(f.editor) && editor_state_validate(f.state, f.editor) do insert(f.op, f.editor, text)
		fetch_drop(f)
	}, fetch_drop)
}

// The editor may be gone after the operation has finished; its address is compared, not read.
@(private = "file")
is_alive :: proc(editor: ^eb.Code_Editor) -> bool {
	for c in alive_controllers do if c.editor == editor do return true
	return false
}

@(private = "file")
show_no_edit_message :: proc(editor: ^eb.Code_Editor, position: ec.Position, preference: Paste_Preference) {
	messages := message_controller_get(editor)
	if messages == nil do return
	label: string
	switch v in preference {
	case base.Hierarchical_Kind: label = v.value
	case string: label = v
	case []base.Hierarchical_Kind:
		values := make([]string, len(v), context.temp_allocator)
		for kind, i in v do values[i] = kind.value
		label = strings.join(values, ", ", context.temp_allocator) if len(values) > 0 else "empty"
	}
	message_controller_show_message(messages, strings.concatenate({"No paste edits for '", label, "' found"}, context.temp_allocator), position)
}

// ---------------------------------------------------------------------------------------------------------------------
// Paste as...

// Takes over the session.
@(private = "file")
pick_edit :: proc(op: ^Paste_Operation, session: ^Post_Edit_Session) {
	op.session = session
	services := op.controller.editor.services
	first := -1
	if op.preference != nil {
		for edit, i in session.edits {
			id, by_id := op.preference.(string)
			if by_id do by_id = edit.provider.id == id
			kind, has_kind := edit.kind.?
			if by_id || has_kind && preference_contains(op.preference, kind) {
				first = i
				break
			}
		}
	}
	if op.preference != nil || len(session.edits) == 0 {
		if first >= 0 do apply_picked(op, first)
		else {
			if op.preference != nil do show_no_edit_message(op.controller.editor, ec.range_get_start_position(op.ranges[0]), op.preference)
			operation_finish(op)
		}
		return
	}

	quick_input := platform.services_get(services, pui.Quick_Input_Service)
	if quick_input == nil {
		operation_finish(op)
		return
	}
	count := len(session.edits)
	total := count + 2 if configure_default_action != nil else count
	items := make([]^pui.Quick_Pick_Item, total, editing_heap())
	for edit, i in session.edits {
		kind := edit.kind.? or_else {}
		items[i] = new_clone(pui.Quick_Pick_Item {
			label       = base.string_to_utf16(edit.title, editing_heap()),
			description = base.string_to_utf16(kind.value, editing_heap()),
			data        = rawptr(uintptr(i + 1)),
		}, editing_heap())
	}
	if configure_default_action != nil {
		items[count] = new_clone(pui.Quick_Pick_Item{type = .Separator}, editing_heap())
		items[count + 1] = new_clone(pui.Quick_Pick_Item{label = base.string_to_utf16(configure_default_action.label, editing_heap())}, editing_heap())
	}
	picks := base.promise_resolved(items, proc(items: []^pui.Quick_Pick_Item) {
		for item in items {
			delete(item.label, editing_heap())
			delete(item.description, editing_heap())
			free(item, editing_heap())
		}
		delete(items, editing_heap())
	})
	// The picker takes the focus, not the selection: the state token stays valid.
	picking := pui.quick_input_service_pick(quick_input, picks, {placeholder = "Select Paste Action"}, editor_state_cancellation_token_source_token(op.state))
	base.promise_release(picks)
	op.refs += 1
	base.promise_then(picking, op, proc(data: rawptr, result: pui.Quick_Pick_Result, err: base.Error) {
		op := cast(^Paste_Operation)data
		defer operation_release(op)
		if op.is_finished do return
		if err != nil || !result.accepted || len(result.items) == 0 {
			operation_finish(op)
			return
		}
		if index := int(uintptr(result.items[0].data)); index > 0 {
			apply_picked(op, index - 1)
			return
		}
		operation_finish(op)
		if action := configure_default_action; action != nil do if running := base.action_run(action, nil); running != nil do base.promise_release(running)
	}, operation_release)
	base.promise_release(picking)
}

@(private = "file")
apply_picked :: proc(op: ^Paste_Operation, index: int) {
	c := op.controller
	base.dispose(&op.on_cancel) // the edit changes the state
	op.on_abort = base.cancellation_token_on_cancellation_requested(base.cancellation_token_source_token(op.cts), op, proc(data: rawptr, _: struct{}) {operation_finish(cast(^Paste_Operation)data)})
	op.refs += 1
	post_edit_apply_once(c.editor, op.ranges, op.session.edits[index], op, proc(data: rawptr, err: base.Error) {
		op := cast(^Paste_Operation)data
		defer operation_release(op)
		if err != nil && !op.is_finished do platform.notification_service_error(op.controller.editor.services.notification, base.to_error_message(err))
		operation_finish(op)
	})
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
paste_as_args := [?]platform.Command_Argument{{name = "args"}}
@(private = "file")
paste_as_metadata := platform.Command_Metadata {
	description = "Paste as",
	args        = paste_as_args[:],
}

@(private = "file")
PASTE_AS_SCHEMA :: `{"oneOf": [
	{"type": "object", "required": ["kind"], "properties": {"kind": {"type": "string", "description": "The kind of the paste edit to try pasting with.\nIf there are multiple edits for this kind, the editor will show a picker. If there are no edits of this kind, the editor will show an error message."}}},
	{"type": "object", "required": ["preferences"], "properties": {"preferences": {"type": "array", "description": "List of preferred paste edit kind to try applying.\nThe first edit matching the preferences will be applied.", "items": {"type": "string"}}}}
]}`

@(private = "file")
run_paste_as :: proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
	c := copy_paste_controller_get(editor)
	if c == nil do return nil
	preference: Paste_Preference
	if o, ok := args.(^base.Js_Object); ok {
		if kind, has_kind := base.js_object_get(o, "kind").(string); has_kind {
			preference = base.Hierarchical_Kind{kind}
		} else if list, is_list := base.js_object_get(o, "preferences").(^base.Js_Array); is_list {
			kinds := make([dynamic]base.Hierarchical_Kind, context.temp_allocator)
			for item in list.items do if value, is_string := item.(string); is_string do append(&kinds, base.Hierarchical_Kind{value})
			preference = kinds[:]
		}
	}
	return copy_paste_controller_paste_as(c, preference)
}

register_copy_paste :: proc() {
	platform.register_raw_context_keys(&PASTE_WIDGET_VISIBLE)
	eb.register_editor_contribution(COPY_PASTE_CONTROLLER_ID, create, .Eager) // eager because it listens to events on the container dom node of the editor
	register_default_paste_providers()

	is_visible := platform.raw_context_key_expr(PASTE_WIDGET_VISIBLE)
	eb.register_editor_command({
		id           = CHANGE_PASTE_TYPE_COMMAND_ID,
		precondition = is_visible,
		kb_opts      = {{primary = editing_key({.Ctrl_Cmd}, .Period), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := copy_paste_controller_get(editor); c != nil do copy_paste_controller_change_paste_type(c)
		return nil
	})
	eb.register_editor_command({
		id           = "editor.hidePasteWidget",
		precondition = is_visible,
		kb_opts      = {{primary = editing_key({}, .Escape), weight = EDITING_WEIGHT}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := copy_paste_controller_get(editor); c != nil do copy_paste_controller_clear_widgets(c)
		return nil
	})
	paste_as_args[0].schema = eb.command_argument_schema_create(PASTE_AS_SCHEMA)
	eb.register_editor_action({
		id           = PASTE_AS_COMMAND_ID,
		label        = "Paste As...",
		precondition = ec.editor_context_writable(),
		metadata     = &paste_as_metadata,
	}, nil, run_paste_as)
	eb.register_editor_action({
		id           = "editor.action.pasteAsText",
		label        = "Paste as Text",
		precondition = ec.editor_context_writable(),
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		c := copy_paste_controller_get(editor)
		return copy_paste_controller_paste_as(c, DEFAULT_TEXT_PASTE_OR_DROP_EDIT_PROVIDER_ID) if c != nil else nil
	})
}
