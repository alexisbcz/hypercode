// Ported from vscode/src/vs/editor/common/cursor/cursor.ts (MIT)
package editor_common

import "core:slice"
import "core:strconv"
import "hc:base"

Cursors_Controller :: struct {
	model:                    ^Text_Model,
	known_model_version_id:   int,
	ctx:                      Cursor_Context,
	cursors:                  Cursor_Collection,
	has_focus:                bool,
	is_handling:              bool,
	composition_state:        Maybe(Composition_State),
	column_select_data:       Maybe(Column_Select_Data),
	auto_closed_actions:      [dynamic]Auto_Closed_Action,
	prev_edit_operation_type: Edit_Operation_Type,
}

// The configuration is borrowed until cursors_controller_update_configuration gets another one.
cursors_controller_init :: proc(
	c: ^Cursors_Controller,
	model: ^Text_Model,
	view_model: Cursor_Simple_Model,
	coordinates_converter: Coordinates_Converter,
	cursor_config: ^Cursor_Configuration,
) {
	c^ = {
		model                  = model,
		known_model_version_id = text_model_get_version_id(model),
		ctx                    = {model, view_model, coordinates_converter, cursor_config},
	}
	c.auto_closed_actions = make([dynamic]Auto_Closed_Action)
	cursor_collection_init(&c.cursors, c.ctx)
}

cursors_controller_destroy :: proc(c: ^Cursors_Controller) {
	cursor_collection_destroy(&c.cursors)
	for &action in c.auto_closed_actions do auto_closed_action_destroy(&action, c.model)
	delete(c.auto_closed_actions)
	c.auto_closed_actions = nil
	composition_state_clear(c)
}

cursors_controller_update_configuration :: proc(c: ^Cursors_Controller, cursor_config: ^Cursor_Configuration) {
	c.ctx.cursor_config = cursor_config
	cursor_collection_update_context(&c.cursors, c.ctx)
}

cursors_controller_on_line_mapping_changed :: proc(c: ^Cursors_Controller, collector: ^View_Model_Events_Collector) {
	// If the versions differ, there are model change events that I didn't yet receive.
	//
	// This can happen when editing the model, and the view model receives the change events first, and the view model emits line
	// mapping changed events, all before the cursor gets a chance to recover from markers.
	//
	// The model change listener will be called soon and we'll ensure a valid cursor state there.
	if c.known_model_version_id != text_model_get_version_id(c.model) do return
	// Ensure valid state
	set_current_states(c, collector, "viewModel")
}

@(private = "file")
set_current_states :: proc(c: ^Cursors_Controller, collector: ^View_Model_Events_Collector, source: string) {
	states := make([]Partial_Cursor_State, len(c.cursors.cursors), context.temp_allocator)
	for &cursor, i in c.cursors.cursors do states[i] = cursor_state_to_partial(cursor_as_cursor_state(&cursor))
	cursors_controller_set_states(c, collector, source, .Not_Set, states)
}

cursors_controller_set_has_focus :: proc(c: ^Cursors_Controller, has_focus: bool) {
	c.has_focus = has_focus
}

@(private = "file")
validate_auto_closed_actions :: proc(c: ^Cursors_Controller) {
	if len(c.auto_closed_actions) == 0 do return
	selections := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
	slice.stable_sort_by(selections, proc(a, b: Selection) -> bool {return range_compare_ranges_using_starts(a, b) < 0})
	invalid := make([dynamic]Auto_Closed_Action, context.temp_allocator)
	valid_count := 0
	for action in c.auto_closed_actions {
		if auto_closed_action_is_valid(action, c.model, selections) {
			c.auto_closed_actions[valid_count] = action
			valid_count += 1
		} else {
			append(&invalid, action)
		}
	}
	// Disposal fires decoration events whose listeners may re-enter the cursor.
	resize(&c.auto_closed_actions, valid_count)
	for &action in invalid do auto_closed_action_destroy(&action, c.model)
}

// ------ some getters/setters

cursors_controller_get_primary_cursor_state :: proc(c: ^Cursors_Controller) -> Cursor_State {
	return cursor_collection_get_primary_cursor(&c.cursors)
}

cursors_controller_get_last_added_cursor_index :: proc(c: ^Cursors_Controller) -> int {
	return cursor_collection_get_last_added_cursor_index(&c.cursors)
}

// Owned by the caller.
cursors_controller_get_cursor_states :: proc(c: ^Cursors_Controller, allocator := context.allocator) -> []Cursor_State {
	return cursor_collection_get_all(&c.cursors, allocator)
}

// Returns whether something changed.
cursors_controller_set_states :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	source: string,
	reason: Cursor_Change_Reason,
	states: []Partial_Cursor_State,
) -> bool {
	limited_states := states
	limit := c.ctx.cursor_config.multi_cursor_limit
	reached_max_cursor_count := len(states) > limit
	if reached_max_cursor_count do limited_states = states[:limit]

	old_state := capture_cursor_model_state(c)
	cursor_collection_set_states(&c.cursors, limited_states)
	cursor_collection_normalize(&c.cursors)
	c.column_select_data = nil
	validate_auto_closed_actions(c)
	return emit_state_changed_if_necessary(c, collector, source, reason, old_state, reached_max_cursor_count)
}

