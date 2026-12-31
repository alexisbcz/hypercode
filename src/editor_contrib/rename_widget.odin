// Ported from vscode/src/vs/editor/contrib/rename/browser/renameWidget.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:math"
import "core:strings"
import "core:time"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

CONTEXT_RENAME_INPUT_VISIBLE := platform.Raw_Context_Key {
	key           = "renameInputVisible",
	default_value = false,
	description   = "Whether the rename input widget is visible",
}
// Upstream declares it and never sets it.
CONTEXT_RENAME_INPUT_FOCUSED := platform.Raw_Context_Key {
	key           = "renameInputFocused",
	default_value = false,
	description   = "Whether the rename input widget is focused",
}

@(private = "file")
RENAME_WIDGET_CSS :: `
.monaco-editor .rename-box {
	z-index: 100;
	color: inherit;
	border-radius: 4px;
	box-shadow: var(--vscode-shadow-lg);
}

.monaco-editor .rename-box.preview {
	padding: 4px 4px 0 4px;
}

.monaco-editor .rename-box .rename-input-with-button {
	padding: 3px;
	border-radius: 4px;
	width: calc(100% - 8px); /* 4px padding on each side */
}

.monaco-editor .rename-box .rename-input {
	width: calc(100% - 8px); /* 4px padding on each side */
	padding: 0;
}

.monaco-editor .rename-box .rename-input:focus {
	outline: none;
}

.monaco-editor .rename-box .rename-suggestions-button {
	display: flex;
	align-items: center;
	padding: 3px;
	background-color: transparent;
	border: none;
	border-radius: 5px;
	cursor: pointer;
}

.monaco-editor .rename-box .rename-suggestions-button:hover {
	background-color: var(--vscode-toolbar-hoverBackground)
}

.monaco-editor .rename-box .rename-candidate-list-container .monaco-list-row {
	border-radius: 2px;
}

.monaco-editor .rename-box .rename-label {
	display: none;
	opacity: .8;
}

.monaco-editor .rename-box.preview .rename-label {
	display: inherit;
}
`

@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("renameWidget", RENAME_WIDGET_CSS)}

New_Name_Source :: enum u8 {
	Input_Field, // user entered the new name
	Rename_Suggestion, // user picked from rename suggestions
	// user _likely_ edited a rename suggestion ("likely" because when input started being edited, a rename suggestion had focus)
	User_Edited_Rename_Suggestion,
}

// Various statistics regarding rename input field
Rename_Widget_Stats :: struct {
	rename_suggestion_count:                     int,
	source:                                      New_Name_Source,
	time_before_first_input_field_edit:          Maybe(f64), // milliseconds
	rename_suggestions_invocations:              int,
	had_automatic_rename_suggestions_invocation: bool,
}

Rename_Widget_Result :: struct {
	accepted:      bool, // false: the user did not pick a new name; focus_editor says whether to focus the editor
	focus_editor:  bool,
	new_name:      string16,
	wants_preview: bool,
	stats:         Rename_Widget_Stats,
}

// Asks the providers of names. The promises, which the callee gets, are in the temp allocator.
Rename_Candidates_Source :: struct {
	data: rawptr,
	call: proc(data: rawptr, trigger_kind: ec.New_Symbol_Name_Trigger_Kind, token: base.Cancellation_Token) -> []^base.Promise([]ec.New_Symbol_Name),
}

@(private = "file")
Button_State :: enum u8 {
	None,
	Sparkle,
	Stop,
}

Rename_Widget :: struct {
	editor:                     ^eb.Code_Editor,
	services:                   ^platform.Services,
	accept_keybindings:         [2]string, // commands: accept, preview
	content_widget:             eb.Content_Widget,
	refs:                       int, // the owner and pending work
	is_disposed:                bool,
	// UI state
	dom_node:                   ^dom.Element,
	label:                      ^dom.Element,
	input_box:                  ^dom.Element,
	input:                      ^dom.Element,
	button:                     ^dom.Element,
	button_state:               Button_State,
	candidates:                 ^Candidate_List,
	available_above:            f64,
	available_below:            f64,
	// Model state
	position:                   ec.Position,
	current_name:               string16, // owned
	// Is true if input field got changes when a rename candidate was focused; otherwise, false
	is_editing_candidate:       bool,
	visible:                    bool,
	session_start:              time.Tick, // before the first edit of the input
	time_before_first_edit:     Maybe(f64),
	suggestions_invocations:    int,
	had_automatic_invocation:   bool,
	candidate_providers_cts:    ^base.Cancellation_Token_Source,
	// The session
	session:                    int, // counts them
	result:                     ^base.Promise(Rename_Widget_Result), // nil without an open input
	support_preview:            bool,
	session_token:              base.Cancellation_Token, // retained while the session is not cleaned up
	source:                     Maybe(Rename_Candidates_Source),
	session_store:              base.Disposable_Store,
	visible_context_key:        platform.Context_Key,
	disposables:                base.Disposable_Store,
}

