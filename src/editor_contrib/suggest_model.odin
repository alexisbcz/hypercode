// Ported from vscode/src/vs/editor/contrib/suggest/browser/suggestModel.ts (MIT)
//
// Upstream keeps the results of all requests until `clear`. Here completion models and items count their users instead.
package editor_contrib

import "base:runtime"
import "core:slice"
import "core:strconv"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

Suggest_Cancel_Event :: struct {
	retrigger: bool,
}

Suggest_Trigger_Event :: struct {
	auto:     bool,
	shy:      bool,
	position: ec.Position,
}

Suggest_Event :: struct {
	completion_model: ^Completion_Model, // borrowed
	is_frozen:        bool,
	trigger_options:  Suggest_Trigger_Options,
}

Suggest_Trigger_Options :: struct {
	auto:         bool,
	shy:          bool,
	refilter:     bool,
	retrigger:    bool,
	trigger_kind: ec.Completion_Trigger_Kind,
}

// Everything is borrowed for the duration of suggest_model_trigger.
Suggest_Request :: struct {
	using options:           Suggest_Trigger_Options,
	trigger_character:       string16,
	clipboard_text:          Maybe(string16),
	kind_filter:             Maybe(Suggest_Kinds), // default: from the settings
	provider_filter:         []^ec.Completion_Item_Provider, // empty = all
	provider_items_to_reuse: []Suggest_Reuse,
}

Suggest_State :: enum u8 {
	Idle,
	Manual,
	Auto,
}

@(private = "file")
Line_Context :: struct {
	line_number:          int,
	column:               int,
	leading_line_content: string16,
	word_start:           int, // the columns of the word before the position; equal without one
	word_end:             int,
	trigger_options:      Suggest_Trigger_Options,
}

@(private = "file")
Character_Supports :: struct {
	character: string16, // owned
	providers: [dynamic]^ec.Completion_Item_Provider,
}

// Runs until the completions and the word distance have arrived.
@(private = "file")
Pending :: struct {
	model:          ^Suggest_Model,
	options:        Suggest_Trigger_Options,
	clipboard_text: Maybe(string16), // owned
	token:          ^base.Cancellation_Token_Source,
	completions:    ^base.Promise(^Suggest_Items),
	word_distance:  ^base.Promise(^Word_Distance),
	waiting:        base.Disposable,
}

Suggest_Model :: struct {
	editor:                     ^eb.Code_Editor,
	features:                   ^ec.Language_Features_Service,
	on_did_cancel:              base.Emitter(Suggest_Cancel_Event),
	on_did_trigger:             base.Emitter(Suggest_Trigger_Event),
	on_did_suggest:             base.Emitter(Suggest_Event),

	to_dispose:                 base.Disposable_Store,
	trigger_character_listener: base.Disposable_Store,
	supports_by_character:      [dynamic]Character_Supports,
	trigger_quick_suggest:      base.Timeout_Timer,
	editor_is_composing:        bool,

	trigger_state:              Maybe(Suggest_Trigger_Options),
	pending:                    ^Pending,
	line_context:               Maybe(Line_Context), // owned text
	current_selection:          ec.Selection,

	// Where automatic suggestions that showed last closed because nothing matched what was typed anymore: the line, and the line content
	// before that text (owned). With editor.suggest.reopenOnDelete, Backspace requests them again while the cursor stays in that text.
	closed_line:                int, // 0: they did not
	closed_prefix:              string16,

	// The providers that the current suggestions were requested from, empty for all of them, and whether they showed any items. Only a new
	// request resets them, not requesting the suggestions again (`retrigger`), so that Backspace can request closed suggestions again.
	// Typing another trigger character while suggestions show adds its providers.
	requested_providers:        [dynamic]^ec.Completion_Item_Provider,
	showed_items:               bool,

	completion_model:           ^Completion_Model,
}

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

