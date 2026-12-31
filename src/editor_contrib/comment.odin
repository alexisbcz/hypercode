// Ported from vscode/src/vs/editor/contrib/comment/browser/{comment.ts,blockCommentCommand.ts,lineCommentCommand.ts} (MIT)
package editor_contrib

import "core:slice"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
Block_Comment_Command :: struct {
	selection:       ec.Selection,
	insert_space:    bool,
	service:         ^ec.Language_Configuration_Service,
	used_end_length: int, // of the end token, if the cursor goes between the two tokens
	selection_id:    string,
}

block_comment_command_create :: proc(selection: ec.Selection, insert_space: bool, service: ^ec.Language_Configuration_Service) -> ec.I_Command {
	c := new(Block_Comment_Command, editing_heap())
	c.selection, c.insert_space, c.service = selection, insert_space, service
	return {
		data                 = c,
		get_edit_operations  = block_comment_edits,
		compute_cursor_state = block_comment_cursor,
		destroy              = proc(data: rawptr) {free(data, editing_heap())},
	}
}

// -1 outside of the text.
@(private = "file")
unit_at :: proc(text: string16, index: int) -> int {
	return int(text[index]) if index >= 0 && index < len(text) else -1
}

// Ignores the case of ASCII letters.
@(private = "file")
haystack_has_needle_at_offset :: proc(haystack, needle: string16, offset: int) -> bool {
	if offset < 0 || offset + len(needle) > len(haystack) do return false
	lower :: proc(unit: u16) -> u16 {return unit + 32 if unit >= 'A' && unit <= 'Z' else unit}
	for i in 0 ..< len(needle) do if lower(haystack[offset + i]) != lower(needle[i]) do return false
	return true
}

@(private = "file")
Operations :: struct {
	ops:   [2]ec.Single_Edit_Operation,
	count: int,
}

@(private = "file")
create_remove_block_comment_operations :: proc(r: ec.Range, start_length, end_length: int) -> (result: Operations) {
	if ec.range_is_empty(r) {
		// Remove both continuously
		result.ops[0] = ec.edit_operation_delete({r.start_line_number, r.start_column - start_length, r.end_line_number, r.end_column + end_length})
		result.count = 1
		return
	}
	// Remove block comment start, then its end
	result.ops[0] = ec.edit_operation_delete({r.start_line_number, r.start_column - start_length, r.start_line_number, r.start_column})
	result.ops[1] = ec.edit_operation_delete({r.end_line_number, r.end_column, r.end_line_number, r.end_column + end_length})
	result.count = 2
	return
}

@(private = "file")
create_add_block_comment_operations :: proc(r: ec.Range, start_token, end_token: string16, insert_space: bool) -> (result: Operations) {
	if ec.range_is_empty(r) {
		// Insert both continuously
		result.ops[0] = ec.edit_operation_replace(r, editing_concat(start_token, "  ", end_token))
		result.count = 1
		return
	}
	space: string16 = " " if insert_space else ""
	result.ops[0] = ec.edit_operation_insert({r.start_line_number, r.start_column}, editing_concat(start_token, space))
	result.ops[1] = ec.edit_operation_insert({r.end_line_number, r.end_column}, editing_concat(space, end_token))
	result.count = 2
	return
}

@(private = "file")
comments_at :: proc(service: ^ec.Language_Configuration_Service, model: ^ec.Text_Model, line_number, column: int) -> ec.Comments_Configuration {
	ec.tokenization_text_model_part_tokenize_if_cheap(model.tokenization, line_number)
	language_id := ec.text_model_get_language_id_at_position(model, line_number, column)
	return ec.language_configuration_service_get_language_configuration(service, language_id).comments.? or_else {}
}

