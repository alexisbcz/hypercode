// Ported from vscode/src/vs/editor/contrib/gotoSymbol/browser/link/goToDefinitionAtPosition.ts (MIT)
//
// Cmd+hover underlines the word with a definition and previews it, Cmd+click goes there.
package editor_contrib

import "core:fmt"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

GO_TO_DEFINITION_AT_POSITION_ID :: "editor.contrib.gotodefinitionatposition"

@(private = "file")
MAX_SOURCE_PREVIEW_LINES :: 8

@(private = "file")
GO_TO_DEFINITION_CSS :: `
.monaco-editor .goto-definition-link {
	text-decoration: underline;
	cursor: pointer;
	color: var(--vscode-editorLink-activeForeground) !important;
}
`

@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("goToDefinitionAtPosition", GO_TO_DEFINITION_CSS)}

Go_To_Definition_At_Position :: struct {
	editor:                   ^eb.Code_Editor,
	services:                 ^platform.Services,
	refs:                     int, // the editor and pending work
	is_disposed:              bool,
	gesture:                  ^Click_Link_Gesture,
	listeners:                base.Disposable_Store,
	for_keyboard:             base.Disposable_Store,
	link_decorations:         eb.Editor_Decorations_Collection,
	current_word:             Maybe(ec.Word_At_Position), // owns the word
	previous_promise:         ^base.Promise([]ec.Location_Link),
	request:                  int,
}

go_to_definition_at_position_get :: proc(editor: ^eb.Code_Editor) -> ^Go_To_Definition_At_Position {
	return cast(^Go_To_Definition_At_Position)eb.code_editor_get_contribution(editor, GO_TO_DEFINITION_AT_POSITION_ID)
}

@(private = "file")
create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	g := new(Go_To_Definition_At_Position, lf_heap())
	g.editor, g.services, g.refs = editor, editor.services, 1
	g.link_decorations.editor = editor
	g.listeners.items.allocator, g.for_keyboard.items.allocator = lf_heap(), lf_heap()
	g.gesture = click_link_gesture_create(editor)
	base.store_add(&g.listeners, base.subscribe(&g.gesture.on_mouse_move_or_relevant_key_down, g, proc(data: rawptr, e: Click_Link_Move_Event) {
		start_find_definition_from_mouse(cast(^Go_To_Definition_At_Position)data, e.mouse, e.keyboard)
	}))
	base.store_add(&g.listeners, base.subscribe(&g.gesture.on_execute, g, proc(data: rawptr, e: ^Click_Link_Mouse_Event) {
		g := cast(^Go_To_Definition_At_Position)data
		position, ok := e.target.position.?
		if !ok || !is_enabled(g, e, nil) do return
		g.refs += 1
		p := go_to_definition(g, position, e.has_side_by_side_modifier)
		done :: proc(data: rawptr) {
			g := cast(^Go_To_Definition_At_Position)data
			if !g.is_disposed do eb.editor_decorations_collection_clear(&g.link_decorations)
			release(g)
		}
		base.promise_finally(p, g, done, done)
		base.promise_release(p)
	}))
	base.store_add(&g.listeners, base.subscribe(&g.gesture.on_cancel, g, proc(data: rawptr, _: struct{}) {forget(cast(^Go_To_Definition_At_Position)data)}))
	return {data = g, dispose = proc(data: rawptr) {
		g := cast(^Go_To_Definition_At_Position)data
		g.is_disposed = true
		base.store_destroy(&g.listeners)
		base.store_destroy(&g.for_keyboard)
		click_link_gesture_destroy(g.gesture)
		cancel_previous(g)
		set_current_word(g, nil)
		eb.code_editor_decorations_collection_destroy(&g.link_decorations)
		release(g)
	}}
}

@(private = "file")
release :: proc(data: rawptr) {
	g := cast(^Go_To_Definition_At_Position)data
	g.refs -= 1
	if g.refs == 0 do free(g, lf_heap())
}

