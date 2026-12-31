// Ported from vscode/src/vs/editor/browser/view/viewController.ts (MIT)
package editor_browser

import "hc:base"
import ui "hc:base_ui"
import ec "hc:editor_common"

Mouse_Dispatch_Data :: struct {
	position:                ec.Position, // in view coordinates
	mouse_column:            int, // the wanted column, also behind the end of the line
	reveal_type:             Navigation_Command_Reveal_Type,
	started_on_line_numbers: bool,
	in_selection_mode:       bool,
	mouse_down_count:        int,
	alt_key:                 bool,
	ctrl_key:                bool,
	meta_key:                bool,
	shift_key:               bool,
	left_button:             bool,
	middle_button:           bool,
	on_injected_text:        bool,
}

// `ICommandDelegate`: how input reaches the commands. Texts are borrowed for the duration of the call.
Command_Delegate :: struct {
	data:              rawptr,
	// nil and "" = not known
	paste:             proc(data: rawptr, text: string16, paste_on_new_line: bool, multicursor_text: []string16, mode: string, is_block: bool),
	type:              proc(data: rawptr, text: string16),
	composition_type:  proc(data: rawptr, text: string16, replace_prev_char_cnt, replace_next_char_cnt, position_delta: int),
	start_composition: proc(data: rawptr),
	end_composition:   proc(data: rawptr),
	cut:               proc(data: rawptr),
}

// Everything is borrowed.
View_Controller :: struct {
	configuration:     ^ec.Editor_Configuration,
	view_model:        ^ec.View_Model,
	user_input_events: ^View_User_Input_Events,
	command_delegate:  Command_Delegate,
}

view_controller_paste :: proc(v: ^View_Controller, text: string16, paste_on_new_line: bool, multicursor_text: []string16, mode: string, is_block: bool) {
	v.command_delegate.paste(v.command_delegate.data, text, paste_on_new_line, multicursor_text, mode, is_block)
}

view_controller_type :: proc(v: ^View_Controller, text: string16) {
	v.command_delegate.type(v.command_delegate.data, text)
}

view_controller_composition_type :: proc(v: ^View_Controller, text: string16, replace_prev_char_cnt, replace_next_char_cnt, position_delta: int) {
	v.command_delegate.composition_type(v.command_delegate.data, text, replace_prev_char_cnt, replace_next_char_cnt, position_delta)
}

view_controller_composition_start :: proc(v: ^View_Controller) {v.command_delegate.start_composition(v.command_delegate.data)}

view_controller_composition_end :: proc(v: ^View_Controller) {v.command_delegate.end_composition(v.command_delegate.data)}

view_controller_cut :: proc(v: ^View_Controller) {v.command_delegate.cut(v.command_delegate.data)}

view_controller_set_selection :: proc(v: ^View_Controller, model_selection: ec.Selection) {
	core_navigation_set_selection(v.view_model, {source = "keyboard", selection = model_selection})
}

@(private = "file")
validate_view_column :: proc(v: ^View_Controller, view_position: ec.Position) -> ec.Position {
	return {view_position.line_number, max(view_position.column, ec.view_model_get_line_min_column(v.view_model, view_position.line_number))}
}

@(private = "file")
has_multicursor_modifier :: proc(v: ^View_Controller, data: Mouse_Dispatch_Data) -> bool {
	switch v.configuration.options.multi_cursor_modifier {
	case .Alt_Key: return data.alt_key
	case .Ctrl_Key: return data.ctrl_key
	case .Meta_Key: return data.meta_key
	}
	return false
}

@(private = "file")
has_non_multicursor_modifier :: proc(v: ^View_Controller, data: Mouse_Dispatch_Data) -> bool {
	switch v.configuration.options.multi_cursor_modifier {
	case .Alt_Key: return data.ctrl_key || data.meta_key
	case .Ctrl_Key: return data.alt_key || data.meta_key
	case .Meta_Key: return data.ctrl_key || data.alt_key
	}
	return false
}

// The text inside brackets, if the position is right after an opening bracket or right before a closing one.
@(private = "file")
try_select_bracket_content :: proc(model: ^ec.Text_Model, pos: ec.Position) -> (selection: ec.Selection, ok: bool) {
	if pos.column > 1 {
		pair, found := ec.bracket_pairs_text_model_part_match_bracket(model.bracket_pairs, {pos.line_number, pos.column - 1})
		if found && ec.range_get_end_position(pair[0]) == pos {
			return ec.selection_from_positions(ec.range_get_end_position(pair[0]), ec.range_get_start_position(pair[1])), true
		}
	}
	if pos.column <= ec.text_model_get_line_max_column(model, pos.line_number) {
		pair, found := ec.bracket_pairs_text_model_part_match_bracket(model.bracket_pairs, pos)
		if found && ec.range_get_start_position(pair[1]) == pos {
			return ec.selection_from_positions(ec.range_get_end_position(pair[0]), ec.range_get_start_position(pair[1])), true
		}
	}
	return
}

