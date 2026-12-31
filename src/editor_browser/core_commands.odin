// Ported from vscode/src/vs/editor/browser/coreCommands.ts (MIT)
//
// Cursor movement, scrolling, selection and basic editing. View_Controller and contributions call the `core_navigation_*` and
// `core_editing_*` procs directly; register_core_commands makes them commands with keybindings.
package editor_browser

import "base:runtime"
import "core:math"
import "core:strconv"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"

@(private = "file")
heap :: proc() -> runtime.Allocator {return runtime.heap_allocator()}

// ---------------------------------------------------------------------------------------------------------------------
// editorScroll

Editor_Scroll_Direction :: enum u8 {
	Up,
	Right,
	Down,
	Left,
}

Editor_Scroll_Unit :: enum u8 {
	Line,
	Wrapped_Line,
	Page,
	Half_Page,
	Editor,
	Column,
}

Editor_Scroll_Arguments :: struct {
	direction:     Editor_Scroll_Direction,
	unit:          Editor_Scroll_Unit,
	value:         int,
	reveal_cursor: bool,
	select:        bool,
}

@(private = "file")
is_absent_or :: proc(object: ^base.Js_Object, key: string, $T: typeid) -> bool {
	value := base.js_object_get(object, key)
	if value == nil do return true
	_, ok := value.(T)
	return ok
}

@(private = "file")
object_of :: proc(arg: any) -> ^base.Js_Object {
	args := [1]any{arg}
	object, _ := platform.command_arg_js(args[:], 0).(^base.Js_Object)
	return object
}

@(private = "file")
is_editor_scroll_args :: proc(arg: any) -> bool {
	object := object_of(arg)
	if object == nil do return false
	if _, ok := base.js_object_get(object, "to").(string); !ok do return false
	return is_absent_or(object, "by", string) && is_absent_or(object, "value", f64) && is_absent_or(object, "revealCursor", bool)
}

// ok is false without a known direction.
editor_scroll_parse :: proc(args: ^base.Js_Object) -> (result: Editor_Scroll_Arguments, ok: bool) {
	switch base.js_object_get(args, "to").(string) or_else "" {
	case "up": result.direction = .Up
	case "right": result.direction = .Right
	case "down": result.direction = .Down
	case "left": result.direction = .Left
	case: return // illegal arguments
	}
	switch base.js_object_get(args, "by").(string) or_else "" {
	case "line": result.unit = .Line
	case "page": result.unit = .Page
	case "halfPage": result.unit = .Half_Page
	case "editor": result.unit = .Editor
	case "column": result.unit = .Column
	case: result.unit = .Wrapped_Line
	}
	value := base.js_object_get(args, "value").(f64) or_else 0
	result.value = value == 0 ? 1 : int(math.floor(value))
	result.reveal_cursor = !base.js_value_is_falsy(base.js_object_get(args, "revealCursor"))
	result.select = !base.js_value_is_falsy(base.js_object_get(args, "select"))
	return result, true
}

// Does nothing for a unit that does not fit the direction.
core_navigation_editor_scroll :: proc(vm: ^ec.View_Model, source: string, args: Editor_Scroll_Arguments) {
	layout := vm.view_layout
	horizontal := args.direction == .Left || args.direction == .Right
	if horizontal != (args.unit == .Column) do return
	if horizontal {
		delta := f64(args.direction == .Left ? -args.value : args.value)
		left := ec.view_layout_get_current_scroll_left(layout) + delta * f64(ec.view_model_get_cursor_config(vm).typical_halfwidth_character_width)
		ec.view_layout_set_scroll_position(layout, {scroll_left = left}, .Smooth)
		return
	}
	desired_scroll_top := compute_desired_scroll_top(vm, args)
	if args.reveal_cursor {
		// must ensure cursor is in new visible range
		visible := ec.view_model_get_completely_visible_view_range_at_scroll_top(vm, desired_scroll_top)
		padded := ec.view_model_get_view_range_with_cursor_padding(vm, visible)
		state := ec.cursor_move_commands_find_position_in_viewport_if_outside(vm, ec.view_model_get_primary_cursor_state(vm), padded, args.select)
		ec.view_model_set_cursor_states(vm, source, .Explicit, {state})
	}
	ec.view_layout_set_scroll_position(layout, {scroll_top = desired_scroll_top}, .Smooth)
}

@(private = "file")
compute_desired_scroll_top :: proc(vm: ^ec.View_Model, args: Editor_Scroll_Arguments) -> f64 {
	layout := vm.view_layout
	config := ec.view_model_get_cursor_config(vm)
	lines: int
	#partial switch args.unit {
	case .Line:
		// scrolling by model lines
		converter := vm.coordinates_converter
		viewport := ec.view_layout_get_future_viewport(layout)
		visible_view_range := ec.view_model_get_completely_visible_view_range_at_scroll_top(vm, viewport.top)
		first := converter.convert_view_range_to_model_range(converter.data, visible_view_range).start_line_number
		top_line := args.direction == .Up ? max(1, first - args.value) : min(ec.text_model_get_line_count(vm.model), first + args.value)
		view_position := converter.convert_model_position_to_view_position(converter.data, {top_line, 1})
		return ec.view_layout_get_vertical_offset_for_line_number(layout, view_position.line_number)
	case .Editor:
		top_line := 0
		if args.direction == .Down do top_line = ec.text_model_get_line_count(vm.model) - config.page_size
		return ec.view_layout_get_vertical_offset_for_line_number(layout, top_line)
	case .Page: lines = config.page_size * args.value
	case .Half_Page: lines = int(math.floor(f64(config.page_size) / 2 + 0.5)) * args.value
	case: lines = args.value
	}
	if args.direction == .Up do lines = -lines
	return ec.view_layout_get_current_scroll_top(layout) + f64(lines) * f64(config.line_height)
}

// ---------------------------------------------------------------------------------------------------------------------
// Navigation

Navigation_Command_Reveal_Type :: enum u8 {
	Regular, // do regular revealing
	Minimal, // do only minimal revealing
	None, // do not reveal the position
}

Move_Command_Options :: struct {
	source:        string, // "mouse", "keyboard", ...
	position:      ec.Position,
	view_position: Maybe(ec.Position),
	reveal_type:   Navigation_Command_Reveal_Type,
}

Column_Select_Command_Options :: struct {
	source:           string,
	position:         ec.Position,
	view_position:    ec.Position,
	mouse_column:     int,
	do_column_select: bool,
}

Create_Cursor_Command_Options :: struct {
	source:        string,
	position:      ec.Position,
	view_position: Maybe(ec.Position),
	whole_line:    bool,
}

Set_Selection_Command_Options :: struct {
	source:    string,
	selection: ec.Selection,
}

Source_Command_Options :: struct {
	source: string,
}

