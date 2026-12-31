// Ported from vscode/src/vs/editor/contrib/snippet/browser/snippetController2.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:mem/virtual"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

SNIPPET_CONTROLLER2_ID :: "snippetController2"

SNIPPET_IN_SNIPPET_MODE := platform.Raw_Context_Key{key = "inSnippetMode", default_value = false, description = "Whether the editor in current in snippet mode"}
SNIPPET_HAS_NEXT_TABSTOP := platform.Raw_Context_Key{key = "hasNextTabstop", default_value = false, description = "Whether there is a next tab stop when in snippet mode"}
SNIPPET_HAS_PREV_TABSTOP := platform.Raw_Context_Key{key = "hasPrevTabstop", default_value = false, description = "Whether there is a previous tab stop when in snippet mode"}
SNIPPET_IN_SNIPPET_CHOICE := platform.Raw_Context_Key{key = "inSnippetChoice", default_value = false, description = "Whether the current snippet tab stop is a choice"}

Snippet_Insert_Options :: struct {
	using session:    Snippet_Session_Insert_Options,
	undo_stop_before: bool,
	undo_stop_after:  bool,
	reason:           ^ec.Text_Model_Edit_Source,
}

SNIPPET_INSERT_DEFAULT_OPTIONS :: Snippet_Insert_Options {
	session          = {adjust_whitespace = true},
	undo_stop_before = true,
	undo_stop_after  = true,
}

Snippet_Controller2 :: struct {
	editor:              ^eb.Code_Editor,
	in_snippet:          platform.Context_Key,
	has_next_tabstop:    platform.Context_Key,
	has_prev_tabstop:    platform.Context_Key,
	in_snippet_choice:   platform.Context_Key,
	session:             ^Snippet_Session, // nil: not in a snippet
	snippet_listener:    base.Disposable_Store,
	model_version_id:    int,
	current_choice:      ^Snippet_Marker,
	choice_provider:     ec.Completion_Item_Provider,
	has_choices:         bool, // the session may need the provider
	choice_registration: base.Disposable,
	pending_suggest:     base.Disposable,
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

snippet_controller2_get :: proc(editor: ^eb.Code_Editor) -> ^Snippet_Controller2 {
	return cast(^Snippet_Controller2)eb.code_editor_get_contribution(editor, SNIPPET_CONTROLLER2_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Snippet_Controller2, heap())
	c.editor = editor
	c.in_snippet = platform.raw_context_key_bind_to(SNIPPET_IN_SNIPPET_MODE, editor.context_key_service)
	c.has_next_tabstop = platform.raw_context_key_bind_to(SNIPPET_HAS_NEXT_TABSTOP, editor.context_key_service)
	c.has_prev_tabstop = platform.raw_context_key_bind_to(SNIPPET_HAS_PREV_TABSTOP, editor.context_key_service)
	c.in_snippet_choice = platform.raw_context_key_bind_to(SNIPPET_IN_SNIPPET_CHOICE, editor.context_key_service)
	c.snippet_listener.items.allocator = heap()
	c.model_version_id = -1
	c.choice_provider = {
		data                     = c,
		debug_display_name       = "snippetChoiceCompletions",
		provide_completion_items = provide_choices,
	}
	return {data = c, dispose = proc(data: rawptr) {
		c := cast(^Snippet_Controller2)data
		end_session(c)
		base.store_destroy(&c.snippet_listener)
		free(c, heap())
	}}
}

// Both insert at every selection (`string16`) or replace ranges (`[]Snippet_Edit`). Inside of a snippet, the first kind nests.
snippet_controller2_insert :: proc(c: ^Snippet_Controller2, template: string16, options := SNIPPET_INSERT_DEFAULT_OPTIONS) {
	insert(c, template, options)
}

snippet_controller2_apply :: proc(c: ^Snippet_Controller2, edits: []Snippet_Edit, options := SNIPPET_INSERT_DEFAULT_OPTIONS) {
	insert(c, edits, options)
}

@(private = "file")
insert :: proc(c: ^Snippet_Controller2, template: Snippet_Template, options: Snippet_Insert_Options) {
	model := eb.code_editor_get_model(c.editor)
	if model == nil do return

	// don't listen while inserting the snippet as that is the inflight state causing cancelation
	base.store_clear(&c.snippet_listener)
	disable_choices(c)

	if options.undo_stop_before do ec.text_model_push_stack_element(model)

	// don't merge
	text, is_text := template.(string16)
	if c.session != nil && !is_text do snippet_controller2_cancel(c)

	ok: bool
	if c.session == nil {
		c.model_version_id = ec.text_model_get_alternative_version_id(model)
		c.session = snippet_session_create(c.editor)
		ok = snippet_session_insert(c.session, template, options.session, options.reason)
	} else {
		ok = snippet_session_merge(c.session, text, options.session)
	}
	if !ok {
		snippet_controller2_cancel(c)
		return
	}

	if options.undo_stop_after do ec.text_model_push_stack_element(model)

	// regster completion item provider when there is any choice element
	c.has_choices = snippet_session_has_choice(c.session)

	update_state(c)
	if c.session == nil do return

	base.store_add(&c.snippet_listener, base.subscribe(&c.editor.on_did_change_model_content, c, proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
		if e.is_flush do snippet_controller2_cancel(cast(^Snippet_Controller2)data)
	}))
	base.store_add(&c.snippet_listener, base.subscribe(&c.editor.on_did_change_model, c, proc(data: rawptr, _: ec.Model_Changed_Event) {
		snippet_controller2_cancel(cast(^Snippet_Controller2)data)
	}))
	base.store_add(&c.snippet_listener, base.subscribe(&c.editor.on_did_change_cursor_selection, c, proc(data: rawptr, _: ec.Cursor_Selection_Changed_Event) {
		update_state(cast(^Snippet_Controller2)data)
	}))
}