@(private = "file")
block_comment_edits :: proc(data: rawptr, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
	c := cast(^Block_Comment_Command)data
	s := c.selection
	c.selection_id = builder.track_selection(builder.data, s, nil)
	config := comments_at(c.service, model, s.start_line_number, s.start_column)
	start_token, end_token := config.block_comment_start_token, config.block_comment_end_token
	if len(start_token) == 0 || len(end_token) == 0 do return // Mode does not support block comments

	start_line := base.text_clone(ec.text_model_get_line_content(model, s.start_line_number), context.temp_allocator)
	end_line := base.text_clone(ec.text_model_get_line_content(model, s.end_line_number), context.temp_allocator)
	start_index := base.text_last_index_of(start_line, start_token, s.start_column - 1 + len(start_token))
	end_index := base.text_index_of(end_line, end_token, s.end_column - 1 - len(end_token))
	if start_index != -1 && end_index != -1 {
		after_start := start_index + len(start_token)
		force_add: bool
		if s.start_line_number == s.end_line_number {
			// `substring` swaps its arguments if they are in the wrong order
			from, to := min(after_start, end_index), max(after_start, end_index)
			force_add = base.text_index_of(start_line[from:to], end_token) >= 0
		} else {
			force_add = base.text_index_of(start_line[after_start:], end_token) >= 0 || base.text_index_of(end_line[:end_index], end_token) >= 0
		}
		if force_add do start_index, end_index = -1, -1
	}
	operations: Operations
	if start_index != -1 && end_index != -1 {
		// Consider spaces as part of the comment tokens
		start_length, end_length := len(start_token), len(end_token)
		if c.insert_space && unit_at(start_line, start_index + start_length) == ' ' do start_length += 1
		if c.insert_space && end_index > 0 && unit_at(end_line, end_index - 1) == ' ' {
			end_length += 1
			end_index -= 1
		}
		range := ec.Range{s.start_line_number, start_index + start_length + 1, s.end_line_number, end_index + 1}
		operations = create_remove_block_comment_operations(range, start_length, end_length)
	} else {
		operations = create_add_block_comment_operations(s, start_token, end_token, c.insert_space)
		c.used_end_length = len(end_token) if operations.count == 1 else 0
	}
	for op in operations.ops[:operations.count] do builder.add_tracked_edit_operation(builder.data, op.range, op.text, false)
}

@(private = "file")
block_comment_cursor :: proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
	c := cast(^Block_Comment_Command)data
	inverse := helper.get_inverse_edit_operations(helper.data)
	switch len(inverse) {
	case 0:
		return helper.get_tracked_selection(helper.data, c.selection_id)
	case 2:
		start, end := inverse[0].range, inverse[1].range
		return ec.selection_create(start.end_line_number, start.end_column, end.start_line_number, end.start_column)
	}
	range := inverse[0].range
	column := range.end_column
	if c.used_end_length > 0 do column -= c.used_end_length + 1 // minus 1 space before endToken
	return ec.selection_create(range.end_line_number, column, range.end_line_number, column)
}

Line_Comment_Type :: enum u8 {
	Toggle,
	Force_Add,
	Force_Remove,
}

@(private = "file")
Line_Comment_Command :: struct {
	service:                ^ec.Language_Configuration_Service,
	selection:              ec.Selection,
	indent_size:            int,
	type:                   Line_Comment_Type,
	insert_space:           bool,
	ignore_empty_lines:     bool,
	ignore_first_line:      bool,
	selection_id:           string, // borrowed from the builder
	delta_column:           int,
	move_end_position_down: bool,
}

line_comment_command_create :: proc(
	service: ^ec.Language_Configuration_Service,
	selection: ec.Selection,
	indent_size: int,
	type: Line_Comment_Type,
	insert_space, ignore_empty_lines: bool,
	ignore_first_line := false,
) -> ec.I_Command {
	c := new(Line_Comment_Command, editing_heap())
	c^ = {
		service            = service,
		selection          = selection,
		indent_size        = indent_size,
		type               = type,
		insert_space       = insert_space,
		ignore_empty_lines = ignore_empty_lines,
		ignore_first_line  = ignore_first_line,
	}
	return {
		data                 = c,
		get_edit_operations  = line_comment_edits,
		compute_cursor_state = line_comment_cursor,
		destroy              = proc(data: rawptr) {free(data, editing_heap())},
	}
}

@(private = "file")
Line_Data :: struct {
	ignore: bool,
	offset: int, // of the comment token
	length: int,
}

