// Ported from vscode/src/vs/editor/contrib/wordOperations/browser/wordOperations.ts and
// vscode/src/vs/editor/contrib/wordPartOperations/browser/wordPartOperations.ts (MIT)
//
// Upstream has a class for every command; here they are rows of two tables.
package editor_contrib

import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
Move_Kind :: enum u8 {
	Word_Left,
	Word_Right,
	// With the default separators, whatever the setting says
	Word_Accessibility_Left,
	Word_Accessibility_Right,
	Part_Left,
	Part_Right,
}

@(private = "file")
Move_Command :: struct {
	id:                string,
	kind:              Move_Kind,
	navigation_type:   ec.Word_Navigation_Type,
	in_selection_mode: bool,
}

@(private = "file")
word_move_commands := [?]Move_Command{
	{"cursorWordStartLeft", .Word_Left, .Word_Start, false},
	{"cursorWordEndLeft", .Word_Left, .Word_End, false},
	{"cursorWordLeft", .Word_Left, .Word_Start_Fast, false},
	{"cursorWordStartLeftSelect", .Word_Left, .Word_Start, true},
	{"cursorWordEndLeftSelect", .Word_Left, .Word_End, true},
	{"cursorWordLeftSelect", .Word_Left, .Word_Start_Fast, true},
	{"cursorWordStartRight", .Word_Right, .Word_Start, false},
	{"cursorWordEndRight", .Word_Right, .Word_End, false},
	{"cursorWordRight", .Word_Right, .Word_End, false},
	{"cursorWordStartRightSelect", .Word_Right, .Word_Start, true},
	{"cursorWordEndRightSelect", .Word_Right, .Word_End, true},
	{"cursorWordRightSelect", .Word_Right, .Word_End, true},
	// Accessibility navigation commands should only be enabled on windows since they are tuned to what NVDA expects
	{"cursorWordAccessibilityLeft", .Word_Accessibility_Left, .Word_Accessibility, false},
	{"cursorWordAccessibilityLeftSelect", .Word_Accessibility_Left, .Word_Accessibility, true},
	{"cursorWordAccessibilityRight", .Word_Accessibility_Right, .Word_Accessibility, false},
	{"cursorWordAccessibilityRightSelect", .Word_Accessibility_Right, .Word_Accessibility, true},
}

@(private = "file")
part_move_commands := [?]Move_Command{
	{"cursorWordPartLeft", .Part_Left, .Word_Start, false},
	{"cursorWordPartLeftSelect", .Part_Left, .Word_Start, true},
	{"cursorWordPartRight", .Part_Right, .Word_End, false},
	{"cursorWordPartRightSelect", .Part_Right, .Word_End, true},
}

@(private = "file")
Delete_Kind :: enum u8 {
	Word_Left,
	Word_Right,
	Part_Left,
	Part_Right,
}

@(private = "file")
Delete_Command :: struct {
	id:                    string,
	kind:                  Delete_Kind,
	navigation_type:       ec.Word_Navigation_Type,
	whitespace_heuristics: bool,
}

@(private = "file")
word_delete_commands := [?]Delete_Command{
	{"deleteWordStartLeft", .Word_Left, .Word_Start, false},
	{"deleteWordEndLeft", .Word_Left, .Word_End, false},
	{"deleteWordLeft", .Word_Left, .Word_Start, true},
	{"deleteWordStartRight", .Word_Right, .Word_Start, false},
	{"deleteWordEndRight", .Word_Right, .Word_End, false},
	{"deleteWordRight", .Word_Right, .Word_End, true},
}

@(private = "file")
part_delete_commands := [?]Delete_Command{
	{"deleteWordPartLeft", .Part_Left, .Word_Start, true},
	{"deleteWordPartRight", .Part_Right, .Word_End, true},
}

@(private = "file")
separators_of :: proc(editor: ^eb.Code_Editor) -> ^ec.Word_Character_Classifier {
	options := eb.code_editor_get_options(editor)
	return ec.get_map_for_word_separators(options.word_separators, options.word_segmenter_locales)
}

