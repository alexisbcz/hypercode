// Ported from vscode/src/vs/editor/browser/widget/codeEditor/codeEditorWidget.ts (MIT)
//
// The context keys, the decorations collection and the themed CSS of the code editor.
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// ---------------------------------------------------------------------------------------------------------------------
// Context keys: `EditorContextKeysManager` and `EditorModeContext`

Editor_Context_Key_Set :: struct {
	editor_focus, text_input_focus, editor_text_focus, tab_moves_focus, editor_readonly:            platform.Context_Key,
	in_diff_editor, editor_column_selection, has_multiple_selections, has_non_empty_selection:      platform.Context_Key,
	can_undo, can_redo:                                                                            platform.Context_Key,

	lang_id, has_completion_item_provider, has_code_actions_provider, has_code_lens_provider:       platform.Context_Key,
	has_definition_provider, has_declaration_provider, has_implementation_provider:                 platform.Context_Key,
	has_type_definition_provider, has_hover_provider, has_document_highlight_provider:              platform.Context_Key,
	has_document_symbol_provider, has_reference_provider, has_rename_provider:                      platform.Context_Key,
	has_document_formatting_provider, has_document_selection_formatting_provider:                   platform.Context_Key,
	has_multiple_document_formatting_provider, has_multiple_document_selection_formatting_provider: platform.Context_Key,
	has_signature_help_provider, has_inlay_hints_provider, is_in_embedded_editor:                   platform.Context_Key,
}

@(private)
editor_context_keys_init :: proc(e: ^Code_Editor) {
	s := e.context_key_service
	k := &e.context_key_values
	bind := platform.raw_context_key_bind_to
	platform.context_key_service_create_key(s, "editorId", code_editor_get_id(e))
	simple_input := bind(ec.EDITOR_CONTEXT_SIMPLE_INPUT, s)
	k.editor_focus = bind(ec.EDITOR_CONTEXT_FOCUS, s)
	k.text_input_focus = bind(ec.EDITOR_CONTEXT_TEXT_INPUT_FOCUS, s)
	k.editor_text_focus = bind(ec.EDITOR_CONTEXT_TEXT_FOCUS, s)
	k.tab_moves_focus = bind(ec.EDITOR_CONTEXT_TAB_MOVES_FOCUS, s)
	k.editor_readonly = bind(ec.EDITOR_CONTEXT_READ_ONLY, s)
	k.in_diff_editor = bind(ec.EDITOR_CONTEXT_IN_DIFF_EDITOR, s)
	k.editor_column_selection = bind(ec.EDITOR_CONTEXT_COLUMN_SELECTION, s)
	k.has_multiple_selections = bind(ec.EDITOR_CONTEXT_HAS_MULTIPLE_SELECTIONS, s)
	k.has_non_empty_selection = bind(ec.EDITOR_CONTEXT_HAS_NON_EMPTY_SELECTION, s)
	k.can_undo = bind(ec.EDITOR_CONTEXT_CAN_UNDO, s)
	k.can_redo = bind(ec.EDITOR_CONTEXT_CAN_REDO, s)

	on_focus :: proc(data: rawptr, _: struct{}) {update_from_focus(cast(^Code_Editor)data)}
	base.store_add(&e.store, base.subscribe(&e.on_did_change_configuration, e, proc(data: rawptr, _: ec.Configuration_Changed_Event) {
		update_from_config(cast(^Code_Editor)data)
		update_from_model(cast(^Code_Editor)data)
	}))
	base.store_add(&e.store, base.subscribe(&e.on_did_change_cursor_selection, e, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {
		update_from_selection(cast(^Code_Editor)data)
	}))
	base.store_add(&e.store, base.subscribe(code_editor_on_did_focus_editor_widget(e), e, on_focus))
	base.store_add(&e.store, base.subscribe(code_editor_on_did_blur_editor_widget(e), e, on_focus))
	base.store_add(&e.store, base.subscribe(code_editor_on_did_focus_editor_text(e), e, on_focus))
	base.store_add(&e.store, base.subscribe(code_editor_on_did_blur_editor_text(e), e, on_focus))
	base.store_add(&e.store, base.subscribe(&e.on_did_change_model, e, proc(data: rawptr, _: ec.Model_Changed_Event) {
		update_from_model(cast(^Code_Editor)data)
	}))

	update_from_config(e)
	update_from_selection(e)
	update_from_focus(e)
	update_from_model(e)
	platform.context_key_set(simple_input, e.is_simple_widget)
}

