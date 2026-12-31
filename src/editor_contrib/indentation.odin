// Ported from vscode/src/vs/editor/contrib/indentation/{browser/indentation.ts,common/indentation.ts,common/indentUtils.ts} (MIT)
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import pui "hc:platform_ui"

AUTO_INDENT_ON_PASTE_ID :: "editor.contrib.autoIndentOnPaste"

// ---- common/indentation.ts

@(private = "file")
is_model_empty :: proc(model: ^ec.Text_Model) -> bool {
	return ec.text_model_get_line_count(model) == 1 && ec.text_model_get_line_max_column(model, 1) == 1
}

// Shifts one level; the result is in the temporary allocator.
@(private = "file")
shifted :: proc(indentation: string16, options: ec.Text_Model_Resolved_Options, unshift: bool) -> string16 {
	shift := ec.shift_command_unshift_indent if unshift else ec.shift_command_shift_indent
	return shift(indentation, len(indentation) + 1, options.tab_size, options.indent_size, options.insert_spaces, context.temp_allocator)
}

// Everything is in the temporary allocator.
@(private)
indentation_get_reindent_edits :: proc(model: ^ec.Text_Model, service: ^ec.Language_Configuration_Service, start, end: int) -> []ec.Identified_Single_Edit_Operation {
	if is_model_empty(model) || service == nil do return nil
	rules := ec.language_configuration_service_get_language_configuration(service, ec.text_model_get_language_id(model)).indent_rules_support
	if rules == nil do return nil
	processed := ec.Processed_Indent_Rules_Support{ec.virtual_model_from_text_model(model), rules, service}
	first, last := start, min(end, ec.text_model_get_line_count(model))
	// Skip `unIndentedLinePattern` lines
	for first <= last && ec.processed_indent_rules_support_should_ignore(&processed, first) do first += 1
	if first > last - 1 do return nil
	options := ec.text_model_get_options(model)

	edits := make([dynamic]ec.Identified_Single_Edit_Operation, context.temp_allocator)
	// indentation being passed to lines below
	// Calculate indentation for the first line
	// If there is no passed-in indentation, we use the indentation of the first line as base.
	global_indent := base.text_clone(base.get_leading_whitespace(ec.text_model_get_line_content(model, first)), context.temp_allocator)
	// ideal_indent doesn't equal global_indent when there is a line matching `indentNextLinePattern`.
	ideal_indent := global_indent
	if ec.processed_indent_rules_support_should_increase(&processed, first) {
		ideal_indent = shifted(ideal_indent, options, false)
		global_indent = shifted(global_indent, options, false)
	} else if ec.processed_indent_rules_support_should_indent_next_line(&processed, first) {
		ideal_indent = shifted(ideal_indent, options, false)
	}
	// Calculate indentation adjustment for all following lines
	for line_number in first + 1 ..= last {
		if is_line_start_inside_string(model, line_number) do continue
		old_indentation := base.get_leading_whitespace(ec.text_model_get_line_content(model, line_number))
		current_ideal := ideal_indent
		if ec.processed_indent_rules_support_should_decrease(&processed, line_number, current_ideal) {
			ideal_indent = shifted(ideal_indent, options, true)
			global_indent = shifted(global_indent, options, true)
		}
		if old_indentation != ideal_indent {
			text := ec.normalize_indentation(ideal_indent, options.indent_size, options.insert_spaces, context.temp_allocator)
			append(&edits, ec.Identified_Single_Edit_Operation{
				operation = ec.edit_operation_replace_move({line_number, 1, line_number, len(old_indentation) + 1}, text),
			})
		}
		// calculate the ideal indentation of the next line
		if ec.processed_indent_rules_support_should_ignore(&processed, line_number) {
			// In reindent phase, if the line matches `unIndentedLinePattern` we inherit indentation from above lines
			// but don't change the two indentations.
			continue
		} else if ec.processed_indent_rules_support_should_increase(&processed, line_number, current_ideal) {
			global_indent = shifted(global_indent, options, false)
			ideal_indent = global_indent
		} else if ec.processed_indent_rules_support_should_indent_next_line(&processed, line_number, current_ideal) {
			ideal_indent = shifted(ideal_indent, options, false)
		} else {
			ideal_indent = global_indent
		}
	}
	return edits[:]
}

