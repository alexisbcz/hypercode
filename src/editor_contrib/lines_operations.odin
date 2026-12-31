// Ported from vscode/src/vs/editor/contrib/linesOperations/browser/linesOperations.ts (MIT)
package editor_contrib

import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:regex"

@(private = "file")
Edits :: [dynamic]ec.Identified_Single_Edit_Operation

@(private = "file")
add_edit :: proc(edits: ^Edits, range: ec.Range, text: string16) {
	append(edits, ec.Identified_Single_Edit_Operation{operation = ec.edit_operation_replace(range, text)})
}

// Between two undo stops.
@(private = "file")
execute_edits :: proc(editor: ^eb.Code_Editor, id: string, edits: Edits, end_cursor_state: []ec.Selection) {
	eb.code_editor_push_undo_stop(editor)
	state: eb.End_Cursor_State
	if end_cursor_state != nil do state = end_cursor_state
	eb.code_editor_execute_edits(editor, id, edits[:], state)
	eb.code_editor_push_undo_stop(editor)
}

@(private = "file")
Run :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection)

@(private = "file")
Action :: struct {
	id:    string,
	label: string,
	run:   Run,
	flag:  bool, // down or descending
}

@(private = "file")
run_action :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	action := cast(^Action)data
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	action.run(editor, model, action, eb.code_editor_get_selections(editor, context.temp_allocator))
	return nil
}

@(private = "file")
actions := [?]Action{
	{"editor.action.copyLinesUpAction", "Copy Line Up", run_copy_lines, false},
	{"editor.action.copyLinesDownAction", "Copy Line Down", run_copy_lines, true},
	{"editor.action.duplicateSelection", "Duplicate Selection", run_duplicate_selection, false},
	{"editor.action.moveLinesUpAction", "Move Line Up", run_move_lines, false},
	{"editor.action.moveLinesDownAction", "Move Line Down", run_move_lines, true},
	{"editor.action.sortLinesAscending", "Sort Lines Ascending", run_sort_lines, false},
	{"editor.action.sortLinesDescending", "Sort Lines Descending", run_sort_lines, true},
	{"editor.action.removeDuplicateLines", "Delete Duplicate Lines", run_delete_duplicate_lines, false},
	{"editor.action.deleteLines", "Delete Line", run_delete_lines, false},
	{"editor.action.indentLines", "Indent Line", run_indent_lines, false},
	{"editor.action.outdentLines", "Outdent Line", run_outdent_lines, false},
	{"editor.action.insertLineBefore", "Insert Line Above", run_insert_line, false},
	{"editor.action.insertLineAfter", "Insert Line Below", run_insert_line, true},
	{"deleteAllLeft", "Delete All Left", run_delete_all_left, false},
	{"deleteAllRight", "Delete All Right", run_delete_all_right, false},
	{"editor.action.joinLines", "Join Lines", run_join_lines, false},
	{"editor.action.transpose", "Transpose Characters around the Cursor", run_transpose, false},
	{"editor.action.reverseLines", "Reverse lines", run_reverse_lines, false},
}

@(private = "file")
run_copy_lines :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	Entry :: struct {
		selection: ec.Selection,
		index:     int,
		ignore:    bool,
	}
	entries := make([]Entry, len(selections), context.temp_allocator)
	for s, i in selections do entries[i] = {s, i, false}
	slice.stable_sort_by(entries, proc(a, b: Entry) -> bool {return ec.range_compare_ranges_using_starts(a.selection, b.selection) < 0})
	// Remove selections that would result in copying the same line
	prev := &entries[0]
	for &curr in entries[1:] {
		if prev.selection.end_line_number != curr.selection.start_line_number do continue
		// these two selections would copy the same line
		if prev.index < curr.index {
			// prev wins
			curr.ignore = true
		} else {
			// curr wins
			prev.ignore = true
			prev = &curr
		}
	}
	commands := make([]ec.I_Command, len(entries), context.temp_allocator)
	for entry, i in entries do commands[i] = copy_lines_command_create(entry.selection, action.flag, entry.ignore)
	editing_execute_commands(editor, action.id, commands)
}

