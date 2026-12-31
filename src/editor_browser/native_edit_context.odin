// Ported from vscode/src/vs/editor/browser/controller/editContext/native/nativeEditContext.ts (MIT)
//
// The only edit context: a hidden focusable element that receives the text input of the window. Upstream mirrors the text around the
// cursor into the browser's EditContext and gets ranges of it back; here `dom` delivers committed text and compositions, so only the text
// of a running composition is tracked, as offsets relative to the primary cursor.
//
// Also has nativeEditContext.css, nativeEditContextUtils.ts (the focus tracker) and nativeEditContextRegistry.ts.
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

@(private = "file")
CSS :: `
.monaco-editor .native-edit-context {
	margin: 0;
	padding: 0;
	position: absolute;
	overflow-y: scroll;
	scrollbar-width: none;
	z-index: -10;
	white-space: pre-wrap;
	outline: none;
}

.monaco-editor .edit-context-composition-none {
	background-color: transparent;
	border-bottom: none;
}

.monaco-editor :not(.hc-black, .hc-light) .edit-context-composition-secondary {
	border-bottom: 1px solid var(--vscode-editor-compositionBorder);
}

.monaco-editor :not(.hc-black, .hc-light) .edit-context-composition-primary {
	border-bottom: 2px solid var(--vscode-editor-compositionBorder);
}

.monaco-editor :is(.hc-black, .hc-light) .edit-context-composition-secondary {
	border: 1px solid var(--vscode-editor-compositionBorder);
}

.monaco-editor :is(.hc-black, .hc-light) .edit-context-composition-primary {
	border: 2px solid var(--vscode-editor-compositionBorder);
}
`

@(init, private = "file")
register :: proc "contextless" () {
	context = runtime.default_context()
	ui.register_widget_css("editor-native-edit-context", CSS)
}

@(private = "file")
Native_Edit_Context :: struct {
	using edit_context:        Edit_Context,
	owner_id:                  string, // borrowed
	view_controller:           ^View_Controller,
	screen_reader_support:     Screen_Reader_Support,
	accessible_text:           Editor_Accessible_Text,
	listeners:                 base.Disposable_Store,
	primary_selection:         ec.Selection, // in model coordinates
	has_focus:                 bool, // `FocusTracker.isFocused`
	typing_disabled:           bool, // IME was disabled while this editor had the focus

	// The running composition. Its text is in the document, before and after each cursor.
	composing:                 bool,
	composed_text:             string16, // owned
	composed_cursor:           int, // the offset of the cursors in it
	clause_start, clause_end:  int, // the part that is being converted; empty = none
	is_editing:                bool, // the edits of the composition are running
	abandoned:                 bool, // the document changed under the composition: its text stays as it is
	awaits_commit:             bool, // it ended with a text, which the Before_Input right after it brings
	end_timer:                 base.Mutable_Disposable, // ends a composition that was abandoned or whose commit never came
	decorations:               []string,

	// For render, from prepare_render
	visible_range:             Maybe(Horizontal_Position),
	character_bounds:          Maybe(dom.Box), // of the first character of the converted part; in the overflow guard
}