@(private = "file")
set_states :: proc(vm: ^ec.View_Model, source: string, states: ..ec.Partial_Cursor_State) -> bool {
	ec.text_model_push_stack_element(vm.model)
	return ec.view_model_set_cursor_states(vm, source, .Explicit, states)
}

// The states go away with the next frame.
@(private = "file")
cursor_states :: proc(vm: ^ec.View_Model) -> []ec.Cursor_State {
	return ec.view_model_get_cursor_states(vm, context.temp_allocator)
}

@(private = "file")
partial_states :: proc(states: []ec.Cursor_State) -> [dynamic]ec.Partial_Cursor_State {
	result := make([dynamic]ec.Partial_Cursor_State, 0, len(states) + 1, context.temp_allocator)
	for state in states do append(&result, ec.cursor_state_to_partial(state))
	return result
}

@(private = "file")
base_move_to :: proc(vm: ^ec.View_Model, args: Move_Command_Options, in_selection_mode: bool) {
	state := ec.cursor_move_commands_move_to(vm, ec.view_model_get_primary_cursor_state(vm), in_selection_mode, args.position, args.view_position)
	if set_states(vm, args.source, state) && args.reveal_type != .None do ec.view_model_reveal_all_cursors(vm, args.source, true, true)
}

core_navigation_move_to :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {base_move_to(vm, args, false)}

core_navigation_move_to_select :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {base_move_to(vm, args, true)}

@(private = "file")
apply_column_select :: proc(vm: ^ec.View_Model, source: string, result: ec.Column_Select_Result) {
	states := make([]ec.Partial_Cursor_State, len(result.view_states), context.temp_allocator)
	for state, i in result.view_states do states[i] = ec.cursor_state_from_view_state(state)
	ec.view_model_set_cursor_states(vm, source, .Explicit, states)
	ec.view_model_set_cursor_column_select_data(vm, {
		is_real                 = true,
		from_view_line_number   = result.from_line_number,
		from_view_visual_column = result.from_visual_column,
		to_view_line_number     = result.to_line_number,
		to_view_visual_column   = result.to_visual_column,
	})
	if result.reversed do ec.view_model_reveal_top_most_cursor(vm, source)
	else do ec.view_model_reveal_bottom_most_cursor(vm, source)
}

core_navigation_column_select :: proc(vm: ^ec.View_Model, args: Column_Select_Command_Options) {
	ec.text_model_push_stack_element(vm.model)
	prev := ec.view_model_get_cursor_column_select_data(vm)
	position := ec.text_model_validate_position(vm.model, args.position)
	converter := vm.coordinates_converter
	view_position := converter.validate_view_position(converter.data, args.view_position, position)
	from_line, from_column := view_position.line_number, args.mouse_column - 1
	if args.do_column_select do from_line, from_column = prev.from_view_line_number, prev.from_view_visual_column
	apply_column_select(vm, args.source, ec.column_selection_column_select(
		ec.view_model_get_cursor_config(vm),
		ec.view_model_as_cursor_simple_model(vm),
		from_line,
		from_column,
		view_position.line_number,
		args.mouse_column - 1,
		context.temp_allocator,
	))
}

@(private = "file")
column_select_towards :: proc(vm: ^ec.View_Model, source: string, direction: ec.Cursor_Move_Direction, is_paged: bool) {
	ec.text_model_push_stack_element(vm.model)
	prev := ec.view_model_get_cursor_column_select_data(vm)
	config, model := ec.view_model_get_cursor_config(vm), ec.view_model_as_cursor_simple_model(vm)
	result: ec.Column_Select_Result
	#partial switch direction {
	case .Left: result = ec.column_selection_column_select_left(config, model, prev, context.temp_allocator)
	case .Right: result = ec.column_selection_column_select_right(config, model, prev, context.temp_allocator)
	case .Up: result = ec.column_selection_column_select_up(config, model, prev, is_paged, context.temp_allocator)
	case .Down: result = ec.column_selection_column_select_down(config, model, prev, is_paged, context.temp_allocator)
	}
	apply_column_select(vm, source, result)
}

core_navigation_cursor_move :: proc(vm: ^ec.View_Model, source: string, args: ec.Cursor_Move_Parsed_Arguments) {
	// Without history the source is programmatic, so that the move is not added to the navigation history
	effective_source := args.no_history ? platform.TEXT_EDITOR_SELECTION_SOURCE_PROGRAMMATIC : source
	states: []ec.Partial_Cursor_State
	ok: bool
	#partial switch args.direction {
	case .View_Port_Top, .View_Port_Bottom, .View_Port_Center, .View_Port_If_Outside:
		states, ok = ec.cursor_move_commands_viewport_move(vm, cursor_states(vm), args.direction, args.select, args.value, context.temp_allocator)
	case:
		states, ok = ec.cursor_move_commands_simple_move(vm, cursor_states(vm), args.direction, args.select, args.value, args.unit, context.temp_allocator)
	}
	if !ok do states = nil
	set_states(vm, effective_source, ..states)
	ec.view_model_reveal_all_cursors(vm, effective_source, true)
}

core_navigation_create_cursor :: proc(vm: ^ec.View_Model, args: Create_Cursor_Command_Options) {
	primary := ec.view_model_get_primary_cursor_state(vm)
	new_state :=
		args.whole_line \
		? ec.cursor_move_commands_line(vm, primary, false, args.position, args.view_position) \
		: ec.cursor_move_commands_move_to(vm, primary, false, args.position, args.view_position)

	states := cursor_states(vm)
	partial := partial_states(states)
	// Check if we should remove a cursor (sort of like a toggle)
	if len(states) > 1 {
		for state, i in states {
			if s, ok := new_state.model_state.?; ok && !contains(state.model_state.selection, s.position) do continue
			if s, ok := new_state.view_state.?; ok && !contains(state.view_state.selection, s.position) do continue
			// => Remove the cursor
			ordered_remove(&partial, i)
			set_states(vm, args.source, ..partial[:])
			return
		}
	}
	// => Add the new cursor
	append(&partial, new_state)
	set_states(vm, args.source, ..partial[:])

	contains :: proc(selection: ec.Selection, position: ec.Position) -> bool {
		return ec.range_contains_position(selection.range, position)
	}
}

core_navigation_last_cursor_move_to_select :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {
	index := ec.view_model_get_last_added_cursor_index(vm)
	states := cursor_states(vm)
	partial := partial_states(states)
	partial[index] = ec.cursor_move_commands_move_to(vm, states[index], true, args.position, args.view_position)
	set_states(vm, args.source, ..partial[:])
}

@(private = "file")
word_command :: proc(vm: ^ec.View_Model, args: Move_Command_Options, in_selection_mode: bool) {
	set_states(vm, args.source, ec.cursor_move_commands_word(vm, ec.view_model_get_primary_cursor_state(vm), in_selection_mode, args.position))
	if args.reveal_type != .None do ec.view_model_reveal_all_cursors(vm, args.source, true, true)
}