// Analyze lines and decide which lines are relevant and what the toggle should do.
@(private = "file")
analyze_lines :: proc(c: ^Line_Comment_Command, model: ^ec.Text_Model, s: ec.Selection, config: ec.Comments_Configuration) -> (lines: []Line_Data, should_remove: bool) {
	token := config.line_comment_token
	token_ends_with_space := token[len(token) - 1] == ' '
	lines = make([]Line_Data, s.end_line_number - s.start_line_number + 1, context.temp_allocator)
	only_whitespace_lines := true
	should_remove = c.type != .Force_Add
	for &line, i in lines {
		line.length = len(token)
		if i == 0 && c.ignore_first_line {
			line.ignore = true
			continue
		}
		content := ec.text_model_get_line_content(model, s.start_line_number + i)
		content_start := base.first_non_whitespace_index(content)
		if content_start == -1 {
			// Empty or whitespace only line
			line.ignore = c.ignore_empty_lines
			line.offset = 0 if config.line_comment_no_indent else len(content)
			continue
		}
		only_whitespace_lines = false
		line.offset = 0 if config.line_comment_no_indent else content_start
		if should_remove && !haystack_has_needle_at_offset(content, token, line.offset) {
			// Every line so far has been a line comment, but this one is not
			if c.type == .Toggle do should_remove = false
			else do line.ignore = true
		}
		// Remove a following space if present, unless the comment token brings its own (e.g. `@REM `)
		if should_remove && c.insert_space && !token_ends_with_space && unit_at(content, content_start + line.length) == ' ' do line.length += 1
	}
	if c.type == .Toggle && only_whitespace_lines {
		// For only whitespace lines, we insert comments
		should_remove = false
		// Also, no longer ignore them
		for &line in lines do line.ignore = false
	}
	return
}

@(private = "file")
execute_line_comments :: proc(c: ^Line_Comment_Command, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder, s: ec.Selection, config: ec.Comments_Configuration) {
	lines, should_remove := analyze_lines(c, model, s, config)
	if !should_remove do normalize_insertion_point(model, lines, s.start_line_number, c.indent_size)
	token := config.line_comment_token
	// A comment token that already ends with whitespace (e.g. `@REM `) brings its own separator
	inserted := editing_concat(token, " ") if c.insert_space && token[len(token) - 1] != ' ' else token
	cursor := ec.selection_get_position(s)
	for line, i in lines {
		if line.ignore do continue
		line_number := s.start_line_number + i
		if should_remove {
			builder.add_edit_operation(builder.data, {line_number, line.offset + 1, line_number, line.offset + line.length + 1}, "", false)
			continue
		}
		builder.add_edit_operation(builder.data, {line_number, line.offset + 1, line_number, line.offset + 1}, inserted, false)
		if cursor == {line_number, line.offset + 1} && ec.text_model_get_line_max_column(model, line_number) == cursor.column {
			c.delta_column = len(inserted)
		}
	}
	c.selection_id = builder.track_selection(builder.data, s, nil)
}

// Adjust insertion points to have them vertically aligned in the add line comment case
@(private = "file")
normalize_insertion_point :: proc(model: ^ec.Text_Model, lines: []Line_Data, start_line_number, indent_size: int) {
	next_visible_column :: proc(column, indent_size: int, is_tab: bool) -> int {
		return column + (indent_size - column % indent_size) if is_tab else column + 1
	}
	min_visible_column := 1 << 30
	for line, i in lines {
		if line.ignore do continue
		content := ec.text_model_get_line_content(model, start_line_number + i)
		column := 0
		for j := 0; column < min_visible_column && j < line.offset; j += 1 do column = next_visible_column(column, indent_size, content[j] == '\t')
		min_visible_column = min(min_visible_column, column)
	}
	min_visible_column = min_visible_column / indent_size * indent_size
	for &line, i in lines {
		if line.ignore do continue
		content := ec.text_model_get_line_content(model, start_line_number + i)
		column, j := 0, 0
		for ; column < min_visible_column && j < line.offset; j += 1 do column = next_visible_column(column, indent_size, content[j] == '\t')
		line.offset = j - 1 if column > min_visible_column else j
	}
}