// Owned by the caller, who ends it with view_part_destroy. `owner_id` and the pointers are borrowed. The options
// effective_edit_context and accessibility_support select no other implementation: there is only one.
edit_context_create :: proc(
	owner_id: string,
	ctx: ^ec.View_Context,
	overflow_guard: ^dom.Element,
	view_controller: ^View_Controller,
	visible_range_provider: Visible_Range_Provider,
) -> ^Edit_Context {
	n := new(Native_Edit_Context)
	view_part_init(&n.part, n, ctx)
	n.owner_id = owner_id
	n.view_controller = view_controller
	n.primary_selection = ec.selection_create(1, 1, 1, 1)

	node := dom.create_element(overflow_guard.doc, "div")
	n.dom_node = node
	dom.set_class_name(node, "native-edit-context")
	part_fingerprints_write(node, .Text_Area)
	dom.set_attribute(node, "contenteditable", "true")
	dom.set_attribute(node, "autocorrect", "off")
	dom.set_attribute(node, "autocapitalize", "off")
	dom.set_attribute(node, "autocomplete", "off")
	dom.set_attribute(node, "spellcheck", "false")
	update_dom_attributes(n)
	dom.append_child(overflow_guard, node)
	screen_reader_support_init(&n.screen_reader_support, node, ctx, view_controller)
	editor_accessible_text_init(&n.accessible_text, node, overflow_guard, ctx, view_controller, visible_range_provider, &n.primary_selection)

	n.focus = proc(data: rawptr) {
		c := cast(^Native_Edit_Context)data
		dom.focus(c.dom_node)
		// If the editor is off DOM, focus cannot be really set, so let's double check that we have managed to set the focus
		refresh_focus_state(c)
	}
	n.is_focused = proc(data: rawptr) -> bool {return (cast(^Native_Edit_Context)data).has_focus}
	n.refresh_focus_state = refresh_focus_state
	n.set_aria_options = proc(data: rawptr, options: Editor_Aria_Options) {
		screen_reader_support_set_aria_options(&(cast(^Native_Edit_Context)data).screen_reader_support, options)
	}
	// Last rendered data needed for correct hit-testing and determining the mouse position. Without this, the selection will blink as
	// incorrect mouse position is calculated
	n.get_last_render_data = proc(data: rawptr) -> Maybe(ec.Position) {
		return ec.selection_get_position((cast(^Native_Edit_Context)data).primary_selection)
	}
	n.write_screen_reader_content = proc(data: rawptr, _: string) {
		screen_reader_support_write_screen_reader_content(&(cast(^Native_Edit_Context)data).screen_reader_support)
	}

	n.destroy = destroy
	n.prepare_render = prepare_render
	n.render = render
	// Render to update the bounds, which are skipped while unfocused
	n.on_focus_changed = proc(_: rawptr, _: ec.View_Focus_Changed_Event) -> bool {return true}
	n.on_cursor_state_changed = on_cursor_state_changed
	n.on_configuration_changed = proc(data: rawptr, e: ec.View_Configuration_Changed_Event) -> bool {
		c := cast(^Native_Edit_Context)data
		screen_reader_support_on_configuration_changed(&c.screen_reader_support, e)
		update_dom_attributes(c)
		return true
	}
	// true for inline decorations that can end up relayouting text
	n.on_decorations_changed = proc(_: rawptr, _: ec.View_Decorations_Changed_Event) -> bool {return true}
	text_changed :: proc(data: rawptr) -> bool {
		dom.accessible_changed((cast(^Native_Edit_Context)data).dom_node, .Value)
		return true
	}
	n.on_flushed = proc(data: rawptr, _: ec.View_Flushed_Event) -> bool {return text_changed(data)}
	n.on_lines_changed = proc(data: rawptr, _: ec.View_Lines_Changed_Event) -> bool {return text_changed(data)}
	n.on_lines_deleted = proc(data: rawptr, _: ec.View_Lines_Deleted_Event) -> bool {return text_changed(data)}
	n.on_lines_inserted = proc(data: rawptr, _: ec.View_Lines_Inserted_Event) -> bool {return text_changed(data)}
	n.on_scroll_changed = proc(_: rawptr, _: ec.View_Scroll_Changed_Event) -> bool {return true}
	n.on_zones_changed = proc(_: rawptr, _: ec.View_Zones_Changed_Event) -> bool {return true}

	listen :: proc(n: ^Native_Edit_Context, type: dom.Event_Type, call: proc(data: rawptr, e: ^dom.Event)) {
		base.store_add(&n.listeners, dom.add_listener(n.dom_node, type, n, call))
	}
	listen(n, .Focus, proc(data: rawptr, _: ^dom.Event) {refresh_focus_state(data)})
	listen(n, .Blur, on_blur)
	listen(n, .Copy, on_copy)
	listen(n, .Cut, on_cut)
	listen(n, .Paste, on_paste)
	listen(n, .Key_Down, on_key_down)
	listen(n, .Key_Up, proc(data: rawptr, e: ^dom.Event) {
		event := ui.standard_keyboard_event(e)
		view_controller_emit_key_up((cast(^Native_Edit_Context)data).view_controller, &event)
	})
	listen(n, .Before_Input, on_before_input)
	listen(n, .Composition_Start, on_composition_start)
	listen(n, .Composition_Update, on_composition_update)
	listen(n, .Composition_End, on_composition_end)
	base.store_add(&n.listeners, base.subscribe(&base.ime.on_did_change, n, proc(data: rawptr, _: struct{}) {
		c := cast(^Native_Edit_Context)data
		if base.ime_is_enabled() do set_typing_disabled(c, false)
		else if c.has_focus do set_typing_disabled(c, true)
	}))

	native_edit_contexts[owner_id] = n
	return n
}