core_navigation_word_select :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {word_command(vm, args, false)}

core_navigation_word_select_drag :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {word_command(vm, args, true)}

core_navigation_last_cursor_word_select :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {
	index := ec.view_model_get_last_added_cursor_index(vm)
	states := cursor_states(vm)
	partial := partial_states(states)
	partial[index] = ec.cursor_move_commands_word(vm, states[index], ec.single_cursor_state_has_selection(states[index].model_state), args.position)
	set_states(vm, args.source, ..partial[:])
}

@(private = "file")
line_command :: proc(vm: ^ec.View_Model, args: Move_Command_Options, in_selection_mode: bool) {
	set_states(vm, args.source, ec.cursor_move_commands_line(vm, ec.view_model_get_primary_cursor_state(vm), in_selection_mode, args.position, args.view_position))
	if args.reveal_type != .None do ec.view_model_reveal_all_cursors(vm, args.source, false, true)
}

core_navigation_line_select :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {line_command(vm, args, false)}

core_navigation_line_select_drag :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {line_command(vm, args, true)}

@(private = "file")
last_cursor_line_command :: proc(vm: ^ec.View_Model, args: Move_Command_Options, in_selection_mode: bool) {
	index := ec.view_model_get_last_added_cursor_index(vm)
	states := cursor_states(vm)
	partial := partial_states(states)
	partial[index] = ec.cursor_move_commands_line(vm, states[index], in_selection_mode, args.position, args.view_position)
	set_states(vm, args.source, ..partial[:])
}

core_navigation_last_cursor_line_select :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {last_cursor_line_command(vm, args, false)}

core_navigation_last_cursor_line_select_drag :: proc(vm: ^ec.View_Model, args: Move_Command_Options) {last_cursor_line_command(vm, args, true)}

core_navigation_set_selection :: proc(vm: ^ec.View_Model, args: Set_Selection_Command_Options) {
	set_states(vm, args.source, ec.cursor_state_from_model_selection(args.selection))
}

// The source of the selection is "keyboard", whoever asks.
core_navigation_select_all :: proc(vm: ^ec.View_Model, _: Source_Command_Options) {
	set_states(vm, "keyboard", ec.cursor_move_commands_select_all(vm, ec.view_model_get_primary_cursor_state(vm)))
}

// `line_number` counts from 0, like the argument of the command.
core_navigation_reveal_line :: proc(vm: ^ec.View_Model, source: string, line_number: int, reveal_at := ec.Vertical_Reveal_Type.Simple) {
	line := clamp(line_number + 1, 1, ec.text_model_get_line_count(vm.model))
	range := ec.Range{line, 1, line, ec.text_model_get_line_max_column(vm.model, line)}
	converter := vm.coordinates_converter
	ec.view_model_reveal_range(vm, source, false, converter.convert_model_range_to_view_range(converter.data, range), reveal_at, .Smooth)
}

// ---------------------------------------------------------------------------------------------------------------------
// Editing

@(private = "file")
Core_Edit :: enum u8 {
	Line_Break_Insert,
	Outdent,
	Tab,
	Delete_Left,
	Delete_Right,
}

// The ids of the editing commands, which are also the sources of their edits.
CORE_EDITING_LINE_BREAK_INSERT_ID :: "lineBreakInsert"
CORE_EDITING_OUTDENT_ID :: "outdent"
CORE_EDITING_TAB_ID :: "tab"
CORE_EDITING_DELETE_LEFT_ID :: "deleteLeft"
CORE_EDITING_DELETE_RIGHT_ID :: "deleteRight"

@(private = "file")
run_core_edit :: proc(editor: ^Code_Editor, edit: Core_Edit) {
	vm := code_editor_get_view_model(editor)
	if vm == nil do return // the editor has no view => has no cursors
	context.allocator = vm.allocator
	config := ec.view_model_get_cursor_config(vm)
	model := ec.text_model_as_cursor_simple_model(vm.model)
	selections := ec.view_model_get_selections(vm, context.temp_allocator)
	prev := ec.view_model_get_prev_edit_operation_type(vm)
	commands: []ec.I_Command
	defer delete(commands)
	push_before: bool
	switch edit {
	case .Line_Break_Insert:
		code_editor_push_undo_stop(editor)
		commands = ec.enter_operation_line_break_insert(config, vm.model, selections)
		code_editor_execute_commands(editor, CORE_EDITING_LINE_BREAK_INSERT_ID, commands)
	case .Outdent:
		code_editor_push_undo_stop(editor)
		commands = ec.type_operations_outdent(config, selections)
		code_editor_execute_commands(editor, CORE_EDITING_OUTDENT_ID, commands)
		code_editor_push_undo_stop(editor)
	case .Tab:
		code_editor_push_undo_stop(editor)
		commands = ec.type_operations_tab(config, vm.model, selections)
		code_editor_execute_commands(editor, CORE_EDITING_TAB_ID, commands)
		code_editor_push_undo_stop(editor)
	case .Delete_Left:
		auto_closed := ec.view_model_get_cursor_auto_closed_characters(vm, context.temp_allocator)
		push_before, commands = ec.delete_operations_delete_left(prev, config, model, selections, auto_closed)
		if push_before do code_editor_push_undo_stop(editor)
		code_editor_execute_commands(editor, CORE_EDITING_DELETE_LEFT_ID, commands)
		ec.view_model_set_prev_edit_operation_type(vm, .Deleting_Left)
	case .Delete_Right:
		push_before, commands = ec.delete_operations_delete_right(prev, config, model, selections)
		if push_before do code_editor_push_undo_stop(editor)
		code_editor_execute_commands(editor, CORE_EDITING_DELETE_RIGHT_ID, commands)
		ec.view_model_set_prev_edit_operation_type(vm, .Deleting_Right)
	}
}

core_editing_line_break_insert :: proc(editor: ^Code_Editor) {run_core_edit(editor, .Line_Break_Insert)}
core_editing_outdent :: proc(editor: ^Code_Editor) {run_core_edit(editor, .Outdent)}
core_editing_tab :: proc(editor: ^Code_Editor) {run_core_edit(editor, .Tab)}
core_editing_delete_left :: proc(editor: ^Code_Editor) {run_core_edit(editor, .Delete_Left)}
core_editing_delete_right :: proc(editor: ^Code_Editor) {run_core_edit(editor, .Delete_Right)}

core_editing_undo :: proc(editor: ^Code_Editor) -> ^base.Promise(struct{}) {
	model := code_editor_get_model(editor)
	if model == nil || code_editor_get_options(editor).read_only do return nil
	return ec.text_model_undo(model)
}