@(private = "file")
attempt_remove_block_comment :: proc(model: ^ec.Text_Model, s: ec.Selection, start_token, end_token: string16) -> (operations: Operations, ok: bool) {
	line_of :: proc(model: ^ec.Text_Model, line_number: int) -> string16 {return ec.text_model_get_line_content(model, line_number)}
	start_line, end_line := s.start_line_number, s.end_line_number
	allowed_before := len(end_token) + max(ec.text_model_get_line_first_non_whitespace_column(model, s.start_line_number), s.start_column)
	start_index := base.text_last_index_of(line_of(model, start_line), start_token, allowed_before - 1)
	end_index := base.text_index_of(line_of(model, end_line), end_token, s.end_column - 1 - len(start_token))
	if start_index != -1 && end_index == -1 {
		end_index = base.text_index_of(line_of(model, start_line), end_token, start_index + len(start_token))
		end_line = start_line
	}
	if start_index == -1 && end_index != -1 {
		start_index = base.text_last_index_of(line_of(model, end_line), start_token, end_index)
		start_line = end_line
	}
	if ec.range_is_empty(s) && (start_index == -1 || end_index == -1) {
		start_index = base.text_index_of(line_of(model, start_line), start_token)
		if start_index != -1 do end_index = base.text_index_of(line_of(model, start_line), end_token, start_index + len(start_token))
	}
	if start_index == -1 || end_index == -1 do return
	// We have to adjust to possible inner white space.
	start_length, end_length := len(start_token), len(end_token)
	if unit_at(line_of(model, start_line), start_index + start_length) == ' ' do start_length += 1
	if unit_at(line_of(model, end_line), end_index - 1) == ' ' {
		end_length += 1
		end_index -= 1
	}
	return create_remove_block_comment_operations({start_line, start_index + start_length + 1, end_line, end_index + 1}, start_length, end_length), true
}

// The language has no line comments: delegate to the block comment command
@(private = "file")
execute_block_comment :: proc(c: ^Line_Comment_Command, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder, s: ec.Selection, config: ec.Comments_Configuration) {
	c.selection_id = builder.track_selection(builder.data, s, nil)
	start_token, end_token := config.block_comment_start_token, config.block_comment_end_token
	if len(start_token) == 0 || len(end_token) == 0 do return // Mode does not support block comments
	operations, removes := attempt_remove_block_comment(model, s, start_token, end_token)
	if !removes {
		first := ec.text_model_get_line_first_non_whitespace_column(model, s.start_line_number)
		// Line is empty or contains only whitespace. Upstream passes on column 0 for a selection, which means column 1.
		if first == 0 do first = ec.text_model_get_line_max_column(model, s.start_line_number) if ec.range_is_empty(s) else 1
		range := ec.Range{s.start_line_number, first, s.end_line_number, ec.text_model_get_line_max_column(model, s.end_line_number)}
		operations = create_add_block_comment_operations(range, start_token, end_token, c.insert_space)
		// Leave cursor after token and Space
		if operations.count == 1 do c.delta_column = len(start_token) + 1
	}
	for op in operations.ops[:operations.count] do builder.add_edit_operation(builder.data, op.range, op.text, false)
}

@(private = "file")
line_comment_edits :: proc(data: rawptr, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
	c := cast(^Line_Comment_Command)data
	s := c.selection
	c.move_end_position_down = false
	if s.start_line_number == s.end_line_number && c.ignore_first_line {
		is_last := s.start_line_number == ec.text_model_get_line_count(model)
		range := ec.Range{s.start_line_number, ec.text_model_get_line_max_column(model, s.start_line_number), s.start_line_number + 1, 1}
		builder.add_edit_operation(builder.data, range, "" if is_last else "\n", false)
		c.selection_id = builder.track_selection(builder.data, s, nil)
		return
	}
	if s.start_line_number < s.end_line_number && s.end_column == 1 {
		c.move_end_position_down = true
		s = ec.selection_set_end_position(s, s.end_line_number - 1, ec.text_model_get_line_max_column(model, s.end_line_number - 1))
	}
	config := comments_at(c.service, model, s.start_line_number, 1)
	if len(config.line_comment_token) > 0 do execute_line_comments(c, model, builder, s, config)
	else do execute_block_comment(c, model, builder, s, config)
}

@(private = "file")
line_comment_cursor :: proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
	c := cast(^Line_Comment_Command)data
	s := helper.get_tracked_selection(helper.data, c.selection_id)
	if c.move_end_position_down do s = ec.selection_set_end_position(s, s.end_line_number + 1, 1)
	return ec.selection_create(s.selection_start_line_number, s.selection_start_column + c.delta_column, s.position_line_number, s.position_column + c.delta_column)
}