@(private = "file")
destroy :: proc(data: rawptr) {
	n := cast(^Native_Edit_Context)data
	// The listeners are still there: a composition ends and the view model learns that the focus is gone.
	if dom.active_element(n.dom_node.doc) == n.dom_node do dom.blur(n.dom_node)
	handle_focused_changed(n, false)
	if n.composing do end_composition(n)
	if native_edit_contexts[n.owner_id] == n do delete_key(&native_edit_contexts, n.owner_id)
	base.mutable_disposable_destroy(&n.end_timer)
	base.store_destroy(&n.listeners)
	screen_reader_support_destroy(&n.screen_reader_support)
	editor_accessible_text_destroy(&n.accessible_text)
	dom.destroy(n.dom_node)
	base.text_delete_utf16(n.composed_text)
	delete(n.decorations)
	edit_context_dispose_emitters(&n.edit_context)
	free(n)
}

@(private = "file")
update_dom_attributes :: proc(n: ^Native_Edit_Context) {
	buffer: [24]u8
	dom.set_attribute(n.dom_node, "tabindex", fmt.bprint(buffer[:], n.ctx.configuration.options.tab_index))
	dom.set_attribute(n.dom_node, "aria-readonly", "true" if n.ctx.configuration.options.read_only else "false")
}

// ---- Registry

@(private = "file")
native_edit_contexts: map[string]^Native_Edit_Context

// `NativeEditContextRegistry.get`: the edit context of the editor with this id, or nil.
native_edit_context_registry_get :: proc(owner_id: string) -> ^Edit_Context {
	n := native_edit_contexts[owner_id]
	return &n.edit_context if n != nil else nil
}

// Call before a paste that does not come from a paste event. `e` comes from native_edit_context_registry_get.
native_edit_context_handle_will_paste :: proc(e: ^Edit_Context) {
	screen_reader_support_on_will_paste(&(cast(^Native_Edit_Context)e.data).screen_reader_support)
}

// Upstream only traces.
native_edit_context_handle_will_copy :: proc(e: ^Edit_Context) {}

// ---- Focus

@(private = "file")
handle_focused_changed :: proc(n: ^Native_Edit_Context, focused: bool) {
	if n.has_focus == focused do return
	n.has_focus = focused
	screen_reader_support_handle_focus_change(&n.screen_reader_support, focused)
	ec.view_model_set_has_focus(n.ctx.view_model, focused)
}

@(private = "file")
refresh_focus_state :: proc(data: rawptr) {
	n := cast(^Native_Edit_Context)data
	handle_focused_changed(n, dom.active_element(n.dom_node.doc) == n.dom_node)
}

@(private = "file")
on_blur :: proc(data: rawptr, e: ^dom.Event) {
	n := cast(^Native_Edit_Context)data
	// Usually it was cancelled before, but not if the element left the tree. A commit still arrives, even without the focus.
	if n.composing && !n.awaits_commit do end_composition(n)
	// The focus moved to another element while IME is disabled (no related target means that the window lost the focus)
	if e.related_target != nil do set_typing_disabled(n, false)
	handle_focused_changed(n, false)
}