@(private = "file")
run_duplicate_selection :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	commands := make([]ec.I_Command, len(selections), context.temp_allocator)
	for s, i in selections {
		if ec.range_is_empty(s) {
			commands[i] = copy_lines_command_create(s, true)
		} else {
			at := ec.Range{s.end_line_number, s.end_column, s.end_line_number, s.end_column}
			commands[i] = ec.replace_command_that_selects_text_create(at, ec.text_model_get_value_in_range(model, s, .Text_Defined, context.temp_allocator))
		}
	}
	editing_execute_commands(editor, action.id, commands)
}

@(private = "file")
run_move_lines :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	auto_indent := eb.code_editor_get_options(editor).auto_indent
	commands := make([]ec.I_Command, len(selections), context.temp_allocator)
	for s, i in selections do commands[i] = move_lines_command_create(s, action.flag, auto_indent, model.language_configuration)
	editing_execute_commands(editor, action.id, commands)
}

@(private = "file")
whole_document :: proc(model: ^ec.Text_Model) -> ec.Selection {
	line_count := ec.text_model_get_line_count(model)
	return ec.selection_create(1, 1, line_count, ec.text_model_get_line_max_column(model, line_count))
}

// One selection within a line stands for the whole document.
@(private = "file")
or_whole_document :: proc(model: ^ec.Text_Model, selections: []ec.Selection) -> (result: []ec.Selection, is_whole: bool) {
	if len(selections) != 1 || selections[0].start_line_number != selections[0].end_line_number do return selections, false
	result = make([]ec.Selection, 1, context.temp_allocator)
	result[0] = whole_document(model)
	return result, true
}

@(private = "file")
run_sort_lines :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, original_selections: []ec.Selection) {
	selections, _ := or_whole_document(model, original_selections)
	for s in selections do if !sort_lines_command_can_run(model, s, action.flag) do return
	commands := make([]ec.I_Command, len(selections), context.temp_allocator)
	for s, i in selections do commands[i] = sort_lines_command_create(s, action.flag)
	editing_execute_commands(editor, action.id, commands)
}

@(private = "file")
is_model_empty :: proc(model: ^ec.Text_Model) -> bool {
	return ec.text_model_get_line_count(model) == 1 && ec.text_model_get_line_max_column(model, 1) == 1
}

@(private = "file")
line_of :: proc(model: ^ec.Text_Model, line_number: int) -> string16 {
	return base.text_clone(ec.text_model_get_line_content(model, line_number), context.temp_allocator)
}

@(private = "file")
run_delete_duplicate_lines :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, original_selections: []ec.Selection) {
	if is_model_empty(model) do return
	edits := make(Edits, context.temp_allocator)
	end_cursor_state := make([dynamic]ec.Selection, context.temp_allocator)
	lines_deleted := 0
	selections, is_whole := or_whole_document(model, original_selections)
	for s in selections {
		unique := make(map[string16]struct{}, context.temp_allocator)
		lines := make([dynamic]string16, context.temp_allocator)
		for i in s.start_line_number ..= s.end_line_number {
			line := line_of(model, i)
			if line in unique do continue
			append(&lines, line)
			unique[line] = {}
		}
		add_edit(&edits, {s.start_line_number, 1, s.end_line_number, ec.text_model_get_line_max_column(model, s.end_line_number)}, editing_join_lines(lines[:]))
		start := s.start_line_number - lines_deleted
		append(&end_cursor_state, ec.selection_create(start, 1, start + len(lines) - 1, len(lines[len(lines) - 1]) + 1))
		lines_deleted += s.end_line_number - s.start_line_number + 1 - len(lines)
	}
	execute_edits(editor, action.id, edits, nil if is_whole else end_cursor_state[:])
}