cursors_controller_set_cursor_column_select_data :: proc(c: ^Cursors_Controller, data: Column_Select_Data) {
	c.column_select_data = data
}

cursors_controller_reveal_all :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	source: string,
	minimal_reveal: bool,
	vertical_type: Vertical_Reveal_Type,
	reveal_horizontal: bool,
	scroll_type: Scroll_Type,
) {
	event := View_Reveal_Range_Request_Event {
		source            = source,
		minimal_reveal    = minimal_reveal,
		vertical_type     = vertical_type,
		reveal_horizontal = reveal_horizontal,
		scroll_type       = scroll_type,
	}
	if len(c.cursors.cursors) > 1 {
		event.selections = cursor_collection_get_view_selections(&c.cursors, context.temp_allocator)
	} else {
		event.range = range_from_positions(c.cursors.cursors[0].view_state.position)
	}
	view_model_events_collector_emit_view_event(collector, event)
}

cursors_controller_reveal_primary :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	source: string,
	minimal_reveal: bool,
	vertical_type: Vertical_Reveal_Type,
	reveal_horizontal: bool,
	scroll_type: Scroll_Type,
) {
	selections := [1]Selection{c.cursors.cursors[0].view_state.selection}
	view_model_events_collector_emit_view_event(
		collector,
		View_Reveal_Range_Request_Event {
			source = source,
			minimal_reveal = minimal_reveal,
			selections = selections[:],
			vertical_type = vertical_type,
			reveal_horizontal = reveal_horizontal,
			scroll_type = scroll_type,
		},
	)
}

// Owned by the caller.
cursors_controller_save_state :: proc(c: ^Cursors_Controller, allocator := context.allocator) -> []Cursor_State_View_State {
	result := make([]Cursor_State_View_State, len(c.cursors.cursors), allocator)
	for cursor, i in c.cursors.cursors {
		s := cursor.model_state.selection
		result[i] = {
			in_selection_mode = !range_is_empty(s),
			selection_start   = selection_get_selection_start(s),
			position          = selection_get_position(s),
		}
	}
	return result
}

// Zero line numbers and columns count as missing.
cursors_controller_restore_state :: proc(c: ^Cursors_Controller, collector: ^View_Model_Events_Collector, states: []Cursor_State_View_State) {
	desired := make([]Partial_Cursor_State, len(states), context.temp_allocator)
	for state, i in states {
		position := Position{1, 1}
		if state.position.line_number != 0 do position.line_number = state.position.line_number
		if state.position.column != 0 do position.column = state.position.column
		start := position
		if state.selection_start.line_number != 0 do start.line_number = state.selection_start.line_number
		if state.selection_start.column != 0 do start.column = state.selection_start.column
		desired[i] = cursor_state_from_model_selection(selection_from_positions(start, position))
	}
	cursors_controller_set_states(c, collector, "restoreState", .Not_Set, desired)
	cursors_controller_reveal_all(c, collector, "restoreState", false, .Simple, true, .Immediate)
}

cursors_controller_on_model_content_changed :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	event: Content_Or_Injected_Text_Changed_Event,
) {
	switch e in event {
	case Model_Injected_Text_Changed_Event:
		// If injected texts change, the view positions of all cursors need to be updated.
		if c.is_handling do return // The view positions will be updated when handling finishes
		// set_states might remove markers, which could trigger a decoration change.
		// If there are injected text decorations for that line, this procedure is called again and an endless recursion happens.
		// is_handling prevents that.
		c.is_handling = true
		set_current_states(c, collector, "modelChange")
		c.is_handling = false

	case Internal_Model_Content_Change_Event:
		raw := e.raw_content_changed_event
		c.known_model_version_id = raw.version_id
		if c.is_handling do return

		c.prev_edit_operation_type = .Other
		if model_raw_content_changed_event_contains_event(raw, .Flush) {
			// a model.setValue() was called
			cursor_collection_destroy(&c.cursors)
			cursor_collection_init(&c.cursors, c.ctx)
			validate_auto_closed_actions(c)
			emit_state_changed_if_necessary(c, collector, "model", .Content_Flush, nil, false)
		} else if c.has_focus && len(raw.resulting_selection) > 0 {
			states := cursor_state_from_model_selections(raw.resulting_selection, context.temp_allocator)
			reason: Cursor_Change_Reason = raw.is_undoing ? .Undo : raw.is_redoing ? .Redo : .Recover_From_Markers
			if cursors_controller_set_states(c, collector, "modelChange", reason, states) {
				cursors_controller_reveal_all(c, collector, "modelChange", false, .Simple, true, .Smooth)
			}
		} else {
			selections := cursor_collection_read_selection_from_markers(&c.cursors, context.temp_allocator)
			states := cursor_state_from_model_selections(selections, context.temp_allocator)
			cursors_controller_set_states(c, collector, "modelChange", .Recover_From_Markers, states)
		}
	}
}

cursors_controller_get_selection :: proc(c: ^Cursors_Controller) -> Selection {
	return c.cursors.cursors[0].model_state.selection
}

cursors_controller_get_top_most_view_position :: proc(c: ^Cursors_Controller) -> Position {
	return cursor_collection_get_top_most_view_position(&c.cursors)
}