// Upstream moves the focus to a read-only text area. Here the element keeps it, with its keys, but gets neither text nor compositions.
@(private = "file")
set_typing_disabled :: proc(n: ^Native_Edit_Context, disabled: bool) {
	if n.typing_disabled == disabled do return
	if disabled {
		cancel_host_composition(n) // while the end of it still arrives
		if n.composing do end_composition(n)
	}
	n.typing_disabled = disabled
	dom.set_attribute(n.dom_node, "contenteditable", "false" if disabled else "true")
}

// ---- Clipboard

@(private = "file")
on_copy :: proc(data: rawptr, e: ^dom.Event) {
	n := cast(^Native_Edit_Context)data
	event := create_clipboard_copy_event(e, false, n.ctx)
	base.fire(&n.on_will_copy, &event)
	if event.is_handled do return
	event.ensure_clipboard_gets_editor_data(&event)
}

@(private = "file")
on_cut :: proc(data: rawptr, e: ^dom.Event) {
	n := cast(^Native_Edit_Context)data
	event := create_clipboard_copy_event(e, true, n.ctx)
	base.fire(&n.on_will_cut, &event)
	if event.is_handled do return
	// The cut will most likely result in a selection change, which we want to ignore
	screen_reader_support_on_will_cut(&n.screen_reader_support)
	event.ensure_clipboard_gets_editor_data(&event)
	view_controller_cut(n.view_controller)
}

@(private = "file")
on_paste :: proc(data: rawptr, e: ^dom.Event) {
	n := cast(^Native_Edit_Context)data
	event := create_clipboard_paste_event(e)
	base.fire(&n.on_will_paste, &event)
	dom.prevent_default(e)
	if event.is_handled || e.transfer == nil || len(event.text) == 0 do return
	paste(n.view_controller, n.ctx.configuration.options.empty_selection_clipboard, event.text, event.metadata)
}

@(private = "file")
paste :: proc(v: ^View_Controller, empty_selection_clipboard: bool, text: string16, metadata: Maybe(Clipboard_Stored_Metadata)) {
	m := metadata.? or_else {}
	view_controller_paste(v, text, empty_selection_clipboard && m.is_from_empty_selection, m.multicursor_text, m.mode, m.is_block)
}

// The default for something dropped into the editor: moves the cursor to `position`, in model coordinates, and inserts the paths of
// the files, separated by spaces, or else the text. Returns whether there was something. For the Code_Editor, when neither
// on_drop_into_editor nor a contribution takes the drop; the edit context itself never sees drag events.
edit_context_drop_transfer :: proc(v: ^View_Controller, position: ec.Position, transfer: ^dom.Data_Transfer) -> bool {
	if transfer == nil do return false
	text: string16
	metadata: Maybe(Clipboard_Stored_Metadata)
	if files := dom.transfer_files(transfer); len(files) > 0 {
		text = base.string_to_utf16(strings.join(files, " ", context.temp_allocator), context.temp_allocator)
	} else {
		text = dom.transfer_get_text(transfer)
		if stored := dom.transfer_get_data(transfer, CLIPBOARD_METADATA_FORMAT); stored != "" do metadata = clipboard_stored_metadata_from_json(stored)
	}
	if len(text) == 0 do return false
	view_controller_set_selection(v, ec.selection_from_positions(position, position))
	paste(v, false, text, metadata)
	return true
}

// ---- Keys and text

@(private = "file")
on_key_down :: proc(data: rawptr, e: ^dom.Event) {
	n := cast(^Native_Edit_Context)data
	if n.awaits_commit do end_composition(n)
	event := ui.standard_keyboard_event(e)
	// When the IME is visible, the keys, like arrow-left and arrow-right, should be used to navigate in the IME, and should not be propagated further
	if event.key_code == .KEY_IN_COMPOSITION do dom.stop_propagation(e)
	view_controller_emit_key_down(n.view_controller, &event)
}

