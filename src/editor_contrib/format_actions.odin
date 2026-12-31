// Ported from vscode/src/vs/editor/contrib/format/browser/formatActions.ts (MIT)
package editor_contrib

import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

FORMAT_ON_TYPE_ID :: "editor.contrib.autoFormat"
FORMAT_ON_PASTE_ID :: "editor.contrib.formatOnPaste"

// On type --------------------------------------------------------------------------------------------------------------

@(private = "file")
Format_On_Type :: struct {
	editor:       ^eb.Code_Editor,
	services:     ^platform.Services,
	disposables:  base.Disposable_Store,
	on_did_type:  base.Disposable, // while there is a formatter
	trigger_chars: [dynamic]u16,
	running:      [dynamic]^On_Type_Run,
}

// The edits for one typed character
@(private = "file")
On_Type_Run :: struct {
	f:        ^Format_On_Type, // nil when the run is over
	cts:      ^base.Cancellation_Token_Source,
	listener: base.Disposable,
	position: ec.Position,
}

@(private = "file")
create_format_on_type :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	f := new(Format_On_Type, lf_heap())
	f.editor, f.services = editor, editor.services
	f.disposables.items.allocator, f.trigger_chars.allocator, f.running.allocator = lf_heap(), lf_heap(), lf_heap()
	base.store_add(&f.disposables, base.subscribe(&lf_features(f.services).on_type_formatting_edit_provider.on_did_change, f, proc(data: rawptr, _: int) {update_format_on_type(cast(^Format_On_Type)data)}))
	base.store_add(&f.disposables, base.subscribe(&editor.on_did_change_model, f, proc(data: rawptr, _: ec.Model_Changed_Event) {update_format_on_type(cast(^Format_On_Type)data)}))
	base.store_add(&f.disposables, base.subscribe(&editor.on_did_change_model_language, f, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {update_format_on_type(cast(^Format_On_Type)data)}))
	base.store_add(&f.disposables, base.subscribe(&editor.on_did_change_configuration, f, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Format_On_Type] do update_format_on_type(cast(^Format_On_Type)data)
	}))
	update_format_on_type(f)
	return {data = f, dispose = proc(data: rawptr) {
		f := cast(^Format_On_Type)data
		base.store_destroy(&f.disposables)
		end_format_on_type(f)
		delete(f.trigger_chars)
		delete(f.running)
		lf_free_later(f)
	}}
}

@(private = "file")
end_format_on_type :: proc(f: ^Format_On_Type) {
	base.dispose(&f.on_did_type)
	clear(&f.trigger_chars)
	for len(f.running) > 0 do end_run(f.running[len(f.running) - 1])
}

// The answer, which still comes, frees the run.
@(private = "file")
end_run :: proc(r: ^On_Type_Run) {
	if r.f == nil do return
	if i, ok := slice.linear_search(r.f.running[:], r); ok do unordered_remove(&r.f.running, i)
	r.f = nil
	base.dispose(&r.listener)
	base.cancellation_token_source_destroy(r.cts, true)
	r.cts = nil
}

@(private = "file")
update_format_on_type :: proc(f: ^Format_On_Type) {
	// clean up
	end_format_on_type(f)

	// we are disabled, there is no model or no support
	model := eb.code_editor_get_model(f.editor)
	if model == nil || !eb.code_editor_get_options(f.editor).format_on_type do return
	providers := ec.language_feature_registry_ordered(&lf_features(f.services).on_type_formatting_edit_provider, model, false, context.temp_allocator)
	if len(providers) == 0 || len(providers[0].auto_format_trigger_characters) == 0 do return

	// register typing listeners that will trigger the format
	for ch in providers[0].auto_format_trigger_characters do if len(ch) > 0 do append(&f.trigger_chars, ch[0])
	f.on_did_type = base.subscribe(&f.editor.on_did_type, f, proc(data: rawptr, text: string16) {
		f := cast(^Format_On_Type)data
		if len(text) == 0 do return
		last := [1]u16{text[len(text) - 1]}
		if slice.contains(f.trigger_chars[:], last[0]) do trigger_format_on_type(f, string16(last[:]))
	})
}