rename_widget_create :: proc(editor: ^eb.Code_Editor, accept_keybindings: [2]string) -> ^Rename_Widget {
	w := new(Rename_Widget, lf_heap())
	w.editor, w.services, w.accept_keybindings, w.refs = editor, editor.services, accept_keybindings, 1
	w.disposables.items.allocator, w.session_store.items.allocator = lf_heap(), lf_heap()
	w.visible_context_key = platform.raw_context_key_bind_to(CONTEXT_RENAME_INPUT_VISIBLE, editor.context_key_service)
	w.content_widget = {
		data                  = w,
		allow_editor_overflow = true,
		get_id                = proc(_: rawptr) -> string {return "__renameInputWidget"},
		get_dom_node          = proc(data: rawptr) -> ^dom.Element {return get_dom_node(cast(^Rename_Widget)data)},
		get_position          = get_position,
		before_render         = before_render,
		after_render          = after_render,
	}
	eb.code_editor_add_content_widget(editor, &w.content_widget)
	base.store_add(&w.disposables, base.subscribe(&editor.on_did_change_configuration, w, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Font_Info] do update_font(cast(^Rename_Widget)data)
	}))
	base.store_add(&w.disposables, base.subscribe(&w.services.theme.on_did_color_theme_change, w, proc(data: rawptr, _: ^platform.Color_Theme) {
		update_styles(cast(^Rename_Widget)data)
	}))
	return w
}

// Ends an open input.
rename_widget_destroy :: proc(w: ^Rename_Widget) {
	if w == nil || w.is_disposed do return
	rename_widget_cancel_input(w, false)
	clean_up_session(w)
	w.is_disposed = true
	base.store_destroy(&w.disposables)
	base.store_destroy(&w.session_store)
	eb.code_editor_remove_content_widget(w.editor, &w.content_widget)
	candidate_list_destroy(w.candidates)
	w.candidates = nil
	lf_release_node(&w.dom_node)
	lf_delete16(w.current_name)
	w.current_name = ""
	widget_release(w)
}

@(private = "file")
widget_release :: proc(data: rawptr) {
	w := cast(^Rename_Widget)data
	w.refs -= 1
	if w.refs == 0 do lf_free_later(w)
}

// Elements -------------------------------------------------------------------------------------------------------------

@(private = "file")
get_dom_node :: proc(w: ^Rename_Widget) -> ^dom.Element {
	if w.dom_node != nil do return w.dom_node
	doc := eb.code_editor_get_container_dom_node(w.editor).doc
	w.dom_node = dom.node_retain(dom.create_element(doc, "div"))
	dom.set_class_name(w.dom_node, "monaco-editor rename-box")
	create_input(w, doc)

	w.candidates = candidate_list_create(w, w.dom_node, eb.code_editor_get_options(w.editor).font_info)

	w.label = ui.append_emmet(w.dom_node, "div.rename-label")
	update_font(w)
	update_styles(w)
	return w.dom_node
}

