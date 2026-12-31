// Ported from vscode/src/vs/editor/contrib/linesOperations/browser/{copyLinesCommand.ts,moveLinesCommand.ts,sortLinesCommand.ts} (MIT)
package editor_contrib

import "core:slice"
import "hc:base"
import ec "hc:editor_common"

@(private = "file")
Copy_Lines_Command :: struct {
	selection:               ec.Selection,
	is_copying_down:         bool,
	noop:                    bool,
	selection_id:            string, // borrowed from the builder
	start_line_number_delta: int,
	end_line_number_delta:   int,
}

copy_lines_command_create :: proc(selection: ec.Selection, is_copying_down: bool, noop := false) -> ec.I_Command {
	c := new(Copy_Lines_Command, editing_heap())
	c.selection, c.is_copying_down, c.noop = selection, is_copying_down, noop
	return {
		data                 = c,
		get_edit_operations  = copy_lines_edits,
		compute_cursor_state = copy_lines_cursor,
		destroy              = proc(data: rawptr) {free(data, editing_heap())},
	}
}

// Without the last line if only its line break is selected.
@(private = "file")
without_empty_last_line :: proc(model: ^ec.Text_Model, s: ec.Selection) -> (result: ec.Selection, changed: bool) {
	if s.start_line_number < s.end_line_number && s.end_column == 1 {
		return ec.selection_set_end_position(s, s.end_line_number - 1, ec.text_model_get_line_max_column(model, s.end_line_number - 1)), true
	}
	return s, false
}

@(private = "file")
end_of_line :: proc(model: ^ec.Text_Model, line_number: int) -> ec.Range {
	column := ec.text_model_get_line_max_column(model, line_number)
	return {line_number, column, line_number, column}
}

@(private = "file")
copy_lines_edits :: proc(data: rawptr, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
	c := cast(^Copy_Lines_Command)data
	c.start_line_number_delta, c.end_line_number_delta = 0, 0
	s, changed := without_empty_last_line(model, c.selection)
	if changed do c.end_line_number_delta = 1

	lines := make([dynamic]string16, context.temp_allocator)
	for i in s.start_line_number ..= s.end_line_number {
		append(&lines, base.text_clone(ec.text_model_get_line_content(model, i), context.temp_allocator))
	}
	source_text := editing_join_lines(lines[:])
	if len(source_text) == 0 && c.is_copying_down {
		// Duplicating empty line
		c.start_line_number_delta += 1
		c.end_line_number_delta += 1
	}
	if c.noop {
		end := end_of_line(model, s.end_line_number)
		end.end_line_number, end.end_column = s.end_line_number + 1, 1
		builder.add_edit_operation(builder.data, end, "" if s.end_line_number == ec.text_model_get_line_count(model) else "\n", false)
	} else if !c.is_copying_down {
		builder.add_edit_operation(builder.data, end_of_line(model, s.end_line_number), editing_concat("\n", source_text), false)
	} else {
		builder.add_edit_operation(builder.data, {s.start_line_number, 1, s.start_line_number, 1}, editing_concat(source_text, "\n"), false)
	}
	c.selection_id = builder.track_selection(builder.data, s, nil)
}

@(private = "file")
copy_lines_cursor :: proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
	c := cast(^Copy_Lines_Command)data
	result := helper.get_tracked_selection(helper.data, c.selection_id)
	if c.start_line_number_delta == 0 && c.end_line_number_delta == 0 do return result
	range := result.range
	if c.start_line_number_delta != 0 {
		range.start_line_number += c.start_line_number_delta
		range.start_column = 1
	}
	if c.end_line_number_delta != 0 {
		range.end_line_number += c.end_line_number_delta
		range.end_column = 1
	}
	return ec.selection_from_range(range, ec.selection_get_direction(c.selection))
}

@(private = "file")
Move_Lines_Command :: struct {
	selection:                      ec.Selection,
	is_moving_down:                 bool,
	auto_indent:                    ec.Editor_Auto_Indent_Strategy,
	service:                        ^ec.Language_Configuration_Service,
	selection_id:                   string, // borrowed from the builder
	move_end_position_down:         bool,
	move_end_line_selection_shrink: bool,
	// For the indent converter
	tab_size:                       int,
	indent_size:                    int,
	insert_spaces:                  bool,
}

