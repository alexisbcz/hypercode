// Ported from vscode/src/vs/editor/contrib/quickAccess/browser/gotoLineQuickAccess.ts (MIT)
package editor_contrib

import "core:fmt"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

GO_TO_LINE_PREFIX :: ":"
GO_TO_OFFSET_PREFIX :: "::"
@(private = "file")
ZERO_BASED_OFFSET_STORAGE_KEY :: "gotoLine.useZeroBasedOffset"
@(private = "file")
NO_EDITOR :: "Open a text editor first to go to a line or an offset."

// Goes to a line, or with "::" to an offset. The owner sets `services` and the editor access, then calls
// goto_line_quick_access_init. Make the provider with editor_navigation_quick_access_provider.
Goto_Line_Quick_Access :: struct {
	using navigation: Editor_Navigation_Quick_Access, // first field
}

goto_line_quick_access_init :: proc(p: ^Goto_Line_Quick_Access) {
	p.can_accept_in_background = true
	p.provide_with_text_editor = provide_with_text_editor
	p.provide_without_text_editor = provide_without_text_editor
}

@(private = "file")
Goto_Line_Item :: struct {
	using item: pui.Quick_Pick_Item, // first field; owns its texts
	position:   Maybe(ec.Position),
}

@(private = "file")
set_item :: proc(picker: ^pui.Quick_Pick, label, aria_label: string, position: Maybe(ec.Position)) {
	item := new(Goto_Line_Item, lf_heap())
	item.label = base.string_to_utf16(label, lf_heap())
	item.aria_label = lf_clone(aria_label)
	item.position = position
	pui.quick_pick_set_items(picker, {item}, nil, proc(_: rawptr, items: []^pui.Quick_Pick_Item) {
		for item in items {
			lf_delete16(item.label)
			lf_delete(item.aria_label)
			free(item, lf_heap())
		}
	})
}

@(private = "file")
provide_without_text_editor :: proc(_: ^Editor_Navigation_Quick_Access, picker: ^pui.Quick_Pick, _: base.Cancellation_Token) -> base.Disposable {
	picker.aria_label = NO_EDITOR
	set_item(picker, NO_EDITOR, "", nil)
	return {}
}

@(private = "file")
Line_Session :: struct {
	ctx:              ^Quick_Access_Text_Editor_Context,
	picker:           ^pui.Quick_Pick,
	offset_button:    pui.Quick_Input_Button,
	buttons:          [1]^pui.Quick_Input_Button,
	has_button:       bool,
	restore_relative: bool, // the line numbers
	store:            base.Disposable_Store,
}

@(private = "file")
set_line_numbers :: proc(editor: ^eb.Code_Editor, value: string) {
	options: ec.Editor_Options
	options.values[.Line_Numbers] = value
	eb.code_editor_update_options(editor, &options)
}

@(private = "file")
provide_with_text_editor :: proc(p: ^Editor_Navigation_Quick_Access, ctx: ^Quick_Access_Text_Editor_Context, picker: ^pui.Quick_Pick, _: base.Cancellation_Token, _: ^pui.Quick_Access_Run_Options) -> base.Disposable {
	s := new(Line_Session, lf_heap())
	s.ctx, s.picker = ctx, picker
	s.store.items.allocator = lf_heap()

	// Set initial ariaLabel for screen readers
	picker.aria_label = "Go to line. Type a line number, optionally followed by colon and column number."

	// Goto line once picked
	base.store_add(&s.store, base.subscribe(&picker.on_did_accept, s, proc(data: rawptr, event: pui.Quick_Pick_Accept_Event) {
		s := cast(^Line_Session)data
		if len(s.picker.selected_items) == 0 do return
		position, ok := (cast(^Goto_Line_Item)s.picker.selected_items[0]).position.?
		if !ok do return
		picker := s.picker
		navigation_goto(s.ctx, {range = ec.range_from_positions(position), key_mods = pui.quick_pick_key_mods(picker), preserve_focus = event.in_background})
		if !event.in_background do pui.quick_input_hide(picker)
	}))

	// Add a toggle to switch between 1- and 0-based offsets.
	s.offset_button = {
		icon_class = "codicon codicon-index-zero",
		tooltip    = "Toggle Zero-Based Offset",
		location   = .Input,
		is_toggle  = true,
		checked    = use_zero_based_offset(p),
	}
	s.buttons = {&s.offset_button}
	base.store_add(&s.store, base.subscribe(&picker.on_did_trigger_button, s, proc(data: rawptr, button: ^pui.Quick_Input_Button) {
		s := cast(^Line_Session)data
		if button != &s.offset_button do return
		if storage := s.ctx.p.services.storage; storage != nil {
			platform.storage_service_store(storage, ZERO_BASED_OFFSET_STORAGE_KEY, button.checked, .Application, .User)
		}
		update(s)
	}))

	// React to picker changes
	update(s)
	base.store_add(&s.store, base.subscribe(&picker.on_did_change_value, s, proc(data: rawptr, _: string) {update(cast(^Line_Session)data)}))

	// Adjust line number visibility as needed
	if eb.code_editor_get_options(ctx.editor).line_numbers.render_type == .Relative {
		s.restore_relative = true
		set_line_numbers(ctx.editor, "on")
	}

	return base.to_disposable(s, proc(data: rawptr) {
		s := cast(^Line_Session)data
		base.store_destroy(&s.store)
		if s.restore_relative && s.ctx.editor != nil do set_line_numbers(s.ctx.editor, "relative")
		if s.has_button do pui.quick_input_set_buttons(s.picker, nil)
		lf_free_later(s)
	})
}