@(private = "file")
create_input :: proc(w: ^Rename_Widget, doc: ^dom.Document) {
	w.input_box = ui.append_emmet(w.dom_node, "div.rename-input-with-button")
	dom.style_set(w.input_box, .Display, "flex")
	dom.style_set_property(w.input_box, "flex-direction", "row")
	dom.style_set_property(w.input_box, "align-items", "center")

	w.input = dom.create_element(doc, "input")
	dom.append_child(w.input_box, w.input)
	dom.set_class_name(w.input, "rename-input")
	dom.set_attribute(w.input, "type", "text")
	dom.style_set_property(w.input, "border", "none")
	dom.set_attribute(w.input, "aria-label", "Rename input. Type new name and press Enter to commit.")

	w.button = ui.append_emmet(w.input_box, "div.rename-suggestions-button")
	dom.set_attribute(w.button, "tabindex", "0")
	hover := ui.get_base_layer_hover_delegate()
	if hover.setup_delayed_hover != nil {
		base.store_add(&w.disposables, hover.setup_delayed_hover(hover.data, w.button, {data = w, create = proc(data: rawptr) -> ui.Hover_Options {
			w := cast(^Rename_Widget)data
			return {content = "Cancel" if w.button_state == .Stop else "Generate New Name Suggestions", style = .Pointer}
		}}, {}))
	}

	// notify if selection changes to cancel request to rename-suggestion providers
	changed :: proc(data: rawptr, _: ^dom.Event) {on_input_changed(cast(^Rename_Widget)data)}
	base.store_add(&w.disposables, dom.add_listener(w.input, .Input, w, changed))
	base.store_add(&w.disposables, dom.add_listener(w.input, .Key_Down, w, proc(data: rawptr, e: ^dom.Event) {
		if e.key == "ArrowLeft" || e.key == "ArrowRight" do on_input_changed(cast(^Rename_Widget)data)
	}))
	base.store_add(&w.disposables, dom.add_listener(w.input, .Click, w, changed))

	// focus "container" border instead of input box
	base.store_add(&w.disposables, dom.add_listener(w.input, .Focus, w, proc(data: rawptr, _: ^dom.Event) {
		box := (cast(^Rename_Widget)data).input_box
		dom.style_set_property(box, "outline-width", "1px")
		dom.style_set_property(box, "outline-style", "solid")
		dom.style_set_property(box, "outline-offset", "-1px")
		dom.style_set_property(box, "outline-color", "var(--vscode-focusBorder)")
	}))
	base.store_add(&w.disposables, dom.add_listener(w.input, .Blur, w, proc(data: rawptr, _: ^dom.Event) {
		dom.style_set_property((cast(^Rename_Widget)data).input_box, "outline-style", "none")
	}))

	// The generate and the cancel button
	base.store_add(&w.disposables, dom.add_listener(w.button, .Click, w, proc(data: rawptr, _: ^dom.Event) {
		request_candidates(cast(^Rename_Widget)data, true)
	}))
	base.store_add(&w.disposables, dom.add_listener(w.button, .Key_Down, w, proc(data: rawptr, e: ^dom.Event) {
		event := ui.standard_keyboard_event(e)
		if !ui.standard_keyboard_event_equals(&event, u32(base.Key_Code.Enter)) && !ui.standard_keyboard_event_equals(&event, u32(base.Key_Code.Space)) do return
		dom.stop_propagation(e)
		dom.prevent_default(e)
		request_candidates(cast(^Rename_Widget)data, true)
	}))
}

@(private = "file")
on_input_changed :: proc(w: ^Rename_Widget) {
	if _, focused := candidate_list_focused(w.candidates); focused do w.is_editing_candidate = true
	if w.time_before_first_edit == nil do w.time_before_first_edit = time.duration_milliseconds(time.tick_since(w.session_start))
	if w.candidate_providers_cts != nil do base.cancellation_token_source_cancel(w.candidate_providers_cts)
	ui.list_set_focus(w.candidates.list, nil)
}

@(private = "file")
set_button :: proc(w: ^Rename_Widget, state: Button_State) {
	w.button_state = state
	dom.clear_children(w.button)
	dom.append_child(w.button, ui.render_icon(w.button.doc, base.CODICON_STOP_CIRCLE if state == .Stop else base.CODICON_SPARKLE))
	dom.set_attribute(w.button, "aria-label", "Cancel generating new name suggestions" if state == .Stop else "Generating new name suggestions")
	dom.focus(w.input)
}

@(private = "file")
update_styles :: proc(w: ^Rename_Widget) {
	if w.dom_node == nil do return
	theme := platform.theme_service_get_color_theme(w.services.theme)
	css :: proc(theme: ^platform.Color_Theme, id: string) -> string {
		c, ok := platform.color_theme_get_color(theme, id).?
		return base.color_to_string(c, context.temp_allocator) if ok else ""
	}
	shadow, widget_border := css(theme, platform.WIDGET_SHADOW), css(theme, platform.WIDGET_BORDER)
	dom.style_set_property(w.dom_node, "background-color", css(theme, platform.EDITOR_WIDGET_BACKGROUND))
	dom.style_set_property(w.dom_node, "box-shadow", fmt.tprintf("0 0 8px 2px %s", shadow) if shadow != "" else "")
	dom.style_set_property(w.dom_node, "border", fmt.tprintf("1px solid %s", widget_border) if widget_border != "" else "")
	dom.style_set_property(w.dom_node, "color", css(theme, platform.INPUT_FOREGROUND))

	background, border := css(theme, platform.INPUT_BACKGROUND), css(theme, platform.INPUT_BORDER)
	dom.style_set_property(w.input_box, "background-color", background)
	dom.style_set_property(w.input, "background-color", background)
	dom.style_set_property(w.input_box, "border-width", "1px" if border != "" else "0px")
	dom.style_set_property(w.input_box, "border-style", "solid" if border != "" else "none")
	dom.style_set_property(w.input_box, "border-color", border)
}