// The text inside a string, if the position is right after the opening quote or right before the closing one.
@(private = "file")
try_select_string_content :: proc(model: ^ec.Text_Model, pos: ec.Position) -> (selection: ec.Selection, ok: bool) {
	line_number, column := pos.line_number, pos.column
	tokenization := model.tokenization

	if !ec.tokenization_text_model_part_has_accurate_tokens_for_line(tokenization, line_number) {
		if !ec.tokenization_text_model_part_is_cheap_to_tokenize(tokenization, line_number) do return
		ec.tokenization_text_model_part_force_tokenization(tokenization, line_number)
	}

	// Expand to the run of string tokens around the click.
	line_tokens := ec.tokenization_text_model_part_get_line_tokens(tokenization, line_number)
	start_index := ec.line_tokens_find_token_index_at_offset(line_tokens, column - 1)
	end_index := start_index
	for start_index > 0 && ec.line_tokens_get_standard_token_type(line_tokens, start_index - 1) == .String do start_index -= 1
	for end_index + 1 < ec.line_tokens_get_count(line_tokens) && ec.line_tokens_get_standard_token_type(line_tokens, end_index + 1) == .String do end_index += 1

	// The click must be after the opening or before the closing quote.
	token_start := ec.line_tokens_get_start_offset(line_tokens, start_index)
	token_end := ec.line_tokens_get_end_offset(line_tokens, end_index)
	if column != token_start + 2 && column != token_end do return

	// The token must look like a complete string.
	line_content := ec.text_model_get_line_content(model, line_number)
	if token_start >= len(line_content) || token_end < 1 || token_end > len(line_content) do return
	first_char := line_content[token_start]
	if first_char != '"' && first_char != '\'' && first_char != '`' do return
	if line_content[token_end - 1] != first_char do return
	if token_end - 1 > token_start + 1 && base.contains_rtl(line_content[token_start + 1:token_end - 1]) do return

	return ec.selection_create(line_number, token_start + 2, line_number, token_end), true
}

view_controller_dispatch_mouse :: proc(v: ^View_Controller, data: Mouse_Dispatch_Data) {
	options := v.configuration.options
	selection_clipboard_is_on := base.IS_LINUX && options.selection_clipboard
	if data.middle_button && !selection_clipboard_is_on {
		// scroll_on_middle_click is handled by a contribution
		if !options.scroll_on_middle_click do column_select(v, data.position, data.mouse_column, data.in_selection_mode)
	} else if data.started_on_line_numbers {
		// If the dragging started on the gutter, then operations work on the entire line
		if has_multicursor_modifier(v, data) {
			if data.in_selection_mode do core_navigation_last_cursor_line_select(v.view_model, usual_args(v, data.position, data.reveal_type))
			else do create_cursor(v, data.position, true)
		} else {
			line_select(v, data)
		}
	} else if data.mouse_down_count >= 4 {
		core_navigation_select_all(v.view_model, {source = "mouse"})
	} else if data.mouse_down_count == 3 {
		if has_multicursor_modifier(v, data) {
			args := usual_args(v, data.position, data.reveal_type)
			if data.in_selection_mode do core_navigation_last_cursor_line_select_drag(v.view_model, args)
			else do core_navigation_last_cursor_line_select(v.view_model, args)
		} else {
			line_select(v, data)
		}
	} else if data.mouse_down_count == 2 {
		if data.on_injected_text do return
		if has_multicursor_modifier(v, data) {
			core_navigation_last_cursor_word_select(v.view_model, usual_args(v, data.position, data.reveal_type))
		} else if data.in_selection_mode {
			core_navigation_word_select_drag(v.view_model, usual_args(v, data.position, data.reveal_type))
		} else {
			selection: ec.Selection
			found := false
			if options.double_click_selects_block {
				model := v.view_model.model
				model_pos := to_model_position(v, data.position)
				selection, found = try_select_bracket_content(model, model_pos)
				if !found do selection, found = try_select_string_content(model, model_pos)
			}
			if found do core_navigation_set_selection(v.view_model, {source = "mouse", selection = selection})
			else do core_navigation_word_select(v.view_model, usual_args(v, data.position, data.reveal_type))
		}
	} else if has_multicursor_modifier(v, data) {
		// Do multi-cursor operations only when purely alt is pressed
		if has_non_multicursor_modifier(v, data) do return
		if data.shift_key do column_select(v, data.position, data.mouse_column, true)
		else if data.in_selection_mode do core_navigation_last_cursor_move_to_select(v.view_model, usual_args(v, data.position, data.reveal_type))
		else do create_cursor(v, data.position, false)
	} else if data.in_selection_mode {
		if data.alt_key || options.column_selection do column_select(v, data.position, data.mouse_column, true)
		else do core_navigation_move_to_select(v.view_model, usual_args(v, data.position, data.reveal_type))
	} else {
		view_controller_move_to(v, data.position, data.reveal_type)
	}
}