@(private = "file")
is_line_start_inside_string :: proc(model: ^ec.Text_Model, line_number: int) -> bool {
	if !ec.tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, line_number) do return false
	ec.tokenization_text_model_part_tokenize_if_cheap(model.tokenization, line_number)
	tokens := ec.tokenization_text_model_part_get_line_tokens(model.tokenization, line_number)
	starts_with_string := ec.line_tokens_get_standard_token_type(tokens, 0) == .String
	line := ec.text_model_get_line_content(model, line_number)
	if len(line) > 0 && !starts_with_string do return false
	if starts_with_string && len(base.get_leading_whitespace(line)) > 0 do return true
	// Tokenize inserted whitespace to distinguish a new string from a continuation, including on empty lines.
	lines := [1]string16{editing_concat(" ", line)}
	with_indent := ec.tokenization_text_model_part_tokenize_lines_at(model.tokenization, line_number, lines[:], context.temp_allocator)
	return len(with_indent) > 0 && ec.line_tokens_get_standard_token_type(with_indent[0], 0) == .String
}

// ---- Commands that convert the indentation of the whole document

@(private = "file")
Convert_Command :: struct {
	selection:      ec.Selection,
	tab_size:       int,
	tabs_to_spaces: bool,
	selection_id:   string, // borrowed from the builder
}

indentation_convert_command_create :: proc(selection: ec.Selection, tab_size: int, tabs_to_spaces: bool) -> ec.I_Command {
	c := new(Convert_Command, editing_heap())
	c.selection, c.tab_size, c.tabs_to_spaces = selection, tab_size, tabs_to_spaces
	return {
		data = c,
		get_edit_operations = convert_edits,
		compute_cursor_state = proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
			return helper.get_tracked_selection(helper.data, (cast(^Convert_Command)data).selection_id)
		},
		destroy = proc(data: rawptr) {free(data, editing_heap())},
	}
}

@(private = "file")
convert_edits :: proc(data: rawptr, model: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
	c := cast(^Convert_Command)data
	c.selection_id = builder.track_selection(builder.data, c.selection, nil)
	if is_model_empty(model) do return
	text: [dynamic]u16
	defer delete(text)
	for line_number in 1 ..= ec.text_model_get_line_count(model) {
		end := ec.text_model_get_line_first_non_whitespace_column(model, line_number)
		if end == 0 do end = ec.text_model_get_line_max_column(model, line_number)
		if end == 1 do continue
		original := ec.text_model_get_line_content(model, line_number)[:end - 1]
		clear(&text)
		if c.tabs_to_spaces {
			for i in 0 ..< len(original) {
				if original[i] == '\t' do for _ in 0 ..< c.tab_size do append(&text, ' ')
				else do append(&text, original[i])
			}
		} else {
			// Every run of `tab_size` spaces becomes a tab
			spaces := 0
			for i in 0 ..< len(original) {
				if original[i] != ' ' {
					spaces = 0
					append(&text, original[i])
					continue
				}
				spaces += 1
				append(&text, ' ')
				if spaces == c.tab_size {
					resize(&text, len(text) - spaces)
					append(&text, '\t')
					spaces = 0
				}
			}
		}
		builder.add_edit_operation(builder.data, {line_number, 1, line_number, end}, string16(text[:]), false)
	}
}

@(private = "file")
run_convert :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	to_spaces := data != nil
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	selection, ok := eb.code_editor_get_selection(editor).?
	if !ok do return nil
	commands := [1]ec.I_Command{indentation_convert_command_create(selection, ec.text_model_get_options(model).tab_size, to_spaces)}
	editing_execute_commands(editor, "editor.action.indentationToSpaces" if to_spaces else "editor.action.indentationToTabs", commands[:])
	if current := eb.code_editor_get_model(editor); current != nil do ec.text_model_update_options(current, {insert_spaces = to_spaces})
	return nil
}

// ---- The size of the indentation

@(private = "file")
Size_Action :: struct {
	id, label, description: string,
	insert_spaces:          bool,
	display_size_only:      bool,
	metadata:               platform.Command_Metadata,
}