@(private = "file")
update_font :: proc(w: ^Rename_Widget) {
	if w.dom_node == nil do return
	eb.code_editor_apply_font_info(w.editor, w.input)
	dom.style_set_px(w.label, .Font_Size, eb.code_editor_get_options(w.editor).font_info.font_size * 0.8)
}

// Content widget -------------------------------------------------------------------------------------------------------

@(private = "file")
below_first := [2]eb.Content_Widget_Position_Preference{.Below, .Above}
@(private = "file")
above_first := [2]eb.Content_Widget_Position_Preference{.Above, .Below}

@(private = "file")
get_position :: proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
	w := cast(^Rename_Widget)data
	editor_node := eb.code_editor_get_dom_node(w.editor)
	if !w.visible || !eb.code_editor_has_model(w.editor) || editor_node == nil do return nil

	body_box := ui.get_client_area(get_dom_node(w).doc.body)
	editor_box := ui.get_dom_node_page_position(editor_node)
	w.available_above = get_top_for_position(w) + editor_box.top
	w.available_below = body_box.height - w.available_above

	// approximate # of candidates to fit in (inclusive of rename input box & rename label)
	fits_below := w.available_below > candidate_height(eb.code_editor_get_options(w.editor).font_info) * 6
	return eb.Content_Widget_Position{position = w.position, preference = below_first[:] if fits_below else above_first[:]}
}

@(private = "file")
get_top_for_position :: proc(w: ^Rename_Widget) -> f64 {
	ranges := eb.code_editor_get_visible_ranges(w.editor, context.temp_allocator)
	first := ranges[0].start_line_number if len(ranges) > 0 else max(1, w.position.line_number - 5)
	return eb.code_editor_get_top_for_line_number(w.editor, w.position.line_number) - eb.code_editor_get_top_for_line_number(w.editor, first)
}

@(private = "file")
before_render :: proc(data: rawptr) -> Maybe(ec.Dimension) {
	w := cast(^Rename_Widget)data
	key_label :: proc(w: ^Rename_Widget, id: string) -> string {
		kb, ok := platform.keybinding_service_lookup_keybinding(w.services.keybindings, id).?
		return kb.get_label(kb.data, context.temp_allocator).? or_else "" if ok else ""
	}
	dom.set_text_utf8(w.label, fmt.tprintf("%s to Rename, %s to Preview", key_label(w, w.accept_keybindings[0]), key_label(w, w.accept_keybindings[1])))
	dom.style_set_px(w.dom_node, .Min_Width, 200) // to prevent from widening when candidates come in
	return nil
}

@(private = "file")
after_render :: proc(data: rawptr, position: Maybe(eb.Content_Widget_Position_Preference), _: Maybe(eb.Content_Widget_Rendered_Coordinate)) {
	w := cast(^Rename_Widget)data
	preference, shown := position.?
	if !shown {
		// cancel rename when input widget isn't rendered anymore
		rename_widget_cancel_input(w, true)
		return
	}
	if !eb.code_editor_has_model(w.editor) do return
	available := w.available_below if preference == .Below else w.available_above
	w.candidates.available_height = available - ui.get_total_height(w.label) - ui.get_total_height(w.input_box)
	w.candidates.minimum_width = ui.get_total_width(w.input_box)
}

// Session --------------------------------------------------------------------------------------------------------------

rename_widget_accept_input :: proc(w: ^Rename_Widget, wants_preview: bool) {
	if w.result == nil do return
	r := Rename_Widget_Result{accepted = true, wants_preview = w.support_preview && wants_preview}
	r.stats = {
		rename_suggestion_count                     = ui.list_length(w.candidates.list),
		time_before_first_input_field_edit          = w.time_before_first_edit,
		rename_suggestions_invocations              = w.suggestions_invocations,
		had_automatic_rename_suggestions_invocation = w.had_automatic_invocation,
	}
	if name, focused := candidate_list_focused(w.candidates); focused {
		r.new_name = name
		r.stats.source = .Rename_Suggestion
	} else {
		r.new_name = dom.control_value(w.input)
		r.stats.source = .User_Edited_Rename_Suggestion if w.is_editing_candidate else .Input_Field
	}
	if r.new_name == w.current_name || strings.trim_space(lf_utf8(r.new_name)) == "" {
		rename_widget_cancel_input(w, true)
		return
	}
	r.new_name = lf_clone16(r.new_name)
	complete(w, r)
}