move_lines_command_create :: proc(
	selection: ec.Selection,
	is_moving_down: bool,
	auto_indent: ec.Editor_Auto_Indent_Strategy,
	service: ^ec.Language_Configuration_Service,
) -> ec.I_Command {
	c := new(Move_Lines_Command, editing_heap())
	c.selection, c.is_moving_down, c.auto_indent, c.service = selection, is_moving_down, auto_indent, service
	return {
		data                 = c,
		get_edit_operations  = move_lines_edits,
		compute_cursor_state = move_lines_cursor,
		destroy              = proc(data: rawptr) {free(data, editing_heap())},
	}
}

// The model as it looks after the move.
@(private = "file")
Moved_Model :: struct {
	model:           ^ec.Text_Model,
	from, to:        int, // line `from` is line `to` of the model
	shifted:         [2]int, // these lines are one line further down; {0, 0} = none
	content:         Maybe(string16), // of line `from`
}

@(private = "file")
moved_line :: proc(m: ^Moved_Model, line_number: int) -> int {
	if line_number == m.from do return m.to
	if m.shifted[0] > 0 && line_number >= m.shifted[0] && line_number <= m.shifted[1] do return line_number - 1
	return line_number
}

@(private = "file")
moved_virtual_model :: proc(m: ^Moved_Model) -> ec.Virtual_Model {
	return {
		data = m,
		get_line_tokens = proc(data: rawptr, line_number: int) -> ec.View_Line_Tokens {
			m := cast(^Moved_Model)data
			inner := ec.virtual_model_from_text_model(m.model)
			return inner.get_line_tokens(inner.data, moved_line(m, line_number))
		},
		get_language_id = proc(data: rawptr) -> string {return ec.text_model_get_language_id((cast(^Moved_Model)data).model)},
		get_language_id_at_position = proc(data: rawptr, line_number, column: int) -> string {
			return ec.text_model_get_language_id_at_position((cast(^Moved_Model)data).model, line_number, column)
		},
		get_line_content = proc(data: rawptr, line_number: int) -> string16 {
			m := cast(^Moved_Model)data
			if content, ok := m.content.?; ok && line_number == m.from do return content
			return ec.text_model_get_line_content(m.model, moved_line(m, line_number))
		},
	}
}

@(private = "file")
converter_of :: proc(c: ^Move_Lines_Command) -> ec.Indent_Converter {
	return {
		data = c,
		shift_indent = proc(data: rawptr, indentation: string16) -> string16 {
			c := cast(^Move_Lines_Command)data
			return ec.shift_command_shift_indent(indentation, len(indentation) + 1, c.tab_size, c.indent_size, c.insert_spaces, context.temp_allocator)
		},
		unshift_indent = proc(data: rawptr, indentation: string16) -> string16 {
			c := cast(^Move_Lines_Command)data
			return ec.shift_command_unshift_indent(indentation, len(indentation) + 1, c.tab_size, c.indent_size, c.insert_spaces, context.temp_allocator)
		},
	}
}

@(private = "file")
spaces_of_line :: proc(c: ^Move_Lines_Command, model: ^ec.Text_Model, line_number: int) -> int {
	return editing_get_space_count(base.get_leading_whitespace(ec.text_model_get_line_content(model, line_number)), c.tab_size)
}