core_editing_redo :: proc(editor: ^Code_Editor) -> ^base.Promise(struct{}) {
	model := code_editor_get_model(editor)
	if model == nil || code_editor_get_options(editor).read_only do return nil
	return ec.text_model_redo(model)
}

// ---------------------------------------------------------------------------------------------------------------------
// Registration

@(private = "file")
Core_Command :: struct {
	id:                string,
	run:               proc(vm: ^ec.View_Model, source: string, args: ^base.Js_Object, command: ^Core_Command),
	in_selection_mode: bool,
	is_paged:          bool,
	move:              ec.Cursor_Move_Parsed_Arguments,
	scroll:            Editor_Scroll_Arguments,
	edit:              Core_Edit,
}

@(private = "file")
Core_Handler :: struct {
	handler_id: string,
}

@(private = "file")
core_commands: [dynamic]^Core_Command
@(private = "file")
core_handlers: [dynamic]^Core_Handler
@(private = "file")
native_input_commands: [dynamic]base.Disposable

@(private)
core_commands_shutdown :: proc() {
	for command in core_commands do free(command, heap())
	for handler in core_handlers do free(handler, heap())
	for &d in native_input_commands do base.dispose(&d)
	delete(core_commands)
	delete(core_handlers)
	delete(native_input_commands)
	core_commands, core_handlers, native_input_commands = nil, nil, nil
}

@(private = "file")
CORE_WEIGHT :: int(platform.Keybinding_Weight.Editor_Core)

@(private = "file")
PAGE_SIZE_MARKER :: -1

@(private = "file")
CTRL_CMD :: base.KEY_MOD_CTRL_CMD
@(private = "file")
SHIFT :: base.KEY_MOD_SHIFT
@(private = "file")
ALT :: base.KEY_MOD_ALT
@(private = "file")
WIN_CTRL :: base.KEY_MOD_WIN_CTRL

@(private = "file")
key :: proc(code: base.Key_Code) -> u32 {return u32(code)}

// Registers a command that needs the view model. Without keys it has no keybinding.
@(private = "file")
add :: proc(command: Core_Command, keys: Maybe(platform.Keybindings) = nil, metadata: ^platform.Command_Metadata = nil, precondition: ^platform.Context_Key_Expression = nil, extra_weight := 0, args: base.Js_Value = nil) {
	c := new(Core_Command, heap())
	c^ = command
	append(&core_commands, c)
	kb: [1]Command_Keybinding_Options
	opts := Command_Options{id = command.id, metadata = metadata, precondition = precondition}
	if k, ok := keys.?; ok {
		kb[0] = {keys = k, weight = CORE_WEIGHT + extra_weight, kb_expr = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_INPUT_FOCUS), args = args}
		opts.kb_opts = kb[:]
	}
	register_editor_command(opts, c, proc(data: rawptr, _: ^platform.Services, editor: ^Code_Editor, args: base.Js_Value) -> ^base.Promise(struct{}) {
		self := cast(^Core_Command)data
		vm := code_editor_get_view_model(editor)
		if vm == nil do return nil // the editor has no view => has no cursors
		object, is_object := args.(^base.Js_Object)
		if !is_object do object = base.js_object_create(context.temp_allocator)
		self.run(vm, base.js_object_get(object, "source").(string) or_else "", object, self)
		return nil
	})
}

@(private = "file")
add_edit :: proc(id: string, edit: Core_Edit, writable: bool, when_: ^platform.Context_Key_Expression, keys: platform.Keybindings) {
	c := new(Core_Command, heap())
	c.id, c.edit = id, edit
	append(&core_commands, c)
	register_editor_command({
		id           = id,
		precondition = writable ? ec.editor_context_writable() : nil,
		kb_opts      = {{keys = keys, weight = CORE_WEIGHT, kb_expr = when_}},
	}, c, proc(data: rawptr, _: ^platform.Services, editor: ^Code_Editor, _: base.Js_Value) -> ^base.Promise(struct{}) {
		run_core_edit(editor, (cast(^Core_Command)data).edit)
		return nil
	})
}

@(private = "file")
move_options :: proc(source: string, args: ^base.Js_Object) -> (options: Move_Command_Options, ok: bool) {
	options.source = source
	options.position = position_from_js_value(base.js_object_get(args, "position")) or_return
	if p, has := position_from_js_value(base.js_object_get(args, "viewPosition")); has do options.view_position = p
	switch base.js_object_get(args, "revealType").(f64) or_else 0 {
	case 1: options.reveal_type = .Minimal
	case 2: options.reveal_type = .None
	}
	return options, true
}

// A command around one of the procs that take Move_Command_Options.
@(private = "file")
add_move :: proc(id: string, $call: proc(vm: ^ec.View_Model, args: Move_Command_Options)) {
	add({id = id, run = proc(vm: ^ec.View_Model, source: string, args: ^base.Js_Object, _: ^Core_Command) {
		if options, ok := move_options(source, args); ok do call(vm, options)
	}})
}

@(private = "file")
run_column_select_towards :: proc(vm: ^ec.View_Model, source: string, _: ^base.Js_Object, c: ^Core_Command) {
	column_select_towards(vm, source, c.move.direction, c.is_paged)
}

@(private = "file")
run_cursor_move_based :: proc(vm: ^ec.View_Model, source: string, args: ^base.Js_Object, c: ^Core_Command) {
	value := c.move.value
	if value == PAGE_SIZE_MARKER {
		value = int(base.js_object_get(args, "pageSize").(f64) or_else 0)
		if value == 0 do value = ec.view_model_get_cursor_config(vm).page_size
	}
	states, _ := ec.cursor_move_commands_simple_move(vm, cursor_states(vm), c.move.direction, c.move.select, value, c.move.unit, context.temp_allocator)
	set_states(vm, source, ..states)
	ec.view_model_reveal_all_cursors(vm, source, true)
}

@(private = "file")
run_home :: proc(vm: ^ec.View_Model, source: string, _: ^base.Js_Object, c: ^Core_Command) {
	set_states(vm, source, ..ec.cursor_move_commands_move_to_beginning_of_line(vm, cursor_states(vm), c.in_selection_mode, context.temp_allocator))
	ec.view_model_reveal_all_cursors(vm, source, true)
}

@(private = "file")
run_end :: proc(vm: ^ec.View_Model, source: string, args: ^base.Js_Object, c: ^Core_Command) {
	sticky := !base.js_value_is_falsy(base.js_object_get(args, "sticky"))
	set_states(vm, source, ..ec.cursor_move_commands_move_to_end_of_line(vm, cursor_states(vm), c.in_selection_mode, sticky, context.temp_allocator))
	ec.view_model_reveal_all_cursors(vm, source, true)
}