rename_widget_cancel_input :: proc(w: ^Rename_Widget, focus_editor: bool) {
	if w.result != nil do complete(w, {focus_editor = focus_editor})
}

@(private = "file")
complete :: proc(w: ^Rename_Widget, r: Rename_Widget_Result) {
	p := w.result
	w.result = nil
	candidate_list_clear(w.candidates)
	base.promise_resolve(p, r)
	base.promise_release(p)
}

rename_widget_focus_next_suggestion :: proc(w: ^Rename_Widget) {
	if w.candidates != nil && !candidate_list_move(w.candidates, true) do dom.control_set_value(w.input, w.current_name)
}

rename_widget_focus_previous_suggestion :: proc(w: ^Rename_Widget) {
	if w.candidates != nil && !candidate_list_move(w.candidates, false) do dom.control_set_value(w.input, w.current_name)
}

// Shows the input. A nil source means that there are no providers of names. The value belongs to the promise, the promise to the
// caller; the input closes itself. Cancelling the token cancels the input.
rename_widget_get_input :: proc(
	w: ^Rename_Widget,
	where_: ec.Range,
	current_name: string16,
	support_preview: bool,
	source: Maybe(Rename_Candidates_Source),
	token: base.Cancellation_Token,
) -> ^base.Promise(Rename_Widget_Result) {
	rename_widget_cancel_input(w, false)
	clean_up_session(w)
	get_dom_node(w)
	selection_start, selection_end := get_selection(w, where_, current_name)

	w.session += 1
	w.session_token = base.cancellation_token_retain(token)
	w.source = source
	w.support_preview = support_preview
	w.suggestions_invocations = 0
	w.had_automatic_invocation = false
	lf_delete16(w.current_name)
	w.current_name = lf_clone16(current_name)
	if source == nil {
		dom.style_set(w.button, .Display, "none")
	} else {
		dom.style_set(w.button, .Display, "flex")
		request_candidates(w, false)
	}

	w.is_editing_candidate = false
	dom.toggle_class(w.dom_node, "preview", support_preview)
	w.position = {where_.start_line_number, where_.start_column}
	dom.control_set_value(w.input, current_name)
	size := max(f64(where_.end_column - where_.start_column) * 1.1, 20) // determines width
	dom.set_attribute(w.input, "size", fmt.tprint(int(size)))
	w.session_start = time.tick_now()
	w.time_before_first_edit = nil

	w.result = base.promise_create(Rename_Widget_Result, proc(r: Rename_Widget_Result) {lf_delete16(r.new_name)})
	out := base.promise_retain(w.result)

	Ending :: struct {
		w:       ^Rename_Widget, // a reference
		session: int,
	}
	ending := new_clone(Ending{w, w.session}, lf_heap())
	w.refs += 1
	end :: proc(data: rawptr) {
		e := cast(^Ending)data
		w := e.w
		if !w.is_disposed && w.session == e.session {
			clean_up_session(w)
			hide(w)
		}
		widget_release(w)
		free(e, lf_heap())
	}
	base.promise_finally(out, ending, end, end)

	base.store_add(&w.session_store, base.cancellation_token_on_cancellation_requested(token, w, proc(data: rawptr, _: struct{}) {
		rename_widget_cancel_input(cast(^Rename_Widget)data, true)
	}))
	base.store_add(&w.session_store, base.subscribe(eb.code_editor_on_did_blur_editor_widget(w.editor), w, proc(data: rawptr, _: struct{}) {
		w := cast(^Rename_Widget)data
		rename_widget_cancel_input(w, !dom.has_focus(w.dom_node.doc))
	}))
	show(w, selection_start, selection_end)
	return out
}

@(private = "file")
clean_up_session :: proc(w: ^Rename_Widget) {
	base.store_clear(&w.session_store)
	if w.candidate_providers_cts != nil do base.cancellation_token_source_destroy(w.candidate_providers_cts, true)
	w.candidate_providers_cts = nil
	w.source = nil
	if w.session_token != nil do base.cancellation_token_release(w.session_token)
	w.session_token = nil
}

