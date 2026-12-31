// Ported from vscode/src/vs/editor/common/commands/shiftCommand.ts (MIT)
package editor_common

import "base:runtime"
import "hc:base"

Shift_Command_Opts :: struct {
	is_unshift:     bool,
	tab_size:       int,
	indent_size:    int,
	insert_spaces:  bool,
	use_tab_stops:  bool,
	auto_indent:    Editor_Auto_Indent_Strategy,
}

@(private = "file")
Shift_Command :: struct {
	opts:                                     Shift_Command_Opts,
	selection:                                Selection,
	language_configuration_service:           ^Language_Configuration_Service,
	selection_id:                             string,
	use_last_edit_range_for_cursor_end_position: bool,
	selection_start_column_stays_put:         bool,
	allocator:                                runtime.Allocator,
}

shift_command_create :: proc(
	range: Selection,
	opts: Shift_Command_Opts,
	language_configuration_service: ^Language_Configuration_Service,
) -> I_Command {
	command := new(Shift_Command)
	command.opts = opts
	command.selection = range
	command.language_configuration_service = language_configuration_service
	command.allocator = context.allocator
	return {
		data = command,
		get_edit_operations = get_edit_operations,
		compute_cursor_state = compute_cursor_state,
		destroy = proc(data: rawptr) {
			c := (^Shift_Command)(data)
			free(c, c.allocator)
		},
	}
}

@(private = "file")
repeat :: proc(unit: u16, count: int, allocator: runtime.Allocator) -> string16 {
	units := make([]u16, max(0, count), allocator)
	for &u in units do u = unit
	return string16(units)
}

// The indentation of the line with the content at `column` moved to the previous tab stop. Owned by the caller.
shift_command_unshift_indent :: proc(
	line: string16,
	column, tab_size, indent_size: int,
	insert_spaces: bool,
	allocator := context.allocator,
) -> string16 {
	// Determine the visible column where the content starts
	content_start := cursor_columns_visible_column_from_column(line, column, tab_size)
	// The tab stop is a multiple of the indent
	if insert_spaces do return repeat(' ', cursor_columns_prev_indent_tab_stop(content_start, indent_size), allocator)
	return repeat('\t', cursor_columns_prev_render_tab_stop(content_start, tab_size) / tab_size, allocator)
}

// Like shift_command_unshift_indent, to the next tab stop.
shift_command_shift_indent :: proc(
	line: string16,
	column, tab_size, indent_size: int,
	insert_spaces: bool,
	allocator := context.allocator,
) -> string16 {
	content_start := cursor_columns_visible_column_from_column(line, column, tab_size)
	if insert_spaces do return repeat(' ', cursor_columns_next_indent_tab_stop(content_start, indent_size), allocator)
	return repeat('\t', cursor_columns_next_render_tab_stop(content_start, tab_size) / tab_size, allocator)
}

@(private = "file")
add :: proc(c: ^Shift_Command, builder: Edit_Operation_Builder, line_number, end_column: int, text: string16) {
	range := Range{line_number, 1, line_number, end_column}
	if c.use_last_edit_range_for_cursor_end_position do builder.add_tracked_edit_operation(builder.data, range, text, false)
	else do builder.add_edit_operation(builder.data, range, text, false)
}