@(private = "file")
set_current_word :: proc(g: ^Go_To_Definition_At_Position, word: Maybe(ec.Word_At_Position)) {
	next := word
	if w, ok := next.?; ok do next = ec.Word_At_Position{lf_clone16(w.word), w.start_column, w.end_column}
	if old, ok := g.current_word.?; ok do lf_delete16(old.word)
	g.current_word = next
}

@(private = "file")
forget :: proc(g: ^Go_To_Definition_At_Position) {
	eb.editor_decorations_collection_clear(&g.link_decorations)
	set_current_word(g, nil)
}

@(private = "file")
cancel_previous :: proc(g: ^Go_To_Definition_At_Position) {
	if g.previous_promise == nil do return
	p := g.previous_promise
	g.previous_promise = nil
	base.promise_cancel(p)
	base.promise_release(p)
}

// The same as moving the mouse with Ctrl or Cmd, for the hover at the cursor: https://github.com/microsoft/vscode/issues/46257
// The promise, which the caller owns, resolves when the link is shown.
go_to_definition_at_position_start_find_definition_from_cursor :: proc(g: ^Go_To_Definition_At_Position, position: ec.Position) -> ^base.Promise(struct{}) {
	// First find the definition and add decorations
	// to the editor to be shown with the content hover widget
	found := start_find_definition(g, position)
	// Add listeners for editor cursor move and key down events
	// Dismiss the "extended" editor decorations when the user hides
	// the hover widget. There is no event for the widget itself so these
	// serve as a best effort. After removing the link decorations, the hover
	// widget is clean and will only show declarations per next request.
	g.refs += 1
	base.promise_then(found, g, proc(data: rawptr, _: struct{}, _: base.Error) {
		g := cast(^Go_To_Definition_At_Position)data
		defer release(g)
		if g.is_disposed do return
		base.store_add(&g.for_keyboard, base.subscribe(&g.editor.on_did_change_cursor_position, g, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
			g := cast(^Go_To_Definition_At_Position)data
			forget(g)
			base.store_clear(&g.for_keyboard)
		}))
		base.store_add(&g.for_keyboard, base.subscribe(&g.editor.on_key_down, g, proc(data: rawptr, _: ^ui.Standard_Keyboard_Event) {
			g := cast(^Go_To_Definition_At_Position)data
			forget(g)
			base.store_clear(&g.for_keyboard)
		}))
	}, release)
	return found
}

@(private = "file")
start_find_definition_from_mouse :: proc(g: ^Go_To_Definition_At_Position, e: ^Click_Link_Mouse_Event, with_key: ^Click_Link_Keyboard_Event) {
	// check if we are active and on a content widget
	if e.target.type == .Content_Widget && eb.editor_decorations_collection_length(&g.link_decorations) > 0 do return
	position, ok := e.target.position.?
	if !ok || !is_enabled(g, e, with_key) {
		forget(g)
		return
	}
	lf_ignore(start_find_definition(g, position))
}

@(private = "file")
Find_Request :: struct {
	g:          ^Go_To_Definition_At_Position, // a reference
	id:         int,
	position:   ec.Position,
	word:       struct {start_column, end_column: int},
	state:      Editor_State,
	link_range: ec.Range,
	range:      ec.Range, // of the definition
	document:   ^base.Promise(^ec.Resolved_Text_Editor_Model),
	out:        ^base.Promise(struct{}),
}

@(private = "file")
find_finish :: proc(data: rawptr) {
	r := cast(^Find_Request)data
	if r.document != nil do base.promise_release(r.document)
	base.promise_resolve(r.out, struct{}{})
	base.promise_release(r.out)
	release(r.g)
	free(r, lf_heap())
}