suggest_model_create :: proc(editor: ^eb.Code_Editor) -> ^Suggest_Model {
	m := new(Suggest_Model, heap())
	m.editor = editor
	m.features = platform.services_get(editor.services, ec.Language_Features_Service)
	m.to_dispose.items.allocator = heap()
	m.trigger_character_listener.items.allocator = heap()
	m.supports_by_character.allocator = heap()
	m.requested_providers.allocator = heap()
	m.current_selection = eb.code_editor_get_selection(editor).? or_else ec.selection_create(1, 1, 1, 1)

	// wire up various listeners
	add :: proc(m: ^Suggest_Model, d: base.Disposable) {base.store_add(&m.to_dispose, d)}
	add(m, base.subscribe(&editor.on_did_change_model, m, proc(data: rawptr, _: ec.Model_Changed_Event) {
		m := cast(^Suggest_Model)data
		update_trigger_characters(m)
		suggest_model_cancel(m)
	}))
	add(m, base.subscribe(&editor.on_did_change_model_language, m, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		m := cast(^Suggest_Model)data
		update_trigger_characters(m)
		suggest_model_cancel(m)
	}))
	add(m, base.subscribe(&editor.on_did_change_configuration, m, proc(data: rawptr, _: ec.Configuration_Changed_Event) {
		update_trigger_characters(cast(^Suggest_Model)data)
	}))
	add(m, base.subscribe(&m.features.completion_provider.on_did_change, m, proc(data: rawptr, _: int) {
		m := cast(^Suggest_Model)data
		update_trigger_characters(m)
		update_active_suggest_session(m)
	}))
	add(m, base.subscribe(&editor.on_did_composition_start, m, proc(data: rawptr, _: struct{}) {
		(cast(^Suggest_Model)data).editor_is_composing = true
	}))
	add(m, base.subscribe(&editor.on_did_composition_end, m, proc(data: rawptr, _: struct{}) {
		m := cast(^Suggest_Model)data
		m.editor_is_composing = false
		// trigger or refilter when composition ends
		if m.trigger_state == nil do do_trigger_quick_suggest(m)
		else do refilter_completion_items(m)
	}))
	add(m, base.subscribe(&editor.on_did_change_cursor_selection, m, proc(data: rawptr, e: ec.Cursor_Selection_Changed_Event) {
		// only trigger suggest when the editor isn't composing a character
		m := cast(^Suggest_Model)data
		if !m.editor_is_composing do on_cursor_change(m, e)
	}))
	add(m, base.subscribe(&editor.on_did_change_model_content, m, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		// only filter completions when the editor isn't composing a character
		// e.g. a dead key + u makes ü but just the dead key cannot be used for filtering
		m := cast(^Suggest_Model)data
		if !m.editor_is_composing && m.trigger_state != nil do refilter_completion_items(m, true)
	}))

	update_trigger_characters(m)
	return m
}