@(private = "file")
run_move :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	command := cast(^Move_Command)data
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	simple := ec.text_model_as_cursor_simple_model(model)
	separators := separators_of(editor)
	if command.kind == .Word_Accessibility_Left || command.kind == .Word_Accessibility_Right {
		separators = ec.get_map_for_word_separators(ec.USUAL_WORD_SEPARATORS, eb.code_editor_get_options(editor).word_segmenter_locales)
	}
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)
	has_multicursor := len(selections) > 1
	for &s in selections {
		position := ec.Position{s.position_line_number, s.position_column}
		to: ec.Position
		switch command.kind {
		case .Word_Left, .Word_Accessibility_Left:
			to = ec.word_operations_move_word_left(separators, simple, position, command.navigation_type, has_multicursor)
		case .Word_Right, .Word_Accessibility_Right:
			to = ec.word_operations_move_word_right(separators, simple, position, command.navigation_type)
		case .Part_Left:
			to = ec.word_part_operations_move_word_part_left(separators, simple, position, has_multicursor)
		case .Part_Right:
			to = ec.word_part_operations_move_word_part_right(separators, simple, position)
		}
		// move just position, or everything
		if command.in_selection_mode do s = ec.selection_create(s.selection_start_line_number, s.selection_start_column, to.line_number, to.column)
		else do s = ec.selection_from_positions(to)
	}
	ec.text_model_push_stack_element(model)
	states := ec.cursor_state_from_model_selections(selections, context.temp_allocator)
	ec.view_model_set_cursor_states(eb.code_editor_get_view_model(editor), "moveWordCommand", .Explicit, states)
	if len(selections) == 1 {
		eb.code_editor_reveal_position(editor, {selections[0].position_line_number, selections[0].position_column}, .Smooth)
	}
	return nil
}

@(private = "file")
run_delete :: proc(data: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
	command := cast(^Delete_Command)data
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	options := eb.code_editor_get_options(editor)
	config := ec.language_configuration_service_get_language_configuration(model.language_configuration, ec.text_model_get_language_id(model))
	ctx := ec.Delete_Word_Context{
		word_separators        = separators_of(editor),
		model                  = ec.text_model_as_cursor_simple_model(model),
		whitespace_heuristics  = command.whitespace_heuristics,
		auto_closing_delete    = options.auto_closing_delete,
		auto_closing_brackets  = options.auto_closing_brackets,
		auto_closing_quotes    = options.auto_closing_quotes,
		auto_closing_pairs     = ec.resolved_language_configuration_get_auto_closing_pairs(config),
		auto_closed_characters = ec.view_model_get_cursor_auto_closed_characters(eb.code_editor_get_view_model(editor), context.temp_allocator),
	}
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)
	commands := make([]ec.I_Command, len(selections), context.temp_allocator)
	for selection, i in selections {
		ctx.selection = selection
		range: Maybe(ec.Range)
		switch command.kind {
		case .Word_Left: range = ec.word_operations_delete_word_left(ctx, command.navigation_type)
		case .Word_Right: range = ec.word_operations_delete_word_right(ctx, command.navigation_type)
		case .Part_Left: range = ec.word_part_operations_delete_word_part_left(ctx)
		case .Part_Right: range = ec.word_part_operations_delete_word_part_right(ctx)
		}
		nothing := ec.Range{1, 1, 1, 1}
		if command.kind == .Word_Right || command.kind == .Part_Right {
			line_count := ec.text_model_get_line_count(model)
			max_column := ec.text_model_get_line_max_column(model, line_count)
			nothing = {line_count, max_column, line_count, max_column}
		}
		commands[i] = ec.replace_command_create(range.? or_else nothing, "")
	}
	editing_execute_commands(editor, command.id, commands)
	return nil
}

@(private = "file")
run_delete_inside_word :: proc(_: rawptr, _: ^platform.Services, editor: ^eb.Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
	model := eb.code_editor_get_model(editor)
	if model == nil do return nil
	object := editing_args_object(args)
	only_word := object != nil && !base.js_value_is_falsy(base.js_object_get(object, "onlyWord"))
	separators := separators_of(editor)
	selections := eb.code_editor_get_selections(editor, context.temp_allocator)
	commands := make([]ec.I_Command, len(selections), context.temp_allocator)
	for selection, i in selections {
		range := ec.word_operations_delete_inside_word(separators, ec.text_model_as_cursor_simple_model(model), selection, only_word)
		commands[i] = ec.replace_command_create(range, "")
	}
	editing_execute_commands(editor, "deleteInsideWord", commands)
	return nil
}

@(private = "file")
delete_inside_word_args: [1]platform.Command_Argument
@(private = "file")
delete_inside_word_metadata: platform.Command_Metadata