@(private = "file")
update_from_config :: proc(e: ^Code_Editor) {
	options := code_editor_get_options(e)
	k := &e.context_key_values
	platform.context_key_set(k.tab_moves_focus, options.tab_focus_mode)
	platform.context_key_set(k.editor_readonly, options.read_only)
	platform.context_key_set(k.in_diff_editor, options.in_diff_editor)
	platform.context_key_set(k.editor_column_selection, options.column_selection)
}

@(private = "file")
update_from_selection :: proc(e: ^Code_Editor) {
	k := &e.context_key_values
	selections := code_editor_get_selections(e, context.temp_allocator)
	if selections == nil {
		platform.context_key_reset(k.has_multiple_selections)
		platform.context_key_reset(k.has_non_empty_selection)
		return
	}
	non_empty := false
	for s in selections do if !ec.range_is_empty(s.range) do non_empty = true
	platform.context_key_set(k.has_multiple_selections, len(selections) > 1)
	platform.context_key_set(k.has_non_empty_selection, non_empty)
}

@(private = "file")
update_from_focus :: proc(e: ^Code_Editor) {
	k := &e.context_key_values
	platform.context_key_set(k.editor_focus, code_editor_has_widget_focus(e) && !e.is_simple_widget)
	platform.context_key_set(k.editor_text_focus, code_editor_has_text_focus(e) && !e.is_simple_widget)
	platform.context_key_set(k.text_input_focus, code_editor_has_text_focus(e))
}

@(private = "file")
update_from_model :: proc(e: ^Code_Editor) {
	model := code_editor_get_model(e)
	platform.context_key_set(e.context_key_values.can_undo, model != nil && ec.text_model_can_undo(model))
	platform.context_key_set(e.context_key_values.can_redo, model != nil && ec.text_model_can_redo(model))
}

@(private)
editor_mode_context_init :: proc(e: ^Code_Editor) {
	s := e.context_key_service
	k := &e.context_key_values
	bind := platform.raw_context_key_bind_to
	k.lang_id = bind(ec.EDITOR_CONTEXT_LANGUAGE_ID, s)
	k.has_completion_item_provider = bind(ec.EDITOR_CONTEXT_HAS_COMPLETION_ITEM_PROVIDER, s)
	k.has_code_actions_provider = bind(ec.EDITOR_CONTEXT_HAS_CODE_ACTIONS_PROVIDER, s)
	k.has_code_lens_provider = bind(ec.EDITOR_CONTEXT_HAS_CODE_LENS_PROVIDER, s)
	k.has_definition_provider = bind(ec.EDITOR_CONTEXT_HAS_DEFINITION_PROVIDER, s)
	k.has_declaration_provider = bind(ec.EDITOR_CONTEXT_HAS_DECLARATION_PROVIDER, s)
	k.has_implementation_provider = bind(ec.EDITOR_CONTEXT_HAS_IMPLEMENTATION_PROVIDER, s)
	k.has_type_definition_provider = bind(ec.EDITOR_CONTEXT_HAS_TYPE_DEFINITION_PROVIDER, s)
	k.has_hover_provider = bind(ec.EDITOR_CONTEXT_HAS_HOVER_PROVIDER, s)
	k.has_document_highlight_provider = bind(ec.EDITOR_CONTEXT_HAS_DOCUMENT_HIGHLIGHT_PROVIDER, s)
	k.has_document_symbol_provider = bind(ec.EDITOR_CONTEXT_HAS_DOCUMENT_SYMBOL_PROVIDER, s)
	k.has_reference_provider = bind(ec.EDITOR_CONTEXT_HAS_REFERENCE_PROVIDER, s)
	k.has_rename_provider = bind(ec.EDITOR_CONTEXT_HAS_RENAME_PROVIDER, s)
	k.has_signature_help_provider = bind(ec.EDITOR_CONTEXT_HAS_SIGNATURE_HELP_PROVIDER, s)
	k.has_inlay_hints_provider = bind(ec.EDITOR_CONTEXT_HAS_INLAY_HINTS_PROVIDER, s)
	k.has_document_formatting_provider = bind(ec.EDITOR_CONTEXT_HAS_DOCUMENT_FORMATTING_PROVIDER, s)
	k.has_document_selection_formatting_provider = bind(ec.EDITOR_CONTEXT_HAS_DOCUMENT_SELECTION_FORMATTING_PROVIDER, s)
	k.has_multiple_document_formatting_provider = bind(ec.EDITOR_CONTEXT_HAS_MULTIPLE_DOCUMENT_FORMATTING_PROVIDER, s)
	k.has_multiple_document_selection_formatting_provider = bind(ec.EDITOR_CONTEXT_HAS_MULTIPLE_DOCUMENT_SELECTION_FORMATTING_PROVIDER, s)
	k.is_in_embedded_editor = bind(ec.EDITOR_CONTEXT_IS_IN_EMBEDDED_EDITOR, s)

	// update when model/mode changes
	base.store_add(&e.store, base.subscribe(&e.on_did_change_model, e, proc(data: rawptr, _: ec.Model_Changed_Event) {update_mode_context(cast(^Code_Editor)data)}))
	base.store_add(&e.store, base.subscribe(&e.on_did_change_model_language, e, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {update_mode_context(cast(^Code_Editor)data)}))

	// update when registries change
	f := platform.services_get(e.services, ec.Language_Features_Service)
	assert(f != nil, "Create an ec.Language_Features_Service first")
	watch :: proc(e: ^Code_Editor, emitter: ^base.Emitter(int)) {
		base.store_add(&e.store, base.subscribe(emitter, e, proc(data: rawptr, _: int) {update_mode_context(cast(^Code_Editor)data)}))
	}
	watch(e, &f.completion_provider.on_did_change)
	watch(e, &f.code_action_provider.on_did_change)
	watch(e, &f.code_lens_provider.on_did_change)
	watch(e, &f.definition_provider.on_did_change)
	watch(e, &f.declaration_provider.on_did_change)
	watch(e, &f.implementation_provider.on_did_change)
	watch(e, &f.type_definition_provider.on_did_change)
	watch(e, &f.hover_provider.on_did_change)
	watch(e, &f.document_highlight_provider.on_did_change)
	watch(e, &f.document_symbol_provider.on_did_change)
	watch(e, &f.reference_provider.on_did_change)
	watch(e, &f.rename_provider.on_did_change)
	watch(e, &f.document_formatting_edit_provider.on_did_change)
	watch(e, &f.document_range_formatting_edit_provider.on_did_change)
	watch(e, &f.signature_help_provider.on_did_change)
	watch(e, &f.inlay_hints_provider.on_did_change)
	update_mode_context(e)
}