@(private = "file")
move_lines_edits :: proc(data: rawptr, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
	c := cast(^Move_Lines_Command)data
	line_count := ec.text_model_get_line_count(model)
	if (c.is_moving_down && c.selection.end_line_number == line_count) || (!c.is_moving_down && c.selection.start_line_number == 1) {
		c.selection_id = builder.track_selection(builder.data, c.selection, nil)
		return
	}
	s: ec.Selection
	s, c.move_end_position_down = without_empty_last_line(model, c.selection)
	options := ec.text_model_get_options(model)
	c.tab_size, c.indent_size, c.insert_spaces = options.tab_size, options.indent_size, options.insert_spaces

	if s.start_line_number == s.end_line_number && ec.text_model_get_line_max_column(model, s.start_line_number) == 1 {
		// Current line is empty
		line_number := s.start_line_number
		other := line_number + 1 if c.is_moving_down else line_number - 1
		if ec.text_model_get_line_max_column(model, other) == 1 {
			// Other line number is empty too, so no editing is needed
			// Add a no-op to force running by the model
			builder.add_edit_operation(builder.data, {1, 1, 1, 1}, "", false)
		} else {
			// Type content from other line number on line number
			builder.add_edit_operation(builder.data, {line_number, 1, line_number, 1}, ec.text_model_get_line_content(model, other), false)
			// Remove content from other line number
			builder.add_edit_operation(builder.data, {other, 1, other, ec.text_model_get_line_max_column(model, other)}, "", false)
		}
		// Track selection at the other line number
		s = ec.selection_create(other, 1, other, 1)
	} else if c.is_moving_down {
		move_down(c, model, builder, s)
	} else {
		move_up(c, model, builder, s)
	}
	c.selection_id = builder.track_selection(builder.data, s, nil)
}

@(private = "file")
move_down :: proc(c: ^Move_Lines_Command, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder, s: ec.Selection) {
	moving := s.end_line_number + 1
	moving_text := base.text_clone(ec.text_model_get_line_content(model, moving), context.temp_allocator)
	// Delete line that needs to be moved
	builder.add_edit_operation(builder.data, {moving - 1, ec.text_model_get_line_max_column(model, moving - 1), moving, ec.text_model_get_line_max_column(model, moving)}, "", false)
	inserting := moving_text
	insert_at := ec.Range{s.start_line_number, 1, s.start_line_number, 1}
	if !should_auto_indent(c, model, s) {
		// Insert line that needs to be moved before
		builder.add_edit_operation(builder.data, insert_at, editing_concat(inserting, "\n"), false)
		return
	}
	if result, matched := match_enter_rule(c, model, moving, s.start_line_number - 1).?; matched {
		// if s.startLineNumber - 1 matches onEnter rule, we still honor that.
		indentation := editing_generate_indent(result + spaces_of_line(c, model, moving), c.tab_size, c.insert_spaces)
		inserting = editing_concat(indentation, base.text_trim_start(moving_text))
	} else {
		// no enter rule matches, let's check indentatin rules then.
		moved := Moved_Model{model = model, from = s.start_line_number, to = moving}
		indent, ok := ec.get_good_indent_for_line(
			c.auto_indent, moved_virtual_model(&moved), ec.text_model_get_language_id_at_position(model, moving, 1),
			s.start_line_number, converter_of(c), c.service,
		)
		if ok {
			new_count := editing_get_space_count(indent, c.tab_size)
			if new_count != spaces_of_line(c, model, moving) {
				inserting = editing_concat(editing_generate_indent(new_count, c.tab_size, c.insert_spaces), base.text_trim_start(moving_text))
			}
		}
	}
	// add edit operations for moving line first to make sure it's executed after we make indentation change
	// to s.startLineNumber
	builder.add_edit_operation(builder.data, insert_at, editing_concat(inserting, "\n"), false)

	// check if the line being moved before matches onEnter rules, if so let's adjust the indentation by onEnter rules.
	if result, matched := match_enter_rule_moving_down(c, model, s.start_line_number, moving, inserting).?; matched {
		if result != 0 do indent_moving_block(c, model, builder, s, result)
		return
	}
	// it doesn't match onEnter rules, let's check indentation rules then.
	moved := Moved_Model{
		model   = model,
		from    = s.start_line_number,
		to      = moving,
		shifted = {s.start_line_number + 1, s.end_line_number + 1},
		content = inserting,
	}
	indent, ok := ec.get_good_indent_for_line(
		c.auto_indent, moved_virtual_model(&moved), ec.text_model_get_language_id_at_position(model, moving, 1),
		s.start_line_number + 1, converter_of(c), c.service,
	)
	if ok do adjust_moving_block(c, model, builder, s, indent)
}

