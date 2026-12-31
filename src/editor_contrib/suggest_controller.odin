// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestController.ts (MIT)
package editor_contrib

import "base:runtime"
import "core:fmt"
import "core:slice"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

SUGGEST_TRIGGER_ACTION_ID :: "editor.action.triggerSuggest"

@(private = "file")
Insert_Flag :: enum u8 {
	No_Before_Undo_Stop,
	No_After_Undo_Stop,
	Keep_Alternative_Suggestions,
	Alternative_Overwrite_Config,
}
@(private = "file")
Insert_Flags :: bit_set[Insert_Flag;u8]

// Spies on what's happening right of the cursor. two cases:
// 1. end of line -> check that it's still end of line
// 2. mid of line -> add a marker and compute the delta
@(private = "file")
Line_Suffix :: struct {
	model:    ^ec.Text_Model, // nil: disposed, or no suffix
	position: ec.Position,
	marker:   string, // "" = none; owned
	listener: base.Disposable,
}

// Edits after an item was accepted, which wait for its details, and the way back when another item takes its place.
@(private = "file")
Accepted :: struct {
	refs:             int, // the resolving, the alternatives
	controller:       ^Suggest_Controller, // nil when that is gone
	flags:            Insert_Flags,
	model:            ^ec.Text_Model, // compared only
	model_version:    int,
	item:             ^Suggest_Item, // retained
	token:            ^base.Cancellation_Token_Source,

	// while resolving
	promise:          ^base.Promise(struct{}),
	waiting:          base.Disposable,
	doc_listener:     base.Disposable,
	type_listener:    base.Disposable,
	changed_position: Maybe(ec.Position),
	did_type:         bool,
	undo_stop_after:  bool,
}

// suggest_controller_trigger_suggest_and_accept_best while it waits.
@(private = "file")
Best :: struct {
	controller:   ^Suggest_Controller,
	fallback:     string, // owned
	position_now: ec.Position,
	listeners:    base.Disposable_Store,
	is_triggered: bool,
}