@(private = "file")
on_before_input :: proc(data: rawptr, e: ^dom.Event) {
	n := cast(^Native_Edit_Context)data
	switch e.input_type {
	case "insertText":
		dom.prevent_default(e)
		if n.awaits_commit {
			is_composed := slice.equal(base.text_units(e.data), base.text_units(n.composed_text))
			was_abandoned := n.abandoned
			if !was_abandoned do replace_composed_text(n, e.data, len(e.data), len(e.data))
			end_composition(n)
			// The text of an abandoned composition stayed in the document
			if !was_abandoned || is_composed do return
		}
		if len(e.data) > 0 do view_controller_type(n.view_controller, e.data)
	case "insertParagraph", "insertLineBreak":
		dom.prevent_default(e)
		newline := [1]u16{'\n'}
		view_controller_type(n.view_controller, string16(newline[:]))
	}
	// Deleting, undo and redo are commands with keybindings. Copy, cut and paste have their own events.
}

// ---- Composition

@(private = "file")
on_composition_start :: proc(data: rawptr, _: ^dom.Event) {
	n := cast(^Native_Edit_Context)data
	if n.composing do end_composition(n)
	n.composing = true
	n.abandoned = false
	set_composed(n, {}, 0)
	// Ultimately fires on_did_composition_start on the editor to notify for example the suggest model of the composition state. Updates
	// the composition state of the cursor controller which determines behavior of typing with interceptors
	view_controller_composition_start(n.view_controller)
	// Emits View_Composition_Start_Event which can be depended on by view event handlers
	ec.view_model_on_composition_start(n.ctx.view_model)
}

@(private = "file")
on_composition_update :: proc(data: rawptr, e: ^dom.Event) {
	n := cast(^Native_Edit_Context)data
	if !n.composing || n.abandoned || n.awaits_commit do return
	selection_start := clamp(e.selection_start, 0, len(e.data))
	selection_end := clamp(e.selection_start + e.selection_length, selection_start, len(e.data))
	replace_composed_text(n, e.data, selection_start, selection_end)
	update_composition_decorations(n)
}

// The committed text arrives as Before_Input right after this event and replaces the provisional one there; until then the composition
// goes on. Without a text it was cancelled: the provisional text goes away.
@(private = "file")
on_composition_end :: proc(data: rawptr, e: ^dom.Event) {
	n := cast(^Native_Edit_Context)data
	if !n.composing do return
	if len(e.data) > 0 {
		n.awaits_commit = true
		schedule_end(n)
		return
	}
	if !n.abandoned do replace_composed_text(n, {}, 0, 0)
	end_composition(n)
}

// Ends the composition soon, with the text that it has in the document. Not from view events: the end emits some.
@(private = "file")
schedule_end :: proc(n: ^Native_Edit_Context) {
	base.mutable_disposable_set(&n.end_timer, base.disposable_timeout(n, proc(data: rawptr) {
		c := cast(^Native_Edit_Context)data
		cancel_host_composition(c)
		if c.composing do end_composition(c)
	}))
}

@(private = "file")
end_composition :: proc(n: ^Native_Edit_Context) {
	n.composing = false
	n.abandoned = false
	n.awaits_commit = false
	base.mutable_disposable_clear(&n.end_timer)
	set_composed(n, {}, 0)
	set_composition_decorations(n, nil)
	view_controller_composition_end(n.view_controller)
	ec.view_model_on_composition_end(n.ctx.view_model)
}

@(private = "file")
set_composed :: proc(n: ^Native_Edit_Context, text: string16, cursor: int) {
	old := n.composed_text
	n.composed_text = base.text_clone_utf16(text) if len(text) > 0 else {}
	n.composed_cursor = cursor
	n.clause_start, n.clause_end = 0, 0
	base.text_delete_utf16(old)
}