@(private = "file")
size_actions := [3]Size_Action{
	{id = "editor.action.indentUsingTabs", label = "Indent Using Tabs", description = "Use indentation with tabs."},
	{id = "editor.action.indentUsingSpaces", label = "Indent Using Spaces", description = "Use indentation with spaces.", insert_spaces = true},
	{id = "editor.action.changeTabDisplaySize", label = "Change Tab Display Size", description = "Change the space size equivalent of the tab.", insert_spaces = true, display_size_only = true},
}

@(private = "file")
SIZE_LABELS := [8]string16{"1", "2", "3", "4", "5", "6", "7", "8"}

@(private = "file")
Size_Pick :: struct {
	action:   ^Size_Action,
	services: ^platform.Services,
	uri:      base.Uri, // owned: the document may be closed in the meantime
	items:    [8]pui.Quick_Pick_Item,
	pointers: [8]^pui.Quick_Pick_Item,
	active:   int,
}

@(private = "file")
run_change_size :: proc(data: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	models := platform.services_get(services, ec.Model_Service)
	model := eb.code_editor_get_model(editor)
	if model == nil || models == nil || platform.services_get(services, pui.Quick_Input_Service) == nil do return nil
	configured := ec.model_service_get_creation_options(models, ec.text_model_get_language_id(model), model.uri, model.is_for_simple_widget).tab_size
	current := ec.text_model_get_options(model).tab_size

	pick := new(Size_Pick, editing_heap())
	pick.action = cast(^Size_Action)data
	pick.services = services
	pick.uri = base.uri_clone(model.uri, editing_heap())
	// auto focus the tabSize set for the current editor
	pick.active = clamp(current - 1, 0, 7)
	for &item, i in pick.items {
		pick.pointers[i] = &item
		item.label = SIZE_LABELS[i]
		switch n := i + 1; {
		case n == configured && n == current: item.description = "Configured Tab Size"
		case n == configured: item.description = "Default Tab Size"
		case n == current: item.description = "Current Tab Size"
		}
	}
	// quick input is sensitive to being opened so soon after another
	base.set_timeout(50, pick, show_size_pick)
	return nil
}

@(private = "file")
show_size_pick :: proc(data: rawptr) {
	pick := cast(^Size_Pick)data
	quick_input := platform.services_get(pick.services, pui.Quick_Input_Service)
	if quick_input == nil {
		size_pick_destroy(pick)
		return
	}
	picks := base.promise_resolved(pick.pointers[:])
	defer base.promise_release(picks)
	active := base.promise_resolved(pick.pointers[pick.active])
	defer base.promise_release(active)
	promise := pui.quick_input_service_pick(quick_input, picks, {placeholder = "Select Tab Size for Current File", active_item = active})
	defer base.promise_release(promise)
	base.promise_then(promise, pick, proc(data: rawptr, result: pui.Quick_Pick_Result, err: base.Error) {
		pick := cast(^Size_Pick)data
		defer size_pick_destroy(pick)
		if err != nil || !result.accepted || len(result.items) == 0 do return
		models := platform.services_get(pick.services, ec.Model_Service)
		if models == nil do return
		model := ec.model_service_get_model(models, pick.uri)
		if model == nil do return
		for &item, i in pick.items {
			if result.items[0] != &item do continue
			size := i + 1
			if pick.action.display_size_only do ec.text_model_update_options(model, {tab_size = size})
			else do ec.text_model_update_options(model, {tab_size = size, indent_size = size, insert_spaces = pick.action.insert_spaces})
		}
	}, proc(data: rawptr) {size_pick_destroy(cast(^Size_Pick)data)})
}

@(private = "file")
size_pick_destroy :: proc(pick: ^Size_Pick) {
	base.uri_destroy(pick.uri, editing_heap())
	free(pick, editing_heap())
}

@(private = "file")
run_detect_indentation :: proc(_: rawptr, services: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	models := platform.services_get(services, ec.Model_Service)
	model := eb.code_editor_get_model(editor)
	if model == nil || models == nil do return nil
	options := ec.model_service_get_creation_options(models, ec.text_model_get_language_id(model), model.uri, model.is_for_simple_widget)
	ec.text_model_detect_indentation(model, options.insert_spaces, options.tab_size)
	return nil
}

// ---- Reindent

