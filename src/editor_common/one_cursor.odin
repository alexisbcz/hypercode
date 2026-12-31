// Ported from vscode/src/vs/editor/common/cursor/oneCursor.ts (MIT)
package editor_common

// Represents a single cursor.
Cursor :: struct {
	model_state:       Single_Cursor_State,
	view_state:        Single_Cursor_State,
	sel_tracked_range: string, // "" = none; borrowed from the model
	track_selection:   bool,
}

cursor_create :: proc(ctx: ^Cursor_Context) -> (c: Cursor) {
	c.track_selection = true
	state := single_cursor_state_create({1, 1, 1, 1}, .Simple, 0, {1, 1}, 0)
	cursor_set_state(&c, ctx, state, state)
	return
}

cursor_destroy :: proc(c: ^Cursor, ctx: ^Cursor_Context) {
	remove_tracked_range(c, ctx)
}

cursor_start_tracking_selection :: proc(c: ^Cursor, ctx: ^Cursor_Context) {
	c.track_selection = true
	update_tracked_range(c, ctx)
}

cursor_stop_tracking_selection :: proc(c: ^Cursor, ctx: ^Cursor_Context) {
	c.track_selection = false
	remove_tracked_range(c, ctx)
}

@(private = "file")
update_tracked_range :: proc(c: ^Cursor, ctx: ^Cursor_Context) {
	if !c.track_selection do return
	c.sel_tracked_range = text_model_set_tracked_range(
		ctx.model,
		c.sel_tracked_range,
		c.model_state.selection.range,
		.Always_Grows_When_Typing_At_Edges,
	)
}

@(private = "file")
remove_tracked_range :: proc(c: ^Cursor, ctx: ^Cursor_Context) {
	if c.sel_tracked_range == "" do return
	c.sel_tracked_range = text_model_set_tracked_range(ctx.model, c.sel_tracked_range, nil, .Always_Grows_When_Typing_At_Edges)
}

cursor_as_cursor_state :: proc(c: ^Cursor) -> Cursor_State {
	return {c.model_state, c.view_state}
}

cursor_read_selection_from_markers :: proc(c: ^Cursor, ctx: ^Cursor_Context) -> Selection {
	selection := c.model_state.selection
	direction := selection_get_direction(selection)
	range, ok := text_model_get_tracked_range(ctx.model, c.sel_tracked_range).?
	assert(ok, "the selection is not tracked")
	// Avoid selecting text when recovering from markers
	if range_is_empty(selection) && !range_is_empty(range) do range = range_collapse_to_end(range)
	return selection_from_range(range, direction)
}

cursor_ensure_valid_state :: proc(c: ^Cursor, ctx: ^Cursor_Context) {
	cursor_set_state(c, ctx, c.model_state, c.view_state)
}

@(private = "file")
validate_view_state :: proc(view_model: Cursor_Simple_Model, s: Single_Cursor_State) -> Single_Cursor_State {
	position := s.position
	start := range_get_start_position(s.selection_start)
	end := range_get_end_position(s.selection_start)

	valid_position := view_model.normalize_position(view_model.data, position, .None)
	valid_start := start == position ? valid_position : view_model.normalize_position(view_model.data, start, .None)
	valid_end := end == start ? valid_start : view_model.normalize_position(view_model.data, end, .None)
	// fast path: the state is valid
	if position == valid_position && start == valid_start && end == valid_end do return s

	return single_cursor_state_create(
		range_from_positions(valid_start, valid_end),
		s.selection_start_kind,
		s.selection_start_leftover_visible_columns + start.column - valid_start.column,
		valid_position,
		s.leftover_visible_columns + position.column - valid_position.column,
	)
}

// Validates the states and computes a missing one from the other.
cursor_set_state :: proc(c: ^Cursor, ctx: ^Cursor_Context, model_state, view_state: Maybe(Single_Cursor_State)) {
	converter := ctx.coordinates_converter
	view, has_view := view_state.?
	if has_view do view = validate_view_state(ctx.view_model, view)

	model, has_model := model_state.?
	if has_model {
		selection_start := text_model_validate_range(ctx.model, model.selection_start)
		position := text_model_validate_position(ctx.model, model.position)
		model = single_cursor_state_create(
			selection_start,
			model.selection_start_kind,
			model.selection_start == selection_start ? model.selection_start_leftover_visible_columns : 0,
			position,
			model.position == position ? model.leftover_visible_columns : 0,
		)
	} else {
		if !has_view do return
		// We only have the view state => compute the model state
		start := converter.convert_view_range_to_model_range(converter.data, view.selection_start)
		position := converter.convert_view_position_to_model_position(converter.data, view.position)
		model = single_cursor_state_create(
			text_model_validate_range(ctx.model, start),
			view.selection_start_kind,
			view.selection_start_leftover_visible_columns,
			text_model_validate_position(ctx.model, position),
			view.leftover_visible_columns,
		)
	}

	view_selection_start: Range
	view_position: Position
	if has_view {
		view_selection_start = converter.validate_view_range(converter.data, view.selection_start, model.selection_start)
		view_position = converter.validate_view_position(converter.data, view.position, model.position)
	} else {
		// We only have the model state => compute the view state
		start := range_get_start_position(model.selection_start)
		end := range_get_end_position(model.selection_start)
		view_start := converter.convert_model_position_to_view_position(converter.data, start, .None, false, false)
		view_end := converter.convert_model_position_to_view_position(converter.data, end, .None, false, false)
		view_selection_start = range_from_positions(view_start, view_end)
		view_position = converter.convert_model_position_to_view_position(converter.data, model.position, .None, false, false)
	}

	c.model_state = model
	c.view_state = single_cursor_state_create(
		view_selection_start,
		model.selection_start_kind,
		model.selection_start_leftover_visible_columns,
		view_position,
		model.leftover_visible_columns,
	)
	update_tracked_range(c, ctx)
}