cursors_controller_get_bottom_most_view_position :: proc(c: ^Cursors_Controller) -> Position {
	return cursor_collection_get_bottom_most_view_position(&c.cursors)
}

cursors_controller_get_cursor_column_select_data :: proc(c: ^Cursors_Controller) -> Column_Select_Data {
	if data, ok := c.column_select_data.?; ok do return data
	view_state := c.cursors.cursors[0].view_state
	start := range_get_start_position(view_state.selection_start)
	config := c.ctx.cursor_config
	return {
		is_real                 = false,
		from_view_line_number   = start.line_number,
		from_view_visual_column = cursor_configuration_visible_column_from_column(config, c.ctx.view_model, start),
		to_view_line_number     = view_state.position.line_number,
		to_view_visual_column   = cursor_configuration_visible_column_from_column(config, c.ctx.view_model, view_state.position),
	}
}

// Owned by the caller.
cursors_controller_get_selections :: proc(c: ^Cursors_Controller, allocator := context.allocator) -> []Selection {
	return cursor_collection_get_selections(&c.cursors, allocator)
}

cursors_controller_get_position :: proc(c: ^Cursors_Controller) -> Position {
	return c.cursors.cursors[0].model_state.position
}

cursors_controller_set_selections :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	source: string,
	selections: []Selection,
	reason: Cursor_Change_Reason,
) {
	cursors_controller_set_states(c, collector, source, reason, cursor_state_from_model_selections(selections, context.temp_allocator))
}

cursors_controller_get_prev_edit_operation_type :: proc(c: ^Cursors_Controller) -> Edit_Operation_Type {
	return c.prev_edit_operation_type
}

cursors_controller_set_prev_edit_operation_type :: proc(c: ^Cursors_Controller, type: Edit_Operation_Type) {
	c.prev_edit_operation_type = type
}

// ------ auxiliary handling logic

@(private = "file")
auto_closed_character_options := Model_Decoration_Options {
	description       = "auto-closed-character",
	inline_class_name = "auto-closed-character",
	stickiness        = .Never_Grows_When_Typing_At_Edges,
}

@(private = "file")
auto_closed_enclosing_options := Model_Decoration_Options {
	description = "auto-closed-enclosing",
	stickiness  = .Never_Grows_When_Typing_At_Edges,
}

@(private = "file")
push_auto_closed_action :: proc(c: ^Cursors_Controller, characters, enclosing: []Range) {
	add :: proc(model: ^Text_Model, ranges: []Range, options: ^Model_Decoration_Options) -> []string {
		decorations := make([]Model_Delta_Decoration, len(ranges), context.temp_allocator)
		for r, i in ranges do decorations[i] = {r, options}
		return text_model_delta_decorations(model, nil, decorations)
	}
	character_ids := add(c.model, characters, &auto_closed_character_options)
	enclosing_ids := add(c.model, enclosing, &auto_closed_enclosing_options)
	append(&c.auto_closed_actions, Auto_Closed_Action{character_ids, enclosing_ids})
}

// Takes over the commands of the result.
@(private = "file")
execute_edit_operation :: proc(c: ^Cursors_Controller, op_result: Edit_Operation_Result, edit_reason: ^Text_Model_Edit_Source) {
	commands := op_result.commands
	defer {
		for command in commands do i_command_destroy(command)
		delete(commands)
	}
	if op_result.should_push_stack_element_before do text_model_push_stack_element(c.model)

	selections_before := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
	result, ok := command_executor_execute_commands(c.model, selections_before, commands, edit_reason, context.temp_allocator)
	if ok {
		// The commands were applied correctly
		interpret_command_result(c, result)

		// Check for auto-closing closed characters
		characters := make([dynamic]Range, context.temp_allocator)
		enclosing := make([dynamic]Range, context.temp_allocator)
		for command in commands {
			character_range, enclosing_range := type_with_auto_closing_command_get_ranges(command) or_continue
			append(&characters, character_range)
			append(&enclosing, enclosing_range)
		}
		if len(characters) > 0 do push_auto_closed_action(c, characters[:], enclosing[:])
		c.prev_edit_operation_type = op_result.type
	}

	if op_result.should_push_stack_element_after do text_model_push_stack_element(c.model)

	if ok && op_result.follow_up.call != nil {
		selections := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
		next, has_next := op_result.follow_up.call(op_result.follow_up.data, selections)
		if has_next do execute_edit_operation(c, next, edit_reason)
	}
}

@(private = "file")
interpret_command_result :: proc(c: ^Cursors_Controller, cursor_state: []Selection) {
	selections := cursor_state
	if len(selections) == 0 do selections = cursor_collection_read_selection_from_markers(&c.cursors, context.temp_allocator)
	c.column_select_data = nil
	cursor_collection_set_selections(&c.cursors, selections)
	cursor_collection_normalize(&c.cursors)
}

// ---------------------------------------------------------------------------------------------------------------------
// ----- emitting events