@(private = "file")
move_up :: proc(c: ^Move_Lines_Command, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder, s: ec.Selection) {
	moving := s.start_line_number - 1
	// Delete line that needs to be moved
	builder.add_edit_operation(builder.data, {moving, 1, moving + 1, 1}, "", false)
	// Insert line that needs to be moved after
	builder.add_edit_operation(builder.data, end_of_line(model, s.end_line_number), editing_concat("\n", ec.text_model_get_line_content(model, moving)), false)
	if !should_auto_indent(c, model, s) do return

	// check if s.startLineNumber - 2 matches onEnter rules, if so adjust the moving block by onEnter rules.
	if result, matched := match_enter_rule(c, model, s.start_line_number, s.start_line_number - 2).?; matched {
		if result != 0 do indent_moving_block(c, model, builder, s, result)
		return
	}
	// it doesn't match any onEnter rule, let's check indentation rules then.
	moved := Moved_Model{model = model, from = moving, to = s.start_line_number}
	indent, ok := ec.get_good_indent_for_line(
		c.auto_indent, moved_virtual_model(&moved), ec.text_model_get_language_id_at_position(model, s.start_line_number, 1),
		moving, converter_of(c), c.service,
	)
	if ok do adjust_moving_block(c, model, builder, s, indent)
}

// Shifts the block so that its first line gets `indent`.
@(private = "file")
adjust_moving_block :: proc(c: ^Move_Lines_Command, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder, s: ec.Selection, indent: string16) {
	offset := editing_get_space_count(indent, c.tab_size) - spaces_of_line(c, model, s.start_line_number)
	if offset != 0 do indent_moving_block(c, model, builder, s, offset)
}

@(private = "file")
indent_moving_block :: proc(c: ^Move_Lines_Command, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder, s: ec.Selection, offset: int) {
	for i in s.start_line_number ..= s.end_line_number {
		original := base.get_leading_whitespace(ec.text_model_get_line_content(model, i))
		indent := editing_generate_indent(editing_get_space_count(original, c.tab_size) + offset, c.tab_size, c.insert_spaces)
		if indent == original do continue
		builder.add_edit_operation(builder.data, {i, 1, i, len(original) + 1}, indent, false)
		if i == s.end_line_number && s.end_column <= len(original) + 1 && len(indent) == 0 {
			// as users select part of the original indent white spaces
			// when we adjust the indentation of endLine, we should adjust the cursor position as well.
			c.move_end_line_selection_shrink = true
		}
	}
}

// By how many spaces line `line_number` has to move to follow the on-enter rule. nil if no rule applies.
@(private = "file")
enter_result :: proc(c: ^Move_Lines_Command, model: ^ec.Text_Model, line_number: int, preceding_line: int) -> Maybe(int) {
	enter, ok := ec.get_enter_action(c.auto_indent, model, end_of_line(model, preceding_line), c.service)
	if !ok do return nil
	converter := converter_of(c)
	prefix: string16
	switch enter.indent_action {
	case .None, .Indent: prefix = editing_concat(enter.indentation, enter.append_text)
	case .Indent_Outdent: prefix = enter.indentation
	case .Outdent: prefix = editing_concat(converter.unshift_indent(converter.data, enter.indentation), enter.append_text)
	}
	line := ec.text_model_get_line_content(model, line_number)
	if base.text_index_of(base.text_trim_start(line), base.text_trim_start(prefix)) < 0 do return nil
	indentation := base.get_leading_whitespace(prefix)
	metadata, has_metadata := ec.get_indent_metadata(model, line_number, c.service)
	if has_metadata && .Decrease in metadata do indentation = converter.unshift_indent(converter.data, indentation)
	return editing_get_space_count(indentation, c.tab_size) - spaces_of_line(c, model, line_number)
}

// `line_number` is moving down; `above` is the line that will be at its position, with the text `above_text`.
@(private = "file")
match_enter_rule_moving_down :: proc(c: ^Move_Lines_Command, model: ^ec.Text_Model, line_number, above: int, above_text: string16) -> Maybe(int) {
	if base.last_non_whitespace_index(above_text) >= 0 do return enter_result(c, model, line_number, above)
	// go upwards, starting from `line - 1`
	return match_enter_rule(c, model, line_number, line_number - 1)
}