@(private = "file")
run_reindent :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	only_selected := data != nil
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	service := model.language_configuration
	id := "editor.action.reindentselectedlines" if only_selected else "editor.action.reindentlines"
	edits := make([dynamic]ec.Identified_Single_Edit_Operation, context.temp_allocator)
	if only_selected {
		for s in eb.code_editor_get_selections(editor, context.temp_allocator) {
			start, end := s.start_line_number, s.end_line_number
			if start != end && s.end_column == 1 do end -= 1
			if start == 1 {
				if start == end do continue
			} else {
				start -= 1
			}
			append(&edits, ..indentation_get_reindent_edits(model, service, start, end))
		}
	} else {
		append(&edits, ..indentation_get_reindent_edits(model, service, 1, ec.text_model_get_line_count(model)))
	}
	if len(edits) == 0 do return nil
	eb.code_editor_push_undo_stop(editor)
	eb.code_editor_execute_edits(editor, id, edits[:])
	eb.code_editor_push_undo_stop(editor)
	return nil
}

// ---- Auto indent on paste

@(private = "file")
Paste_Command :: struct {
	edits:             []ec.Single_Edit_Operation, // owned
	initial_selection: ec.Selection,
	selection_id:      string, // borrowed from the builder
}

// Copies the edits.
auto_indent_on_paste_command_create :: proc(edits: []ec.Single_Edit_Operation, initial_selection: ec.Selection) -> ec.I_Command {
	c := new(Paste_Command, editing_heap())
	c.edits = make([]ec.Single_Edit_Operation, len(edits), editing_heap())
	for edit, i in edits do c.edits[i] = {edit.range, base.text_clone(edit.text, editing_heap()), edit.force_move_markers}
	c.initial_selection = initial_selection
	return {
		data = c,
		get_edit_operations = proc(data: rawptr, _: ^ec.Text_Model, builder: ec.Edit_Operation_Builder) {
			c := cast(^Paste_Command)data
			for edit in c.edits do builder.add_edit_operation(builder.data, edit.range, edit.text, false)
			s := c.initial_selection
			track_previous: Maybe(bool)
			if len(c.edits) == 1 && ec.range_is_empty(s) {
				r := c.edits[0].range
				if r.start_column == s.end_column && r.start_line_number == s.end_line_number do track_previous = true
				else if r.end_column == s.start_column && r.end_line_number == s.start_line_number do track_previous = false
			}
			c.selection_id = builder.track_selection(builder.data, s, track_previous)
		},
		compute_cursor_state = proc(data: rawptr, _: ^ec.Text_Model, helper: ec.Cursor_State_Computer_Data) -> ec.Selection {
			return helper.get_tracked_selection(helper.data, (cast(^Paste_Command)data).selection_id)
		},
		destroy = proc(data: rawptr) {
			c := cast(^Paste_Command)data
			for edit in c.edits do delete(edit.text, editing_heap())
			delete(c.edits, editing_heap())
			free(c, editing_heap())
		},
	}
}

@(private = "file")
Auto_Indent_On_Paste :: struct {
	editor:   ^eb.Code_Editor,
	store:    base.Disposable_Store,
	on_paste: base.Disposable,
}

@(private = "file")
auto_indent_create :: proc(editor: ^eb.Code_Editor) -> ec.Editor_Contribution {
	a := new(Auto_Indent_On_Paste, editing_heap())
	a.editor = editor
	a.store.items.allocator = editing_heap()
	base.store_add(&a.store, base.subscribe(&editor.on_did_change_configuration, a, proc(data: rawptr, _: ec.Configuration_Changed_Event) {
		auto_indent_update(cast(^Auto_Indent_On_Paste)data)
	}))
	base.store_add(&a.store, base.subscribe(&editor.on_did_change_model, a, proc(data: rawptr, _: ec.Model_Changed_Event) {
		auto_indent_update(cast(^Auto_Indent_On_Paste)data)
	}))
	base.store_add(&a.store, base.subscribe(&editor.on_did_change_model_language, a, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		auto_indent_update(cast(^Auto_Indent_On_Paste)data)
	}))
	return {data = a, dispose = proc(data: rawptr) {
		a := cast(^Auto_Indent_On_Paste)data
		base.dispose(&a.on_paste)
		base.store_destroy(&a.store)
		free(a, editing_heap())
	}}
}