@(private = "file")
run_line_start :: proc(vm: ^ec.View_Model, source: string, _: ^base.Js_Object, c: ^Core_Command) {
	states := cursor_states(vm)
	result := partial_states(states)
	for state, i in states {
		result[i] = ec.cursor_state_from_model_state(ec.single_cursor_state_move(state.model_state, c.in_selection_mode, state.model_state.position.line_number, 1, 0))
	}
	set_states(vm, source, ..result[:])
	ec.view_model_reveal_all_cursors(vm, source, true)
}

@(private = "file")
run_line_end :: proc(vm: ^ec.View_Model, source: string, _: ^base.Js_Object, c: ^Core_Command) {
	states := cursor_states(vm)
	result := partial_states(states)
	for state, i in states {
		line_number := state.model_state.position.line_number
		max_column := ec.text_model_get_line_max_column(vm.model, line_number)
		result[i] = ec.cursor_state_from_model_state(ec.single_cursor_state_move(state.model_state, c.in_selection_mode, line_number, max_column, 0))
	}
	set_states(vm, source, ..result[:])
	ec.view_model_reveal_all_cursors(vm, source, true)
}

@(private = "file")
run_top :: proc(vm: ^ec.View_Model, source: string, _: ^base.Js_Object, c: ^Core_Command) {
	set_states(vm, source, ..ec.cursor_move_commands_move_to_beginning_of_buffer(vm, cursor_states(vm), c.in_selection_mode, context.temp_allocator))
	ec.view_model_reveal_all_cursors(vm, source, true)
}

@(private = "file")
run_bottom :: proc(vm: ^ec.View_Model, source: string, _: ^base.Js_Object, c: ^Core_Command) {
	set_states(vm, source, ..ec.cursor_move_commands_move_to_end_of_buffer(vm, cursor_states(vm), c.in_selection_mode, context.temp_allocator))
	ec.view_model_reveal_all_cursors(vm, source, true)
}

@(private = "file")
run_scroll :: proc(vm: ^ec.View_Model, source: string, _: ^base.Js_Object, c: ^Core_Command) {
	core_navigation_editor_scroll(vm, source, c.scroll)
}

@(private = "file")
is_cursor_move_args :: proc(arg: any) -> bool {
	object := object_of(arg)
	if object == nil do return false
	_, ok := ec.cursor_move_raw_arguments_from_js_value(object)
	return ok
}

@(private = "file")
is_reveal_line_args :: proc(arg: any) -> bool {
	object := object_of(arg)
	if object == nil do return false
	#partial switch _ in base.js_object_get(object, "lineNumber") {
	case f64, string:
	case: return false
	}
	return is_absent_or(object, "at", string)
}

// parseInt; 0 where that gives NaN.
@(private = "file")
parse_leading_int :: proc(text: string) -> int {
	value: int
	parsed: int
	value, _ = strconv.parse_int(text, 10, &parsed)
	return value
}