Suggest_Controller :: struct {
	editor:                      ^eb.Code_Editor,
	model:                       ^Suggest_Model,
	memory:                      ^Suggest_Memory_Service, // borrowed
	widget:                      base.Idle_Value(^Suggest_Widget),
	commit_characters:           ^Suggest_Commit_Character_Controller, // with the widget
	alternatives:                base.Idle_Value(^Suggest_Alternatives),
	overtyping_capturer:         base.Idle_Value(^Overtyping_Capturer),
	word_context_key:            ^Word_Context_Key,
	line_suffix:                 Line_Suffix,
	to_dispose:                  base.Disposable_Store,
	selectors:                   [dynamic]^Suggest_Item_Preselector, // highest priority first
	memory_selector:             Suggest_Item_Preselector,
	accepted:                    [dynamic]^Accepted,
	best:                        [dynamic]^Best,
	ctx_insert_mode:             platform.Context_Key,
	ctx_accept_on_enter:         platform.Context_Key,
	ctx_makes_text_edit:         platform.Context_Key,
	ctx_has_insert_and_replace:  platform.Context_Key,
	ctx_can_resolve:             platform.Context_Key,
	on_will_insert_suggest_item: base.Emitter(^Suggest_Item),
	wants_force_rendering_above: bool,
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

@(private = "file")
line_suffix_options: ^ec.Model_Decoration_Options

suggest_controller_get :: proc(editor: ^eb.Code_Editor) -> ^Suggest_Controller {
	return cast(^Suggest_Controller)eb.code_editor_get_contribution(editor, SUGGEST_CONTROLLER_ID)
}

// ---------------------------------------------------------------------------------------------------------------------
// The text after the cursor

@(private = "file")
line_suffix_clear :: proc(s: ^Line_Suffix) {
	base.dispose(&s.listener)
	if s.model != nil && s.marker != "" do ec.text_model_delta_decorations(s.model, {s.marker}, {}, allocator = context.temp_allocator)
	delete(s.marker, heap())
	s^ = {}
}

@(private = "file")
line_suffix_set :: proc(s: ^Line_Suffix, model: ^ec.Text_Model, position: ec.Position) {
	line_suffix_clear(s)
	s.model, s.position = model, position
	s.listener = base.subscribe(&model.on_will_dispose, s, proc(data: rawptr, _: struct{}) {
		(cast(^Line_Suffix)data).model = nil
	})
	if ec.text_model_get_line_max_column(model, position.line_number) == position.column do return
	end := ec.text_model_get_position_at(model, ec.text_model_get_offset_at(model, position) + 1)
	ids := ec.text_model_delta_decorations(model, {}, {{range = ec.range_from_positions(position, end), options = line_suffix_options}}, allocator = context.temp_allocator)
	if len(ids) > 0 do s.marker = base.text_clone(ids[0], heap())
}

@(private = "file")
line_suffix_delta :: proc(s: ^Line_Suffix, position: ec.Position) -> int {
	// bail out early if things seems fishy
	if s.model == nil || s.position.line_number != position.line_number do return 0
	// read the marker (in case suggest was triggered at line end) or compare the cursor to the line end.
	if s.marker == "" do return ec.text_model_get_line_max_column(s.model, position.line_number) - position.column
	range, ok := ec.text_model_get_decoration_range(s.model, s.marker)
	if !ok do return 0
	return ec.text_model_get_offset_at(s.model, ec.range_get_start_position(range)) - ec.text_model_get_offset_at(s.model, position)
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
widget_of :: proc(c: ^Suggest_Controller) -> ^Suggest_Widget {return base.idle_value_get(&c.widget)}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	c := new(Suggest_Controller, heap())
	c.editor = editor
	c.memory = suggest_memory_service_get(editor.services)
	c.to_dispose.items.allocator = heap()
	c.selectors.allocator = heap()
	c.accepted.allocator = heap()
	c.best.allocator = heap()
	c.model = suggest_model_create(editor)
	add :: proc(c: ^Suggest_Controller, d: base.Disposable) {base.store_add(&c.to_dispose, d)}

	// default selector
	c.memory_selector = {data = c, priority = 0, select = proc(data: rawptr, model: ^ec.Text_Model, pos: ec.Position, items: []^Suggest_Item) -> int {
		return suggest_memory_service_select((cast(^Suggest_Controller)data).memory, model, pos, items)
	}}
	add_selector(c, &c.memory_selector)

	keys := editor.context_key_service
	c.ctx_makes_text_edit = platform.raw_context_key_bind_to(SUGGEST_MAKES_TEXT_EDIT, keys)
	c.ctx_has_insert_and_replace = platform.raw_context_key_bind_to(SUGGEST_HAS_INSERT_AND_REPLACE_RANGE, keys)
	c.ctx_can_resolve = platform.raw_context_key_bind_to(SUGGEST_CAN_RESOLVE, keys)

	// context key: update insert/replace mode
	c.ctx_insert_mode = platform.raw_context_key_bind_to(SUGGEST_INSERT_MODE, keys)
	update_insert_mode(c)

	base.idle_value_init(&c.widget, c, create_widget)
	// Wire up text overtyping capture
	base.idle_value_init(&c.overtyping_capturer, c, proc(data: rawptr) -> ^Overtyping_Capturer {
		c := cast(^Suggest_Controller)data
		return overtyping_capturer_create(c.editor, c.model)
	})
	base.idle_value_init(&c.alternatives, c, proc(data: rawptr) -> ^Suggest_Alternatives {
		return suggest_alternatives_create((cast(^Suggest_Controller)data).editor)
	})
	c.word_context_key = word_context_key_create(editor)

	add(c, base.subscribe(&c.model.on_did_trigger, c, proc(data: rawptr, e: Suggest_Trigger_Event) {
		c := cast(^Suggest_Controller)data
		update_insert_mode(c)
		suggest_widget_show_triggered(widget_of(c), e.auto, 250 if e.shy else 50)
		line_suffix_set(&c.line_suffix, eb.code_editor_get_model(c.editor), e.position)
	}))
	add(c, base.subscribe(&c.model.on_did_suggest, c, on_did_suggest))
	add(c, base.subscribe(&c.model.on_did_cancel, c, proc(data: rawptr, e: Suggest_Cancel_Event) {
		c := cast(^Suggest_Controller)data
		if !e.retrigger do suggest_widget_hide(widget_of(c))
	}))
	add(c, base.subscribe(eb.code_editor_on_did_blur_editor_widget(editor), c, proc(data: rawptr, _: struct{}) {
		suggest_model_cancel((cast(^Suggest_Controller)data).model)
	}))

	// Manage the acceptSuggestionsOnEnter context key
	c.ctx_accept_on_enter = platform.raw_context_key_bind_to(SUGGEST_ACCEPT_SUGGESTIONS_ON_ENTER, keys)
	update_from_config :: proc(data: rawptr, _: ec.Configuration_Changed_Event) {
		c := cast(^Suggest_Controller)data
		platform.context_key_set(c.ctx_accept_on_enter, eb.code_editor_get_options(c.editor).accept_suggestion_on_enter != .Off)
	}
	add(c, base.subscribe(&editor.on_did_change_configuration, c, update_from_config))
	update_from_config(c, {})

	return {data = c, dispose = destroy}
}

@(private = "file")
destroy :: proc(data: rawptr) {
	c := cast(^Suggest_Controller)data
	base.store_destroy(&c.to_dispose)
	for len(c.best) > 0 do best_destroy(c.best[0])
	if c.alternatives.is_initialized do suggest_alternatives_destroy(c.alternatives.value)
	base.idle_value_destroy(&c.alternatives)
	for len(c.accepted) > 0 {
		a := c.accepted[0]
		stop_resolving(a)
		if len(c.accepted) > 0 && c.accepted[0] == a do ordered_remove(&c.accepted, 0)
	}
	if c.widget.is_initialized {
		suggest_commit_character_controller_destroy(c.commit_characters)
		suggest_widget_destroy(c.widget.value)
	}
	base.idle_value_destroy(&c.widget)
	if c.overtyping_capturer.is_initialized do overtyping_capturer_destroy(c.overtyping_capturer.value)
	base.idle_value_destroy(&c.overtyping_capturer)
	word_context_key_destroy(c.word_context_key)
	suggest_model_destroy(c.model)
	line_suffix_clear(&c.line_suffix)
	platform.context_key_reset(c.ctx_makes_text_edit)
	platform.context_key_reset(c.ctx_has_insert_and_replace)
	platform.context_key_reset(c.ctx_can_resolve)
	base.emitter_destroy(&c.on_will_insert_suggest_item)
	delete(c.selectors)
	delete(c.accepted)
	delete(c.best)
	free(c, heap())
}

@(private = "file")
update_insert_mode :: proc(c: ^Suggest_Controller) {
	mode := eb.code_editor_get_options(c.editor).suggest.insert_mode
	platform.context_key_set(c.ctx_insert_mode, "replace" if mode == .Replace else "insert")
}

@(private = "file")
create_widget :: proc(data: rawptr) -> ^Suggest_Widget {
	c := cast(^Suggest_Controller)data
	widget := suggest_widget_create(c.editor)
	base.subscribe(&widget.on_did_select.emitter, c, proc(data: rawptr, selected: Selected_Suggestion) {
		insert_suggestion(cast(^Suggest_Controller)data, selected, {})
	})

	// Wire up logic to accept a suggestion on certain characters
	c.commit_characters = suggest_commit_character_controller_create(c.editor, widget, c.model, c, proc(data: rawptr, selected: Selected_Suggestion) {
		insert_suggestion(cast(^Suggest_Controller)data, selected, {.No_After_Undo_Stop})
	})

	// Wire up the context keys that depend on the focused item
	base.subscribe(&widget.on_did_focus.emitter, c, proc(data: rawptr, e: Selected_Suggestion) {
		c := cast(^Suggest_Controller)data
		item := e.item
		smart := eb.code_editor_get_options(c.editor).accept_suggestion_on_enter == .Smart && suggest_model_state(c.model) == .Auto
		platform.context_key_set(c.ctx_makes_text_edit, !smart || makes_text_edit(c, item))
		platform.context_key_set(c.ctx_has_insert_and_replace, item.edit_insert_end != item.edit_replace_end)
		can_resolve := item.provider.resolve_completion_item != nil || suggest_has_documentation(item.completion.documentation)
		// `detail !== label`: true for every label that is not the same text
		if !can_resolve do can_resolve = !suggest_is_string_label(item.completion.label) || item.completion.detail != base.utf16_to_string(item.completion.label.label, context.temp_allocator)
		platform.context_key_set(c.ctx_can_resolve, can_resolve)
	})

	if c.wants_force_rendering_above do suggest_widget_force_rendering_above(widget)
	return widget
}

// Whether inserting the item changes anything: not when everything has been typed already.
@(private = "file")
makes_text_edit :: proc(c: ^Suggest_Controller, item: ^Suggest_Item) -> bool {
	// snippet, other editor -> makes edit
	if .Insert_As_Snippet in item.completion.insert_text_rules || item.completion.additional_text_edits != nil do return true
	model := eb.code_editor_get_model(c.editor)
	position, ok := eb.code_editor_get_position(c.editor).?
	if model == nil || !ok do return true
	start_column := item.edit_start.column
	if position.column - start_column != len(item.completion.insert_text) do return true // unequal lengths -> makes edit
	text_now := ec.text_model_get_value_in_range(model, {position.line_number, start_column, position.line_number, position.column}, allocator = context.temp_allocator)
	return text_now != item.completion.insert_text
}

@(private = "file")
on_did_suggest :: proc(data: rawptr, e: Suggest_Event) {
	c := cast(^Suggest_Controller)data
	if e.trigger_options.shy do return
	model := eb.code_editor_get_model(c.editor)
	position, has_position := eb.code_editor_get_position(c.editor).?
	if model == nil || !has_position do return

	index := -1
	for selector in c.selectors {
		index = selector.select(selector.data, model, position, completion_model_items(e.completion_model))
		if index != -1 do break
	}
	index = max(index, 0)
	// selecting an item can "pump" out selection/cursor change events which can cancel suggest halfway through this function. therefore we
	// need to check again and bail if the session has been canceled
	if suggest_model_state(c.model) == .Idle do return

	no_focus := false
	if e.trigger_options.auto {
		// don't "focus" item when configured to do
		by_trigger_character := e.trigger_options.trigger_kind == .Trigger_Character
		switch eb.code_editor_get_options(c.editor).suggest.selection_mode {
		case .Always: // simple: always or never
		case .Never: no_focus = true
		case .When_Trigger_Character: no_focus = !by_trigger_character // on with trigger character
		case .When_Quick_Suggestion: no_focus = by_trigger_character && !e.trigger_options.refilter // without trigger character or when refiltering
		}
	}
	suggest_widget_show_suggestions(widget_of(c), e.completion_model, index, e.is_frozen, e.trigger_options.auto, no_focus)
}

// ---------------------------------------------------------------------------------------------------------------------
// Accepting

@(private = "file")
accepted_release :: proc(a: ^Accepted) {
	a.refs -= 1
	if a.refs > 0 do return
	suggest_item_release(a.item)
	base.cancellation_token_source_destroy(a.token)
	free(a, heap())
}

// Drops the reference of the resolving.
@(private = "file")
stop_resolving :: proc(a: ^Accepted) {
	if a.promise == nil do return
	base.dispose(&a.waiting)
	base.dispose(&a.doc_listener)
	base.dispose(&a.type_listener)
	base.promise_release(a.promise)
	a.promise = nil
	if i, found := slice.linear_search(a.controller.accepted[:], a); found do ordered_remove(&a.controller.accepted, i)
	accepted_release(a)
}

@(private = "file")
to_edits :: proc(edits: []ec.Single_Edit_Operation) -> []ec.Identified_Single_Edit_Operation {
	out := make([]ec.Identified_Single_Edit_Operation, len(edits), context.temp_allocator)
	for edit, i in edits do out[i].operation = ec.edit_operation_replace_move(edit.range, edit.text)
	return out
}

// The details arrive after the item was inserted: applies the additional edits, unless the text before them changed.
@(private = "file")
on_details :: proc(data: rawptr, _: struct{}, _: base.Error) {
	a := cast(^Accepted)data
	a.waiting = {}
	a.refs += 1 // the edits below can end the editor
	defer accepted_release(a)
	defer stop_resolving(a)
	c := a.controller
	edits := a.item.completion.additional_text_edits
	if edits == nil || base.cancellation_token_is_cancellation_requested(base.cancellation_token_source_token(a.token)) do return
	if eb.code_editor_get_model(c.editor) != a.model do return
	if position, ok := a.changed_position.?; ok {
		for edit in edits do if ec.position_is_before(position, ec.range_get_start_position(edit.range)) do return
	}
	if a.did_type do eb.code_editor_push_undo_stop(c.editor)
	scroll_state := eb.stable_editor_scroll_state_capture(c.editor)
	eb.code_editor_execute_edits(c.editor, "suggestController.additionalTextEdits.async", to_edits(edits))
	eb.stable_editor_scroll_state_restore_relative_vertical_position_of_cursor(scroll_state, c.editor)
	if a.did_type || a.undo_stop_after do eb.code_editor_push_undo_stop(c.editor)
}

@(private = "file")
insert_suggestion :: proc(c: ^Suggest_Controller, selected: Maybe(Selected_Suggestion), insert_flags: Insert_Flags) {
	event, has_event := selected.?
	if !has_event || event.item == nil {
		suggest_alternatives_reset(base.idle_value_get(&c.alternatives))
		suggest_model_cancel(c.model)
		return
	}
	model := eb.code_editor_get_model(c.editor)
	snippet_controller := snippet_controller2_get(c.editor)
	if model == nil || snippet_controller == nil do return

	item := suggest_item_retain(event.item)
	completion_model := completion_model_retain(event.model)
	defer {
		suggest_item_release(item)
		completion_model_release(completion_model)
	}
	flags := insert_flags
	temp := context.temp_allocator

	base.fire(&c.on_will_insert_suggest_item, item)

	a := new(Accepted, heap())
	a^ = {
		refs            = 1,
		controller      = c,
		flags           = flags,
		model           = model,
		model_version   = ec.text_model_get_alternative_version_id(model),
		item            = suggest_item_retain(item),
		token           = base.cancellation_token_source_create(),
		undo_stop_after = .No_After_Undo_Stop not_in flags,
	}
	defer accepted_release(a)

	// pushing undo stops *before* additional text edits and *after* the main edit
	if .No_Before_Undo_Stop not_in flags do eb.code_editor_push_undo_stop(c.editor)

	// compute overwrite[Before|After] deltas BEFORE applying extra edits
	overwrite_before, overwrite_after := suggest_controller_get_overwrite_info(c, item, .Alternative_Overwrite_Config in flags)

	// keep item in memory
	suggest_memory_service_memorize(c.memory, model, eb.code_editor_get_position(c.editor).?, item)

	completion := &item.completion
	if completion.additional_text_edits != nil {
		// cancel -> stops all listening and closes widget
		suggest_model_cancel(c.model)

		// sync additional edits
		scroll_state := eb.stable_editor_scroll_state_capture(c.editor)
		column_delta := eb.code_editor_get_position(c.editor).?.column - item.position.column
		edits := to_edits(completion.additional_text_edits)
		for &edit in edits {
			r := &edit.range
			if r.start_line_number != item.position.line_number || r.start_column <= item.position.column do continue
			// shift additional edit when it is "after" the completion insertion position
			if r.start_line_number == r.end_line_number do r.end_column += column_delta
			r.start_column += column_delta
		}
		eb.code_editor_execute_edits(c.editor, "suggestController.additionalTextEdits.sync", edits)
		eb.stable_editor_scroll_state_restore_relative_vertical_position_of_cursor(scroll_state, c.editor)
	} else if !item.is_resolved {
		// async additional edits
		a.doc_listener = base.subscribe(&c.editor.on_did_change_model_content, a, proc(data: rawptr, e: ec.Model_Content_Changed_Event) {
			a := cast(^Accepted)data
			if e.is_flush {
				base.cancellation_token_source_cancel(a.token)
				base.dispose(&a.doc_listener)
				return
			}
			for change in e.changes {
				end := ec.range_get_end_position(change.range)
				position, has_position := a.changed_position.?
				if !has_position || ec.position_is_before(end, position) do a.changed_position = end
			}
		})
		flags += {.No_After_Undo_Stop}
		a.type_listener = base.subscribe(&c.editor.on_will_type, a, proc(data: rawptr, _: string16) {
			a := cast(^Accepted)data
			base.dispose(&a.type_listener)
			a.did_type = true
			if a.undo_stop_after do eb.code_editor_push_undo_stop(a.controller.editor)
		})
		a.refs += 1
		append(&c.accepted, a)
		a.promise = suggest_item_resolve(item, base.cancellation_token_source_token(a.token))
		a.waiting = base.promise_then(a.promise, a, on_details)
	}

	insert_text := completion.insert_text
	if .Insert_As_Snippet not_in completion.insert_text_rules do insert_text = snippet_parser_escape(insert_text, temp)

	// cancel -> stops all listening and closes widget
	suggest_model_cancel(c.model)

	snippet_controller2_insert(snippet_controller, insert_text, {
		session = {
			overwrite_before    = overwrite_before,
			overwrite_after     = overwrite_after,
			adjust_whitespace   = .Keep_Whitespace not_in completion.insert_text_rules,
			clipboard_text      = completion_model.clipboard_text,
			overtyping_capturer = base.idle_value_get(&c.overtyping_capturer),
		},
		reason = ec.edit_sources_suggest(ec.provider_id_from_extension_id(completion.extension_id)),
	})

	if .No_After_Undo_Stop not_in flags do eb.code_editor_push_undo_stop(c.editor)

	if command, ok := completion.command.?; ok {
		if command.id == SUGGEST_TRIGGER_ACTION_ID do suggest_model_trigger(c.model, {options = {auto = true, retrigger = true}}) // retigger
		else do run_command(c.editor.services, item, command) // exec command, done
	}

	if .Keep_Alternative_Suggestions in flags {
		a.flags = flags
		a.refs += 1
		suggest_alternatives_set(base.idle_value_get(&c.alternatives), event, {a, accept_next, proc(data: rawptr) {accepted_release(cast(^Accepted)data)}})
	}

	if n := len(completion.additional_text_edits); n > 0 {
		ui.aria_alert(fmt.tprintf("Accepting '%s' made %d additional edits", base.utf16_to_string(item.text_label, temp), n))
	}
}

@(private = "file")
accept_next :: proc(data: rawptr, next: Selected_Suggestion) {
	a := cast(^Accepted)data
	c := a.controller
	model := eb.code_editor_get_model(c.editor)
	if model != a.model do return

	// cancel resolving of additional edits
	base.cancellation_token_source_cancel(a.token)

	// this is not so pretty. when inserting the 'next' suggestion we undo until we are at the state at which we were before inserting the
	// previous suggestion...
	if !ec.text_model_can_undo(model) do return
	if a.model_version != ec.text_model_get_alternative_version_id(model) {
		if undone := ec.text_model_undo(model); undone != nil do base.promise_release(undone)
	}
	insert_suggestion(c, next, Insert_Flags{.No_Before_Undo_Stop, .No_After_Undo_Stop} + (a.flags & {.Alternative_Overwrite_Config}))
}

// The item owns the command.
@(private = "file")
run_command :: proc(services: ^platform.Services, item: ^Suggest_Item, command: ec.Command) {
	arguments := make([]any, len(command.arguments), context.temp_allocator)
	for &argument, i in command.arguments do arguments[i] = argument
	promise := platform.command_service_execute_command(services.commands, command.id, ..arguments)
	if promise == nil do return
	base.promise_then(promise, suggest_item_retain(item), proc(data: rawptr, _: base.Js_Value, err: base.Error) {
		item := cast(^Suggest_Item)data
		if err != nil {
			if item.completion.extension_id != "" do base.on_unexpected_external_error(err)
			else do base.on_unexpected_error(err)
		}
		suggest_item_release(item)
	}, proc(data: rawptr) {suggest_item_release(cast(^Suggest_Item)data)})
	base.promise_release(promise)
}

suggest_controller_get_overwrite_info :: proc(c: ^Suggest_Controller, item: ^Suggest_Item, toggle_mode: bool) -> (overwrite_before, overwrite_after: int) {
	replace := (eb.code_editor_get_options(c.editor).suggest.insert_mode == .Replace) != toggle_mode
	position := eb.code_editor_get_position(c.editor).?
	column_delta := position.column - item.position.column
	overwrite_before = item.position.column - item.edit_start.column + column_delta
	end_column := item.edit_replace_end.column if replace else item.edit_insert_end.column
	overwrite_after = end_column - item.position.column + line_suffix_delta(&c.line_suffix, position)
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Triggering

// `only_from`: the providers to ask, empty for all. `no_filter`: also shows the kinds that the settings hide.
suggest_controller_trigger_suggest :: proc(c: ^Suggest_Controller, only_from: []^ec.Completion_Item_Provider = nil, auto := false, no_filter := false) {
	if eb.code_editor_get_model(c.editor) == nil do return
	request := Suggest_Request{options = {auto = auto}, provider_filter = only_from}
	if no_filter do request.kind_filter = Suggest_Kinds{}
	suggest_model_trigger(c.model, request)
	if position, ok := eb.code_editor_get_position(c.editor).?; ok do eb.code_editor_reveal_position(c.editor, position, .Smooth)
	eb.code_editor_focus(c.editor)
}

@(private = "file")
best_destroy :: proc(b: ^Best) {
	base.store_destroy(&b.listeners)
	if i, found := slice.linear_search(b.controller.best[:], b); found do ordered_remove(&b.controller.best, i)
	delete(b.fallback, heap())
	free(b, heap())
}

// Types the default text and ends.
@(private = "file")
best_fall_back :: proc(b: ^Best) {
	c := b.controller
	command := base.text_clone(b.fallback, context.temp_allocator)
	same_position := eb.code_editor_get_position(c.editor) == b.position_now
	best_destroy(b)
	if !same_position do return
	if promise := platform.command_service_execute_command(c.editor.services.commands, command); promise != nil do base.promise_release(promise)
}

// Inserts the best suggestion without showing the list. `fallback` is the command to run when there is nothing to insert.
suggest_controller_trigger_suggest_and_accept_best :: proc(c: ^Suggest_Controller, fallback: string) {
	position_now, ok := eb.code_editor_get_position(c.editor).?
	if !ok do return

	b := new(Best, heap())
	b.controller, b.position_now = c, position_now
	b.fallback = base.text_clone(fallback, heap())
	b.listeners.items.allocator = heap()
	append(&c.best, b)

	// wait for trigger because only then the cancel-event is trustworthy
	base.store_add(&b.listeners, base.subscribe(&c.model.on_did_trigger, b, proc(data: rawptr, _: Suggest_Trigger_Event) {
		b := cast(^Best)data
		if !b.is_triggered do b.is_triggered = true
		else do best_fall_back(b) // retrigger -> try to type default text
	}))
	base.store_add(&b.listeners, base.subscribe(&c.model.on_did_cancel, b, proc(data: rawptr, _: Suggest_Cancel_Event) {
		b := cast(^Best)data
		if b.is_triggered do best_fall_back(b)
	}))
	base.store_add(&b.listeners, base.subscribe(&c.model.on_did_suggest, b, proc(data: rawptr, e: Suggest_Event) {
		b := cast(^Best)data
		if !b.is_triggered do return
		c := b.controller
		items := completion_model_items(e.completion_model)
		model := eb.code_editor_get_model(c.editor)
		if len(items) == 0 || model == nil {
			best_fall_back(b)
			return
		}
		index := suggest_memory_service_select(c.memory, model, eb.code_editor_get_position(c.editor).?, items)
		if !makes_text_edit(c, items[index]) {
			best_fall_back(b)
			return
		}
		best_destroy(b)
		eb.code_editor_push_undo_stop(c.editor)
		insert_suggestion(c, Selected_Suggestion{items[index], index, e.completion_model}, {.Keep_Alternative_Suggestions, .No_Before_Undo_Stop, .No_After_Undo_Stop})
	}))

	suggest_model_trigger(c.model, {options = {shy = true}})
	eb.code_editor_reveal_position(c.editor, position_now, .Smooth)
	eb.code_editor_focus(c.editor)
}

suggest_controller_accept_selected_suggestion :: proc(c: ^Suggest_Controller, keep_alternative_suggestions, alternative_overwrite_config: bool) {
	flags: Insert_Flags
	if keep_alternative_suggestions do flags += {.Keep_Alternative_Suggestions}
	if alternative_overwrite_config do flags += {.Alternative_Overwrite_Config}
	selected, ok := suggest_widget_get_focused_item(widget_of(c))
	insert_suggestion(c, selected if ok else nil, flags)
}

suggest_controller_accept_next_suggestion :: proc(c: ^Suggest_Controller) {suggest_alternatives_next(base.idle_value_get(&c.alternatives))}
suggest_controller_accept_prev_suggestion :: proc(c: ^Suggest_Controller) {suggest_alternatives_prev(base.idle_value_get(&c.alternatives))}

suggest_controller_cancel_suggest_widget :: proc(c: ^Suggest_Controller) {
	suggest_model_cancel(c.model)
	suggest_widget_hide(widget_of(c))
}

suggest_controller_force_rendering_above :: proc(c: ^Suggest_Controller) {
	if c.widget.is_initialized do suggest_widget_force_rendering_above(c.widget.value)
	else do c.wants_force_rendering_above = true // Defer this until the widget is created
}

suggest_controller_stop_force_rendering_above :: proc(c: ^Suggest_Controller) {
	if c.widget.is_initialized do suggest_widget_stop_force_rendering_above(c.widget.value)
	else do c.wants_force_rendering_above = false
}

@(private = "file")
add_selector :: proc(c: ^Suggest_Controller, selector: ^Suggest_Item_Preselector) {
	assert(!slice.contains(c.selectors[:], selector), "Value is already registered")
	append(&c.selectors, selector)
	slice.stable_sort_by(c.selectors[:], proc(a, b: ^Suggest_Item_Preselector) -> bool {return a.priority > b.priority})
}

// The selector is borrowed until suggest_controller_unregister_selector or the end of the editor.
suggest_controller_register_selector :: proc(c: ^Suggest_Controller, selector: ^Suggest_Item_Preselector) {add_selector(c, selector)}

suggest_controller_unregister_selector :: proc(c: ^Suggest_Controller, selector: ^Suggest_Item_Preselector) {
	if i, found := slice.linear_search(c.selectors[:], selector); found do ordered_remove(&c.selectors, i)
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands

@(private = "file")
Handler :: proc(c: ^Suggest_Controller, args: base.Js_Value)

register_suggest :: proc() {
	suggest_register_context_keys_and_commands()
	suggest_widget_register_colors()
	suggest_renderer_register_icon()
	platform.register_raw_context_keys(&SUGGEST_HAS_OTHER_SUGGESTIONS, &WORD_CONTEXT_KEY_AT_END)
	line_suffix_options = ec.model_decoration_options_register({description = "suggest-line-suffix", stickiness = .Never_Grows_When_Typing_At_Edges})
	eb.register_editor_contribution(SUGGEST_CONTROLLER_ID, create, .Before_First_Interaction)
	ec.register_editor_feature(proc(services: ^platform.Services) -> base.Disposable {
		return {data = services, dispose = proc(data: rawptr, _: u64) {
			services := cast(^platform.Services)data
			memory := platform.services_get(services, Suggest_Memory_Service)
			if memory == nil do return
			platform.services_set(services, (^Suggest_Memory_Service)(nil))
			suggest_memory_service_destroy(memory)
		}}
	})

	WEIGHT :: int(platform.Keybinding_Weight.Editor_Contrib) + 90
	Expr :: ^platform.Context_Key_Expression
	expr :: platform.raw_context_key_expr
	not :: platform.raw_context_key_to_negated
	and :: platform.context_key_expr_and
	key :: proc(k: base.Key_Code) -> u32 {return u32(k)}
	cmd, shift, alt, win_ctrl: u32 = base.KEY_MOD_CTRL_CMD, base.KEY_MOD_SHIFT, base.KEY_MOD_ALT, base.KEY_MOD_WIN_CTRL

	visible := expr(platform.suggest_widget_visible)
	input_focus := expr(ec.EDITOR_CONTEXT_TEXT_INPUT_FOCUS)
	has_focused, no_focused := expr(SUGGEST_HAS_FOCUSED_SUGGESTION), not(SUGGEST_HAS_FOCUSED_SUGGESTION)

	eb.register_editor_action({
		id           = SUGGEST_TRIGGER_ACTION_ID,
		label        = "Trigger Suggest",
		precondition = and(ec.editor_context_writable(), expr(ec.EDITOR_CONTEXT_HAS_COMPLETION_ITEM_PROVIDER), not(platform.suggest_widget_visible)),
		kb_opts      = {{
			kb_expr   = input_focus,
			primary   = cmd | key(.Space),
			secondary = {cmd | key(.Key_I)},
			mac       = platform.Platform_Keys{primary = win_ctrl | key(.Space), secondary = {alt | key(.Escape), cmd | key(.Key_I)}},
			weight    = int(platform.Keybinding_Weight.Editor_Contrib),
		}},
	}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		c := suggest_controller_get(editor)
		if c == nil do return nil
		auto := false
		if object, ok := args.(^base.Js_Object); ok do auto = base.js_object_get(object, "auto").(bool) or_else false
		suggest_controller_trigger_suggest(c, auto = auto)
		return nil
	})

	register :: proc(id: string, precondition: Expr, handler: Handler, kb_opts: []eb.Command_Keybinding_Options = nil, menu_opts: []eb.Command_Menu_Options = nil) {
		eb.register_editor_command({id = id, precondition = precondition, kb_opts = kb_opts, menu_opts = menu_opts}, rawptr(handler), proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
			if c := suggest_controller_get(editor); c != nil do (cast(Handler)data)(c, args)
			return nil
		})
	}
	menu :: proc(group: string, order: f64, title: string, when_: Expr) -> eb.Command_Menu_Options {
		return {menu_id = SUGGEST_WIDGET_STATUSBAR_MENU, group = group, order = order, title = title, when_ = when_}
	}

	two_ranges := expr(SUGGEST_HAS_INSERT_AND_REPLACE_RANGE)
	inserts := and(has_focused, two_ranges, platform.raw_context_key_is_equal_to(SUGGEST_INSERT_MODE, "insert"))
	replaces := and(has_focused, two_ranges, platform.raw_context_key_is_equal_to(SUGGEST_INSERT_MODE, "replace"))

	register("acceptSelectedSuggestion", and(visible, has_focused), proc(c: ^Suggest_Controller, _: base.Js_Value) {
		suggest_controller_accept_selected_suggestion(c, true, false)
	}, {
		// normal tab
		{primary = key(.Tab), kb_expr = and(visible, input_focus), weight = WEIGHT},
		// accept on enter has special rules
		{primary = key(.Enter), kb_expr = and(visible, input_focus, expr(SUGGEST_ACCEPT_SUGGESTIONS_ON_ENTER), expr(SUGGEST_MAKES_TEXT_EDIT)), weight = WEIGHT},
	}, {
		menu("left", 1, "Insert", and(has_focused, not(SUGGEST_HAS_INSERT_AND_REPLACE_RANGE))),
		menu("left", 1, "Insert", inserts),
		menu("left", 1, "Replace", replaces),
	})
	register("acceptAlternativeSelectedSuggestion", and(visible, input_focus, has_focused), proc(c: ^Suggest_Controller, _: base.Js_Value) {
		suggest_controller_accept_selected_suggestion(c, false, true)
	}, {{primary = shift | key(.Enter), secondary = {shift | key(.Tab)}, kb_expr = input_focus, weight = WEIGHT}}, {
		menu("left", 2, "Replace", inserts),
		menu("left", 2, "Insert", replaces),
	})

	// continue to support the old command
	platform.commands_registry_register_command_alias("acceptSelectedSuggestionOnEnter", "acceptSelectedSuggestion")

	register("hideSuggestWidget", visible, proc(c: ^Suggest_Controller, _: base.Js_Value) {
		suggest_controller_cancel_suggest_widget(c)
	}, {{primary = key(.Escape), secondary = {shift | key(.Escape)}, kb_expr = input_focus, weight = WEIGHT}})

	can_select := and(visible, platform.context_key_expr_or(expr(SUGGEST_MULTIPLE_SUGGESTIONS), no_focused))
	register("selectNextSuggestion", can_select, proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_select_next(widget_of(c))}, {{
		primary   = key(.Down_Arrow),
		secondary = {cmd | key(.Down_Arrow)},
		mac       = platform.Platform_Keys{primary = key(.Down_Arrow), secondary = {cmd | key(.Down_Arrow), win_ctrl | key(.Key_N)}},
		kb_expr   = input_focus,
		weight    = WEIGHT,
	}}, {menu("left", 0, "Select", no_focused)})
	register("selectNextPageSuggestion", can_select, proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_select_next_page(widget_of(c))},
		{{primary = key(.Page_Down), secondary = {cmd | key(.Page_Down)}, kb_expr = input_focus, weight = WEIGHT}})
	register("selectLastSuggestion", can_select, proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_select_last(widget_of(c))})
	register("selectPrevSuggestion", can_select, proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_select_previous(widget_of(c))}, {{
		primary   = key(.Up_Arrow),
		secondary = {cmd | key(.Up_Arrow)},
		mac       = platform.Platform_Keys{primary = key(.Up_Arrow), secondary = {cmd | key(.Up_Arrow), win_ctrl | key(.Key_P)}},
		kb_expr   = input_focus,
		weight    = WEIGHT,
	}})
	register("selectPrevPageSuggestion", can_select, proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_select_previous_page(widget_of(c))},
		{{primary = key(.Page_Up), secondary = {cmd | key(.Page_Up)}, kb_expr = input_focus, weight = WEIGHT}})
	register("selectFirstSuggestion", can_select, proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_select_first(widget_of(c))})

	space_keys := eb.Command_Keybinding_Options {
		primary   = cmd | key(.Space),
		secondary = {cmd | key(.Key_I)},
		mac       = platform.Platform_Keys{primary = win_ctrl | key(.Space), secondary = {cmd | key(.Key_I)}},
		kb_expr   = input_focus,
		weight    = WEIGHT,
	}
	register("focusSuggestion", and(visible, no_focused), proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_focus_selected(widget_of(c))}, {space_keys})
	register("focusAndAcceptSuggestion", and(visible, no_focused), proc(c: ^Suggest_Controller, _: base.Js_Value) {
		suggest_widget_focus_selected(widget_of(c))
		suggest_controller_accept_selected_suggestion(c, true, false)
	})
	register("toggleSuggestionDetails", and(visible, has_focused), proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_toggle_details(widget_of(c))}, {space_keys}, {
		menu("right", 1, "Show Less", and(expr(SUGGEST_DETAILS_VISIBLE), expr(SUGGEST_CAN_RESOLVE))),
		menu("right", 1, "Show More", and(not(SUGGEST_DETAILS_VISIBLE), expr(SUGGEST_CAN_RESOLVE))),
	})
	register("toggleExplainMode", visible, proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_toggle_explain_mode(widget_of(c))},
		{{primary = cmd | key(.Slash), weight = int(platform.Keybinding_Weight.Editor_Contrib)}})
	register("toggleSuggestionFocus", visible, proc(c: ^Suggest_Controller, _: base.Js_Value) {suggest_widget_toggle_details_focus(widget_of(c))}, {{
		primary = cmd | alt | key(.Space),
		mac     = platform.Platform_Keys{primary = win_ctrl | alt | key(.Space)},
		kb_expr = input_focus,
		weight  = WEIGHT,
	}})

	// tab completions
	tab_completion := and(
		input_focus, platform.context_key_expr_equals("config.editor.tabCompletion", "on"), not(platform.suggest_widget_visible), not(SNIPPET_IN_SNIPPET_MODE),
	)
	register("insertBestCompletion", and(tab_completion, expr(WORD_CONTEXT_KEY_AT_END), not(SUGGEST_HAS_OTHER_SUGGESTIONS)), proc(c: ^Suggest_Controller, args: base.Js_Value) {
		fallback := "tab"
		if object, ok := args.(^base.Js_Object); ok do fallback = base.js_object_get(object, "fallback").(string) or_else fallback
		suggest_controller_trigger_suggest_and_accept_best(c, fallback)
	}, {{primary = key(.Tab), weight = WEIGHT}})
	register("insertNextSuggestion", and(tab_completion, expr(SUGGEST_HAS_OTHER_SUGGESTIONS)), proc(c: ^Suggest_Controller, _: base.Js_Value) {
		suggest_controller_accept_next_suggestion(c)
	}, {{primary = key(.Tab), kb_expr = input_focus, weight = WEIGHT}})
	register("insertPrevSuggestion", and(tab_completion, expr(SUGGEST_HAS_OTHER_SUGGESTIONS)), proc(c: ^Suggest_Controller, _: base.Js_Value) {
		suggest_controller_accept_prev_suggestion(c)
	}, {{primary = shift | key(.Tab), kb_expr = input_focus, weight = WEIGHT}})

	register("suggestWidgetCopy", expr(SUGGEST_DETAILS_FOCUSED), proc(c: ^Suggest_Controller, _: base.Js_Value) {
		dom.exec_command(c.editor.dom_element.doc, .Copy)
	}, {{
		primary = cmd | key(.Key_C),
		win     = platform.Platform_Keys{primary = cmd | key(.Key_C), secondary = {cmd | key(.Insert)}},
		kb_expr = expr(SUGGEST_DETAILS_FOCUSED),
		weight  = WEIGHT + 10,
	}})
	eb.register_editor_action({id = "editor.action.resetSuggestSize", label = "Reset Suggest Widget Size"}, nil, proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		if c := suggest_controller_get(editor); c != nil do suggest_widget_reset_persisted_size(widget_of(c))
		return nil
	})
}