// This allows selecting only part of the symbol name in the input field based on the selection in the editor
@(private = "file")
get_selection :: proc(w: ^Rename_Widget, where_: ec.Range, current_name: string16) -> (start, end: int) {
	end = len(current_name)
	selection, ok := eb.code_editor_get_selection(w.editor).?
	if ok && !ec.range_is_empty(selection.range) && !ec.range_spans_multiple_lines(selection.range) && ec.range_contains_range(where_, selection.range) {
		start = max(0, selection.start_column - where_.start_column)
		end = min(where_.end_column, selection.end_column) - where_.start_column
	}
	return
}

@(private = "file")
show :: proc(w: ^Rename_Widget, selection_start, selection_end: int) {
	eb.code_editor_reveal_line_in_center_if_outside_viewport(w.editor, w.position.line_number, .Smooth)
	w.visible = true
	platform.context_key_set(w.visible_context_key, true)
	eb.code_editor_layout_content_widget(w.editor, &w.content_widget)

	Selecting :: struct {
		w:          ^Rename_Widget, // a reference
		session:    int,
		start, end: int,
	}
	s := new_clone(Selecting{w, w.session, selection_start, selection_end}, lf_heap())
	w.refs += 1
	base.set_timeout(100, s, proc(data: rawptr) {
		s := cast(^Selecting)data
		w := s.w
		if !w.is_disposed && w.session == s.session && w.result != nil {
			dom.focus(w.input)
			dom.control_select(w.input, s.start, s.end)
		}
		widget_release(w)
		free(s, lf_heap())
	})
}

@(private = "file")
hide :: proc(w: ^Rename_Widget) {
	w.visible = false
	platform.context_key_reset(w.visible_context_key)
	eb.code_editor_layout_content_widget(w.editor, &w.content_widget)
}

// Candidates -----------------------------------------------------------------------------------------------------------

@(private = "file")
Candidates_Request :: struct {
	w:       ^Rename_Widget, // a reference
	session: int,
}

// Stops the running request; starts one unless the button was a stop button.
@(private = "file")
request_candidates :: proc(w: ^Rename_Widget, is_manually_triggered: bool) {
	source, has_source := w.source.?
	if !has_source do return
	if w.candidate_providers_cts != nil do base.cancellation_token_source_destroy(w.candidate_providers_cts, true)
	w.candidate_providers_cts = nil
	if w.button_state == .Stop do return

	w.candidate_providers_cts = base.cancellation_token_source_create()
	token := base.cancellation_token_source_token(w.candidate_providers_cts)
	candidates := source.call(source.data, .Invoke if is_manually_triggered else .Automatic, token)
	if len(candidates) == 0 {
		set_button(w, .Sparkle)
		return
	}
	if !is_manually_triggered do w.had_automatic_invocation = true
	w.suggestions_invocations += 1
	set_button(w, .Stop)

	all := base.promise_all_settled(candidates)
	for p in candidates do base.promise_release(p)
	raced := base.race_cancellation(all, w.session_token)
	base.promise_release(all)
	r := new_clone(Candidates_Request{w, w.session}, lf_heap())
	w.refs += 1
	drop :: proc(data: rawptr) {
		widget_release((cast(^Candidates_Request)data).w)
		free(data, lf_heap())
	}
	base.promise_then(raced, r, proc(data: rawptr, results: []base.Promise_Result([]ec.New_Symbol_Name), _: base.Error) {
		r := cast(^Candidates_Request)data
		defer drop(r)
		w := r.w
		if w.is_disposed || r.session != w.session do return
		w.button_state = .Sparkle
		if w.result == nil do return // The input is closed.
		set_button(w, .Sparkle)

		// deduplicate and filter out the current value
		typed := dom.control_value(w.input)
		names := make([dynamic]ec.New_Symbol_Name, context.temp_allocator)
		next: for result in results do if result.err == nil do for name in result.value {
			text := name.new_symbol_name
			if strings.trim_space(lf_utf8(text)) == "" || text == typed || text == w.current_name do continue
			for other in names do if other.new_symbol_name == text do continue next
			for other in w.candidates.items do if other.new_symbol_name == text do continue next
			append(&names, name)
		}
		if len(names) == 0 do return
		// show the candidates
		candidate_list_add(w.candidates, names[:])
		// ask editor to re-layout given that the widget is now of a different size after rendering rename candidates
		eb.code_editor_layout_content_widget(w.editor, &w.content_widget)
	}, drop)
	base.promise_release(raced)
}