// Everywhere / macOS
@(private = "file")
keys :: proc(mods: bit_set[Editing_Mod], mac_mods: bit_set[Editing_Mod], code: base.Key_Code) -> platform.Keybindings {
	return {primary = editing_key(mods, code), mac = platform.Platform_Keys{primary = editing_key(mac_mods, code)}}
}

register_word_operations :: proc() {
	is_windows_screen_reader := platform.context_key_expr_and(
		platform.raw_context_key_expr(platform.CONTEXT_ACCESSIBILITY_MODE_ENABLED),
		platform.raw_context_key_expr(platform.IS_WINDOWS_CONTEXT),
	)
	focus := editing_text_input_focus()
	move_focus := focus
	if is_windows_screen_reader != nil {
		move_focus = platform.context_key_expr_and(focus, platform.context_key_expression_negate(is_windows_screen_reader))
	}
	for &command in word_move_commands {
		k: platform.Keybindings
		switch command.id {
		case "cursorWordLeft": k = keys({.Ctrl_Cmd}, {.Alt}, .Left_Arrow)
		case "cursorWordLeftSelect": k = keys({.Ctrl_Cmd, .Shift}, {.Alt, .Shift}, .Left_Arrow)
		case "cursorWordEndRight": k = keys({.Ctrl_Cmd}, {.Alt}, .Right_Arrow)
		case "cursorWordEndRightSelect": k = keys({.Ctrl_Cmd, .Shift}, {.Alt, .Shift}, .Right_Arrow)
		}
		register(command.id, nil, k, move_focus, &command, run_move)
	}
	for &command in word_delete_commands {
		k: platform.Keybindings
		switch command.id {
		case "deleteWordLeft": k = keys({.Ctrl_Cmd}, {.Alt}, .Backspace)
		case "deleteWordRight": k = keys({.Ctrl_Cmd}, {.Alt}, .Delete)
		}
		register(command.id, ec.editor_context_writable(), k, focus, &command, run_delete)
	}

	delete_inside_word_args[0] = {
		name   = "args",
		schema = eb.command_argument_schema_create(`{"type": "object", "properties": {"onlyWord": {"type": "boolean", "default": false, "description": "Delete only the word and leave surrounding whitespace"}}}`),
	}
	delete_inside_word_metadata = {description = "Delete the word at the cursor", args = delete_inside_word_args[:]}
	eb.register_editor_action({
		id           = "deleteInsideWord",
		label        = "Delete Word",
		precondition = ec.editor_context_writable(),
		metadata     = &delete_inside_word_metadata,
	}, nil, run_delete_inside_word)
}

@(private = "file")
register :: proc(id: string, precondition: ^platform.Context_Key_Expression, k: platform.Keybindings, when_: ^platform.Context_Key_Expression, data: rawptr, run: eb.Editor_Command_Runner) {
	kb := [1]eb.Command_Keybinding_Options{{keys = k, kb_expr = when_, weight = EDITING_WEIGHT}}
	eb.register_editor_command({id = id, precondition = precondition, kb_opts = kb[:] if k.mac != nil else nil}, data, run)
}

register_word_part_operations :: proc() {
	focus := editing_text_input_focus()
	mac :: proc(mods: bit_set[Editing_Mod], code: base.Key_Code) -> platform.Keybindings {
		return {mac = platform.Platform_Keys{primary = editing_key(mods, code)}}
	}
	register("deleteWordPartLeft", ec.editor_context_writable(), mac({.Win_Ctrl, .Alt}, .Backspace), focus, &part_delete_commands[0], run_delete)
	register("deleteWordPartRight", ec.editor_context_writable(), mac({.Win_Ctrl, .Alt}, .Delete), focus, &part_delete_commands[1], run_delete)
	for &command in part_move_commands {
		mods := bit_set[Editing_Mod]{.Win_Ctrl, .Alt}
		if command.in_selection_mode do mods += {.Shift}
		register(command.id, nil, mac(mods, .Left_Arrow if command.kind == .Part_Left else .Right_Arrow), focus, &command, run_move)
	}
	// Register previous ids for compatibility purposes
	_ = platform.commands_registry_register_command_alias("cursorWordPartStartLeft", "cursorWordPartLeft")
	_ = platform.commands_registry_register_command_alias("cursorWordPartStartLeftSelect", "cursorWordPartLeftSelect")
}