// Registers all commands of this file, their keybindings and the undo, redo and select all commands. Call once at startup, after
// register_editor_context_keys and before the services are created.
register_core_commands :: proc() {
	Args :: ^base.Js_Object
	core_commands.allocator = heap()
	core_handlers.allocator = heap()
	native_input_commands.allocator = heap()
	register_multi_commands()

	add_move("_moveTo", core_navigation_move_to)
	add_move("_moveToSelect", core_navigation_move_to_select)

	add({id = "columnSelect", run = proc(vm: ^ec.View_Model, source: string, args: Args, _: ^Core_Command) {
		position, has_position := position_from_js_value(base.js_object_get(args, "position"))
		view_position, has_view_position := position_from_js_value(base.js_object_get(args, "viewPosition"))
		mouse_column, has_mouse_column := base.js_object_get(args, "mouseColumn").(f64)
		if !has_position || !has_view_position || !has_mouse_column {
			ec.text_model_push_stack_element(vm.model)
			return // invalid arguments
		}
		do_column_select := !base.js_value_is_falsy(base.js_object_get(args, "doColumnSelect"))
		core_navigation_column_select(vm, {source, position, view_position, int(mouse_column), do_column_select})
	}})

	// Column selection: the second keys are used while `editor.columnSelection` is on
	add_column_select :: proc(id: string, direction: ec.Cursor_Move_Direction, is_paged: bool, code: base.Key_Code) {
		add({id = id, run = run_column_select_towards, is_paged = is_paged, move = {direction = direction}}, platform.Keybindings{
			primary = CTRL_CMD | SHIFT | ALT | key(code),
			linux   = platform.Platform_Keys{},
		})
		platform.register_keybinding_rule_forever({
			id     = id,
			keys   = {primary = SHIFT | key(code)},
			when_  = platform.context_key_expr_and(platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_INPUT_FOCUS), platform.raw_context_key_expr(ec.EDITOR_CONTEXT_COLUMN_SELECTION)),
			weight = CORE_WEIGHT + 1,
		})
	}
	add_column_select("cursorColumnSelectLeft", .Left, false, .Left_Arrow)
	add_column_select("cursorColumnSelectRight", .Right, false, .Right_Arrow)
	add_column_select("cursorColumnSelectUp", .Up, false, .Up_Arrow)
	add_column_select("cursorColumnSelectPageUp", .Up, true, .Page_Up)
	add_column_select("cursorColumnSelectDown", .Down, false, .Down_Arrow)
	add_column_select("cursorColumnSelectPageDown", .Down, true, .Page_Down)

	@(static) cursor_move_args: [1]platform.Command_Argument
	cursor_move_args[0] = {
		name        = ec.CURSOR_MOVE_ARGUMENT_NAME,
		description = ec.CURSOR_MOVE_ARGUMENT_DESCRIPTION,
		type        = .Predicate,
		constraint  = is_cursor_move_args,
		schema      = command_argument_schema_create(ec.CURSOR_MOVE_ARGUMENT_SCHEMA),
	}
	@(static) cursor_move_metadata: platform.Command_Metadata
	cursor_move_metadata = {description = ec.CURSOR_MOVE_DESCRIPTION, args = cursor_move_args[:]}
	add({id = "cursorMove", run = proc(vm: ^ec.View_Model, source: string, args: Args, _: ^Core_Command) {
		raw, is_valid := ec.cursor_move_raw_arguments_from_js_value(args)
		if !is_valid do return
		if parsed, ok := ec.cursor_move_parse(raw); ok do core_navigation_cursor_move(vm, source, parsed)
	}}, nil, &cursor_move_metadata)

	add_cursor_move :: proc(id: string, direction: ec.Cursor_Move_Direction, unit: ec.Cursor_Move_Unit, select: bool, value: int, keys: platform.Keybindings) {
		add({id = id, run = run_cursor_move_based, move = {direction = direction, unit = unit, select = select, value = value}}, keys)
	}
	add_cursor_move("cursorLeft", .Left, .None, false, 1, {
		primary = key(.Left_Arrow),
		mac     = platform.Platform_Keys{key(.Left_Arrow), {WIN_CTRL | key(.Key_B)}},
	})
	add_cursor_move("cursorLeftSelect", .Left, .None, true, 1, {primary = SHIFT | key(.Left_Arrow)})
	add_cursor_move("cursorRight", .Right, .None, false, 1, {
		primary = key(.Right_Arrow),
		mac     = platform.Platform_Keys{key(.Right_Arrow), {WIN_CTRL | key(.Key_F)}},
	})
	add_cursor_move("cursorRightSelect", .Right, .None, true, 1, {primary = SHIFT | key(.Right_Arrow)})
	add_cursor_move("cursorUp", .Up, .Wrapped_Line, false, 1, {
		primary = key(.Up_Arrow),
		mac     = platform.Platform_Keys{key(.Up_Arrow), {WIN_CTRL | key(.Key_P)}},
	})
	add_cursor_move("cursorUpSelect", .Up, .Wrapped_Line, true, 1, {
		primary   = SHIFT | key(.Up_Arrow),
		secondary = {CTRL_CMD | SHIFT | key(.Up_Arrow)},
		mac       = platform.Platform_Keys{primary = SHIFT | key(.Up_Arrow)},
		linux     = platform.Platform_Keys{primary = SHIFT | key(.Up_Arrow)},
	})
	add_cursor_move("cursorPageUp", .Up, .Wrapped_Line, false, PAGE_SIZE_MARKER, {primary = key(.Page_Up)})
	add_cursor_move("cursorPageUpSelect", .Up, .Wrapped_Line, true, PAGE_SIZE_MARKER, {primary = SHIFT | key(.Page_Up)})
	add_cursor_move("cursorDown", .Down, .Wrapped_Line, false, 1, {
		primary = key(.Down_Arrow),
		mac     = platform.Platform_Keys{key(.Down_Arrow), {WIN_CTRL | key(.Key_N)}},
	})
	add_cursor_move("cursorDownSelect", .Down, .Wrapped_Line, true, 1, {
		primary   = SHIFT | key(.Down_Arrow),
		secondary = {CTRL_CMD | SHIFT | key(.Down_Arrow)},
		mac       = platform.Platform_Keys{primary = SHIFT | key(.Down_Arrow)},
		linux     = platform.Platform_Keys{primary = SHIFT | key(.Down_Arrow)},
	})
	add_cursor_move("cursorPageDown", .Down, .Wrapped_Line, false, PAGE_SIZE_MARKER, {primary = key(.Page_Down)})
	add_cursor_move("cursorPageDownSelect", .Down, .Wrapped_Line, true, PAGE_SIZE_MARKER, {primary = SHIFT | key(.Page_Down)})

	add({id = "createCursor", run = proc(vm: ^ec.View_Model, source: string, args: Args, _: ^Core_Command) {
		options, ok := move_options(source, args)
		if !ok do return
		whole_line := !base.js_value_is_falsy(base.js_object_get(args, "wholeLine"))
		core_navigation_create_cursor(vm, {source, options.position, options.view_position, whole_line})
	}})
	add_move("_lastCursorMoveToSelect", core_navigation_last_cursor_move_to_select)

	add({id = "cursorHome", run = run_home}, platform.Keybindings{
		primary = key(.Home),
		mac     = platform.Platform_Keys{key(.Home), {CTRL_CMD | key(.Left_Arrow)}},
	})
	add({id = "cursorHomeSelect", run = run_home, in_selection_mode = true}, platform.Keybindings{
		primary = SHIFT | key(.Home),
		mac     = platform.Platform_Keys{SHIFT | key(.Home), {CTRL_CMD | SHIFT | key(.Left_Arrow)}},
	})
	add({id = "cursorLineStart", run = run_line_start}, platform.Keybindings{mac = platform.Platform_Keys{primary = WIN_CTRL | key(.Key_A)}})
	add({id = "cursorLineStartSelect", run = run_line_start, in_selection_mode = true}, platform.Keybindings{mac = platform.Platform_Keys{primary = WIN_CTRL | SHIFT | key(.Key_A)}})

	@(static) end_args: [1]platform.Command_Argument
	end_args[0] = {
		name   = "args",
		schema = command_argument_schema_create(
			`{"type":"object","properties":{"sticky":{"description":"Stick to the end even when going to longer lines","type":"boolean","default":false}}}`,
		),
	}
	@(static) end_metadata, end_select_metadata: platform.Command_Metadata
	end_metadata = {description = "Go to End", args = end_args[:]}
	end_select_metadata = {description = "Select to End", args = end_args[:]}
	not_sticky := base.js_object_create(context.temp_allocator)
	base.js_object_set(not_sticky, "sticky", false)
	add({id = "cursorEnd", run = run_end}, platform.Keybindings{
		primary = key(.End),
		mac     = platform.Platform_Keys{key(.End), {CTRL_CMD | key(.Right_Arrow)}},
	}, &end_metadata, args = not_sticky)
	add({id = "cursorEndSelect", run = run_end, in_selection_mode = true}, platform.Keybindings{
		primary = SHIFT | key(.End),
		mac     = platform.Platform_Keys{SHIFT | key(.End), {CTRL_CMD | SHIFT | key(.Right_Arrow)}},
	}, &end_select_metadata, args = not_sticky)
	add({id = "cursorLineEnd", run = run_line_end}, platform.Keybindings{mac = platform.Platform_Keys{primary = WIN_CTRL | key(.Key_E)}})
	add({id = "cursorLineEndSelect", run = run_line_end, in_selection_mode = true}, platform.Keybindings{mac = platform.Platform_Keys{primary = WIN_CTRL | SHIFT | key(.Key_E)}})

	add({id = "cursorTop", run = run_top}, platform.Keybindings{
		primary = CTRL_CMD | key(.Home),
		mac     = platform.Platform_Keys{primary = CTRL_CMD | key(.Up_Arrow)},
	})
	add({id = "cursorTopSelect", run = run_top, in_selection_mode = true}, platform.Keybindings{
		primary = CTRL_CMD | SHIFT | key(.Home),
		mac     = platform.Platform_Keys{primary = CTRL_CMD | SHIFT | key(.Up_Arrow)},
	})
	add({id = "cursorBottom", run = run_bottom}, platform.Keybindings{
		primary = CTRL_CMD | key(.End),
		mac     = platform.Platform_Keys{primary = CTRL_CMD | key(.Down_Arrow)},
	})
	add({id = "cursorBottomSelect", run = run_bottom, in_selection_mode = true}, platform.Keybindings{
		primary = CTRL_CMD | SHIFT | key(.End),
		mac     = platform.Platform_Keys{primary = CTRL_CMD | SHIFT | key(.Down_Arrow)},
	})

	@(static) scroll_args: [1]platform.Command_Argument
	scroll_args[0] = {
		name        = "Editor scroll argument object",
		description = `Property-value pairs that can be passed through this argument:
	* 'to': A mandatory direction value.
		'up', 'down'
	* 'by': Unit to move. Default is computed based on 'to' value.
		'line', 'wrappedLine', 'page', 'halfPage', 'editor'
	* 'value': Number of units to move. Default is '1'.
	* 'revealCursor': If 'true' reveals the cursor if it is outside view port.`,
		type        = .Predicate,
		constraint  = is_editor_scroll_args,
		schema      = command_argument_schema_create(
			`{"type":"object","required":["to"],"properties":{"to":{"type":"string","enum":["up","down"]},"by":{"type":"string","enum":["line","wrappedLine","page","halfPage","editor"]},"value":{"type":"number","default":1},"revealCursor":{"type":"boolean"}}}`,
		),
	}
	@(static) scroll_metadata: platform.Command_Metadata
	scroll_metadata = {description = "Scroll editor in the given direction", args = scroll_args[:]}
	add({id = "editorScroll", run = proc(vm: ^ec.View_Model, source: string, args: Args, _: ^Core_Command) {
		if parsed, ok := editor_scroll_parse(args); ok do core_navigation_editor_scroll(vm, source, parsed)
	}}, nil, &scroll_metadata)

	add_scroll :: proc(id: string, direction: Editor_Scroll_Direction, unit: Editor_Scroll_Unit, value: int, keys: platform.Keybindings) {
		add({id = id, run = run_scroll, scroll = {direction = direction, unit = unit, value = value}}, keys)
	}
	add_scroll("scrollLineUp", .Up, .Wrapped_Line, 1, {primary = CTRL_CMD | key(.Up_Arrow), mac = platform.Platform_Keys{primary = WIN_CTRL | key(.Page_Up)}})
	add_scroll("scrollPageUp", .Up, .Page, 1, {
		primary = CTRL_CMD | key(.Page_Up),
		win     = platform.Platform_Keys{primary = ALT | key(.Page_Up)},
		linux   = platform.Platform_Keys{primary = ALT | key(.Page_Up)},
	})
	add_scroll("scrollEditorTop", .Up, .Editor, 1, {})
	add_scroll("scrollLineDown", .Down, .Wrapped_Line, 1, {primary = CTRL_CMD | key(.Down_Arrow), mac = platform.Platform_Keys{primary = WIN_CTRL | key(.Page_Down)}})
	add_scroll("scrollPageDown", .Down, .Page, 1, {
		primary = CTRL_CMD | key(.Page_Down),
		win     = platform.Platform_Keys{primary = ALT | key(.Page_Down)},
		linux   = platform.Platform_Keys{primary = ALT | key(.Page_Down)},
	})
	add_scroll("scrollEditorBottom", .Down, .Editor, 1, {})
	add_scroll("scrollLeft", .Left, .Column, 2, {})
	add_scroll("scrollRight", .Right, .Column, 2, {})

	add_move("_wordSelect", core_navigation_word_select)
	add_move("_wordSelectDrag", core_navigation_word_select_drag)
	add_move("lastCursorWordSelect", core_navigation_last_cursor_word_select)
	add_move("_lineSelect", core_navigation_line_select)
	add_move("_lineSelectDrag", core_navigation_line_select_drag)
	add_move("lastCursorLineSelect", core_navigation_last_cursor_line_select)
	add_move("lastCursorLineSelectDrag", core_navigation_last_cursor_line_select_drag)

	escape := platform.Keybindings{primary = key(.Escape), secondary = {SHIFT | key(.Escape)}}
	add({id = "cancelSelection", run = proc(vm: ^ec.View_Model, source: string, _: Args, _: ^Core_Command) {
		set_states(vm, source, ec.cursor_move_commands_cancel_selection(vm, ec.view_model_get_primary_cursor_state(vm)))
		ec.view_model_reveal_all_cursors(vm, source, true)
	}}, escape, precondition = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HAS_NON_EMPTY_SELECTION))
	add({id = "removeSecondaryCursors", run = proc(vm: ^ec.View_Model, source: string, _: Args, _: ^Core_Command) {
		set_states(vm, source, ec.cursor_state_to_partial(ec.view_model_get_primary_cursor_state(vm)))
		ec.view_model_reveal_all_cursors(vm, source, true)
		ui.aria_status("Removed secondary cursors")
	}}, escape, precondition = platform.raw_context_key_expr(ec.EDITOR_CONTEXT_HAS_MULTIPLE_SELECTIONS), extra_weight = 1)

	@(static) reveal_line_args: [1]platform.Command_Argument
	reveal_line_args[0] = {
		name        = "Reveal line argument object",
		description = `Property-value pairs that can be passed through this argument:
	* 'lineNumber': A mandatory line number value.
	* 'at': Logical position at which line has to be revealed.
		'top', 'center', 'bottom'`,
		type        = .Predicate,
		constraint  = is_reveal_line_args,
		schema      = command_argument_schema_create(
			`{"type":"object","required":["lineNumber"],"properties":{"lineNumber":{"type":["number","string"]},"at":{"type":"string","enum":["top","center","bottom"]}}}`,
		),
	}
	@(static) reveal_line_metadata: platform.Command_Metadata
	reveal_line_metadata = {description = "Reveal the given line at the given logical position", args = reveal_line_args[:]}
	add({id = "revealLine", run = proc(vm: ^ec.View_Model, source: string, args: Args, _: ^Core_Command) {
		line_number: int
		#partial switch v in base.js_object_get(args, "lineNumber") {
		case f64: line_number = int(v)
		case string: line_number = parse_leading_int(v)
		}
		reveal_at := ec.Vertical_Reveal_Type.Simple
		switch base.js_object_get(args, "at").(string) or_else "" {
		case "top": reveal_at = .Top
		case "center": reveal_at = .Center
		case "bottom": reveal_at = .Bottom
		}
		core_navigation_reveal_line(vm, source, line_number, reveal_at)
	}}, nil, &reveal_line_metadata)

	add({id = "setSelection", run = proc(vm: ^ec.View_Model, source: string, args: Args, _: ^Core_Command) {
		if selection, ok := selection_from_js_value(base.js_object_get(args, "selection")); ok do core_navigation_set_selection(vm, {source, selection})
	}})

	register_native_input_command(select_all_command, .Select_All, proc(editor: ^Code_Editor) -> ^base.Promise(struct{}) {
		// Without a view the editor has no cursors
		if vm := code_editor_get_view_model(editor); vm != nil do core_navigation_select_all(vm, {})
		return nil
	})
	register_native_input_command(undo_command, .Undo, core_editing_undo)
	register_native_input_command(redo_command, .Redo, core_editing_redo)

	text_input_focus := platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_INPUT_FOCUS)
	tab_expr := platform.context_key_expr_and(platform.raw_context_key_expr(ec.EDITOR_CONTEXT_TEXT_FOCUS), ec.editor_context_tab_does_not_move_focus())
	add_edit(CORE_EDITING_LINE_BREAK_INSERT_ID, .Line_Break_Insert, true, text_input_focus, {mac = platform.Platform_Keys{primary = WIN_CTRL | key(.Key_O)}})
	add_edit(CORE_EDITING_OUTDENT_ID, .Outdent, true, tab_expr, {primary = SHIFT | key(.Tab)})
	add_edit(CORE_EDITING_TAB_ID, .Tab, true, tab_expr, {primary = key(.Tab)})
	add_edit(CORE_EDITING_DELETE_LEFT_ID, .Delete_Left, false, text_input_focus, {
		primary   = key(.Backspace),
		secondary = {SHIFT | key(.Backspace)},
		mac       = platform.Platform_Keys{key(.Backspace), {SHIFT | key(.Backspace), WIN_CTRL | key(.Key_H), WIN_CTRL | key(.Backspace)}},
	})
	add_edit(CORE_EDITING_DELETE_RIGHT_ID, .Delete_Right, false, text_input_focus, {
		primary = key(.Delete),
		mac     = platform.Platform_Keys{key(.Delete), {WIN_CTRL | key(.Key_D), WIN_CTRL | key(.Delete)}},
	})

	@(static) type_args: [1]platform.Command_Argument
	type_args[0] = {name = "args", schema = command_argument_schema_create(`{"type":"object","required":["text"],"properties":{"text":{"type":"string"}}}`)}
	@(static) type_metadata: platform.Command_Metadata
	type_metadata = {description = "Type", args = type_args[:]}
	register_overwritable_command("default:type", ec.HANDLER_TYPE, ec.HANDLER_TYPE, &type_metadata)
	register_overwritable_command("default:replacePreviousChar", ec.HANDLER_REPLACE_PREVIOUS_CHAR, ec.HANDLER_REPLACE_PREVIOUS_CHAR)
	register_overwritable_command("default:compositionType", ec.HANDLER_COMPOSITION_TYPE, ec.HANDLER_COMPOSITION_TYPE)
	register_overwritable_command("default:compositionStart", ec.HANDLER_COMPOSITION_START, ec.HANDLER_COMPOSITION_START)
	register_overwritable_command("default:compositionEnd", ec.HANDLER_COMPOSITION_END, ec.HANDLER_COMPOSITION_END)
	register_overwritable_command("default:paste", ec.HANDLER_PASTE, ec.HANDLER_PASTE)
	register_overwritable_command("default:cut", ec.HANDLER_CUT, ec.HANDLER_CUT)
}