@(private = "file")
run_reverse_lines :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, original_selections: []ec.Selection) {
	selections, _ := or_whole_document(model, original_selections)
	edits := make(Edits, context.temp_allocator)
	result := make([]ec.Selection, len(selections), context.temp_allocator)
	for s, i in selections {
		end := s.end_line_number
		if s.start_line_number < s.end_line_number && s.end_column == 1 do end -= 1
		// Exclude last line if empty and we're at the end of the document
		if end == ec.text_model_get_line_count(model) && s.start_line_number < end && ec.text_model_get_line_max_column(model, end) == 1 do end -= 1
		range := ec.Range{s.start_line_number, 1, end, ec.text_model_get_line_max_column(model, end)}
		lines := make([dynamic]string16, 0, end - range.start_line_number + 1, context.temp_allocator)
		for line_number := end; line_number >= range.start_line_number; line_number -= 1 do append(&lines, line_of(model, line_number))
		add_edit(&edits, range, editing_join_lines(lines[:]))

		moved :: proc(range: ec.Range, line_number: int) -> int {
			return range.end_line_number - line_number + range.start_line_number if line_number <= range.end_line_number else line_number
		}
		// Keeps the cursor or the selection. The direction changes with the order of the lines.
		o := original_selections[i]
		result[i] = ec.selection_create(moved(range, o.selection_start_line_number), o.selection_start_column, moved(range, o.position_line_number), o.position_column)
	}
	execute_edits(editor, action.id, edits, result)
}

@(private = "file")
run_trim_trailing_whitespace :: proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)
	cursors: []ec.Position
	if editing_args_string(args, "reason") == "auto-save" {
		// See https://github.com/editorconfig/editorconfig-vscode/issues/47
		// It is very convenient for the editor config extension to invoke this action.
		// So, if we get a reason:'auto-save' passed in, let's preserve cursor positions.
		cursors = make([]ec.Position, len(selections), context.temp_allocator)
		for s, i in selections do cursors[i] = ec.selection_get_position(s)
	}
	trim_in_regexes_and_strings := false
	if services.configuration != nil {
		trim_in_regexes_and_strings = platform.configuration_service_get_bool(
			services.configuration, "files.trimTrailingWhitespaceInRegexAndStrings", false,
			{override_identifier = ec.text_model_get_language_id(model), resource = model.uri},
		)
	}
	commands := [1]ec.I_Command{ec.trim_trailing_whitespace_command_create(selections[0], cursors, trim_in_regexes_and_strings)}
	editing_execute_commands(editor, "editor.action.trimTrailingWhitespace", commands[:])
	return nil
}

@(private = "file")
run_delete_lines :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	if is_model_empty(model) do return
	Operation :: struct {
		start, end, column: int,
	}
	operations := make([]Operation, len(selections), context.temp_allocator)
	for s, i in selections {
		end := s.end_line_number
		if s.start_line_number < s.end_line_number && s.end_column == 1 do end -= 1
		operations[i] = {s.start_line_number, end, s.position_column}
	}
	slice.stable_sort_by(operations, proc(a, b: Operation) -> bool {
		return a.start < b.start if a.start != b.start else a.end < b.end
	})
	// Merge delete operations which are adjacent or overlapping
	merged := make([dynamic]Operation, context.temp_allocator)
	previous := operations[0]
	for operation in operations[1:] {
		if previous.end + 1 >= operation.start {
			previous.end = operation.end
		} else {
			append(&merged, previous)
			previous = operation
		}
	}
	append(&merged, previous)

	edits := make(Edits, context.temp_allocator)
	cursor_state := make([dynamic]ec.Selection, context.temp_allocator)
	lines_deleted := 0
	for operation in merged {
		range := ec.Range{operation.start, 1, operation.end, ec.text_model_get_line_max_column(model, operation.end)}
		if range.end_line_number < ec.text_model_get_line_count(model) {
			range.end_line_number += 1
			range.end_column = 1
		} else if range.start_line_number > 1 {
			range.start_line_number -= 1
			range.start_column = ec.text_model_get_line_max_column(model, range.start_line_number)
		}
		add_edit(&edits, range, "")
		line_number := range.start_line_number - lines_deleted
		append(&cursor_state, ec.selection_create(line_number, operation.column, line_number, operation.column))
		lines_deleted += operation.end - operation.start + 1
	}
	eb.code_editor_push_undo_stop(editor)
	eb.code_editor_execute_edits(editor, action.id, edits[:], cursor_state[:])
	eb.code_editor_reveal_all_cursors(editor, true)
	eb.code_editor_push_undo_stop(editor)
}