@(private = "file")
trigger_format_on_type :: proc(f: ^Format_On_Type, ch: string16) {
	model := eb.code_editor_get_model(f.editor)
	if model == nil do return
	selections := eb.code_editor_get_selections(f.editor, context.temp_allocator)
	if len(selections) != 1 || !ec.range_is_empty(selections[0].range) do return

	r := new(On_Type_Run, lf_heap())
	r.f, r.position = f, ec.selection_get_position(selections[0])
	r.cts = base.cancellation_token_source_create()
	append(&f.running, r)

	// install a listener that checks if edits happens before the position on which we format right now. If so, we won't apply the
	// format edits
	r.listener = base.subscribe(&f.editor.on_did_change_model_content, r, proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
		r := cast(^On_Type_Run)data
		cancel := e.is_flush // a model.setValue() was called
		for change in e.changes do if change.range.end_line_number <= r.position.line_number do cancel = true
		if !cancel do return
		base.dispose(&r.listener) // cancel only once
		base.cancellation_token_source_cancel(r.cts)
	})

	token := base.cancellation_token_source_token(r.cts)
	edits := get_on_type_formatting_edits(lf_features(f.services), model, r.position, ch, ec.text_model_get_formatting_options(model), token)
	base.promise_then(edits, r, proc(data: rawptr, edits: []ec.Languages_Text_Edit, err: base.Error) {
		r := cast(^On_Type_Run)data
		defer free(r, lf_heap())
		if err != nil do base.on_unexpected_error(err)
		if r.f == nil do return
		f := r.f
		cancelled := base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(r.cts))
		end_run(r)
		if !cancelled && err == nil && len(edits) > 0 do formatting_edit_execute(f.editor, edits, true)
	}, proc(data: rawptr) {
		end_run(cast(^On_Type_Run)data)
		free(data, lf_heap())
	})
	base.promise_release(edits)
}

// On paste -------------------------------------------------------------------------------------------------------------

@(private = "file")
Format_On_Paste :: struct {
	editor:       ^eb.Code_Editor,
	services:     ^platform.Services,
	disposables:  base.Disposable_Store,
	on_did_paste: base.Disposable, // while there is a formatter
}

@(private = "file")
create_format_on_paste :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	f := new(Format_On_Paste, lf_heap())
	f.editor, f.services = editor, editor.services
	f.disposables.items.allocator = lf_heap()
	base.store_add(&f.disposables, base.subscribe(&editor.on_did_change_configuration, f, proc(data: rawptr, _: ec.Configuration_Changed_Event) {update_format_on_paste(cast(^Format_On_Paste)data)}))
	base.store_add(&f.disposables, base.subscribe(&editor.on_did_change_model, f, proc(data: rawptr, _: ec.Model_Changed_Event) {update_format_on_paste(cast(^Format_On_Paste)data)}))
	base.store_add(&f.disposables, base.subscribe(&editor.on_did_change_model_language, f, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {update_format_on_paste(cast(^Format_On_Paste)data)}))
	base.store_add(&f.disposables, base.subscribe(&lf_features(f.services).document_range_formatting_edit_provider.on_did_change, f, proc(data: rawptr, _: int) {update_format_on_paste(cast(^Format_On_Paste)data)}))
	// Upstream waits for the first event; the contribution may be created after all of them.
	update_format_on_paste(f)
	return {data = f, dispose = proc(data: rawptr) {
		f := cast(^Format_On_Paste)data
		base.store_destroy(&f.disposables)
		base.dispose(&f.on_did_paste)
		lf_free_later(f)
	}}
}

@(private = "file")
update_format_on_paste :: proc(f: ^Format_On_Paste) {
	// clean up
	base.dispose(&f.on_did_paste)

	// we are disabled, there is no model or no formatter
	model := eb.code_editor_get_model(f.editor)
	if model == nil || !eb.code_editor_get_options(f.editor).format_on_paste do return
	if !ec.language_feature_registry_has(&lf_features(f.services).document_range_formatting_edit_provider, model) do return

	f.on_did_paste = base.subscribe(&f.editor.on_did_paste, f, proc(data: rawptr, e: eb.Paste_Event) {
		f := cast(^Format_On_Paste)data
		if !eb.code_editor_has_model(f.editor) || len(eb.code_editor_get_selections(f.editor, context.temp_allocator)) > 1 do return
		lf_ignore(format_document_ranges_with_selected_provider(f.services, {editor = f.editor}, {e.range}, .Silent, {}, nil))
	})
}