// `old_state` nil: there is none.
@(private = "file")
emit_state_changed_if_necessary :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	source: string,
	reason: Cursor_Change_Reason,
	old_state: Maybe(Cursor_Model_State),
	reached_max_cursor_count: bool,
) -> bool {
	version_id := text_model_get_version_id(c.model)
	cursors := c.cursors.cursors[:]
	old, has_old := old_state.?
	model_state_changed := !has_old || len(old.cursor_states) != len(cursors)
	view_state_changed := false
	if !model_state_changed {
		for &cursor, i in cursors {
			state := cursor_as_cursor_state(&cursor)
			if !single_cursor_state_equals(state.model_state, old.cursor_states[i].model_state) do model_state_changed = true
			if !single_cursor_state_equals(state.view_state, old.cursor_states[i].view_state) do view_state_changed = true
		}
		if !model_state_changed && !view_state_changed && old.model_version_id == version_id do return false
	}

	selections := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
	view_selections := cursor_collection_get_view_selections(&c.cursors, context.temp_allocator)

	// Let the view get the event first.
	view_model_events_collector_emit_view_event(
		collector,
		View_Cursor_State_Changed_Event{selections = view_selections, model_selections = selections, reason = reason},
	)

	// Only after the view has been notified, let the rest of the world know...
	if model_state_changed {
		old_selections: []Selection
		if has_old {
			old_selections = make([]Selection, len(old.cursor_states), context.temp_allocator)
			for s, i in old.cursor_states do old_selections[i] = s.model_state.selection
		}
		view_model_events_collector_emit_outgoing_event(
			collector,
			Cursor_State_Changed_Event {
				old_selections = old_selections,
				selections = selections,
				old_model_version_id = old.model_version_id,
				model_version_id = version_id,
				source = len(source) > 0 ? source : "keyboard",
				reason = reason,
				reached_max_cursor_count = reached_max_cursor_count,
			},
		)
	}
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// ----- handlers beyond this point

@(private = "file")
Open_Close_Indices :: struct {
	open:  int,
	close: int,
}

// For each edit, the last closing character of its text and the character that opens it. ok only if all edits have both.
@(private = "file")
find_auto_closing_pairs :: proc(
	c: ^Cursors_Controller,
	edits: []Identified_Single_Edit_Operation,
) -> (
	indices: []Open_Close_Indices,
	ok: bool,
) {
	if len(edits) == 0 do return
	indices = make([]Open_Close_Indices, len(edits), context.temp_allocator)
	for edit, i in edits {
		if len(edit.text) == 0 || base.text_index_of(edit.text, "\n") >= 0 do return
		units := base.text_units(edit.text)
		close_index := len(units) - 1
		search: for ; close_index >= 0; close_index -= 1 {
			switch units[close_index] {
			case ')', ']', '}', '>', '\'', '"', '`': break search
			}
		}
		if close_index < 0 do return
		candidates := c.ctx.cursor_config.auto_closing_pairs.auto_closing_pairs_close_single_char[edit.text[close_index:close_index + 1]]
		if len(candidates) != 1 do return
		// A negative start searches at 0, like String.lastIndexOf.
		open_index := base.text_last_index_of(edit.text, candidates[0].open, max(close_index - 1, 0))
		if open_index == -1 do return
		indices[i] = {open_index, close_index}
	}
	return indices, true
}

// `edits[0]` is marked as tracked if the edits insert brackets or quotes that can be typed over. The result of
// `cursor_state_computer` is freed by the model.
cursors_controller_execute_edits :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	source: string,
	edits: []Identified_Single_Edit_Operation,
	cursor_state_computer: Cursor_State_Computer,
	reason: ^Text_Model_Edit_Source,
) {
	Data :: struct {
		controller: ^Cursors_Controller,
		indices:    []Open_Close_Indices,
		characters: [dynamic]Range,
		enclosing:  [dynamic]Range,
		computer:   Cursor_State_Computer,
	}
	d := Data{controller = c, computer = cursor_state_computer}
	d.characters.allocator = context.temp_allocator
	d.enclosing.allocator = context.temp_allocator
	if source == "snippet" || source == "suggest" {
		indices, ok := find_auto_closing_pairs(c, edits)
		if ok {
			d.indices = indices
			edits[0].is_tracked = true
		}
	}

	computer := Cursor_State_Computer {
		data = &d,
		call = proc(data: rawptr, undo_edits: []Valid_Edit_Operation) -> []Selection {
			d := (^Data)(data)
			for index, i in d.indices {
				r := undo_edits[i].range
				line_number := r.start_line_number
				open_column, close_column := r.start_column + index.open, r.start_column + index.close
				append(&d.characters, Range{line_number, close_column, line_number, close_column + 1})
				append(&d.enclosing, Range{line_number, open_column, line_number, close_column + 1})
			}
			if d.computer.call == nil do return nil
			selections := d.computer.call(d.computer.data, undo_edits)
			// Don't recover the selection from markers because we know what it should be.
			if selections != nil do d.controller.is_handling = true
			return selections
		},
	}
	before := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
	selections := text_model_push_edit_operations(c.model, before, edits, computer, nil, reason, context.temp_allocator)
	if selections != nil {
		c.is_handling = false
		cursors_controller_set_selections(c, collector, source, selections, .Not_Set)
	}
	if len(d.characters) > 0 do push_auto_closed_action(c, d.characters[:], d.enclosing[:])
}