@(private = "file")
run_indent_lines :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	view_model := eb.code_editor_get_view_model(editor)
	commands := ec.type_operations_indent(&view_model.cursor_config, selections)
	defer delete(commands)
	editing_execute_commands(editor, action.id, commands)
}

@(private = "file")
run_outdent_lines :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	eb.core_editing_outdent(editor)
}

@(private = "file")
run_insert_line :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	config := &eb.code_editor_get_view_model(editor).cursor_config
	eb.code_editor_push_undo_stop(editor)
	commands: []ec.I_Command
	if action.flag do commands = ec.enter_operation_line_insert_after(config, model, selections)
	else do commands = ec.enter_operation_line_insert_before(config, model, selections)
	defer delete(commands)
	eb.code_editor_execute_commands(editor, action.id, commands)
}

// `ranges` is not empty and sorted.
@(private = "file")
merge_overlapping :: proc(ranges: []ec.Range) -> []ec.Range {
	effective := make([dynamic]ec.Range, context.temp_allocator)
	for i in 0 ..< len(ranges) - 1 {
		if _, intersect := ec.range_intersect_ranges(ranges[i], ranges[i + 1]); intersect do ranges[i + 1] = ec.range_plus_range(ranges[i], ranges[i + 1])
		else do append(&effective, ranges[i])
	}
	append(&effective, ranges[len(ranges) - 1])
	return effective[:]
}

@(private = "file")
sort_ranges :: proc(ranges: []ec.Range) {
	slice.stable_sort_by(ranges, proc(a, b: ec.Range) -> bool {return ec.range_compare_ranges_using_starts(a, b) < 0})
}

@(private = "file")
delete_to_boundary :: proc(editor: ^eb.Code_Editor, action: ^Action, primary: ec.Selection, ranges: []ec.Range, cursor_after: proc(range: ec.Range, deleted_lines: int, index: int) -> ec.Position) {
	edits := make(Edits, context.temp_allocator)
	// Compute the cursor state after the edit operations were applied; the primary one goes first.
	end_cursor_state := make([dynamic]ec.Selection, context.temp_allocator)
	end_primary: Maybe(ec.Selection)
	deleted_lines := 0
	for range, i in ranges {
		add_edit(&edits, range, "")
		cursor := ec.selection_from_positions(cursor_after(range, deleted_lines, i))
		if _, intersects := ec.range_intersect_ranges(range, primary); intersects do end_primary = cursor
		else do append(&end_cursor_state, cursor)
		deleted_lines += range.end_line_number - range.start_line_number
	}
	if cursor, ok := end_primary.?; ok do inject_at(&end_cursor_state, 0, cursor)
	execute_edits(editor, action.id, edits, end_cursor_state[:])
}

@(private = "file")
run_delete_all_left :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	primary := selections[0]
	ranges := make([]ec.Range, len(selections), context.temp_allocator)
	for s, i in selections do ranges[i] = s.range
	sort_ranges(ranges)
	for &r in ranges {
		if ec.range_is_empty(r) && r.start_column == 1 {
			from_line := max(1, r.start_line_number - 1)
			from_column := 1 if r.start_line_number == 1 else ec.text_model_get_line_length(model, from_line) + 1
			r = {from_line, from_column, r.start_line_number, 1}
		} else if ec.range_is_empty(r) {
			r = {r.start_line_number, 1, r.start_line_number, r.start_column}
		} else {
			r = {r.start_line_number, 1, r.end_line_number, r.end_column}
		}
	}
	delete_to_boundary(editor, action, primary, merge_overlapping(ranges), proc(range: ec.Range, deleted_lines, _: int) -> ec.Position {
		if range.end_column == 1 && deleted_lines > 0 do return {range.start_line_number - deleted_lines, range.start_column}
		return {range.start_line_number, range.start_column}
	})
}