@(private = "file")
start_find_definition :: proc(g: ^Go_To_Definition_At_Position, position: ec.Position) -> ^base.Promise(struct{}) {
	// Dispose listeners for updating decorations when using keyboard to show definition hover
	base.store_clear(&g.for_keyboard)

	// Find word at mouse position
	model := eb.code_editor_get_model(g.editor)
	word: ec.Word_At_Position
	has_word := false
	if model != nil do word, has_word = ec.text_model_get_word_at_position(model, position)
	if !has_word {
		forget(g)
		return lf_done()
	}
	// Return early if word at position is still the same
	if old, ok := g.current_word.?; ok && old.start_column == word.start_column && old.end_column == word.end_column && old.word == word.word do return lf_done()
	set_current_word(g, word)

	// Find definition and decorate word if found
	cancel_previous(g)
	Query :: struct {
		g:        ^Go_To_Definition_At_Position,
		position: ec.Position,
	}
	query := Query{g, position}
	// The callback runs at once.
	g.previous_promise = base.create_cancelable_promise([]ec.Location_Link, &query, proc(data: rawptr, token: base.Cancellation_Token) -> ^base.Promise([]ec.Location_Link) {
		q := cast(^Query)data
		return get_definitions_at_position(lf_features(q.g.services), eb.code_editor_get_model(q.g.editor), q.position, false, token)
	})
	g.request += 1
	g.refs += 1
	r := new(Find_Request, lf_heap())
	r.g, r.id, r.position, r.word = g, g.request, position, {word.start_column, word.end_column}
	r.state = editor_state_create(g.editor, {.Position, .Value, .Selection, .Scroll})
	r.out = base.promise_create(struct{})
	out := base.promise_retain(r.out)
	base.promise_then(g.previous_promise, r, on_definitions, find_finish)
	return out
}

@(private = "file")
on_definitions :: proc(data: rawptr, results: []ec.Location_Link, err: base.Error) {
	r := cast(^Find_Request)data
	waits := false
	defer if !waits do find_finish(r)
	g := r.g
	if err != nil {
		base.on_unexpected_error(err)
		return
	}
	if g.is_disposed do return
	if len(results) == 0 || !editor_state_validate(r.state, g.editor) {
		eb.editor_decorations_collection_clear(&g.link_decorations)
		return
	}
	line := r.position.line_number
	r.link_range = results[0].origin_selection_range.? or_else ec.range_create(line, r.word.start_column, line, r.word.end_column)

	if len(results) > 1 {
		// Multiple results
		combined := r.link_range
		for l in results do if range, ok := l.origin_selection_range.?; ok do combined = ec.range_plus_range(combined, range)
		message: base.Markdown_String
		base.markdown_string_init(&message, allocator = context.temp_allocator)
		base.markdown_string_append_text(&message, fmt.tprintf("Click to show %d definitions.", len(results)))
		add_decoration(g, combined, &message)
		return
	}

	// Single result
	service := platform.services_get(g.services, ec.Text_Model_Service)
	if service == nil do return
	r.range = results[0].range
	r.document = service.create_model_reference(service.data, results[0].uri)
	waits = true
	base.promise_then(r.document, r, proc(data: rawptr, document: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
		r := cast(^Find_Request)data
		defer find_finish(r)
		if err != nil do base.on_unexpected_error(err)
		if err != nil || document == nil || document.text_editor_model == nil || r.g.is_disposed do return
		// The mouse is somewhere else by now.
		if r.id != r.g.request || r.g.current_word == nil do return
		model := document.text_editor_model
		line := r.range.start_line_number
		if line < 1 || line > ec.text_model_get_line_count(model) do return // invalid range
		preview := get_preview_value(model, line, r.range)
		if len(preview) == 0 {
			add_decoration(r.g, r.link_range, nil)
			return
		}
		language := ec.language_service_guess_language_id_by_filepath_or_first_line(platform.services_get(r.g.services, ec.Language_Service), model.uri)
		message: base.Markdown_String
		base.markdown_string_init(&message, allocator = context.temp_allocator)
		base.markdown_string_append_codeblock(&message, language, preview)
		add_decoration(r.g, r.link_range, &message)
	}, find_finish)
}