// Every edit runs between begin_edit and end_edit. ok = false: the editor is read only.
@(private = "file")
begin_edit :: proc(c: ^Cursors_Controller) -> (old_state: Cursor_Model_State, ok: bool) {
	if c.ctx.cursor_config.read_only do return
	old_state = capture_cursor_model_state(c)
	cursor_collection_stop_tracking_selections(&c.cursors)
	c.is_handling = true
	cursor_collection_ensure_valid_state(&c.cursors)
	return old_state, true
}

@(private = "file")
end_edit :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	source: string,
	old_state: Cursor_Model_State,
	reason := Cursor_Change_Reason.Not_Set,
) {
	c.is_handling = false
	cursor_collection_start_tracking_selections(&c.cursors)
	validate_auto_closed_actions(c)
	if emit_state_changed_if_necessary(c, collector, source, reason, old_state, false) {
		cursors_controller_reveal_all(c, collector, source, false, .Simple, true, .Smooth)
	}
}

// Owned by the caller.
cursors_controller_get_auto_closed_characters :: proc(c: ^Cursors_Controller, allocator := context.allocator) -> []Range {
	result := make([dynamic]Range, allocator)
	for action in c.auto_closed_actions {
		for id in action.characters {
			range := text_model_get_decoration_range(c.model, id) or_continue
			append(&result, range)
		}
	}
	return result[:]
}

cursors_controller_start_composition :: proc(c: ^Cursors_Controller) {
	composition_state_clear(c)
	selections := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
	original, ok := capture_composition(c.model, selections, context.allocator)
	c.composition_state = Composition_State{original, ok}
}

cursors_controller_end_composition :: proc(c: ^Cursors_Controller, collector: ^View_Model_Events_Collector, source := "") {
	selections := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
	// Refers to the text of composition_state.
	outcomes := deduce_composition_outcomes(c, selections)
	defer composition_state_free(outcomes.state)
	c.composition_state = nil

	old_state, ok := begin_edit(c)
	if !ok do return
	if source == "keyboard" {
		// composition finishes, let's check if we need to auto complete if necessary.
		result, has_result := type_operations_composition_end_with_interceptors(
			c.ctx.cursor_config,
			c.model,
			outcomes.list,
			cursor_collection_get_selections(&c.cursors, context.temp_allocator),
			cursors_controller_get_auto_closed_characters(c, context.temp_allocator),
		)
		if has_result do execute_edit_operation(c, result, edit_sources_cursor(.Composition_End, source))
	}
	end_edit(c, collector, source, old_state)
}

cursors_controller_type :: proc(c: ^Cursors_Controller, collector: ^View_Model_Events_Collector, text: string16, source := "") {
	old_state, ok := begin_edit(c)
	if !ok do return
	reason := edit_sources_cursor(.Type, source)
	if source == "keyboard" {
		// If this event is coming straight from the keyboard, look for electric characters and enter
		for offset := 0; offset < len(text); {
			char_length := base.next_char_length(text, offset)
			// Here we must interpret each typed character individually
			result := type_operations_type_with_interceptors(
				c.composition_state != nil,
				c.prev_edit_operation_type,
				c.ctx.cursor_config,
				c.model,
				cursor_collection_get_selections(&c.cursors, context.temp_allocator),
				cursors_controller_get_auto_closed_characters(c, context.temp_allocator),
				text[offset:offset + char_length],
			)
			execute_edit_operation(c, result, reason)
			offset += char_length
		}
	} else {
		selections := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
		execute_edit_operation(c, type_operations_type_without_interceptors(c.prev_edit_operation_type, selections, text), reason)
	}
	end_edit(c, collector, source, old_state)
}

cursors_controller_composition_type :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	text: string16,
	replace_prev_char_cnt, replace_next_char_cnt, position_delta: int,
	source := "",
) {
	if len(text) == 0 && replace_prev_char_cnt == 0 && replace_next_char_cnt == 0 {
		// this edit is a no-op
		if position_delta != 0 {
			// but it still wants to move the cursor
			selections := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
			for &s in selections {
				position := selection_get_position(s)
				position.column += position_delta
				s = selection_from_positions(position, position)
			}
			cursors_controller_set_selections(c, collector, source, selections, .Not_Set)
		}
		return
	}
	old_state, ok := begin_edit(c)
	if !ok do return
	result := type_operations_composition_type(
		c.prev_edit_operation_type,
		c.model,
		cursor_collection_get_selections(&c.cursors, context.temp_allocator),
		text,
		replace_prev_char_cnt,
		replace_next_char_cnt,
		position_delta,
	)
	execute_edit_operation(c, result, edit_sources_cursor(.Composition_Type, source))
	end_edit(c, collector, source, old_state)
}

cursors_controller_paste :: proc(
	c: ^Cursors_Controller,
	collector: ^View_Model_Events_Collector,
	text: string16,
	paste_on_new_line: bool,
	multicursor_text: []string16 = nil,
	source := "",
	is_block := false,
) {
	old_state, ok := begin_edit(c)
	if !ok do return
	selections := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
	result := type_operations_paste(c.ctx.cursor_config, selections, text, paste_on_new_line, multicursor_text, is_block)
	execute_edit_operation(c, result, edit_sources_cursor(.Paste, source))
	end_edit(c, collector, source, old_state, .Paste)
}