@(private = "file")
run_delete_all_right :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	ranges := make([]ec.Range, len(selections), context.temp_allocator)
	for s, i in selections {
		ranges[i] = s.range
		if !ec.range_is_empty(s) do continue
		max_column := ec.text_model_get_line_max_column(model, s.start_line_number)
		if s.start_column == max_column do ranges[i] = {s.start_line_number, s.start_column, s.start_line_number + 1, 1}
		else do ranges[i] = {s.start_line_number, s.start_column, s.start_line_number, max_column}
	}
	sort_ranges(ranges)
	delete_to_boundary(editor, action, selections[0], merge_overlapping(ranges), proc(range: ec.Range, _, _: int) -> ec.Position {
		return {range.start_line_number, range.start_column} // upstream's offset is always 0
	})
}

@(private = "file")
run_join_lines :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	primary := selections[0]
	slice.stable_sort_by(selections, proc(a, b: ec.Selection) -> bool {return ec.range_compare_ranges_using_starts(a, b) < 0})
	reduced := make([dynamic]ec.Selection, context.temp_allocator)
	previous := selections[0]
	for current in selections[1:] {
		is_empty := ec.range_is_empty(previous)
		if is_empty && previous.end_line_number == current.start_line_number {
			if ec.selection_equals_selection(primary, previous) do primary = current
			previous = current
		} else if current.start_line_number > previous.end_line_number + (1 if is_empty else 0) {
			append(&reduced, previous)
			previous = current
		} else {
			previous = ec.selection_create(previous.start_line_number, previous.start_column, current.end_line_number, current.end_column)
		}
	}
	append(&reduced, previous)

	edits := make(Edits, context.temp_allocator)
	end_cursor_state := make([dynamic]ec.Selection, context.temp_allocator)
	append(&end_cursor_state, primary)
	line_offset := 0
	for s in reduced {
		start := s.start_line_number
		column_delta := 0
		selection_end_offset := ec.text_model_get_line_length(model, s.end_line_number) - s.end_column
		end := s.end_line_number
		if s.start_line_number == s.end_line_number && start < ec.text_model_get_line_count(model) do end = start + 1
		end_column := ec.text_model_get_line_max_column(model, end)

		text := make([dynamic]u16, context.temp_allocator)
		append(&text, ..transmute([]u16)ec.text_model_get_line_content(model, start))
		for i in start + 1 ..= end {
			first := ec.text_model_get_line_first_non_whitespace_column(model, i)
			if first < 1 {
				column_delta = 0
				continue
			}
			insert_space := len(text) > 0
			if insert_space && (text[len(text) - 1] == ' ' || text[len(text) - 1] == '\t') {
				insert_space = false
				resize(&text, len(base.text_trim_end(string16(text[:]))))
				append(&text, ' ')
			}
			line := ec.text_model_get_line_content(model, i)[first - 1:]
			if insert_space do append(&text, ' ')
			append(&text, ..transmute([]u16)line)
			column_delta = len(line) + (1 if insert_space else 0)
		}

		range := ec.Range{start, 1, end, end_column}
		if !ec.range_is_empty(range) {
			add_edit(&edits, range, string16(text[:]))
			result: ec.Selection
			if ec.range_is_empty(s) {
				column := len(text) - column_delta + 1
				result = ec.selection_create(start - line_offset, column, start - line_offset, column)
			} else if s.start_line_number == s.end_line_number {
				result = ec.selection_create(start - line_offset, s.start_column, s.end_line_number - line_offset, s.end_column)
			} else {
				result = ec.selection_create(start - line_offset, s.start_column, start - line_offset, len(text) - selection_end_offset)
			}
			if _, intersects := ec.range_intersect_ranges(range, primary); intersects do end_cursor_state[0] = result
			else do append(&end_cursor_state, result)
		}
		line_offset += end - start
	}
	execute_edits(editor, action.id, edits, end_cursor_state[:])
}