// Actions --------------------------------------------------------------------------------------------------------------

// Shows progress and takes over the promise.
@(private = "file")
show_formatting :: proc(services: ^platform.Services, p: ^base.Promise(bool)) -> ^base.Promise(struct{}) {
	lf_show_while(services, p)
	done := base.promise_map(p, nil, proc(_: rawptr, _: bool) -> (struct{}, base.Error) {return {}, nil})
	base.promise_release(p)
	return done
}

@(private)
register_format :: proc() {
	register_format_commands()
	eb.register_editor_contribution(FORMAT_ON_TYPE_ID, create_format_on_type, .Before_First_Interaction)
	eb.register_editor_contribution(FORMAT_ON_PASTE_ID, create_format_on_paste, .Before_First_Interaction)

	WEIGHT :: int(platform.Keybinding_Weight.Editor_Contrib)
	text_focus := platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS)
	eb.register_editor_action({
		id                = "editor.action.formatDocument",
		label             = "Format Document",
		precondition      = platform.context_key_expr_and(
			ec.editor_context_not_in_composite_editor(),
			ec.editor_context_writable(),
			platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HAS_DOCUMENT_FORMATTING_PROVIDER),
		),
		kb_opts           = {{
			kb_expr = text_focus,
			primary = base.KEY_MOD_SHIFT | base.KEY_MOD_ALT | u32(base.Key_Code.Key_F),
			linux   = platform.Platform_Keys{primary = base.KEY_MOD_CTRL_CMD | base.KEY_MOD_SHIFT | u32(base.Key_Code.Key_I)},
			weight  = WEIGHT,
		}},
		context_menu_opts = {{group = "1_modification", order = 1.3}},
	}, nil, proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if !eb.code_editor_has_model(editor) do return nil
		return show_formatting(services, format_document_with_selected_provider(services, {editor = editor}, .Explicit, {}, nil))
	})
	eb.register_editor_action({
		id                = "editor.action.formatSelection",
		label             = "Format Selection",
		precondition      = platform.context_key_expr_and(ec.editor_context_writable(), platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HAS_DOCUMENT_SELECTION_FORMATTING_PROVIDER)),
		kb_opts           = {{
			kb_expr = text_focus,
			primary = base.key_chord(base.KEY_MOD_CTRL_CMD | u32(base.Key_Code.Key_K), base.KEY_MOD_CTRL_CMD | u32(base.Key_Code.Key_F)),
			weight  = WEIGHT,
		}},
		context_menu_opts = {{group = "1_modification", order = 1.31, when_ = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HAS_NON_EMPTY_SELECTION)}},
	}, nil, proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		model := eb.code_editor_get_model(editor)
		if model == nil do return nil
		selections := eb.code_editor_get_selections(editor, context.temp_allocator)
		ranges := make([]ec.Range, len(selections), context.temp_allocator)
		for s, i in selections {
			line := s.start_line_number
			ranges[i] = ec.range_create(line, 1, line, ec.text_model_get_line_max_column(model, line)) if ec.range_is_empty(s.range) else s.range
		}
		return show_formatting(services, format_document_ranges_with_selected_provider(services, {editor = editor}, ranges, .Explicit, {}, nil))
	})

	// this is the old format action that does both (format document OR format selection)
	// and we keep it here such that existing keybinding configurations etc will still work
	platform.commands_registry_register_command("editor.action.format", nil, proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
		editors := platform.services_get(services, eb.Code_Editor_Service)
		editor := eb.code_editor_service_get_focused_code_editor(editors) if editors != nil else nil
		if editor == nil do return nil
		selection, ok := eb.code_editor_get_selection(editor).?
		if !ok do return nil
		return platform.command_service_execute_command(services.commands, "editor.action.formatDocument" if ec.range_is_empty(selection.range) else "editor.action.formatSelection")
	})
}