cursors_controller_cut :: proc(c: ^Cursors_Controller, collector: ^View_Model_Events_Collector, source := "") {
	old_state, ok := begin_edit(c)
	if !ok do return
	selections := cursor_collection_get_selections(&c.cursors, context.temp_allocator)
	result := delete_operations_cut(c.ctx.cursor_config, text_model_as_cursor_simple_model(c.model), selections)
	execute_edit_operation(c, result, edit_sources_cursor(.Cut, source))
	end_edit(c, collector, source, old_state)
}

// Destroys the command, even if the editor is read only.
cursors_controller_execute_command :: proc(c: ^Cursors_Controller, collector: ^View_Model_Events_Collector, command: I_Command, source := "") {
	old_state, ok := begin_edit(c)
	if !ok {
		i_command_destroy(command)
		return
	}
	cursor_collection_kill_secondary_cursors(&c.cursors)
	commands := make([]I_Command, 1)
	commands[0] = command
	execute_edit_operation(c, {type = .Other, commands = commands}, edit_sources_cursor(.Execute_Command, source))
	end_edit(c, collector, source, old_state)
}

// Destroys the commands, even if the editor is read only. The slice stays with the caller.
cursors_controller_execute_commands :: proc(c: ^Cursors_Controller, collector: ^View_Model_Events_Collector, commands: []I_Command, source := "") {
	old_state, ok := begin_edit(c)
	if !ok {
		for command in commands do i_command_destroy(command)
		return
	}
	execute_edit_operation(c, {type = .Other, commands = slice.clone(commands)}, edit_sources_cursor(.Execute_Commands, source))
	end_edit(c, collector, source, old_state)
}

// ---------------------------------------------------------------------------------------------------------------------

// A snapshot of the cursor and the model state, in temporary memory.
@(private = "file")
Cursor_Model_State :: struct {
	model_version_id: int,
	cursor_states:    []Cursor_State,
}

@(private = "file")
capture_cursor_model_state :: proc(c: ^Cursors_Controller) -> Cursor_Model_State {
	return {text_model_get_version_id(c.model), cursor_collection_get_all(&c.cursors, context.temp_allocator)}
}

// ---------------------------------------------------------------------------------------------------------------------

// Closing characters that the editor typed. They can be typed over and are deleted together with the opening character.
Auto_Closed_Action :: struct {
	characters: []string, // decoration ids
	enclosing:  []string, // decoration ids
}

@(private = "file")
auto_closed_action_destroy :: proc(action: ^Auto_Closed_Action, model: ^Text_Model) {
	text_model_change_decorations(model, action, proc(data: rawptr, accessor: ^Model_Decorations_Change_Accessor) {
		a := (^Auto_Closed_Action)(data)
		delete(accessor.delta_decorations(accessor.data, a.characters, nil))
		delete(accessor.delta_decorations(accessor.data, a.enclosing, nil))
	})
	delete(action.characters)
	delete(action.enclosing)
	action^ = {}
}