@(private = "file")
get_preview_value :: proc(model: ^ec.Text_Model, line: int, definition: ec.Range) -> string {
	range := definition
	if range.end_line_number - range.start_line_number >= MAX_SOURCE_PREVIEW_LINES do range = get_preview_range_based_on_indentation(model, line)
	range = ec.text_model_validate_range(model, range)

	// Without the common indentation
	min_indent := ec.text_model_get_line_first_non_whitespace_column(model, line)
	for l := line + 1; l < range.end_line_number; l += 1 do min_indent = min(min_indent, ec.text_model_get_line_first_non_whitespace_column(model, l))
	text := lf_utf8(ec.text_model_get_value_in_range(model, range, allocator = context.temp_allocator))
	b := strings.builder_make(context.temp_allocator)
	first := true
	for part in strings.split_iterator(&text, "\n") {
		if !first do strings.write_byte(&b, '\n')
		first = false
		// Only lines that start with all of it lose it. It counts characters, and white space may be more than a byte.
		skip, count := 0, 0
		for c, i in part {
			if count == min_indent - 1 || !strings.is_space(c) do break
			count += 1
			skip = i + 1
			for skip < len(part) && part[skip] & 0xC0 == 0x80 do skip += 1
		}
		strings.write_string(&b, part[skip:] if count == min_indent - 1 else part)
	}
	return strings.trim_space(strings.to_string(b))
}

@(private = "file")
get_preview_range_based_on_indentation :: proc(model: ^ec.Text_Model, line: int) -> ec.Range {
	start_indent := ec.text_model_get_line_first_non_whitespace_column(model, line)
	max_line := min(ec.text_model_get_line_count(model), line + MAX_SOURCE_PREVIEW_LINES)
	end := line + 1
	for ; end < max_line; end += 1 do if ec.text_model_get_line_first_non_whitespace_column(model, end) == start_indent do break
	return ec.range_create(line, 1, end + 1, 1)
}

@(private = "file")
add_decoration :: proc(g: ^Go_To_Definition_At_Position, range: ec.Range, message: ^base.Markdown_String) {
	options := ec.Model_Decoration_Options{description = "goto-definition-link", inline_class_name = "goto-definition-link"}
	messages: [1]base.Markdown_String
	if message != nil {
		messages[0] = message^
		options.hover_message = messages[:]
	}
	eb.editor_decorations_collection_set(&g.link_decorations, {{range = range, options = &options}})
}

@(private = "file")
is_enabled :: proc(g: ^Go_To_Definition_At_Position, e: ^Click_Link_Mouse_Event, with_key: ^Click_Link_Keyboard_Event) -> bool {
	model := eb.code_editor_get_model(g.editor)
	return(
		model != nil &&
		e.is_left_click &&
		e.is_none_or_single_mouse_down &&
		e.target.type == .Content_Text &&
		!e.has_injected_text &&
		(e.has_trigger_modifier || with_key != nil && with_key.key_code_is_trigger_key) &&
		ec.language_feature_registry_has(&lf_features(g.services).definition_provider, model) \
	)
}

@(private = "file")
go_to_definition :: proc(g: ^Go_To_Definition_At_Position, position: ec.Position, open_to_side: bool) -> ^base.Promise(struct{}) {
	eb.code_editor_set_position(g.editor, position)
	in_peek := platform.context_key_service_get_context_key_value(g.editor.context_key_service, PEEK_CONTEXT_IN_PEEK_EDITOR.key)
	is_in_peek, _ := in_peek.(bool)
	can_peek := !open_to_side && eb.code_editor_get_options(g.editor).definition_link_opens_in_peek && !is_in_peek
	return symbol_navigation_action_run(g.services, g.editor, {
		kind   = .Definition,
		config = {open_to_side = open_to_side, open_in_peek = can_peek, mute_message = true},
	})
}

@(private)
register_go_to_definition_at_position :: proc() {
	eb.register_editor_contribution(GO_TO_DEFINITION_AT_POSITION_ID, create, .Before_First_Interaction)
}