@(private = "file")
use_zero_based_offset :: proc(p: ^Editor_Navigation_Quick_Access) -> bool {
	return p.services.storage != nil && platform.storage_service_get_boolean(p.services.storage, ZERO_BASED_OFFSET_STORAGE_KEY, .Application, false)
}

@(private = "file")
update :: proc(s: ^Line_Session) {
	text := base.text_trim(s.picker.value)
	where_ := goto_line_quick_access_parse_position(s.ctx.p, s.ctx.editor, text[min(len(GO_TO_LINE_PREFIX), len(text)):])

	// Show toggle only when input text starts with '::'.
	if where_.in_offset_mode != s.has_button {
		s.has_button = where_.in_offset_mode
		pui.quick_input_set_buttons(s.picker, s.buttons[:] if s.has_button else nil)
	}

	position, ok := where_.position.?
	aria_label := where_.label
	if ok do aria_label = fmt.tprintf("Go to line %d, column %d. Press Enter to navigate.", position.line_number, position.column)
	set_item(s.picker, where_.label, aria_label, where_.position)

	// Clear decorations for invalid range
	if !ok {
		editor_navigation_quick_access_clear_decorations(s.ctx)
		return
	}
	range := ec.range_from_positions(position)
	eb.code_editor_reveal_range_in_center(s.ctx.editor, range, .Smooth)
	editor_navigation_quick_access_add_decorations(s.ctx, range)
}

Goto_Line_Position :: struct {
	position:       Maybe(ec.Position), // nil: there is nowhere to go yet
	in_offset_mode: bool,
	label:          string, // temp allocator
}

// JavaScript's parseInt
@(private = "file")
parse_int :: proc(source: string) -> (value: int, ok: bool) {
	text := strings.trim_left_space(source)
	negative := strings.has_prefix(text, "-")
	if negative || strings.has_prefix(text, "+") do text = text[1:]
	for c in text {
		if c < '0' || c > '9' do break
		value = min(value * 10 + int(c - '0'), 1 << 53)
		ok = true
	}
	return -value if negative else value, ok
}

// The text behind the prefix.
goto_line_quick_access_parse_position :: proc(p: ^Editor_Navigation_Quick_Access, editor: ^eb.Code_Editor, value: string) -> (result: Goto_Line_Position) {
	model := eb.code_editor_get_model(editor) if editor != nil else nil
	if model == nil do return {label = NO_EDITOR}
	tab_size := ec.text_model_get_options(model).tab_size

	// Support ::<offset> notation to navigate to a specific offset in the model.
	if strings.has_prefix(value, ":") {
		result.in_offset_mode = true
		zero_based := use_zero_based_offset(p)
		max_offset := ec.text_model_get_value_length(model)
		offset, ok := parse_int(value[1:])
		if !ok {
			// No valid offset specified.
			result.label = fmt.tprintf("Type a character position to go to (from 0 to %d).", max_offset - 1) if zero_based else fmt.tprintf("Type a character position to go to (from 1 to %d).", max_offset)
			return
		}
		reverse := offset < 0
		// Convert 1-based offset to model's 0-based.
		if !zero_based do offset -= 1 if offset > 0 else -1 if offset < 0 else 0
		// Offset from the end of the buffer
		if reverse do offset += max_offset

		position := ec.text_model_get_position_at(model, offset)
		line := ec.text_model_get_line_content(model, position.line_number)
		result.position = position
		result.label = fmt.tprintf("Press 'Enter' to go to line %d at column %d.", position.line_number, ec.cursor_columns_visible_column_from_column(line, position.column, tab_size) + 1)
		return
	}

	// Support line-col formats of `line,col`, `line:col`, `line#col`
	first, second := value, ""
	has_second := false
	if i := strings.index_any(value, ",:#"); i >= 0 {
		first, second, has_second = value[:i], value[i + 1:], true
	}
	max_line := ec.text_model_get_line_count(model)
	line_number, has_line := parse_int(first)
	if !has_line do return {label = fmt.tprintf("Type a line number to go to (from 1 to %d).", max_line)}

	// Handle negative line numbers and clip to valid range.
	if line_number < 0 do line_number += max_line + 1
	line_number = clamp(line_number, 1, max_line)

	// Treat column number as visible column
	line := ec.text_model_get_line_content(model, line_number)
	max_column := ec.cursor_columns_visible_column_from_column(line, ec.text_model_get_line_max_column(model, line_number), tab_size) + 1
	column, has_column := parse_int(second)
	if !has_column {
		result.position = ec.Position{line_number, 1}
		result.label = fmt.tprintf("Press 'Enter' to go to line %d or enter a column number (from 1 to %d).", line_number, max_column) if has_second else fmt.tprintf("Press 'Enter' to go to line %d or enter colon : to add a column number.", line_number)
		return
	}

	// Handle negative column numbers and clip to valid range.
	if column < 0 do column += max_column
	column = clamp(column, 1, max_column)
	result.position = ec.Position{line_number, ec.cursor_columns_column_from_visible_column(line, column - 1, tab_size)}
	result.label = fmt.tprintf("Press 'Enter' to go to line %d at column %d.", line_number, column)
	return
}