@(private = "file")
auto_indent_update :: proc(a: ^Auto_Indent_On_Paste) {
	// clean up
	base.dispose(&a.on_paste)
	// we are disabled
	options := eb.code_editor_get_options(a.editor)
	if !options.auto_indent_on_paste || options.auto_indent < .Full do return
	// no model
	if !editing_has_model(a.editor) do return
	a.on_paste = base.subscribe(&a.editor.on_did_paste, a, proc(data: rawptr, e: eb.Paste_Event) {
		auto_indent_trigger(cast(^Auto_Indent_On_Paste)data, e.range)
	})
}

@(private = "file")
is_blank :: proc(text: string16) -> bool {return len(base.text_trim_start(text)) == 0}

// `substring`
@(private = "file")
part :: proc(text: string16, start, end: int) -> string16 {
	to := clamp(end, 0, len(text))
	return text[clamp(start, 0, to):to]
}

@(private = "file")
contains_only_whitespace :: proc(model: ^ec.Text_Model, range: ec.Range) -> bool {
	for i in range.start_line_number ..= range.end_line_number {
		line := ec.text_model_get_line_content(model, i)
		start := range.start_column - 1 if i == range.start_line_number else 0
		end := range.end_column - 1 if i == range.end_line_number else len(line)
		if !is_blank(part(line, start, end)) do return false
	}
	return true
}

@(private = "file")
is_in_string :: proc(model: ^ec.Text_Model, position: ec.Position) -> bool {
	type, ok := ec.get_standard_token_type_at_position(model, position)
	return ok && type == .String
}

// The model with another text for one line.
@(private = "file")
One_Line_Model :: struct {
	model: ^ec.Text_Model,
	line:  int,
	text:  string16,
}

@(private = "file")
auto_indent_trigger :: proc(a: ^Auto_Indent_On_Paste, range: ec.Range) {
	selections := eb.code_editor_get_selections(a.editor, context.temp_allocator)
	if len(selections) != 1 do return
	model := eb.code_editor_get_model(a.editor)
	if model == nil || contains_only_whitespace(model, range) do return
	editor_options := eb.code_editor_get_options(a.editor)
	if !editor_options.auto_indent_on_paste_within_string &&
	   (is_in_string(model, ec.range_get_start_position(range)) || is_in_string(model, ec.range_get_end_position(range))) {
		return
	}
	if !ec.tokenization_text_model_part_is_cheap_to_tokenize(model.tokenization, range.start_line_number) do return

	service := model.language_configuration
	language_id := ec.text_model_get_language_id(model)
	options := ec.text_model_get_options(model)
	converter := ec.Indent_Converter{
		data = &options,
		shift_indent = proc(data: rawptr, indentation: string16) -> string16 {
			return shifted(indentation, (cast(^ec.Text_Model_Resolved_Options)data)^, false)
		},
		unshift_indent = proc(data: rawptr, indentation: string16) -> string16 {
			return shifted(indentation, (cast(^ec.Text_Model_Resolved_Options)data)^, true)
		},
	}
	edits := make([dynamic]ec.Single_Edit_Operation, context.temp_allocator)
	start := range.start_line_number
	first_text := base.text_clone(ec.text_model_get_line_content(model, start), context.temp_allocator)
	if is_blank(part(first_text, 0, range.start_column - 1)) {
		indent, ok := ec.get_good_indent_for_line(editor_options.auto_indent, ec.virtual_model_from_text_model(model), language_id, start, converter, service)
		if ok {
			old_indentation := base.get_leading_whitespace(first_text)
			count := editing_get_space_count(indent, options.tab_size)
			if count != editing_get_space_count(old_indentation, options.tab_size) {
				new_indent := editing_generate_indent(count, options.tab_size, options.insert_spaces)
				append(&edits, ec.Single_Edit_Operation{range = {start, 1, start, len(old_indentation) + 1}, text = new_indent})
				first_text = editing_concat(new_indent, first_text[len(old_indentation):])
			} else {
				metadata, has_metadata := ec.get_indent_metadata(model, start, service)
				if has_metadata && (metadata == {} || metadata == {.Unindent}) {
					// we paste content into a line where only contains whitespaces
					// after pasting, the indentation of the first line is already correct
					// the first line doesn't match any indentation rule
					// then no-op.
					return
				}
			}
		}
	}
	first_line := start
	// ignore empty or ignored lines
	for start < range.end_line_number && is_blank(ec.text_model_get_line_content(model, start + 1)) do start += 1

	if start != range.end_line_number {
		one := One_Line_Model{model, first_line, first_text}
		virtual := ec.Virtual_Model{
			data = &one,
			get_line_tokens = proc(data: rawptr, line_number: int) -> ec.View_Line_Tokens {
				inner := ec.virtual_model_from_text_model((cast(^One_Line_Model)data).model)
				return inner.get_line_tokens(inner.data, line_number)
			},
			get_language_id = proc(data: rawptr) -> string {return ec.text_model_get_language_id((cast(^One_Line_Model)data).model)},
			get_language_id_at_position = proc(data: rawptr, line_number, column: int) -> string {
				return ec.text_model_get_language_id_at_position((cast(^One_Line_Model)data).model, line_number, column)
			},
			get_line_content = proc(data: rawptr, line_number: int) -> string16 {
				one := cast(^One_Line_Model)data
				return one.text if line_number == one.line else ec.text_model_get_line_content(one.model, line_number)
			},
		}
		indent, ok := ec.get_good_indent_for_line(editor_options.auto_indent, virtual, language_id, start + 1, converter, service)
		if ok {
			old := editing_get_space_count(base.get_leading_whitespace(ec.text_model_get_line_content(model, start + 1)), options.tab_size)
			offset := editing_get_space_count(indent, options.tab_size) - old
			if offset != 0 do for i in start + 1 ..= range.end_line_number {
				original := base.get_leading_whitespace(ec.text_model_get_line_content(model, i))
				new_indent := editing_generate_indent(editing_get_space_count(original, options.tab_size) + offset, options.tab_size, options.insert_spaces)
				if new_indent != original do append(&edits, ec.Single_Edit_Operation{range = {i, 1, i, len(original) + 1}, text = new_indent})
			}
		}
	}
	if len(edits) == 0 do return
	eb.code_editor_push_undo_stop(a.editor)
	eb.code_editor_execute_command(a.editor, "autoIndentOnPaste", auto_indent_on_paste_command_create(edits[:], selections[0]))
	eb.code_editor_push_undo_stop(a.editor)
}