@(private = "file")
match_enter_rule :: proc(c: ^Move_Lines_Command, model: ^ec.Text_Model, line_number, one_line_above: int) -> Maybe(int) {
	// skip empty lines as empty lines just inherit indentation
	preceding := one_line_above
	for preceding >= 1 && base.last_non_whitespace_index(ec.text_model_get_line_content(model, preceding)) < 0 do preceding -= 1
	if preceding < 1 || line_number > ec.text_model_get_line_count(model) do return nil
	return enter_result(c, model, line_number, preceding)
}

@(private = "file")
should_auto_indent :: proc(c: ^Move_Lines_Command, model: ^ec.Text_Model, s: ec.Selection) -> bool {
	if c.auto_indent < .Full || c.service == nil do return false
	// if it's not easy to tokenize, we stop auto indent.
	if !ec.tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, s.start_line_number) do return false
	language_at_start := ec.text_model_get_language_id_at_position(model, s.start_line_number, 1)
	if language_at_start != ec.text_model_get_language_id_at_position(model, s.end_line_number, 1) do return false
	return ec.language_configuration_service_get_language_configuration(c.service, language_at_start).indent_rules_support != nil
}

@(private = "file")
move_lines_cursor :: proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
	c := cast(^Move_Lines_Command)data
	result := helper.get_tracked_selection(helper.data, c.selection_id)
	if c.move_end_position_down do return ec.selection_set_end_position(result, result.end_line_number + 1, 1)
	if c.move_end_line_selection_shrink && result.start_line_number < result.end_line_number {
		return ec.selection_set_end_position(result, result.end_line_number, 2)
	}
	return result
}

@(private = "file")
Sort_Lines_Command :: struct {
	selection:    ec.Selection,
	descending:   bool,
	selection_id: string, // borrowed from the builder
}

@(private = "file")
Sort_Data :: struct {
	range:         ec.Range,
	before, after: []string16,
}

// The collator of the user's locale; created once for the process.
@(private = "file")
collator: Maybe(base.Intl_Collator)

@(private = "file")
get_sort_data :: proc(model: ^ec.Text_Model, selection: ec.Selection, descending: bool) -> (data: Sort_Data, ok: bool) {
	start := selection.start_line_number
	end := selection.end_line_number
	if selection.end_column == 1 do end -= 1
	// Nothing to sort if user didn't select anything.
	if start >= end do return
	data.before = make([]string16, end - start + 1, context.temp_allocator)
	for &line, i in data.before {
		line = base.text_clone(ec.text_model_get_line_content(model, start + i), context.temp_allocator)
	}
	data.after = slice.clone(data.before, context.temp_allocator)
	if collator == nil do collator = base.intl_collator_create()
	slice.stable_sort_by(data.after, proc(a, b: string16) -> bool {return base.intl_collator_compare(collator.?, a, b) < 0})
	// If descending, reverse the order.
	if descending do slice.reverse(data.after)
	data.range = {start, 1, end, ec.text_model_get_line_max_column(model, end)}
	return data, true
}

// Whether sorting changes anything.
sort_lines_command_can_run :: proc(model: ^ec.Text_Model, selection: ec.Selection, descending: bool) -> bool {
	if model == nil do return false
	data := get_sort_data(model, selection, descending) or_return
	for line, i in data.before do if line != data.after[i] do return true
	return false
}

sort_lines_command_create :: proc(selection: ec.Selection, descending: bool) -> ec.I_Command {
	c := new(Sort_Lines_Command, editing_heap())
	c.selection, c.descending = selection, descending
	return {
		data = c,
		get_edit_operations = proc(data: rawptr, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
			c := cast(^Sort_Lines_Command)data
			if sorted, ok := get_sort_data(model, c.selection, c.descending); ok {
				builder.add_edit_operation(builder.data, sorted.range, editing_join_lines(sorted.after), false)
			}
			c.selection_id = builder.track_selection(builder.data, c.selection, nil)
		},
		compute_cursor_state = proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
			return helper.get_tracked_selection(helper.data, (cast(^Sort_Lines_Command)data).selection_id)
		},
		destroy = proc(data: rawptr) {free(data, editing_heap())},
	}
}