@(private = "file")
run_transpose :: proc(editor: ^eb.Code_Editor, model: ^ec.Text_Model, action: ^Action, selections: []ec.Selection) {
	commands := make([dynamic]ec.I_Command, context.temp_allocator)
	for s in selections {
		if !ec.range_is_empty(s) do continue
		line, column := s.start_line_number, s.start_column
		range := ec.Range{line, max(1, column - 1), line, column + 1}
		at_end := column >= ec.text_model_get_line_max_column(model, line)
		if at_end {
			if line == ec.text_model_get_line_count(model) do continue
			// The cursor is at the end of current line and current line is not empty
			// then we transpose the character before the cursor and the line break if there is any following line.
			range.end_line_number, range.end_column = line + 1, 1
		}
		chars := ec.text_model_get_value_in_range(model, range, .Text_Defined, context.temp_allocator)
		slice.reverse(transmute([]u16)chars)
		if at_end do append(&commands, ec.replace_command_create(range, chars))
		else do append(&commands, ec.replace_command_that_preserves_selection_create(range, chars, ec.selection_create(line, column + 1, line, column + 1)))
	}
	editing_execute_commands(editor, action.id, commands[:])
}

// The result is in the temporary allocator.
@(private = "file")
Case_Action :: struct {
	id:     string,
	label:  string,
	modify: proc(text: string16) -> string16,
}

@(private = "file")
case_actions := [?]Case_Action{
	{"editor.action.transformToUppercase", "Transform to Uppercase", lines_to_upper_case},
	{"editor.action.transformToLowercase", "Transform to Lowercase", lines_to_lower_case},
	{"editor.action.transformToSnakecase", "Transform to Snake Case", lines_to_snake_case},
	{"editor.action.transformToCamelcase", "Transform to Camel Case", lines_to_camel_case},
	{"editor.action.transformToPascalcase", "Transform to Pascal Case", lines_to_pascal_case},
	{"editor.action.transformToTitlecase", "Transform to Title Case", lines_to_title_case},
	{"editor.action.transformToKebabcase", "Transform to Kebab Case", lines_to_kebab_case},
}

@(private = "file")
run_case_action :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	action := cast(^Case_Action)data
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	edits := make(Edits, context.temp_allocator)
	for s in eb.code_editor_get_selections(editor, context.temp_allocator) {
		range := s.range
		if ec.range_is_empty(range) {
			word, ok := eb.code_editor_get_configured_word_at_position(editor, ec.range_get_start_position(range), context.temp_allocator).?
			if !ok do continue
			range.start_column, range.end_column = word.start_column, word.end_column
		}
		add_edit(&edits, range, action.modify(ec.text_model_get_value_in_range(model, range, .Text_Defined, context.temp_allocator)))
	}
	execute_edits(editor, action.id, edits, nil)
	return nil
}

@(private = "file")
append_groups :: proc(out: ^[dynamic]u16, parts: ..string16) {
	for part in parts do append(out, ..transmute([]u16)part)
}

@(private)
lines_to_upper_case :: proc(text: string16) -> string16 {return base.text_to_upper_case(text, context.temp_allocator)}

@(private)
lines_to_lower_case :: proc(text: string16) -> string16 {return base.text_to_lower_case(text, context.temp_allocator)}

@(private)
lines_to_title_case :: proc(text: string16) -> string16 {
	boundary := editing_program(`(^|[^\p{L}\p{N}']|((^|\P{L})'))\p{L}`, {.Global, .Multiline, .Unicode})
	return editing_replace_all(boundary, lines_to_lower_case(text), proc(out: ^[dynamic]u16, groups: []string16) {
		append_groups(out, lines_to_upper_case(groups[0]))
	})
}

@(private)
lines_to_snake_case :: proc(text: string16) -> string16 {
	case_boundary := editing_program(`(\p{Ll})(\p{Lu})`, {.Global, .Multiline, .Unicode})
	single_letters := editing_program(`(\p{Lu}|\p{N})(\p{Lu})(\p{Ll})`, {.Global, .Multiline, .Unicode})
	result := editing_replace_all(case_boundary, text, proc(out: ^[dynamic]u16, g: []string16) {append_groups(out, g[1], "_", g[2])})
	result = editing_replace_all(single_letters, result, proc(out: ^[dynamic]u16, g: []string16) {append_groups(out, g[1], "_", g[2], g[3])})
	return lines_to_lower_case(result)
}