@(private = "file")
update_state :: proc(c: ^Snippet_Controller2) {
	model := eb.code_editor_get_model(c.editor)
	if c.session == nil || model == nil do return // canceled in the meanwhile

	if c.model_version_id == ec.text_model_get_alternative_version_id(model) {
		// undo until the 'before' state happened and makes use cancel snippet mode
		snippet_controller2_cancel(c)
		return
	}
	if !snippet_session_has_placeholder(c.session) {
		// don't listen for selection changes and don't update context keys when the snippet is plain text
		snippet_controller2_cancel(c)
		return
	}
	if snippet_session_is_at_last_placeholder(c.session) || !snippet_session_is_selection_within_placeholders(c.session) {
		ec.text_model_push_stack_element(model)
		snippet_controller2_cancel(c)
		return
	}

	platform.context_key_set(c.in_snippet, true)
	platform.context_key_set(c.has_prev_tabstop, !snippet_session_is_at_first_placeholder(c.session))
	platform.context_key_set(c.has_next_tabstop, !snippet_session_is_at_last_placeholder(c.session))
	handle_choice(c)
}

// ---------------------------------------------------------------------------------------------------------------------
// Choices

@(private = "file")
disable_choices :: proc(c: ^Snippet_Controller2) {
	base.dispose(&c.choice_registration)
}