// `selections` are sorted by their start.
@(private = "file")
auto_closed_action_is_valid :: proc(action: Auto_Closed_Action, model: ^Text_Model, selections: []Selection) -> bool {
	enclosing := make([dynamic]Range, 0, len(action.enclosing), context.temp_allocator)
	for id in action.enclosing {
		range := text_model_get_decoration_range(model, id) or_continue
		// Stop tracking if the range becomes multiline...
		if range.start_line_number != range.end_line_number do return false
		append(&enclosing, range)
	}
	slice.stable_sort_by(enclosing[:], proc(a, b: Range) -> bool {return range_compare_ranges_using_starts(a, b) < 0})
	for s, i in selections {
		if i >= len(enclosing) || !range_strict_contains_range(enclosing[i], s) do return false
	}
	return true
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Exec_Context :: struct {
	model:                        ^Text_Model,
	selections_before:            []Selection,
	commands:                     []I_Command,
	tracked_ranges:               [dynamic]Tracked_Selection,
	operations:                   [dynamic]Identified_Single_Edit_Operation,
	had_tracked_edit_operation:   bool,
	// of the command whose operations are being collected
	major:                        int,
	minor:                        int,
	inserts_auto_whitespace:      bool,
	// of the command whose cursor state is being computed
	inverse_edit_operations:      []Valid_Edit_Operation,
}

@(private = "file")
Tracked_Selection :: struct {
	id:        string,
	direction: Selection_Direction,
}

// Runs one command per cursor (zero = none) as a single edit. Returns the new selections, which belong to the caller, or ok = false
// if nothing was done. The commands are not destroyed.
command_executor_execute_commands :: proc(
	model: ^Text_Model,
	selections_before: []Selection,
	commands: []I_Command,
	edit_reason: ^Text_Model_Edit_Source = nil,
	allocator := context.allocator,
) -> (
	selections_after: []Selection,
	ok: bool,
) {
	ctx := Exec_Context {
		model             = model,
		selections_before = selections_before,
		commands          = commands,
	}
	ctx.tracked_ranges.allocator = context.temp_allocator
	ctx.operations.allocator = context.temp_allocator
	reason := edit_reason != nil ? edit_reason : edit_sources_unknown("executeCommands")
	selections_after, ok = inner_execute_commands(&ctx, reason, allocator)
	for tracked in ctx.tracked_ranges do text_model_set_tracked_range(model, tracked.id, nil, .Always_Grows_When_Typing_At_Edges)
	return
}

@(private = "file")
inner_execute_commands :: proc(
	ctx: ^Exec_Context,
	edit_reason: ^Text_Model_Edit_Source,
	allocator := context.allocator,
) -> (
	selections_after: []Selection,
	ok: bool,
) {
	collect_edit_operations(ctx)
	if len(ctx.operations) == 0 do return

	losers := find_loser_cursors(ctx.operations[:], len(ctx.commands))
	if losers[0] do return // These commands are very messed up

	// Remove operations belonging to losing cursors
	count := 0
	for op in ctx.operations {
		if losers[op.identifier.?.major] do continue
		ctx.operations[count] = op
		count += 1
	}
	resize(&ctx.operations, count)

	// give the hint that edit operations are tracked to the model
	if ctx.had_tracked_edit_operation && count > 0 do ctx.operations[0].is_tracked = true

	computer := Cursor_State_Computer{ctx, compute_cursor_states}
	all_selections := text_model_push_edit_operations(
		ctx.model,
		ctx.selections_before,
		ctx.operations[:],
		computer,
		nil,
		edit_reason,
		context.temp_allocator,
	)
	if all_selections == nil do all_selections = ctx.selections_before

	// Extract losing cursors
	result := make([dynamic]Selection, 0, len(all_selections), allocator)
	for s, i in all_selections do if i >= len(losers) || !losers[i] do append(&result, s)
	return result[:], true
}

@(private = "file")
compute_cursor_states :: proc(data: rawptr, inverse_edit_operations: []Valid_Edit_Operation) -> []Selection {
	ctx := (^Exec_Context)(data)
	// Group by cursor. Operations without an identifier are perhaps auto whitespace trim edits.
	grouped := make([dynamic]Valid_Edit_Operation, 0, len(inverse_edit_operations), context.temp_allocator)
	for op in inverse_edit_operations do if op.identifier != nil do append(&grouped, op)
	slice.stable_sort_by(grouped[:], proc(a, b: Valid_Edit_Operation) -> bool {
		x, y := a.identifier.?, b.identifier.?
		return x.major != y.major ? x.major < y.major : x.minor < y.minor
	})

	selections := make([]Selection, len(ctx.selections_before))
	next := 0
	for &s, i in selections {
		start := next
		for next < len(grouped) && grouped[next].identifier.?.major == i do next += 1
		if next == start {
			s = ctx.selections_before[i]
			continue
		}
		ctx.inverse_edit_operations = grouped[start:next]
		command := ctx.commands[i]
		s = command.compute_cursor_state(
			command.data,
			ctx.model,
			{
				data = ctx,
				get_inverse_edit_operations = proc(helper_data: rawptr) -> []Valid_Edit_Operation {
					return (^Exec_Context)(helper_data).inverse_edit_operations
				},
				get_tracked_selection = proc(helper_data: rawptr, id: string) -> Selection {
					e := (^Exec_Context)(helper_data)
					index, _ := strconv.parse_int(id, 10)
					tracked := e.tracked_ranges[index]
					range, _ := text_model_get_tracked_range(e.model, tracked.id).?
					return selection_from_range(range, tracked.direction)
				},
			},
		)
	}
	return selections
}

@(private = "file")
collect_edit_operations :: proc(ctx: ^Exec_Context) {
	builder := Edit_Operation_Builder {
		data = ctx,
		add_edit_operation = add_edit_operation,
		add_tracked_edit_operation = proc(data: rawptr, range: Range, text: string16, force_move_markers: bool) {
			(^Exec_Context)(data).had_tracked_edit_operation = true
			add_edit_operation(data, range, text, force_move_markers)
		},
		track_selection = track_selection,
	}
	for command, i in ctx.commands {
		if command.get_edit_operations == nil do continue
		ctx.major = i
		ctx.minor = 0
		ctx.inserts_auto_whitespace = command.inserts_auto_whitespace
		command.get_edit_operations(command.data, ctx.model, builder)
	}
}

@(private = "file")
add_edit_operation :: proc(data: rawptr, range: Range, text: string16, force_move_markers: bool) {
	ctx := (^Exec_Context)(data)
	// This command wants to add a no-op => no thank you
	if range_is_empty(range) && len(text) == 0 do return
	append(
		&ctx.operations,
		Identified_Single_Edit_Operation {
			identifier = Single_Edit_Operation_Identifier{ctx.major, ctx.minor},
			operation = {range = range, text = text, force_move_markers = force_move_markers},
			is_auto_whitespace_edit = ctx.inserts_auto_whitespace,
		},
	)
	ctx.minor += 1
}

@(private = "file")
track_selection :: proc(data: rawptr, selection: Selection, track_previous_on_empty: Maybe(bool)) -> string {
	ctx := (^Exec_Context)(data)
	stickiness := Tracked_Range_Stickiness.Never_Grows_When_Typing_At_Edges
	if range_is_empty(selection) {
		track_previous, given := track_previous_on_empty.?
		if !given {
			// Try to lock it with surrounding text
			track_previous = selection.start_column == text_model_get_line_max_column(ctx.model, selection.start_line_number)
		}
		stickiness = track_previous ? .Grows_Only_When_Typing_Before : .Grows_Only_When_Typing_After
	}
	index := len(ctx.tracked_ranges)
	id := text_model_set_tracked_range(ctx.model, "", selection.range, stickiness)
	append(&ctx.tracked_ranges, Tracked_Selection{id, selection_get_direction(selection)})
	buffer := make([]byte, 20, context.temp_allocator)
	return strconv.write_int(buffer, i64(index), 10)
}

// Operations can not overlap! Of two cursors whose operations do, the later one loses. The result has an entry per command.
@(private = "file")
find_loser_cursors :: proc(all_operations: []Identified_Single_Edit_Operation, command_count: int) -> []bool {
	losers := make([]bool, max(command_count, 1), context.temp_allocator)
	if len(all_operations) < 2 do return losers

	Op :: struct {
		range: Range,
		major: int,
	}
	operations := make([dynamic]Op, len(all_operations), context.temp_allocator)
	for op, i in all_operations do operations[i] = {op.range, op.identifier.?.major}
	// Sort operations with last one first
	slice.stable_sort_by(operations[:], proc(a, b: Op) -> bool {return range_compare_ranges_using_ends(a.range, b.range) > 0})

	for i := 1; i < len(operations); i += 1 {
		previous, current := operations[i - 1], operations[i]
		if !position_is_before(range_get_start_position(previous.range), range_get_end_position(current.range)) do continue
		loser := max(previous.major, current.major)
		losers[loser] = true
		for j := 0; j < len(operations); j += 1 {
			if operations[j].major != loser do continue
			ordered_remove(&operations, j)
			if j < i do i -= 1
			j -= 1
		}
		if i > 0 do i -= 1
	}
	return losers
}

// ---------------------------------------------------------------------------------------------------------------------

@(private = "file")
Composition_Line_State :: struct {
	text:                   string16, // owned
	line_number:            int,
	start_selection_offset: int,
	end_selection_offset:   int,
}

// The lines of the cursors when a composition starts.
Composition_State :: struct {
	original: []Composition_Line_State,
	is_valid: bool, // false: a selection spanned several lines
}

@(private = "file")
composition_state_free :: proc(state: Composition_State) {
	for line in state.original do base.text_delete_utf16(line.text)
	delete(state.original)
}

@(private = "file")
composition_state_clear :: proc(c: ^Cursors_Controller) {
	state, ok := c.composition_state.?
	if ok do composition_state_free(state)
	c.composition_state = nil
}

@(private = "file")
capture_composition :: proc(
	model: ^Text_Model,
	selections: []Selection,
	allocator := context.allocator,
) -> (
	result: []Composition_Line_State,
	ok: bool,
) {
	for s in selections do if s.start_line_number != s.end_line_number do return
	result = make([]Composition_Line_State, len(selections), allocator)
	for s, i in selections {
		result[i] = {
			text                   = base.text_clone(text_model_get_line_content(model, s.start_line_number), allocator),
			line_number            = s.start_line_number,
			start_selection_offset = s.start_column - 1,
			end_selection_offset   = s.end_column - 1,
		}
	}
	return result, true
}

@(private = "file")
Composition_Outcomes :: struct {
	list:  []Composition_Outcome, // nil: not known
	state: Composition_State, // to be freed after `list` was used
}

@(private = "file")
deduce_composition_outcomes :: proc(c: ^Cursors_Controller, selections: []Selection) -> (result: Composition_Outcomes) {
	state, has_state := c.composition_state.?
	if !has_state do return
	result.state = state
	if !state.is_valid do return
	current, ok := capture_composition(c.model, selections, context.temp_allocator)
	if !ok || len(state.original) != len(current) do return
	result.list = make([]Composition_Outcome, len(current), context.temp_allocator)
	for line, i in current do result.list[i] = deduce_composition_outcome(state.original[i], line)
	return
}

@(private = "file")
deduce_composition_outcome :: proc(original, current: Composition_Line_State) -> Composition_Outcome {
	common_prefix := min(
		original.start_selection_offset,
		current.start_selection_offset,
		base.common_prefix_length(original.text, current.text),
	)
	common_suffix := min(
		len(original.text) - original.end_selection_offset,
		len(current.text) - current.end_selection_offset,
		base.common_suffix_length(original.text, current.text),
	)
	// Prefix and suffix may overlap, e.g. when a character is typed next to an equal one. String.substring swaps its arguments then.
	cut :: proc(s: string16, start, end: int) -> string16 {
		return s[min(start, end):max(start, end)]
	}
	inserted_end := len(current.text) - common_suffix
	return {
		deleted_text = cut(original.text, common_prefix, len(original.text) - common_suffix),
		deleted_selection_start = original.start_selection_offset - common_prefix,
		deleted_selection_end = original.end_selection_offset - common_prefix,
		inserted_text = cut(current.text, common_prefix, inserted_end),
		inserted_selection_start = current.start_selection_offset - common_prefix,
		inserted_selection_end = current.end_selection_offset - common_prefix,
		inserted_text_range = range_create(current.line_number, common_prefix + 1, current.line_number, inserted_end + 1),
	}
}