suggest_model_destroy :: proc(m: ^Suggest_Model) {
	base.store_destroy(&m.trigger_character_listener)
	base.store_destroy(&m.to_dispose)
	base.emitter_destroy(&m.on_did_cancel)
	base.emitter_destroy(&m.on_did_suggest)
	base.emitter_destroy(&m.on_did_trigger)
	suggest_model_cancel(m)
	base.timeout_timer_destroy(&m.trigger_quick_suggest)
	clear_supports(m)
	delete(m.supports_by_character)
	delete(m.requested_providers)
	free(m, heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// Whether to trigger

@(private = "file")
should_auto_trigger :: proc(editor: ^eb.Code_Editor) -> bool {
	model := eb.code_editor_get_model(editor)
	if model == nil do return false
	pos := eb.code_editor_get_position(editor).?
	ec.tokenization_text_model_part_tokenize_if_cheap(model.tokenization, pos.line_number)

	word := ec.text_model_get_word_at_position(model, pos) or_return
	// after typing a single character before a word
	if word.end_column != pos.column && word.start_column + 1 != pos.column do return false
	return !is_js_number(word.word)
}

// !isNaN(Number(word))
@(private = "file")
is_js_number :: proc(word: string16) -> bool {
	text := base.utf16_to_string(base.text_trim(word), context.temp_allocator)
	if text == "" || text == "Infinity" || text == "-Infinity" || text == "+Infinity" do return true
	if len(text) > 2 && text[0] == '0' {
		radix := 0
		switch text[1] {
		case 'x', 'X': radix = 16
		case 'o', 'O': radix = 8
		case 'b', 'B': radix = 2
		}
		if radix != 0 {
			for ch in text[2:] {
				digit := 99
				switch ch {
				case '0' ..= '9': digit = int(ch - '0')
				case 'a' ..= 'f': digit = int(ch - 'a') + 10
				case 'A' ..= 'F': digit = int(ch - 'A') + 10
				}
				if digit >= radix do return false
			}
			return true
		}
	}
	for ch in text {
		switch ch {
		case '0' ..= '9', '.', 'e', 'E', '+', '-':
		case: return false
		}
	}
	_, ok := strconv.parse_f64(text)
	return ok
}

// For quick suggestions and trigger characters: not while an inline suggestion shows, unless it allows that.
@(private = "file")
can_show_suggest :: proc(editor: ^eb.Code_Editor) -> bool {
	keys := editor.context_key_service
	if base.js_value_is_falsy(platform.context_key_service_get_context_key_value(keys, "inlineSuggestionVisible")) do return true
	if suppress, ok := platform.context_key_service_get_context_key_value(keys, "inlineSuggestionSuppressSuggestions").(bool); ok do return !suppress
	return !eb.code_editor_get_options(editor).inline_suggest.suppress_suggestions
}

@(private = "file")
clear_supports :: proc(m: ^Suggest_Model) {
	for support in m.supports_by_character {
		base.text_delete_utf16(support.character, heap())
		delete(support.providers)
	}
	clear(&m.supports_by_character)
}

@(private = "file")
update_trigger_characters :: proc(m: ^Suggest_Model) {
	base.store_clear(&m.trigger_character_listener)
	clear_supports(m)

	model := eb.code_editor_get_model(m.editor)
	options := eb.code_editor_get_options(m.editor)
	if options.read_only || model == nil || !options.suggest_on_trigger_characters do return

	for support in ec.language_feature_registry_all(&m.features.completion_provider, model, context.temp_allocator) {
		next_character: for ch in support.trigger_characters {
			for &entry in m.supports_by_character do if entry.character == ch {
				if !slice.contains(entry.providers[:], support) do append(&entry.providers, support)
				continue next_character
			}
			entry := Character_Supports{base.text_clone(ch, heap()), make([dynamic]^ec.Completion_Item_Provider, heap())}
			snippets := get_snippet_suggest_support()
			if snippets != nil do append(&entry.providers, snippets)
			if support != snippets do append(&entry.providers, support)
			append(&m.supports_by_character, entry)
		}
	}

	check_trigger_character :: proc(m: ^Suggest_Model, typed: string16) {
		if !can_show_suggest(m.editor) do return
		// don't trigger by trigger characters when this is a case for quick suggest
		if should_auto_trigger(m.editor) do return
		text := typed
		if text == "" {
			// came here from the compositionEnd-event
			current := eb.code_editor_get_model(m.editor)
			if current == nil do return
			position := eb.code_editor_get_position(m.editor).?
			line := ec.text_model_get_line_content(current, position.line_number)
			text = line[:min(position.column - 1, len(line))]
		}
		trigger_on_last_character(m, text)
	}
	base.store_add(&m.trigger_character_listener, base.subscribe(&m.editor.on_did_type, m, proc(data: rawptr, text: string16) {
		check_trigger_character(cast(^Suggest_Model)data, text)
	}))
	base.store_add(&m.trigger_character_listener, base.subscribe(&m.editor.on_did_composition_end, m, proc(data: rawptr, _: struct{}) {
		check_trigger_character(cast(^Suggest_Model)data, "")
	}))
}

// Triggers the providers of the last character of the given text, as typing that character does. Returns `false` when it isn't a trigger
// character.
@(private = "file")
trigger_on_last_character :: proc(m: ^Suggest_Model, text: string16) -> bool {
	last_char: string16
	if n := len(text); n > 0 {
		if !base.is_low_surrogate(int(text[n - 1])) do last_char = text[n - 1:]
		else if n > 1 && base.is_high_surrogate(int(text[n - 2])) do last_char = text[n - 2:]
	}
	if last_char == "" do return false

	supports: []^ec.Completion_Item_Provider
	for entry in m.supports_by_character do if entry.character == last_char do supports = slice.clone(entry.providers[:], context.temp_allocator)
	if supports == nil do return false

	// keep existing items that where not computed by the supports/providers that want to trigger now
	reuse := make([dynamic]Suggest_Reuse, context.temp_allocator)
	clipboard_text: Maybe(string16)
	if m.completion_model != nil {
		for entry in completion_model_get_items_by_provider(m.completion_model) do if !slice.contains(supports, entry.provider) do append(&reuse, entry)
		if len(m.requested_providers) > 0 {
			for support in supports do if !slice.contains(m.requested_providers[:], support) do append(&m.requested_providers, support)
		}
		clipboard_text = m.completion_model.clipboard_text
	}

	suggest_model_trigger(m, {
		options                 = {auto = true, trigger_kind = .Trigger_Character, retrigger = m.completion_model != nil},
		trigger_character       = base.text_clone(last_char, context.temp_allocator),
		clipboard_text          = clipboard_text,
		provider_filter         = supports,
		provider_items_to_reuse = reuse[:],
	})
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// trigger/retrigger/cancel suggest

suggest_model_state :: proc(m: ^Suggest_Model) -> Suggest_State {
	state, active := m.trigger_state.?
	if !active do return .Idle
	return .Auto if state.auto else .Manual
}

@(private = "file")
set_line_context :: proc(m: ^Suggest_Model, ctx: Maybe(Line_Context)) {
	if old, ok := m.line_context.?; ok do base.text_delete_utf16(old.leading_line_content, heap())
	m.line_context = nil
	if value, ok := ctx.?; ok {
		value.leading_line_content = base.text_clone(value.leading_line_content, heap())
		m.line_context = value
	}
}

@(private = "file")
set_closed_without_match :: proc(m: ^Suggest_Model, line_number: int, prefix: string16) {
	old := m.closed_prefix
	m.closed_line = line_number
	m.closed_prefix = base.text_clone(prefix, heap())
	base.text_delete_utf16(old, heap())
}

@(private = "file")
end_pending :: proc(m: ^Suggest_Model, cancel: bool) {
	p := m.pending
	if p == nil do return
	m.pending = nil
	pending_destroy(p, cancel)
}

@(private = "file")
pending_destroy :: proc(p: ^Pending, cancel: bool) {
	base.dispose(&p.waiting)
	base.cancellation_token_source_destroy(p.token, cancel)
	base.promise_release(p.completions)
	base.promise_release(p.word_distance)
	if text, ok := p.clipboard_text.?; ok do base.text_delete_utf16(text, heap())
	free(p, heap())
}

suggest_model_cancel :: proc(m: ^Suggest_Model, retrigger := false) {
	base.timeout_timer_cancel(&m.trigger_quick_suggest)
	set_closed_without_match(m, 0, "")

	if m.trigger_state != nil {
		end_pending(m, true)
		m.trigger_state = nil
		completion_model_release(m.completion_model)
		m.completion_model = nil
		set_line_context(m, nil)
		base.fire(&m.on_did_cancel, Suggest_Cancel_Event{retrigger})
	}
}

@(private = "file")
update_active_suggest_session :: proc(m: ^Suggest_Model) {
	state, active := m.trigger_state.?
	if !active do return
	model := eb.code_editor_get_model(m.editor)
	if model == nil || !ec.language_feature_registry_has(&m.features.completion_provider, model) do suggest_model_cancel(m)
	else do suggest_model_trigger(m, {options = {auto = state.auto, retrigger = true}})
}

@(private = "file")
on_cursor_change :: proc(m: ^Suggest_Model, e: ec.Cursor_Selection_Changed_Event) {
	if eb.code_editor_get_model(m.editor) == nil do return

	prev_selection := m.current_selection
	m.current_selection = eb.code_editor_get_selection(m.editor).?

	if !ec.range_is_empty(e.selection.range) || (e.reason != .Not_Set && e.reason != .Explicit) || (e.source != "keyboard" && e.source != "deleteLeft") {
		// Early exit if nothing needs to be done!
		// Leave some form of early exit check here if you wish to continue being a cursor position change listener ;)
		suggest_model_cancel(m)
		return
	}

	if m.trigger_state == nil && e.reason == .Not_Set {
		if ec.range_contains_range(prev_selection.range, m.current_selection.range) ||
		   ec.position_is_before_or_equal(ec.range_get_end_position(prev_selection.range), ec.selection_get_position(m.current_selection)) {
			// cursor did move RIGHT due to typing -> trigger quick suggest
			do_trigger_quick_suggest(m)
		} else if e.source == "deleteLeft" {
			// cursor did move LEFT due to Backspace -> bring back suggestions that closed because nothing matched
			reopen_after_delete(m)
		}
	} else if m.trigger_state != nil && e.reason == .Explicit {
		// suggest is active and something like cursor keys are used to move the cursor. this means we can refilter at the new position
		refilter_completion_items(m)
	} else if e.reason == .Explicit {
		// suggest is inactive and the cursor moved away from where it closed
		set_closed_without_match(m, 0, "")
	}
}

// Brings back automatic suggestions that closed because nothing matched what was typed anymore, when Backspace keeps the cursor in that
// text. It requests them again from the providers that they were requested from.
@(private = "file")
reopen_after_delete :: proc(m: ^Suggest_Model) {
	closed_line := m.closed_line
	closed_prefix := base.text_clone(m.closed_prefix, context.temp_allocator)
	set_closed_without_match(m, 0, "")
	model := eb.code_editor_get_model(m.editor)
	if closed_line == 0 || model == nil || !eb.code_editor_get_options(m.editor).suggest.reopen_on_delete do return

	ctx := line_context_create(model, eb.code_editor_get_position(m.editor).?, {auto = true})
	if ctx.line_number != closed_line || !base.text_starts_with(ctx.leading_line_content, closed_prefix) do return
	text := ctx.leading_line_content[len(closed_prefix):]
	if len(text) == 0 do return // deleted all of that text
	for unit in base.text_units(text) do if base.text_is_white_space(u32(unit)) do return // typed past it

	if ctx.word_start == ctx.word_end {
		reopen_on_trigger_character(m, ctx)
	} else if can_show_suggest(m.editor) {
		suggest_model_trigger(m, {options = {auto = true, retrigger = true}, provider_filter = m.requested_providers[:]})
	}
}

// With editor.suggest.reopenOnDelete, triggers the providers of the trigger character before the cursor, as typing it does. Returns
// `false` when it doesn't.
@(private = "file")
reopen_on_trigger_character :: proc(m: ^Suggest_Model, ctx: Line_Context) -> bool {
	return eb.code_editor_get_options(m.editor).suggest.reopen_on_delete && can_show_suggest(m.editor) && trigger_on_last_character(m, ctx.leading_line_content)
}

@(private = "file")
do_trigger_quick_suggest :: proc(m: ^Suggest_Model) {
	options := eb.code_editor_get_options(m.editor)
	if quick_suggestions_options_is_all_off(options.quick_suggestions) do return // not enabled

	if options.suggest.snippets_prevent_quick_suggestions {
		// no quick suggestion when in snippet mode
		if snippets := snippet_controller2_get(m.editor); snippets != nil && snippet_controller2_is_in_snippet(snippets) do return
	}

	suggest_model_cancel(m)
	base.timeout_timer_cancel_and_set(&m.trigger_quick_suggest, m, trigger_quick_suggest, f64(options.quick_suggestions_delay))
}

@(private = "file")
trigger_quick_suggest :: proc(data: rawptr) {
	m := cast(^Suggest_Model)data
	if m.trigger_state != nil || !should_auto_trigger(m.editor) do return
	model := eb.code_editor_get_model(m.editor)
	if model == nil || !eb.code_editor_has_widget_focus(m.editor) do return
	pos := eb.code_editor_get_position(m.editor).?

	// validate enabled now
	config := eb.code_editor_get_options(m.editor).quick_suggestions
	if quick_suggestions_options_is_all_off(config) do return

	if !quick_suggestions_options_is_all_on(config) {
		// Check the type of the token that triggered this
		ec.tokenization_text_model_part_tokenize_if_cheap(model.tokenization, pos.line_number)
		line_tokens := ec.tokenization_text_model_part_get_line_tokens(model.tokenization, pos.line_number)
		index := ec.line_tokens_find_token_index_at_offset(line_tokens, max(pos.column - 1 - 1, 0))
		switch quick_suggestions_options_value_for(config, ec.line_tokens_get_standard_token_type(line_tokens, index)) {
		case .Off, .Inline: return
		case .Off_When_Inline_Completions:
		// Inline (AI) completions plug in here: when a provider of them exists for the model and editor.inlineSuggest.enabled is set,
		// upstream first waits up to 750ms for one, and only triggers when none shows. Without providers it triggers at once.
		case .On:
		}
	}

	// do not trigger quick suggestions if inline suggestions are shown
	if !can_show_suggest(m.editor) do return
	if !ec.language_feature_registry_has(&m.features.completion_provider, model) do return

	suggest_model_trigger(m, {options = {auto = true}})
}

// Borrows the text of the line.
@(private = "file")
line_context_create :: proc(model: ^ec.Text_Model, position: ec.Position, options: Suggest_Trigger_Options) -> Line_Context {
	line := ec.text_model_get_line_content(model, position.line_number)
	word := ec.text_model_get_word_until_position(model, position)
	return {
		line_number          = position.line_number,
		column               = position.column,
		leading_line_content = base.text_clone(line[:min(position.column - 1, len(line))], context.temp_allocator),
		word_start           = word.start_column,
		word_end             = word.end_column,
		trigger_options      = options,
	}
}

@(private = "file")
refilter_completion_items :: proc(m: ^Suggest_Model, content_changed := false) {
	options, active := m.trigger_state.?
	model := eb.code_editor_get_model(m.editor)
	if !active || model == nil do return
	options.refilter = true
	on_new_context(m, line_context_create(model, eb.code_editor_get_position(m.editor).?, options), content_changed)
}

suggest_model_trigger :: proc(m: ^Suggest_Model, request: Suggest_Request) {
	model := eb.code_editor_get_model(m.editor)
	if model == nil do return

	// what the request borrows may belong to the model that is replaced
	previous := completion_model_retain(m.completion_model)
	defer completion_model_release(previous)
	provider_filter := slice.clone(request.provider_filter, context.temp_allocator)

	position := eb.code_editor_get_position(m.editor).?
	ctx := line_context_create(model, position, request.options)

	// Cancel previous requests, change state & update UI
	suggest_model_cancel(m, request.retrigger)
	if !request.retrigger {
		clear(&m.requested_providers)
		append(&m.requested_providers, ..provider_filter)
		m.showed_items = false
	}
	m.trigger_state = request.options
	base.fire(&m.on_did_trigger, Suggest_Trigger_Event{auto = request.auto, shy = request.shy, position = position})

	// Capture context when request was sent
	set_line_context(m, ctx)

	// Build context for request
	suggest_ctx := ec.Completion_Context{trigger_kind = request.trigger_kind}
	if len(request.trigger_character) > 0 do suggest_ctx = {trigger_kind = .Trigger_Character, trigger_character = request.trigger_character}

	// kind filter and snippet sort rules
	options := eb.code_editor_get_options(m.editor)
	completion_options := Completion_Options {
		snippet_sort_order      = .Inline,
		kind_filter             = request.kind_filter.? or_else suggest_filter_from_options(m.editor),
		provider_filter         = provider_filter,
		provider_items_to_reuse = request.provider_items_to_reuse,
		hide_deprecated         = !options.suggest.show_deprecated,
	}
	#partial switch options.snippet_suggestions {
	case .Top: completion_options.snippet_sort_order = .Top
	case .Bottom: completion_options.snippet_sort_order = .Bottom
	}

	p := new(Pending, heap())
	p.model = m
	p.options = request.options
	if text, ok := request.clipboard_text.?; ok && len(text) > 0 do p.clipboard_text = base.text_clone(text, heap())
	p.token = base.cancellation_token_source_create()
	p.word_distance = word_distance_create(m.editor)
	p.completions = provide_suggestion_items(
		&m.features.completion_provider,
		model,
		position,
		completion_options,
		suggest_ctx,
		base.cancellation_token_source_token(p.token),
	)
	end_pending(m, true)
	m.pending = p
	p.waiting = base.promise_then(p.completions, p, proc(data: rawptr, _: ^Suggest_Items, err: base.Error) {
		p := cast(^Pending)data
		p.waiting = {}
		if err != nil {
			fail(p, err)
			return
		}
		p.waiting = base.promise_then(p.word_distance, p, proc(data: rawptr, distance: ^Word_Distance, err: base.Error) {
			p := cast(^Pending)data
			p.waiting = {}
			if err != nil {
				fail(p, err)
				return
			}
			on_completions(p.model, p, p.completions.value, distance)
		})
	})
}

@(private = "file")
fail :: proc(p: ^Pending, err: base.Error) {
	base.on_unexpected_error(err)
	end_pending(p.model, false)
}

@(private = "file")
on_completions :: proc(m: ^Suggest_Model, p: ^Pending, completions: ^Suggest_Items, distance: ^Word_Distance) {
	// the update below may start a new request
	m.pending = nil
	defer pending_destroy(p, false)
	model := eb.code_editor_get_model(m.editor)
	context_, has_context := m.line_context.?
	if model == nil || m.trigger_state == nil || !has_context do return

	options := eb.code_editor_get_options(m.editor)
	clipboard_text := p.clipboard_text
	if clipboard_text == nil && completions.needs_clipboard {
		clipboard_text = platform.clipboard_service_read_text(m.editor.services.clipboard, allocator = context.temp_allocator)
	}

	ctx := line_context_create(model, eb.code_editor_get_position(m.editor).?, p.options)
	fuzzy := base.FUZZY_SCORE_OPTIONS_DEFAULT
	fuzzy.first_match_can_be_weak = !options.suggest.match_on_word_start_only
	completion_model_release(m.completion_model)
	m.completion_model = completion_model_create(
		completions.items,
		context_.column,
		{ctx.leading_line_content, ctx.column - context_.column},
		distance,
		&options.suggest,
		options.snippet_suggestions,
		fuzzy,
		clipboard_text,
	)
	on_new_context(m, ctx)
}

// The kinds that the settings hide.
suggest_filter_from_options :: proc(editor: ^eb.Code_Editor) -> (result: Suggest_Kinds) {
	options := eb.code_editor_get_options(editor)

	// snippet setting
	if options.snippet_suggestions == .None do result += {.Snippet}

	// type setting
	s := &options.suggest
	if !s.show_methods do result += {.Method}
	if !s.show_functions do result += {.Function}
	if !s.show_constructors do result += {.Constructor}
	if !s.show_fields do result += {.Field}
	if !s.show_variables do result += {.Variable}
	if !s.show_classes do result += {.Class}
	if !s.show_structs do result += {.Struct}
	if !s.show_interfaces do result += {.Interface}
	if !s.show_modules do result += {.Module}
	if !s.show_properties do result += {.Property}
	if !s.show_events do result += {.Event}
	if !s.show_operators do result += {.Operator}
	if !s.show_units do result += {.Unit}
	if !s.show_values do result += {.Value}
	if !s.show_constants do result += {.Constant}
	if !s.show_enums do result += {.Enum}
	if !s.show_enum_members do result += {.Enum_Member}
	if !s.show_keywords do result += {.Keyword}
	if !s.show_words do result += {.Text}
	if !s.show_colors do result += {.Color}
	if !s.show_files do result += {.File}
	if !s.show_references do result += {.Reference}
	if !s.show_colors do result += {.Customcolor}
	if !s.show_folders do result += {.Folder}
	if !s.show_type_parameters do result += {.Type_Parameter}
	if !s.show_snippets do result += {.Snippet}
	if !s.show_users do result += {.User}
	if !s.show_issues do result += {.Issue}
	return
}

@(private = "file")
on_new_context :: proc(m: ^Suggest_Model, ctx: Line_Context, content_changed := false) {
	// `old` stays readable while the state changes
	old, has_context := m.line_context.?
	if !has_context do return // happens when 24x7 IntelliSense is enabled and still in its delay
	old.leading_line_content = base.text_clone(old.leading_line_content, context.temp_allocator)

	if ctx.line_number != old.line_number {
		// e.g. happens when pressing Enter while IntelliSense is computed
		suggest_model_cancel(m)
		return
	}
	if base.get_leading_whitespace(ctx.leading_line_content) != base.get_leading_whitespace(old.leading_line_content) {
		// cancel IntelliSense when line start changes
		// happens when the current word gets outdented
		suggest_model_cancel(m)
		return
	}

	has_word := ctx.word_start != ctx.word_end
	if ctx.column < old.column {
		// typed -> moved cursor LEFT -> retrigger if still on a word, or if deleted back to a trigger character, as typing it does
		if has_word do suggest_model_trigger(m, {options = {auto = old.trigger_options.auto, retrigger = true}})
		else if !content_changed || !reopen_on_trigger_character(m, ctx) do suggest_model_cancel(m)
		return
	}

	cm := completion_model_retain(m.completion_model)
	if cm == nil do return // happens when IntelliSense is not yet computed
	defer completion_model_release(cm)

	if has_word && ctx.word_start > old.word_start {
		// started a new word while IntelliSense shows -> retrigger but reuse all items that we currently have
		// should_auto_trigger forces tokenization, which can cause pending cursor change events to be emitted, which can cause suggestions
		// to be cancelled, which causes the context to be gone
		if should_auto_trigger(m.editor) && m.line_context != nil {
			suggest_model_trigger(m, {
				options                 = {auto = old.trigger_options.auto, retrigger = true},
				clipboard_text          = cm.clipboard_text,
				provider_items_to_reuse = completion_model_get_items_by_provider(cm),
			})
		}
		return
	}

	if ctx.column > old.column && completion_model_has_incomplete_provider(cm) && has_word {
		// typed -> moved cursor RIGHT & incomple model & still on a word -> retrigger
		reuse := make([dynamic]Suggest_Reuse, context.temp_allocator)
		filter := make([dynamic]^ec.Completion_Item_Provider, context.temp_allocator)
		for entry in completion_model_get_items_by_provider(cm) {
			if len(entry.items) > 0 && entry.items[0].container.incomplete do append(&filter, entry.provider)
			else do append(&reuse, entry)
		}
		suggest_model_trigger(m, {
			options                 = {auto = old.trigger_options.auto, trigger_kind = .Trigger_For_Incomplete_Completions, retrigger = true},
			clipboard_text          = cm.clipboard_text,
			provider_filter         = filter[:],
			provider_items_to_reuse = reuse[:],
		})
		return
	}

	// typed -> moved cursor RIGHT -> update UI
	old_line_context := cm.line_context
	old_line_context.leading_line_content = base.text_clone(old_line_context.leading_line_content, context.temp_allocator)
	is_frozen := false
	completion_model_set_line_context(cm, {ctx.leading_line_content, ctx.column - old.column})

	if len(completion_model_items(cm)) == 0 {
		auto_trigger := should_auto_trigger(m.editor)
		if m.line_context == nil {
			// see above
			suggest_model_cancel(m)
			return
		}

		if auto_trigger && old.word_end < ctx.word_start {
			// retrigger when heading into a new word
			suggest_model_trigger(m, {options = {auto = old.trigger_options.auto, retrigger = true}})
			return
		}

		if !old.trigger_options.auto {
			// freeze when IntelliSense was manually requested
			completion_model_set_line_context(cm, old_line_context)
			is_frozen = len(completion_model_items(cm)) > 0
			if is_frozen && !has_word {
				// there were results before but now there aren't and also we are not on a word anymore -> cancel
				suggest_model_cancel(m)
				return
			}
		} else {
			// nothing left
			suggest_model_cancel(m)
			if m.showed_items && eb.code_editor_get_options(m.editor).suggest.reopen_on_delete {
				// remember the text that nothing matched anymore, and whitespace typed after it, for Backspace
				prefix := base.text_trim_end(ctx.leading_line_content)
				for len(prefix) > 0 && !base.text_is_white_space(u32(prefix[len(prefix) - 1])) do prefix = prefix[:len(prefix) - 1]
				set_closed_without_match(m, ctx.line_number, prefix)
			}
			return
		}
	}

	if len(completion_model_items(cm)) > 0 do m.showed_items = true
	base.fire(&m.on_did_suggest, Suggest_Event{completion_model = cm, trigger_options = ctx.trigger_options, is_frozen = is_frozen})
}