@(private = "file")
get_edit_operations :: proc(data: rawptr, model: ^Text_Model, builder: Edit_Operation_Builder) {
	c := (^Shift_Command)(data)
	opts := c.opts
	start_line, end_line := c.selection.start_line_number, c.selection.end_line_number
	if c.selection.end_column == 1 && start_line != end_line do end_line -= 1
	should_indent_empty_lines := start_line == end_line
	selection_is_empty := range_is_empty(c.selection)

	// if indenting or outdenting on a whitespace only line
	if selection_is_empty {
		if opts.use_tab_stops {
			line := text_model_get_line_content(model, start_line)
			if len(base.text_trim(line)) == 0 do c.use_last_edit_range_for_cursor_end_position = true
		} else if !opts.is_unshift && text_model_get_line_length(model, start_line) == 0 {
			c.use_last_edit_range_for_cursor_end_position = true
		}
	}

	one_indent := opts.insert_spaces ? repeat(' ', opts.indent_size, context.temp_allocator) : "\t"
	// keep track of previous line's "miss-alignment"
	previous_line_extra_spaces, extra_spaces := 0, 0
	for line_number := start_line; line_number <= end_line; line_number += 1 {
		previous_line_extra_spaces = extra_spaces
		extra_spaces = 0
		line_text := text_model_get_line_content(model, line_number)
		indentation_end_index := base.first_non_whitespace_index(line_text)

		// empty line or line with no leading whitespace => nothing to do
		if opts.is_unshift && (len(line_text) == 0 || indentation_end_index == 0) do continue
		// do not indent empty lines => nothing to do
		if !should_indent_empty_lines && !opts.is_unshift && len(line_text) == 0 do continue
		// the entire line is whitespace
		if indentation_end_index == -1 do indentation_end_index = len(line_text)

		if !opts.use_tab_stops {
			if opts.is_unshift {
				indentation_end_index = min(indentation_end_index, opts.indent_size)
				for i in 0 ..< indentation_end_index {
					if base.text_char_code_at(line_text, i) == '\t' {
						indentation_end_index = i + 1
						break
					}
				}
				add(c, builder, line_number, indentation_end_index + 1, "")
			} else {
				add(c, builder, line_number, 1, one_indent)
				// Force the start column to stay put because we're inserting after it
				if line_number == start_line && !selection_is_empty do c.selection_start_column_stays_put = c.selection.start_column == 1
			}
			continue
		}

		if line_number > 1 {
			content_start := cursor_columns_visible_column_from_column(line_text, indentation_end_index + 1, opts.tab_size)
			// The current line is "miss-aligned", so let's see if this is expected...
			// This can only happen when it has trailing commas in the indent
			if content_start % opts.indent_size != 0 &&
			   tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, line_number - 1) {
				at := range_from_positions({line_number - 1, text_model_get_line_max_column(model, line_number - 1)})
				action, ok := get_enter_action(opts.auto_indent, model, at, c.language_configuration_service)
				if ok {
					extra_spaces = previous_line_extra_spaces
					for unit in base.text_units(action.append_text) {
						if extra_spaces >= opts.indent_size || unit != ' ' do break
						extra_spaces += 1
					}
					if action.remove_text != 0 do extra_spaces = max(0, extra_spaces - action.remove_text)

					// Act as if the extra spaces are not part of the indentation
					for _ in 0 ..< extra_spaces {
						if indentation_end_index == 0 || base.text_char_code_at(line_text, indentation_end_index - 1) != ' ' do break
						indentation_end_index -= 1
					}
				}
			}
		}

		// line with no leading whitespace => nothing to do
		if opts.is_unshift && indentation_end_index == 0 do continue

		shift := opts.is_unshift ? shift_command_unshift_indent : shift_command_shift_indent
		desired_indent := shift(
			line_text,
			indentation_end_index + 1,
			opts.tab_size,
			opts.indent_size,
			opts.insert_spaces,
			context.temp_allocator,
		)
		add(c, builder, line_number, indentation_end_index + 1, desired_indent)
		if line_number == start_line && !selection_is_empty {
			// Force the start column to stay put because we're inserting after it
			c.selection_start_column_stays_put = c.selection.start_column <= indentation_end_index + 1
		}
	}

	c.selection_id = builder.track_selection(builder.data, c.selection, nil)
}

@(private = "file")
compute_cursor_state :: proc(data: rawptr, model: ^Text_Model, helper: Cursor_State_Computer_Data) -> Selection {
	c := (^Shift_Command)(data)
	if c.use_last_edit_range_for_cursor_end_position {
		inverse := helper.get_inverse_edit_operations(helper.data)
		// Upstream fails if there was nothing to edit; then the cursor stays
		if len(inverse) > 0 do return selection_from_positions(range_get_end_position(inverse[0].range))
	}
	result := helper.get_tracked_selection(helper.data, c.selection_id)
	if !c.selection_start_column_stays_put do return result

	// The selection start should not move
	if result.start_column <= c.selection.start_column do return result
	start := Position{result.start_line_number, c.selection.start_column}
	end := range_get_end_position(result)
	if selection_get_direction(result) == .LTR do return selection_from_positions(start, end)
	return selection_from_positions(end, start)
}