@(private = "file")
handle_choice :: proc(c: ^Snippet_Controller2) {
	choice, _, has_choice := snippet_session_active_choice(c.session)
	if !has_choice || !c.has_choices {
		disable_choices(c)
		c.current_choice = nil
		platform.context_key_reset(c.in_snippet_choice)
		return
	}

	platform.context_key_set(c.in_snippet_choice, true)
	if c.current_choice == choice do return
	c.current_choice = choice

	if c.choice_registration.dispose == nil {
		model := eb.code_editor_get_model(c.editor)
		features := platform.services_get(c.editor.services, ec.Language_Features_Service)
		c.choice_registration = ec.language_feature_registry_register(&features.completion_provider, ec.Language_Filter {
			language  = ec.text_model_get_language_id(model),
			pattern   = base.uri_fs_path(model.uri, context.temp_allocator),
			scheme    = model.uri.scheme,
			exclusive = true,
		}, &c.choice_provider)
	}

	// trigger suggest with the special choice completion provider, in a microtask
	base.dispose(&c.pending_suggest)
	soon := base.promise_resolved(struct{}{})
	c.pending_suggest = base.promise_then(soon, c, proc(data: rawptr, _: struct{}, _: base.Error) {
		c := cast(^Snippet_Controller2)data
		c.pending_suggest = {}
		show_simple_suggestions(c.editor, &c.choice_provider)
	})
	base.promise_release(soon)
}