@(private = "file")
Simple_Action :: struct {
	id, label, description: string,
	needs_writable:         bool,
	data:                   rawptr,
	run:                    eb.Editor_Command_Runner,
	metadata:               platform.Command_Metadata,
}

@(private = "file")
yes: u8 // its address stands for true

@(private = "file")
simple_actions := [?]Simple_Action{
	{id = "editor.action.indentationToSpaces", label = "Convert Indentation to Spaces", description = "Convert the tab indentation to spaces.", needs_writable = true, data = &yes, run = run_convert},
	{id = "editor.action.indentationToTabs", label = "Convert Indentation to Tabs", description = "Convert the spaces indentation to tabs.", needs_writable = true, run = run_convert},
	{id = "editor.action.detectIndentation", label = "Detect Indentation from Content", description = "Detect the indentation from content.", run = run_detect_indentation},
	{id = "editor.action.reindentlines", label = "Reindent Lines", description = "Reindent the lines of the editor.", needs_writable = true, run = run_reindent},
	{id = "editor.action.reindentselectedlines", label = "Reindent Selected Lines", description = "Reindent the selected lines of the editor.", needs_writable = true, data = &yes, run = run_reindent},
}

register_indentation :: proc() {
	eb.register_editor_contribution(AUTO_INDENT_ON_PASTE_ID, auto_indent_create, .Before_First_Interaction)
	for &action in simple_actions {
		action.metadata = {description = action.description}
		eb.register_editor_action({
			id           = action.id,
			label        = action.label,
			precondition = ec.editor_context_writable() if action.needs_writable else nil,
			metadata     = &action.metadata,
		}, action.data, action.run)
	}
	for &action in size_actions {
		action.metadata = {description = action.description}
		eb.register_editor_action({id = action.id, label = action.label, metadata = &action.metadata}, &action, run_change_size)
	}
}