@(private = "file")
update_mode_context :: proc(e: ^Code_Editor) {
	platform.context_key_service_buffer_change_events(e.context_key_service, e, proc(data: rawptr) {
		e := cast(^Code_Editor)data
		k := &e.context_key_values
		set := platform.context_key_set
		model := code_editor_get_model(e)
		if model == nil {
			// Inlay hints and the two "multiple" keys keep their value, as upstream.
			for key in ([?]platform.Context_Key {
					k.lang_id, k.has_completion_item_provider, k.has_code_actions_provider, k.has_code_lens_provider, k.has_definition_provider,
					k.has_declaration_provider, k.has_implementation_provider, k.has_type_definition_provider, k.has_hover_provider,
					k.has_document_highlight_provider, k.has_document_symbol_provider, k.has_reference_provider, k.has_rename_provider,
					k.has_document_formatting_provider, k.has_document_selection_formatting_provider, k.has_signature_help_provider,
					k.is_in_embedded_editor,
				}) {
				platform.context_key_reset(key)
			}
			return
		}
		f := platform.services_get(e.services, ec.Language_Features_Service)
		set(k.lang_id, ec.text_model_get_language_id(model))
		set(k.has_completion_item_provider, ec.language_feature_registry_has(&f.completion_provider, model))
		set(k.has_code_actions_provider, ec.language_feature_registry_has(&f.code_action_provider, model))
		set(k.has_code_lens_provider, ec.language_feature_registry_has(&f.code_lens_provider, model))
		set(k.has_definition_provider, ec.language_feature_registry_has(&f.definition_provider, model))
		set(k.has_declaration_provider, ec.language_feature_registry_has(&f.declaration_provider, model))
		set(k.has_implementation_provider, ec.language_feature_registry_has(&f.implementation_provider, model))
		set(k.has_type_definition_provider, ec.language_feature_registry_has(&f.type_definition_provider, model))
		set(k.has_hover_provider, ec.language_feature_registry_has(&f.hover_provider, model))
		set(k.has_document_highlight_provider, ec.language_feature_registry_has(&f.document_highlight_provider, model))
		set(k.has_document_symbol_provider, ec.language_feature_registry_has(&f.document_symbol_provider, model))
		set(k.has_reference_provider, ec.language_feature_registry_has(&f.reference_provider, model))
		set(k.has_rename_provider, ec.language_feature_registry_has(&f.rename_provider, model))
		set(k.has_signature_help_provider, ec.language_feature_registry_has(&f.signature_help_provider, model))
		set(k.has_inlay_hints_provider, ec.language_feature_registry_has(&f.inlay_hints_provider, model))
		documents := len(ec.language_feature_registry_all(&f.document_formatting_edit_provider, model, context.temp_allocator))
		ranges := len(ec.language_feature_registry_all(&f.document_range_formatting_edit_provider, model, context.temp_allocator))
		set(k.has_document_formatting_provider, documents > 0 || ranges > 0)
		set(k.has_document_selection_formatting_provider, ranges > 0)
		set(k.has_multiple_document_formatting_provider, documents + ranges > 1)
		set(k.has_multiple_document_selection_formatting_provider, ranges > 1)
		scheme := model.uri.scheme
		set(k.is_in_embedded_editor, scheme == base.SCHEMAS_WALK_THROUGH_SNIPPET || scheme == base.SCHEMAS_VSCODE_CHAT_CODE_BLOCK)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Decorations collection

// Decorations that one owner changes together: `editor.createDecorationsCollection()` is `{editor = editor}`. They are gone when the
// editor shows another model. Free with code_editor_decorations_collection_destroy.
Editor_Decorations_Collection :: struct {
	editor:                  ^Code_Editor,
	decoration_ids:          [dynamic]string, // the ids belong to the model
	model_generation:        int, // of the editor, when the ids were made
	is_changing_decorations: bool,
}

// Leaves the decorations in the model; clear the collection first if they must go.
code_editor_decorations_collection_destroy :: proc(c: ^Editor_Decorations_Collection) {
	delete(c.decoration_ids)
	c.decoration_ids = {}
}

@(private = "file")
live_ids :: proc(c: ^Editor_Decorations_Collection) -> []string {
	if c.model_generation != c.editor.model_generation do clear(&c.decoration_ids)
	return c.decoration_ids[:]
}

editor_decorations_collection_length :: proc(c: ^Editor_Decorations_Collection) -> int {return len(live_ids(c))}

// Fires for changes of any decoration in the editor, except those made through this collection, which must not move.
editor_decorations_collection_on_did_change :: proc(c: ^Editor_Decorations_Collection, data: rawptr, call: proc(data: rawptr, event: ec.Model_Decorations_Changed_Event)) -> base.Disposable {
	Node :: struct {
		collection: ^Editor_Decorations_Collection,
		data:       rawptr,
		call:       proc(data: rawptr, event: ec.Model_Decorations_Changed_Event),
		listener:   base.Disposable,
	}
	n := new(Node, runtime.heap_allocator())
	n^ = {collection = c, data = data, call = call}
	n.listener = base.subscribe(&c.editor.on_did_change_model_decorations, n, proc(data: rawptr, event: ec.Model_Decorations_Changed_Event) {
		n := cast(^Node)data
		if !n.collection.is_changing_decorations do n.call(n.data, event)
	})
	return base.to_disposable(n, proc(data: rawptr) {
		n := cast(^Node)data
		base.dispose(&n.listener)
		free(n, runtime.heap_allocator())
	})
}

editor_decorations_collection_get_range :: proc(c: ^Editor_Decorations_Collection, index: int) -> Maybe(ec.Range) {
	ids := live_ids(c)
	model := code_editor_get_model(c.editor)
	if model == nil || index >= len(ids) do return nil
	range, ok := ec.text_model_get_decoration_range(model, ids[index])
	return range if ok else nil
}

// Owned by the caller.
editor_decorations_collection_get_ranges :: proc(c: ^Editor_Decorations_Collection, allocator := context.allocator) -> []ec.Range {
	model := code_editor_get_model(c.editor)
	if model == nil do return nil
	out := make([dynamic]ec.Range, allocator)
	for id in live_ids(c) {
		if range, ok := ec.text_model_get_decoration_range(model, id); ok do append(&out, range)
	}
	return out[:]
}

editor_decorations_collection_has :: proc(c: ^Editor_Decorations_Collection, decoration: ec.Model_Decoration) -> bool {
	return slice.contains(live_ids(c), decoration.id)
}

editor_decorations_collection_clear :: proc(c: ^Editor_Decorations_Collection) {
	if len(live_ids(c)) > 0 do editor_decorations_collection_set(c, nil)
}

// Replaces all decorations. The ids are borrowed until the next change of the collection.
editor_decorations_collection_set :: proc(c: ^Editor_Decorations_Collection, new_decorations: []ec.Model_Delta_Decoration) -> []string {
	return change(c, live_ids(c), new_decorations)
}

// Adds decorations and returns their ids.
editor_decorations_collection_append :: proc(c: ^Editor_Decorations_Collection, new_decorations: []ec.Model_Delta_Decoration) -> []string {
	live_ids(c)
	return change(c, nil, new_decorations)
}

@(private = "file")
change :: proc(c: ^Editor_Decorations_Collection, old: []string, new_decorations: []ec.Model_Delta_Decoration) -> []string {
	if c.editor.model_data == nil do return c.decoration_ids[:] if old != nil else nil
	c.is_changing_decorations = true
	ids := code_editor_delta_decorations(c.editor, old, new_decorations, context.temp_allocator)
	c.is_changing_decorations = false
	if c.decoration_ids.allocator.procedure == nil do c.decoration_ids.allocator = runtime.heap_allocator()
	if len(old) > 0 do clear(&c.decoration_ids)
	first := len(c.decoration_ids)
	append(&c.decoration_ids, ..ids)
	c.model_generation = c.editor.model_generation
	return c.decoration_ids[first:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Themed CSS

// The lines below errors and warnings. Code_Editor_Service registers it.
@(private)
register_code_editor_theming_participant :: proc() -> base.Disposable {
	return platform.register_theming_participant(nil, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		underline(theme, collector, platform.EDITOR_ERROR_FOREGROUND, ec.EDITOR_ERROR_DECORATION_CLASS, "error", squiggly_svg, "repeat-x")
		underline(theme, collector, platform.EDITOR_WARNING_FOREGROUND, ec.EDITOR_WARNING_DECORATION_CLASS, "warning", squiggly_svg, "repeat-x")
		underline(theme, collector, platform.EDITOR_INFO_FOREGROUND, ec.EDITOR_INFO_DECORATION_CLASS, "info", squiggly_svg, "repeat-x")
		underline(theme, collector, platform.EDITOR_HINT_FOREGROUND, ec.EDITOR_HINT_DECORATION_CLASS, "hint", dot_dot_dot_svg, "no-repeat")
		if color, ok := platform.color_theme_get_color(theme, ec.EDITOR_UNNECESSARY_CODE_OPACITY).?; ok {
			collector.add_rule(collector.data, fmt.tprintf(".monaco-editor.showUnused .%s {{ opacity: %v; }}", ec.EDITOR_UNNECESSARY_INLINE_DECORATION_CLASS, color.rgba.a))
			collector.add_rule(collector.data, fmt.tprintf(":root {{ --monaco-editor-unnecessary-decoration-opacity: %v; }}", color.rgba.a))
		}
	})
}

@(private = "file")
underline :: proc(
	theme: ^platform.Color_Theme,
	collector: platform.Css_Style_Collector,
	color_id: platform.Color_Identifier,
	class_name, variable: string,
	svg: proc(color: string) -> string,
	repeat: string,
) {
	color, ok := platform.color_theme_get_color(theme, color_id).?
	if !ok do return
	url := strings.concatenate({`url("data:image/svg+xml,`, encode_uri_component(svg(base.color_to_string(color, context.temp_allocator))), `")`}, context.temp_allocator)
	collector.add_rule(collector.data, fmt.tprintf(".monaco-editor .%s {{ background: %s %s bottom left; }}", class_name, url, repeat))
	collector.add_rule(collector.data, fmt.tprintf(":root {{ --monaco-editor-%s-decoration: %s; }}", variable, url))
}

@(private = "file")
squiggly_svg :: proc(color: string) -> string {
	return strings.concatenate({
		`<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 6 3' enable-background='new 0 0 6 3' height='3' width='6'><g fill='`, color,
		`'><polygon points='5.5,0 2.5,3 1.1,3 4.1,0'/><polygon points='4,0 6,2 6,0.6 5.4,0'/><polygon points='0,2 1,3 2.4,3 0,0.6'/></g></svg>`,
	}, context.temp_allocator)
}

@(private = "file")
dot_dot_dot_svg :: proc(color: string) -> string {
	return strings.concatenate({
		`<svg xmlns="http://www.w3.org/2000/svg" height="3" width="12"><g fill="`, color,
		`"><circle cx="1" cy="1" r="1"/><circle cx="5" cy="1" r="1"/><circle cx="9" cy="1" r="1"/></g></svg>`,
	}, context.temp_allocator)
}

@(private = "file")
encode_uri_component :: proc(text: string) -> string {
	hex := "0123456789ABCDEF"
	b := strings.builder_make(context.temp_allocator)
	for c in transmute([]u8)text {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', '!', '~', '*', '\'', '(', ')': strings.write_byte(&b, c)
		case:
			strings.write_byte(&b, '%')
			strings.write_byte(&b, hex[c >> 4])
			strings.write_byte(&b, hex[c & 15])
		}
	}
	return strings.to_string(b)
}