@(private = "file")
Candidate_List :: struct {
	w:                ^Rename_Widget,
	container:        ^dom.Element, // needed to control # of list elements visible
	list:             ^ui.List,
	items:            [dynamic]^ec.New_Symbol_Name, // in the list; owned
	font_info:        ec.Font_Info,
	available_height: f64,
	minimum_width:    f64,
	listeners:        base.Disposable_Store,
	is_clearing:      bool,
}

@(private = "file")
CANDIDATE_PADDING :: 2

@(private = "file")
candidate_height :: proc(font_info: ec.Font_Info) -> f64 {
	return f64(font_info.line_height) + CANDIDATE_PADDING * 2 // top & bottom padding
}

@(private = "file")
Candidate_Row :: struct {
	icon:  ^dom.Element,
	label: ^dom.Element,
}

@(private = "file")
candidate_list_create :: proc(w: ^Rename_Widget, parent: ^dom.Element, font_info: ec.Font_Info) -> ^Candidate_List {
	c := new(Candidate_List, lf_heap())
	c.w, c.font_info = w, font_info
	c.items.allocator, c.listeners.items.allocator = lf_heap(), lf_heap()
	c.container = ui.append_emmet(parent, "div.rename-box.rename-candidate-list-container")
	delegate := ui.List_Virtual_Delegate {
		data            = c,
		get_height      = proc(data: rawptr, _: rawptr) -> f64 {return candidate_height((cast(^Candidate_List)data).font_info)},
		get_template_id = proc(_: rawptr, _: rawptr) -> string {return "candidate"},
	}
	renderer := ui.List_Renderer {
		data = c,
		template_id = "candidate",
		render_template = proc(data: rawptr, container: ^dom.Element) -> rawptr {
			font_info := (cast(^Candidate_List)data).font_info
			row := new(Candidate_Row, lf_heap())
			node := ui.append_emmet(container, "div.rename-box.rename-candidate")
			dom.style_set(node, .Display, "flex")
			dom.style_set_property(node, "column-gap", "5px")
			dom.style_set_property(node, "align-items", "center")
			dom.style_set_px(node, .Height, f64(font_info.line_height))
			dom.style_set_property(node, "padding", fmt.tprintf("%dpx", CANDIDATE_PADDING))

			// needed to keep space when the icon is hidden
			icon_container := ui.append_emmet(node, "div")
			dom.style_set(icon_container, .Display, "flex")
			dom.style_set_property(icon_container, "align-items", "center")
			dom.style_set_px(icon_container, .Width, f64(font_info.line_height) * 0.8)
			dom.style_set_px(icon_container, .Height, f64(font_info.line_height) * 0.8)
			row.icon = ui.render_icon(node.doc, base.CODICON_SPARKLE)
			dom.append_child(icon_container, row.icon)

			row.label = ui.append_emmet(node, "div")
			eb.apply_font_info(row.label, font_info)
			return row
		},
		render_element = proc(_: rawptr, element: rawptr, _: int, template: rawptr, _: ui.List_Element_Render_Details) {
			name, row := cast(^ec.New_Symbol_Name)element, cast(^Candidate_Row)template
			dom.style_set(row.icon, .Display, "inherit" if .AI_Generated in name.tags else "none")
			dom.set_text(row.label, name.new_symbol_name)
		},
		dispose_template = proc(_: rawptr, template: rawptr) {free(template, lf_heap())},
	}
	c.list = ui.list_create("NewSymbolNameCandidates", c.container, delegate, {renderer}, {
		keyboard_support           = false, // because we handle keyboard events through proper commands & keybinding service, see rename.odin
		mouse_support              = true,
		multiple_selection_support = false,
	})
	base.store_add(&c.listeners, base.subscribe(&c.list.on_did_change_focus, c, proc(data: rawptr, e: ui.List_Event) {
		c := cast(^Candidate_List)data
		if c.is_clearing || len(e.elements) != 1 do return
		dom.control_set_value(c.w.input, (cast(^ec.New_Symbol_Name)e.elements[0]).new_symbol_name)
		c.w.is_editing_candidate = false
	}))
	base.store_add(&c.listeners, base.subscribe(&c.list.on_did_change_selection, c, proc(data: rawptr, e: ui.List_Event) {
		c := cast(^Candidate_List)data
		if c.is_clearing || len(e.elements) != 1 do return
		c.w.is_editing_candidate = false // because user picked a rename suggestion
		rename_widget_accept_input(c.w, false) // we don't allow preview with mouse click for now
	}))
	// because list widget otherwise remembers last focused element and returns it as focused element
	base.store_add(&c.listeners, base.subscribe(&c.list.on_did_blur, c, proc(data: rawptr, _: struct{}) {
		ui.list_set_focus((cast(^Candidate_List)data).list, nil)
	}))
	styles := pui.DEFAULT_LIST_STYLES
	styles.list_inactive_focus_foreground = fmt.tprintf("var(--vscode-%s)", "quickInputList-focusForeground")
	styles.list_inactive_focus_background = fmt.tprintf("var(--vscode-%s)", "quickInputList-focusBackground")
	ui.list_style(c.list, styles)
	return c
}