@(private)
lines_to_kebab_case :: proc(text: string16) -> string16 {
	underscore_boundary := editing_program(`(\S)(_)(\S)`, {.Global, .Multiline})
	case_boundary := editing_program(`(\p{Ll})(\p{Lu})`, {.Global, .Multiline, .Unicode})
	single_letters := editing_program(`(\p{Lu}|\p{N})(\p{Lu}\p{Ll})`, {.Global, .Multiline, .Unicode})
	result := editing_replace_all(underscore_boundary, text, proc(out: ^[dynamic]u16, g: []string16) {append_groups(out, g[1], "-", g[3])})
	result = editing_replace_all(case_boundary, result, proc(out: ^[dynamic]u16, g: []string16) {append_groups(out, g[1], "-", g[2])})
	result = editing_replace_all(single_letters, result, proc(out: ^[dynamic]u16, g: []string16) {append_groups(out, g[1], "-", g[2])})
	return lines_to_lower_case(result)
}

@(private)
lines_to_camel_case :: proc(text: string16) -> string16 {
	has_line_break := base.text_index_of(text, "\n") >= 0 || base.text_index_of(text, "\r") >= 0
	boundary := editing_program(`[_-]+` if has_line_break else `[_\s-]+`, {.Global, .Multiline})
	valid_word_start := editing_program(`^(\p{Lu}[^\p{Lu}])`, {.Global, .Multiline, .Unicode})
	out := make([dynamic]u16, context.temp_allocator)
	for word, i in editing_split(boundary, text) {
		if i == 0 {
			append_groups(&out, editing_replace_all(valid_word_start, word, proc(out: ^[dynamic]u16, g: []string16) {
				append_groups(out, lines_to_lower_case(g[0]))
			}))
		} else if len(word) > 0 {
			append_groups(&out, lines_to_upper_case(word[:1]), word[1:])
		}
	}
	return string16(out[:])
}

@(private)
lines_to_pascal_case :: proc(text: string16) -> string16 {
	boundary := editing_program(`[_ \t-]`, {.Global, .Multiline})
	upper_case_word := editing_program(`^\p{Lu}+$`, {.Multiline, .Unicode})
	matcher: regex.Matcher
	regex.matcher_init(&matcher, context.temp_allocator)
	out := make([dynamic]u16, context.temp_allocator)
	start := 0
	for i in 1 ..= len(text) {
		// Splits after every ".", which stays with the part before it: /(?<=\.)/
		if i < len(text) && text[i - 1] != '.' do continue
		for word in editing_split(boundary, text[start:i]) {
			if len(word) == 0 do continue
			normalized := editing_concat(lines_to_upper_case(word[:1]), word[1:])
			is_all_caps := len(normalized) > 1 && regex.test(&matcher, upper_case_word, {units = transmute([]u16)normalized})
			append_groups(&out, normalized[:1], lines_to_lower_case(normalized[1:]) if is_all_caps else normalized[1:])
		}
		start = i
	}
	return string16(out[:])
}

@(private = "file")
Key :: struct {
	id:             string,
	is_text_input:  bool, // or the text focus
	keys:           platform.Keybindings,
	mac_secondary:  u32,
}