// { selectionStartLineNumber, selectionStartColumn, positionLineNumber, positionColumn }
selection_from_js_value :: proc(value: base.Js_Value) -> (selection: ec.Selection, ok: bool) {
	object := value.(^base.Js_Object) or_return
	start, position: ec.Position
	start.line_number = int(base.js_object_get(object, "selectionStartLineNumber").(f64) or_return)
	start.column = int(base.js_object_get(object, "selectionStartColumn").(f64) or_return)
	position.line_number = int(base.js_object_get(object, "positionLineNumber").(f64) or_return)
	position.column = int(base.js_object_get(object, "positionColumn").(f64) or_return)
	return ec.selection_from_positions(start, position), true
}

// A command under two names that invokes a handler of the focused editor. Registering another command with `id` replaces it;
// `default_id` still reaches the original. `EditorHandlerCommand`.
@(private = "file")
register_overwritable_command :: proc(default_id, id, handler_id: string, metadata: ^platform.Command_Metadata = nil) {
	handler := new(Core_Handler, heap())
	handler.handler_id = handler_id
	append(&core_handlers, handler)
	run :: proc(data: rawptr, services: ^platform.Services, args: []any) -> ^base.Promise(base.Js_Value) {
		s := platform.services_get(services, Code_Editor_Service)
		if s == nil do return nil
		editor := code_editor_service_get_focused_code_editor(s)
		if editor != nil do code_editor_trigger(editor, "keyboard", (cast(^Core_Handler)data).handler_id, platform.command_arg_js(args, 0))
		return nil
	}
	register_extension_command({id = default_id}, handler, run)
	register_extension_command({id = id, metadata = metadata}, handler, run)
}