@(private = "file")
Line_Action :: struct {
	id, label: string,
	type:      Line_Comment_Type,
}

@(private = "file")
line_actions := [3]Line_Action{
	{"editor.action.commentLine", "Toggle Line Comment", .Toggle},
	{"editor.action.addCommentLine", "Add Line Comment", .Force_Add},
	{"editor.action.removeCommentLine", "Remove Line Comment", .Force_Remove},
}

@(private = "file")
run_line_comment :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	action := cast(^Line_Action)data
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	comments := eb.code_editor_get_options(editor).comments
	Entry :: struct {
		selection:         ec.Selection,
		index:             int,
		ignore_first_line: bool,
	}
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)
	entries := make([]Entry, len(selections), context.temp_allocator)
	for s, i in selections do entries[i] = {s, i, false}
	slice.stable_sort_by(entries, proc(a, b: Entry) -> bool {return ec.range_compare_ranges_using_starts(a.selection, b.selection) < 0})
	// Remove selections that would result in copying the same line
	prev := &entries[0]
	for &curr in entries[1:] {
		if prev.selection.end_line_number != curr.selection.start_line_number do continue
		if prev.index < curr.index {
			curr.ignore_first_line = true
		} else {
			prev.ignore_first_line = true
			prev = &curr
		}
	}
	commands := make([]ec.I_Command, len(entries), context.temp_allocator)
	for entry, i in entries {
		commands[i] = line_comment_command_create(
			model.language_configuration, entry.selection, ec.text_model_get_options(model).indent_size, action.type,
			comments.insert_space, comments.ignore_empty_lines, entry.ignore_first_line,
		)
	}
	editing_execute_commands(editor, action.id, commands)
	return nil
}

@(private = "file")
run_block_comment :: proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	insert_space := eb.code_editor_get_options(editor).comments.insert_space
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)
	commands := make([]ec.I_Command, len(selections), context.temp_allocator)
	for s, i in selections do commands[i] = block_comment_command_create(s, insert_space, model.language_configuration)
	editing_execute_commands(editor, "editor.action.blockComment", commands)
	return nil
}

register_comment :: proc() {
	keys := [3]u32{
		editing_key({.Ctrl_Cmd}, .Slash),
		editing_chord_k(editing_key({.Ctrl_Cmd}, .Key_C)),
		editing_chord_k(editing_key({.Ctrl_Cmd}, .Key_U)),
	}
	line_menu := [1]eb.Command_Menu_Options{
		{menu_id = platform.MENU_MENUBAR_EDIT_MENU, group = "5_insert", order = 1, title = "Toggle Line Comment", mnemonic_title = "&&Toggle Line Comment"},
	}
	for &action, i in line_actions {
		kb := [1]eb.Command_Keybinding_Options{{keys = {primary = keys[i]}, kb_expr = editing_editor_text_focus(), weight = EDITING_WEIGHT}}
		eb.register_editor_action({
			id           = action.id,
			label        = action.label,
			precondition = ec.editor_context_writable(),
			kb_opts      = kb[:],
			menu_opts    = line_menu[:] if i == 0 else nil,
		}, &action, run_line_comment)
	}
	kb := [1]eb.Command_Keybinding_Options{{
		keys = {
			primary = editing_key({.Shift, .Alt}, .Key_A),
			linux   = platform.Platform_Keys{primary = editing_key({.Ctrl_Cmd, .Shift}, .Key_A)},
		},
		kb_expr = editing_editor_text_focus(),
		weight  = EDITING_WEIGHT,
	}}
	menu := [1]eb.Command_Menu_Options{
		{menu_id = platform.MENU_MENUBAR_EDIT_MENU, group = "5_insert", order = 2, title = "Toggle Block Comment", mnemonic_title = "Toggle &&Block Comment"},
	}
	eb.register_editor_action({
		id           = "editor.action.blockComment",
		label        = "Toggle Block Comment",
		precondition = ec.editor_context_writable(),
		kb_opts      = kb[:],
		menu_opts    = menu[:],
	}, nil, run_block_comment)
}
