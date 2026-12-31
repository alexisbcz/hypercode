// Ported from monaco-editor/monaco-lsp-client/src/adapters/languageFeatures/LspCompletionFeature.ts (MIT)
// and the completion converter of vscode/src/vs/workbench/api/common/extHostTypeConverters.ts (MIT)
package editor_lsp

import "base:runtime"
import "hc:base"
import ec "hc:editor_common"
import "hc:lsp"

@(private = "file")
Completion_State :: struct {
	// For items without a range, computed before the request: later the user may have typed on.
	insert, replace: ec.Range,
	commit:          Maybe([]string),
}

// Behind ec.Completion_Item.data.
@(private = "file")
Completion_Data :: struct {
	query: ^Query,
	item:  ^lsp.Completion_Item, // with the defaults of the list
}

@(private)
register_completion :: proc(f: ^Features) {
	base.store_add(&f.store, lsp.capabilities_registry_register_handler(f.client.capabilities, lsp.CAPABILITY_TEXT_DOCUMENT_COMPLETION, true, f, proc(data: rawptr, options: ^lsp.Completion_Registration_Options) -> base.Disposable {
		self := cast(^Features)data
		r := registration_create(self, options.document_selector, options.resolve_provider.? or_else false)
		allocator := registration_allocator(r)
		commit := new(Maybe([]string), allocator)
		if list, ok := options.all_commit_characters.?; ok do commit^ = clone_strings(list, allocator)
		r.extra = commit
		enroll(r, &self.features.completion_provider, ec.Completion_Item_Provider {
			data = r,
			debug_display_name = clone_strings({self.client.options.name}, allocator)[0],
			trigger_characters = to_utf16_list(options.trigger_characters, allocator),
			provide_completion_items = provide_completion_items,
			resolve_completion_item = resolve_completion_item if r.resolves else nil,
		})
		return registration_disposable(r)
	}))
}

@(private = "file")
provide_completion_items :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, completion_context: ec.Completion_Context, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Completion_List)) {
	q := query_begin(data, model, token)
	if q == nil do return nil

	state := new(Completion_State, q.allocator)
	at := ec.range_from_positions(position)
	state.replace = at
	if word, ok := ec.text_model_get_word_at_position(model, position); ok {
		state.replace = {position.line_number, word.start_column, position.line_number, word.end_column}
	}
	state.insert = ec.range_set_end_position(state.replace, position.line_number, position.column)
	state.commit = (cast(^Maybe([]string))q.registration.extra)^
	q.state = state

	how := lsp.Completion_Context{trigger_kind = .Invoked}
	switch completion_context.trigger_kind {
	case .Invoke:
	case .Trigger_Character: how.trigger_kind = .Trigger_Character
	case .Trigger_For_Incomplete_Completions: how.trigger_kind = .Trigger_For_Incomplete_Completions
	}
	if completion_context.trigger_character != "" do how.trigger_character = base.utf16_to_string(completion_context.trigger_character, q.allocator)
	document, where_ := lsp.document_translate(query_document(q), position_to_text(position))
	params := lsp.Completion_Params{text_document = document, position = where_, context_ = how}

	return query_send(q, lsp.TEXT_DOCUMENT_COMPLETION, params, Maybe(ec.Completion_List), proc(q: ^Query, answer: lsp.Completion_Result) -> Maybe(ec.Completion_List) {
		if answer == nil do return nil
		state := cast(^Completion_State)q.state
		items, incomplete := lsp.completion_result_items(answer, q.allocator)
		suggestions := make([]ec.Completion_Item, len(items), q.allocator)
		for &item, i in items {
			if item.commit_characters == nil do item.commit_characters = state.commit
			suggestions[i] = completion_item_from_lsp(q, &item, state)
			suggestions[i].data = new_clone(Completion_Data{q, &item}, q.allocator)
		}
		return ec.Completion_List{suggestions = suggestions, incomplete = incomplete}
	})
}