// `_emitTypeEvent` and `_onType`. An empty selection is the new place of the cursor, any other one is the converted part.
@(private = "file")
replace_composed_text :: proc(n: ^Native_Edit_Context, text: string16, selection_start, selection_end: int) {
	previous_length := len(n.composed_text)
	replace_prev_char_cnt := n.composed_cursor
	replace_next_char_cnt := previous_length - n.composed_cursor
	position_delta := 0
	if selection_start == selection_end && (previous_length > 0 || ec.range_is_empty(n.primary_selection.range)) do position_delta = selection_start - len(text)
	cursor := len(text) + position_delta
	is_same := slice.equal(base.text_units(text), base.text_units(n.composed_text)) && cursor == n.composed_cursor

	set_composed(n, text, cursor)
	if selection_end > selection_start do n.clause_start, n.clause_end = selection_start, selection_end
	if is_same do return
	n.is_editing = true
	if replace_prev_char_cnt != 0 || replace_next_char_cnt != 0 || position_delta != 0 {
		view_controller_composition_type(n.view_controller, text, replace_prev_char_cnt, replace_next_char_cnt, position_delta)
	} else {
		view_controller_type(n.view_controller, text)
	}
	n.is_editing = false
}

// Where the composed text of the primary cursor starts in the model. Fails if the text there is another one, e.g. because the editor is
// read-only or because the document or the cursor was changed by something else.
@(private = "file")
get_composition_offset :: proc(n: ^Native_Edit_Context) -> (offset: int, ok: bool) {
	model := n.ctx.view_model.model
	if len(n.composed_text) == 0 || !ec.range_is_empty(n.primary_selection.range) || !ec.text_model_is_valid_range(model, n.primary_selection.range) do return
	offset = ec.text_model_get_offset_at(model, ec.selection_get_position(n.primary_selection)) - n.composed_cursor
	if offset < 0 do return
	range := ec.range_from_positions(ec.text_model_get_position_at(model, offset), ec.text_model_get_position_at(model, offset + len(n.composed_text)))
	text := ec.text_model_get_value_in_range(model, range, .Text_Defined, context.temp_allocator)
	return offset, slice.equal(base.text_units(text), base.text_units(n.composed_text))
}

@(private = "file")
set_composition_decorations :: proc(n: ^Native_Edit_Context, decorations: []ec.Model_Delta_Decoration) {
	old := n.decorations
	n.decorations = ec.text_model_delta_decorations(n.ctx.view_model.model, old, decorations)
	delete(old)
}

// `_handleTextFormatUpdate`: a thick line under the part that is being converted, thin ones under the rest.
@(private = "file")
update_composition_decorations :: proc(n: ^Native_Edit_Context) {
	@(static) primary, secondary: ^ec.Model_Decoration_Options
	if primary == nil {
		context.allocator = runtime.heap_allocator()
		primary = ec.model_decoration_options_register({description = "textFormatDecoration", inline_class_name = "edit-context-composition-primary"})
		secondary = ec.model_decoration_options_register({description = "textFormatDecoration", inline_class_name = "edit-context-composition-secondary"})
	}
	decorations := make([dynamic]ec.Model_Delta_Decoration, 0, 3, context.temp_allocator)
	if offset, ok := get_composition_offset(n); ok {
		add :: proc(decorations: ^[dynamic]ec.Model_Delta_Decoration, model: ^ec.Text_Model, start, end: int, options: ^ec.Model_Decoration_Options) {
			if start >= end do return
			append(decorations, ec.Model_Delta_Decoration{ec.range_from_positions(ec.text_model_get_position_at(model, start), ec.text_model_get_position_at(model, end)), options})
		}
		model := n.ctx.view_model.model
		add(&decorations, model, offset, offset + n.clause_start, secondary)
		add(&decorations, model, offset + n.clause_start, offset + n.clause_end, primary)
		add(&decorations, model, offset + n.clause_end, offset + len(n.composed_text), secondary)
	}
	set_composition_decorations(n, decorations[:])
}

// Makes the input method forget the composition. Its end arrives at once, if the element has the focus.
@(private = "file")
cancel_host_composition :: proc(n: ^Native_Edit_Context) {
	host := &n.dom_node.doc.host
	if n.composing && host.cancel_composition != nil do host.cancel_composition(host.data)
}

// ---- View events