@(private = "file")
Native_Input_Command :: struct {
	command: dom.Command,
	run:     proc(editor: ^Code_Editor) -> ^base.Promise(struct{}),
}

// Implements a command for the focused editor, or else a focused text field, or else the active editor.
// `EditorOrNativeTextInputCommand`.
@(private = "file")
register_native_input_command :: proc(target: ^Multi_Command, command: dom.Command, run: proc(editor: ^Code_Editor) -> ^base.Promise(struct{})) {
	c := new(Native_Input_Command, heap())
	c^ = {command, run}
	// 1. handle case when focus is in editor.
	append(&native_input_commands, multi_command_add_implementation(target, 10000, "code-editor", c, proc(data: rawptr, services: ^platform.Services, _: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{})) {
		// Only if editor text focus (i.e. not if editor has widget focus).
		s := platform.services_get(services, Code_Editor_Service)
		if s == nil do return
		editor := code_editor_service_get_focused_code_editor(s)
		if editor == nil || !code_editor_has_text_focus(editor) do return
		return true, (cast(^Native_Input_Command)data).run(editor)
	}))
	// 2. handle case when focus is in some other text field.
	append(&native_input_commands, multi_command_add_implementation(target, 1000, "generic-dom-input-textarea", c, proc(data: rawptr, _: ^platform.Services, _: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{})) {
		// Only if focused on an element that allows for entering text
		active := ui.get_active_element()
		if active == nil || !ui.is_editable_element(active) do return
		dom.exec_command(ui.get_active_document(), (cast(^Native_Input_Command)data).command)
		return true, nil
	}))
	// 3. (default) handle case when focus is somewhere else.
	append(&native_input_commands, multi_command_add_implementation(target, 0, "generic-dom", c, proc(data: rawptr, services: ^platform.Services, _: base.Js_Value) -> (handled: bool, promise: ^base.Promise(struct{})) {
		// Redirecting to active editor
		s := platform.services_get(services, Code_Editor_Service)
		if s == nil do return
		editor := code_editor_service_get_active_code_editor(s)
		if editor == nil do return
		code_editor_focus(editor)
		return true, (cast(^Native_Input_Command)data).run(editor)
	}))
	append(&native_input_commands, base.to_disposable(c, proc(data: rawptr) {free(data, heap())}))
}