@(private = "file")
completion_item_from_lsp :: proc(q: ^Query, item: ^lsp.Completion_Item, state: ^Completion_State) -> (out: ec.Completion_Item) {
	allocator := q.allocator
	label := base.string_to_utf16(item.label, allocator)
	out.label.label = label
	if details, ok := item.label_details.?; ok {
		out.label.detail = to_utf16_maybe(details.detail, allocator)
		out.label.description = to_utf16_maybe(details.description, allocator)
	}
	out.kind = completion_item_kind_from_lsp(item.kind)
	set_details(&out, item)
	if sort := item.sort_text.? or_else ""; sort != item.label do out.sort_text = to_utf16_maybe(sort, allocator)
	if filter := item.filter_text.? or_else ""; filter != item.label do out.filter_text = to_utf16_maybe(filter, allocator)
	out.preselect = item.preselect.? or_else false
	out.commit_characters = to_utf16_list(item.commit_characters, allocator)
	set_insert_text(&out, item, allocator)
	out.range = {state.insert, state.replace}
	switch edit in item.text_edit {
	case lsp.Text_Edit:
		range := query_range(q, edit.range)
		out.range = {range, range}
	case lsp.Insert_Replace_Edit:
		out.range = {query_range(q, edit.insert), query_range(q, edit.replace)}
	}
	out.additional_text_edits = single_edit_operations(q, item.additional_text_edits)
	out.command = resolve_command(q.registration.features, item.command, allocator)
	return
}

@(private = "file")
set_details :: proc(out: ^ec.Completion_Item, item: ^lsp.Completion_Item) {
	out.tags = {}
	for tag in item.tags.? or_else nil do if tag == .Deprecated do out.tags += {.Deprecated}
	if item.deprecated.? or_else false do out.tags += {.Deprecated}
	out.detail = item.detail.? or_else ""
	out.documentation = documentation_from_lsp(item.documentation)
}

@(private = "file")
set_insert_text :: proc(out: ^ec.Completion_Item, item: ^lsp.Completion_Item, allocator: runtime.Allocator) {
	text := item.insert_text.? or_else ""
	switch edit in item.text_edit {
	case lsp.Text_Edit: text = edit.new_text
	case lsp.Insert_Replace_Edit: text = edit.new_text
	case nil: if item.insert_text == nil do text = item.label
	}
	out.insert_text = base.string_to_utf16(text, allocator)
	out.insert_text_rules = {}
	if (item.insert_text_format.? or_else .Plain_Text) == .Snippet do out.insert_text_rules += {.Insert_As_Snippet}
	if (item.insert_text_mode.? or_else .Adjust_Indentation) == .As_Is do out.insert_text_rules += {.Keep_Whitespace}
}

@(private = "file")
single_edit_operations :: proc(q: ^Query, edits: Maybe([]lsp.Text_Edit)) -> []ec.Single_Edit_Operation {
	list := edits.? or_else nil
	if len(list) == 0 do return nil
	result := make([]ec.Single_Edit_Operation, len(list), q.allocator)
	for edit, i in list do result[i] = {range = query_range(q, edit.range), text = base.string_to_utf16(edit.new_text, q.allocator)}
	return result
}

@(private = "file")
resolve_completion_item :: proc(data: rawptr, item: ^ec.Completion_Item, token: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Completion_Item)) {
	original := cast(^Completion_Data)item.data
	if original == nil do return nil
	q := query_begin_resolve(original.query, token)
	if q == nil do return nil
	q.state = new_clone(item^, q.allocator)
	return query_send(q, lsp.COMPLETION_ITEM_RESOLVE, original.item^, Maybe(ec.Completion_Item), proc(q: ^Query, answer: lsp.Completion_Item) -> Maybe(ec.Completion_Item) {
		resolved := answer
		// The rest stays what the list shows. The insert text should not change, but some servers do it.
		out := (cast(^ec.Completion_Item)q.state)^
		original := (cast(^Completion_Data)out.data).item
		set_details(&out, &resolved)
		if out.detail == "" do out.detail = original.detail.? or_else ""
		if out.documentation == nil do out.documentation = documentation_from_lsp(original.documentation)
		if resolved.text_edit != nil || resolved.insert_text != nil {
			if resolved.insert_text_format == nil do resolved.insert_text_format = original.insert_text_format
			if resolved.insert_text_mode == nil do resolved.insert_text_mode = original.insert_text_mode
			// Without a text edit in the answer the one of the list still counts.
			if resolved.text_edit != nil || original.text_edit == nil do set_insert_text(&out, &resolved, q.allocator)
		}
		if resolved.additional_text_edits != nil do out.additional_text_edits = single_edit_operations(q, resolved.additional_text_edits)
		if resolved.command != nil do out.command = resolve_command(q.registration.features, resolved.command, q.allocator)
		return out
	})
}