@(private = "file")
provide_choices :: proc(data: rawptr, model: ^ec.Text_Model, position: ec.Position, _: ec.Completion_Context, _: base.Cancellation_Token) -> ^base.Promise(Maybe(ec.Completion_List)) {
	c := cast(^Snippet_Controller2)data
	if c.session == nil || model != eb.code_editor_get_model(c.editor) do return nil
	if current, ok := eb.code_editor_get_position(c.editor).?; !ok || current != position do return nil
	choice, range, has_choice := snippet_session_active_choice(c.session)
	if !has_choice do return nil
	if len(choice.options) == 0 do return nil

	arena := new(virtual.Arena, heap())
	allocator := virtual.arena_allocator(arena)
	word := ec.text_model_get_value_in_range(model, range, allocator = allocator)
	is_any_of_options := false
	for option in choice.options do if option.value == word do is_any_of_options = true

	suggestions := make([]ec.Completion_Item, len(choice.options), allocator)
	for option, i in choice.options {
		value := base.text_clone(option.value, allocator)
		sort_text := make([]u16, i + 1, allocator)
		for &unit in sort_text do unit = 'a'
		suggestions[i] = {
			kind        = .Value,
			label       = {label = value},
			insert_text = value,
			sort_text   = string16(sort_text),
			range       = {range, range},
			filter_text = base.text_concat_utf16(allocator, word, "_", value) if is_any_of_options else "",
			command     = ec.Command{id = "jumpToNextSnippetPlaceholder", title = "Go to next placeholder..."},
			data        = arena,
		}
	}
	return base.promise_resolved(Maybe(ec.Completion_List)(ec.Completion_List{suggestions = suggestions}), proc(value: Maybe(ec.Completion_List)) {
		arena := cast(^virtual.Arena)value.?.suggestions[0].data
		virtual.arena_destroy(arena)
		free(arena, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------

snippet_controller2_finish :: proc(c: ^Snippet_Controller2) {
	for snippet_controller2_is_in_snippet(c) do snippet_controller2_next(c)
}

@(private = "file")
end_session :: proc(c: ^Snippet_Controller2) {
	platform.context_key_reset(c.in_snippet)
	platform.context_key_reset(c.has_prev_tabstop)
	platform.context_key_reset(c.has_next_tabstop)
	platform.context_key_reset(c.in_snippet_choice)
	base.store_clear(&c.snippet_listener)
	disable_choices(c)
	base.dispose(&c.pending_suggest)
	c.has_choices = false
	c.current_choice = nil
	c.model_version_id = -1
	if session := c.session; session != nil {
		c.session = nil
		snippet_session_destroy(session)
	}
}

snippet_controller2_cancel :: proc(c: ^Snippet_Controller2, reset_selection := false) {
	end_session(c)
	if reset_selection {
		// reset selection to the primary cursor when being asked for. this happens when explicitly cancelling snippet mode, e.g. when
		// pressing ESC
		if selection, ok := eb.code_editor_get_selection(c.editor).?; ok do eb.code_editor_set_selections(c.editor, {selection})
	}
}

snippet_controller2_prev :: proc(c: ^Snippet_Controller2) {
	if c.session != nil do snippet_session_prev(c.session)
	update_state(c)
}

snippet_controller2_next :: proc(c: ^Snippet_Controller2) {
	if c.session != nil do snippet_session_next(c.session)
	update_state(c)
}

snippet_controller2_is_in_snippet :: proc(c: ^Snippet_Controller2) -> bool {
	return platform.context_key_get_bool(c.in_snippet)
}

snippet_controller2_get_session_enclosing_range :: proc(c: ^Snippet_Controller2) -> Maybe(ec.Range) {
	return snippet_session_get_enclosing_range(c.session) if c.session != nil else nil
}

register_snippet :: proc() {
	snippet_session_register_decorations()
	platform.register_raw_context_keys(&SNIPPET_IN_SNIPPET_MODE, &SNIPPET_HAS_NEXT_TABSTOP, &SNIPPET_HAS_PREV_TABSTOP, &SNIPPET_IN_SNIPPET_CHOICE)
	eb.register_editor_contribution(SNIPPET_CONTROLLER2_ID, create, .Lazy)

	register :: proc(id: string, precondition: ^platform.Context_Key_Expression, keys: Maybe(platform.Keybindings), handler: proc(c: ^Snippet_Controller2)) {
		kb_opts: []eb.Command_Keybinding_Options
		if k, ok := keys.?; ok {
			kb_opts = {{
				keys    = k,
				weight  = int(platform.Keybinding_Weight.Editor_Contrib) + 30,
				kb_expr = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_INPUT_FOCUS),
			}}
		}
		eb.register_editor_command({id = id, precondition = precondition, kb_opts = kb_opts}, rawptr(handler), proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
			if c := snippet_controller2_get(editor); c != nil do (cast(proc(c: ^Snippet_Controller2))data)(c)
			return nil
		})
	}
	expr := platform.raw_context_key_expr
	has_prev := platform.context_key_expr_and(expr(SNIPPET_IN_SNIPPET_MODE), expr(SNIPPET_HAS_PREV_TABSTOP))

	register("jumpToNextSnippetPlaceholder", platform.context_key_expr_and(expr(SNIPPET_IN_SNIPPET_MODE), expr(SNIPPET_HAS_NEXT_TABSTOP)),
		platform.Keybindings{primary = u32(base.Key_Code.Tab)}, snippet_controller2_next)
	register("jumpToPrevSnippetPlaceholder", has_prev, platform.Keybindings{primary = base.KEY_MOD_SHIFT | u32(base.Key_Code.Tab)}, snippet_controller2_prev)

	// When a snippet choice is active, the suggest widget is shown and would normally claim Shift+Tab for
	// `acceptAlternativeSelectedSuggestion`. Register a higher-weight rule so Shift+Tab navigates to the previous snippet placeholder
	// instead. See #236489.
	platform.register_keybinding_rule_forever({
		id     = "jumpToPrevSnippetPlaceholder",
		weight = int(platform.Keybinding_Weight.Editor_Contrib) + 91,
		when_  = platform.context_key_expr_and(expr(SNIPPET_IN_SNIPPET_MODE), expr(SNIPPET_HAS_PREV_TABSTOP), expr(SNIPPET_IN_SNIPPET_CHOICE), expr(ec.EDITOR_CONTEXT_TEXT_INPUT_FOCUS)),
		keys   = {primary = base.KEY_MOD_SHIFT | u32(base.Key_Code.Tab)},
	})

	register("leaveSnippet", expr(SNIPPET_IN_SNIPPET_MODE), platform.Keybindings {
		primary   = u32(base.Key_Code.Escape),
		secondary = {base.KEY_MOD_SHIFT | u32(base.Key_Code.Escape)},
	}, proc(c: ^Snippet_Controller2) {snippet_controller2_cancel(c, true)})
	register("acceptSnippet", expr(SNIPPET_IN_SNIPPET_MODE), nil, snippet_controller2_finish)
}