@(private = "file")
on_cursor_state_changed :: proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
	n := cast(^Native_Edit_Context)data
	n.primary_selection = e.model_selections[0] if len(e.model_selections) > 0 else ec.selection_create(1, 1, 1, 1)
	screen_reader_support_on_cursor_state_changed(&n.screen_reader_support, e)
	dom.accessible_changed(n.dom_node, .Selection)
	if n.composing && !n.is_editing && !n.abandoned && len(n.composed_text) > 0 {
		if _, ok := get_composition_offset(n); !ok {
			// The cursor left the composition, e.g. by a click. Upstream moves the selection of the EditContext, which makes the browser
			// commit the text.
			n.abandoned = true
			schedule_end(n)
		}
	}
	return true
}

@(private = "file")
prepare_render :: proc(data: rawptr, ctx: ^Rendering_Context) {
	n := cast(^Native_Edit_Context)data
	screen_reader_support_prepare_render(&n.screen_reader_support, ctx)
	n.visible_range = nil
	n.character_bounds = nil
	if !n.has_focus do return // the bounds are only used while this editor has focus
	converter := n.ctx.view_model.coordinates_converter
	view_selection := converter.convert_model_range_to_view_range(converter.data, n.primary_selection.range)
	if ec.range_is_empty(n.primary_selection.range) {
		n.visible_range = rendering_context_visible_range_for_position(ctx, ec.range_get_start_position(view_selection))
	}

	// `_updateCharacterBounds`, for the only character that the platform asks for
	if !n.composing || n.abandoned do return
	offset, ok := get_composition_offset(n)
	if !ok do return
	model := n.ctx.view_model.model
	start := ec.text_model_get_position_at(model, offset + n.clause_start)
	range := converter.convert_model_range_to_view_range(converter.data, ec.range_create(start.line_number, start.column, start.line_number, start.column + 1))
	layout := n.ctx.view_layout
	options := n.ctx.configuration.options
	box := dom.Box {
		x = f64(options.layout_info.content_left) - ec.view_layout_get_current_scroll_left(layout),
		y = ec.view_layout_get_vertical_offset_for_line_number(layout, range.start_line_number) - ec.view_layout_get_current_scroll_top(layout),
		w = options.font_info.typical_halfwidth_character_width,
		h = ec.view_layout_get_line_height_for_line_number(layout, range.start_line_number),
	}
	if lines := rendering_context_lines_visible_ranges_for_range(ctx, range, true); len(lines) > 0 && len(lines[0].ranges) > 0 {
		box.x += lines[0].ranges[0].left
		box.w = lines[0].ranges[0].width
	}
	n.character_bounds = box
}

@(private = "file")
render :: proc(data: rawptr, ctx: ^Restricted_Rendering_Context) {
	n := cast(^Native_Edit_Context)data
	screen_reader_support_render(&n.screen_reader_support, ctx)
	if !n.has_focus do return

	// `_updateSelectionAndControlBounds`
	box, is_composing := n.character_bounds.?
	if !is_composing {
		layout_info := &n.ctx.configuration.options.layout_info
		layout := n.ctx.view_layout
		converter := n.ctx.view_model.coordinates_converter
		view_selection := converter.convert_model_range_to_view_range(converter.data, n.primary_selection.range)
		start := ec.view_layout_get_vertical_offset_for_line_number(layout, view_selection.start_line_number)
		end := ec.view_layout_get_vertical_offset_after_line_number(layout, view_selection.end_line_number)
		box = {
			x = f64(layout_info.content_left) - ec.view_layout_get_current_scroll_left(layout),
			y = start - ec.view_layout_get_current_scroll_top(layout),
			h = end - start,
		}
		if !ec.range_is_empty(n.primary_selection.range) do box.w = f64(layout_info.width - layout_info.content_left)
		else if visible_range, ok := n.visible_range.?; ok do box.x += visible_range.left
	}
	// Relative to the element, which the screen reader support has just placed
	box.x -= n.screen_reader_support.left
	box.y -= n.screen_reader_support.top
	dom.set_ime_caret(n.dom_node, box)
}