@(private = "file")
usual_args :: proc(v: ^View_Controller, view_position: ec.Position, reveal_type: Navigation_Command_Reveal_Type) -> Move_Command_Options {
	validated := validate_view_column(v, view_position)
	return {
		source = "mouse",
		position = to_model_position(v, validated),
		view_position = validated,
		reveal_type = reveal_type,
	}
}

view_controller_move_to :: proc(v: ^View_Controller, view_position: ec.Position, reveal_type: Navigation_Command_Reveal_Type) {
	core_navigation_move_to(v.view_model, usual_args(v, view_position, reveal_type))
}

@(private = "file")
line_select :: proc(v: ^View_Controller, data: Mouse_Dispatch_Data) {
	args := usual_args(v, data.position, data.reveal_type)
	if data.in_selection_mode do core_navigation_line_select_drag(v.view_model, args)
	else do core_navigation_line_select(v.view_model, args)
}

@(private = "file")
column_select :: proc(v: ^View_Controller, view_position: ec.Position, mouse_column: int, do_column_select: bool) {
	validated := validate_view_column(v, view_position)
	core_navigation_column_select(v.view_model, {
		source = "mouse",
		position = to_model_position(v, validated),
		view_position = validated,
		mouse_column = mouse_column,
		do_column_select = do_column_select,
	})
}

@(private = "file")
create_cursor :: proc(v: ^View_Controller, view_position: ec.Position, whole_line: bool) {
	validated := validate_view_column(v, view_position)
	core_navigation_create_cursor(v.view_model, {
		source = "mouse",
		position = to_model_position(v, validated),
		view_position = validated,
		whole_line = whole_line,
	})
}

@(private = "file")
to_model_position :: proc(v: ^View_Controller, view_position: ec.Position) -> ec.Position {
	c := v.view_model.coordinates_converter
	return c.convert_view_position_to_model_position(c.data, view_position)
}

// ----------------------
// The view gives these events in view coordinates.

view_controller_emit_key_down :: proc(v: ^View_Controller, e: ^ui.Standard_Keyboard_Event) {view_user_input_events_emit_key_down(v.user_input_events, e)}

view_controller_emit_key_up :: proc(v: ^View_Controller, e: ^ui.Standard_Keyboard_Event) {view_user_input_events_emit_key_up(v.user_input_events, e)}

view_controller_emit_context_menu :: proc(v: ^View_Controller, e: Editor_Mouse_Event) {view_user_input_events_emit_context_menu(v.user_input_events, e)}

view_controller_emit_mouse_move :: proc(v: ^View_Controller, e: Editor_Mouse_Event) {view_user_input_events_emit_mouse_move(v.user_input_events, e)}

view_controller_emit_mouse_leave :: proc(v: ^View_Controller, e: Partial_Editor_Mouse_Event) {view_user_input_events_emit_mouse_leave(v.user_input_events, e)}

view_controller_emit_mouse_up :: proc(v: ^View_Controller, e: Editor_Mouse_Event) {view_user_input_events_emit_mouse_up(v.user_input_events, e)}

view_controller_emit_mouse_selection_end :: proc(v: ^View_Controller) {view_user_input_events_emit_mouse_selection_end(v.user_input_events)}

view_controller_emit_mouse_down :: proc(v: ^View_Controller, e: Editor_Mouse_Event) {view_user_input_events_emit_mouse_down(v.user_input_events, e)}

view_controller_emit_mouse_drag :: proc(v: ^View_Controller, e: Editor_Mouse_Event) {view_user_input_events_emit_mouse_drag(v.user_input_events, e)}

view_controller_emit_mouse_drop :: proc(v: ^View_Controller, e: Partial_Editor_Mouse_Event) {view_user_input_events_emit_mouse_drop(v.user_input_events, e)}

view_controller_emit_mouse_drop_canceled :: proc(v: ^View_Controller) {view_user_input_events_emit_mouse_drop_canceled(v.user_input_events)}

view_controller_emit_mouse_wheel :: proc(v: ^View_Controller, e: ^ui.Standard_Wheel_Event) {view_user_input_events_emit_mouse_wheel(v.user_input_events, e)}