register_lines_operations :: proc() {
	mac :: proc(key: u32) -> platform.Keybindings {return {mac = platform.Platform_Keys{primary = key}}}
	alt_shift := [2]u32{editing_key({.Alt, .Shift}, .Up_Arrow), editing_key({.Alt, .Shift}, .Down_Arrow)}
	linux := [2]u32{editing_key({.Ctrl_Cmd, .Alt, .Shift}, .Up_Arrow), editing_key({.Ctrl_Cmd, .Alt, .Shift}, .Down_Arrow)}
	secondary := [1]u32{editing_key({.Ctrl_Cmd}, .Delete)}
	keys := [?]Key{
		{id = "editor.action.copyLinesUpAction", keys = {primary = alt_shift[0], linux = platform.Platform_Keys{primary = linux[0]}}},
		{id = "editor.action.copyLinesDownAction", keys = {primary = alt_shift[1], linux = platform.Platform_Keys{primary = linux[1]}}},
		{id = "editor.action.moveLinesUpAction", keys = {primary = editing_key({.Alt}, .Up_Arrow)}},
		{id = "editor.action.moveLinesDownAction", keys = {primary = editing_key({.Alt}, .Down_Arrow)}},
		{id = "editor.action.deleteLines", is_text_input = true, keys = {primary = editing_key({.Ctrl_Cmd, .Shift}, .Key_K)}},
		{id = "editor.action.indentLines", keys = {primary = editing_key({.Ctrl_Cmd}, .Bracket_Right)}},
		{id = "editor.action.outdentLines", keys = {primary = editing_key({.Ctrl_Cmd}, .Bracket_Left)}},
		{id = "editor.action.insertLineBefore", keys = {primary = editing_key({.Ctrl_Cmd, .Shift}, .Enter)}},
		{id = "editor.action.insertLineAfter", keys = {primary = editing_key({.Ctrl_Cmd}, .Enter)}},
		{id = "deleteAllLeft", is_text_input = true, keys = mac(editing_key({.Ctrl_Cmd}, .Backspace))},
		{id = "deleteAllRight", is_text_input = true, keys = {mac = platform.Platform_Keys{primary = editing_key({.Win_Ctrl}, .Key_K), secondary = secondary[:]}}},
		{id = "editor.action.joinLines", keys = mac(editing_key({.Win_Ctrl}, .Key_J))},
	}
	Menu :: struct {
		id, title, mnemonic_title: string,
	}
	menus := [?]Menu{
		{"editor.action.copyLinesUpAction", "Copy Line Up", "&&Copy Line Up"},
		{"editor.action.copyLinesDownAction", "Copy Line Down", "Co&&py Line Down"},
		{"editor.action.moveLinesUpAction", "Move Line Up", "Mo&&ve Line Up"},
		{"editor.action.moveLinesDownAction", "Move Line Down", "Move &&Line Down"},
		{"editor.action.duplicateSelection", "Duplicate Selection", "&&Duplicate Selection"},
	}
	for &action in actions {
		options := eb.Editor_Action_Options{id = action.id, label = action.label, precondition = ec.editor_context_writable()}
		kb: [1]eb.Command_Keybinding_Options
		for key in keys {
			if key.id != action.id do continue
			kb[0] = {keys = key.keys, kb_expr = editing_text_input_focus() if key.is_text_input else editing_editor_text_focus(), weight = EDITING_WEIGHT}
			options.kb_opts = kb[:]
		}
		menu: [1]eb.Command_Menu_Options
		for m, i in menus {
			if m.id != action.id do continue
			menu[0] = {menu_id = platform.MENU_MENUBAR_SELECTION_MENU, group = "2_line", order = f64(i + 1), title = m.title, mnemonic_title = m.mnemonic_title}
			options.menu_opts = menu[:]
		}
		eb.register_editor_action(options, &action, run_action)
	}
	trim_kb := [1]eb.Command_Keybinding_Options{{
		keys    = {primary = editing_chord_k(editing_key({.Ctrl_Cmd}, .Key_X))},
		kb_expr = editing_editor_text_focus(),
		weight  = EDITING_WEIGHT,
	}}
	eb.register_editor_action({
		id           = "editor.action.trimTrailingWhitespace",
		label        = "Trim Trailing Whitespace",
		precondition = ec.editor_context_writable(),
		kb_opts      = trim_kb[:],
	}, nil, run_trim_trailing_whitespace)
	for &action in case_actions {
		eb.register_editor_action({id = action.id, label = action.label, precondition = ec.editor_context_writable()}, &action, run_case_action)
	}
}