@(private = "file")
candidate_list_destroy :: proc(c: ^Candidate_List) {
	if c == nil do return
	base.store_destroy(&c.listeners)
	candidate_list_clear(c)
	ui.list_destroy(c.list)
	delete(c.items)
	free(c, lf_heap())
}

// On top of the others.
@(private = "file")
candidate_list_add :: proc(c: ^Candidate_List, names: []ec.New_Symbol_Name) {
	elements := make([]rawptr, len(names), context.temp_allocator)
	longest := 0
	for name, i in names {
		item := new_clone(name, lf_heap())
		item.new_symbol_name = lf_clone16(name.new_symbol_name)
		append(&c.items, item)
		elements[i] = item
		longest = max(longest, len(name.new_symbol_name))
	}
	ui.list_splice(c.list, 0, 0, elements)

	// adjust list widget layout
	MAX_CANDIDATES :: 7 // max # of candidates we want to show at once
	row := candidate_height(c.font_info)
	height := max(0, min(row * f64(ui.list_length(c.list)), c.available_height, row * MAX_CANDIDATES))
	// 4 padding, 16 sparkle icon, 5 margin-left, 10 (possibly visible) scrollbar width
	width := max(c.minimum_width, 4 + 16 + 5 + math.ceil(f64(longest) * c.font_info.typical_halfwidth_character_width) + 10)
	ui.list_layout(c.list, height, width)

	// adjust list container layout
	dom.style_set_px(c.container, .Height, height)
	dom.style_set_px(c.container, .Width, width)
	ui.aria_status(fmt.tprintf("Received %d rename suggestions", len(names)))
}

@(private = "file")
candidate_list_clear :: proc(c: ^Candidate_List) {
	if c == nil || len(c.items) == 0 do return
	dom.style_set_px(c.container, .Height, 0)
	dom.style_set_px(c.container, .Width, 0)
	c.is_clearing = true
	ui.list_splice(c.list, 0, ui.list_length(c.list))
	c.is_clearing = false
	// The list may be delivering an event about them.
	for item in c.items do base.main_queue_post(item, proc(data: rawptr) {
		lf_delete16((cast(^ec.New_Symbol_Name)data).new_symbol_name)
		free(data, lf_heap())
	})
	clear(&c.items)
}

// The selected or else the focused name, borrowed.
@(private = "file")
candidate_list_focused :: proc(c: ^Candidate_List) -> (name: string16, ok: bool) {
	if c == nil || ui.list_length(c.list) == 0 do return
	if selected := ui.list_get_selected_elements(c.list); len(selected) > 0 do return (cast(^ec.New_Symbol_Name)selected[0]).new_symbol_name, true
	if focused := ui.list_get_focused_elements(c.list); len(focused) > 0 do return (cast(^ec.New_Symbol_Name)focused[0]).new_symbol_name, true
	return
}

// Returns whether a candidate has the focus now.
@(private = "file")
candidate_list_move :: proc(c: ^Candidate_List, forward: bool) -> bool {
	count := ui.list_length(c.list)
	if count == 0 do return false
	focus := ui.list_get_focus(c.list)
	if len(focus) == 0 {
		if forward do ui.list_focus_first(c.list)
		else do ui.list_focus_last(c.list)
	} else if focus[0] == (count - 1 if forward else 0) {
		ui.list_set_focus(c.list, nil)
		if forward do ui.list_reveal(c.list, 0) // without this, it seems like focused element is obstructed
		return false
	} else if forward {
		ui.list_focus_next(c.list)
	} else {
		ui.list_focus_previous(c.list)
	}
	if now := ui.list_get_focus(c.list); len(now) > 0 do ui.list_reveal(c.list, now[0])
	return true
}

@(private)
register_rename_widget :: proc() {
	platform.register_raw_context_keys(&CONTEXT_RENAME_INPUT_VISIBLE, &CONTEXT_RENAME_INPUT_FOCUSED)
}
