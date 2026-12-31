// Ported from vscode/src/vs/editor/common/cursor/cursorCollection.ts (MIT)
package editor_common

import "core:slice"

Cursor_Collection :: struct {
	ctx:                     Cursor_Context,
	// `cursors[0]` is the primary cursor, thus there is always one. The others are secondary cursors.
	cursors:                 [dynamic]Cursor,
	// Identifies the last cursor that was added / moved (think Ctrl+drag). 0 is the primary cursor.
	last_added_cursor_index: int,
}

cursor_collection_init :: proc(c: ^Cursor_Collection, ctx: Cursor_Context) {
	c.ctx = ctx
	c.cursors = make([dynamic]Cursor, 0, 1)
	c.last_added_cursor_index = 0
	append(&c.cursors, cursor_create(&c.ctx))
}

cursor_collection_destroy :: proc(c: ^Cursor_Collection) {
	for &cursor in c.cursors do cursor_destroy(&cursor, &c.ctx)
	delete(c.cursors)
	c.cursors = nil
}

cursor_collection_start_tracking_selections :: proc(c: ^Cursor_Collection) {
	for &cursor in c.cursors do cursor_start_tracking_selection(&cursor, &c.ctx)
}

cursor_collection_stop_tracking_selections :: proc(c: ^Cursor_Collection) {
	for &cursor in c.cursors do cursor_stop_tracking_selection(&cursor, &c.ctx)
}

cursor_collection_update_context :: proc(c: ^Cursor_Collection, ctx: Cursor_Context) {
	c.ctx = ctx
}

cursor_collection_ensure_valid_state :: proc(c: ^Cursor_Collection) {
	for &cursor in c.cursors do cursor_ensure_valid_state(&cursor, &c.ctx)
}

// Owned by the caller, like all slices below.
cursor_collection_read_selection_from_markers :: proc(c: ^Cursor_Collection, allocator := context.allocator) -> []Selection {
	result := make([]Selection, len(c.cursors), allocator)
	for &cursor, i in c.cursors do result[i] = cursor_read_selection_from_markers(&cursor, &c.ctx)
	return result
}

cursor_collection_get_all :: proc(c: ^Cursor_Collection, allocator := context.allocator) -> []Cursor_State {
	result := make([]Cursor_State, len(c.cursors), allocator)
	for &cursor, i in c.cursors do result[i] = cursor_as_cursor_state(&cursor)
	return result
}

cursor_collection_get_view_positions :: proc(c: ^Cursor_Collection, allocator := context.allocator) -> []Position {
	result := make([]Position, len(c.cursors), allocator)
	for cursor, i in c.cursors do result[i] = cursor.view_state.position
	return result
}

cursor_collection_get_top_most_view_position :: proc(c: ^Cursor_Collection) -> Position {
	result := c.cursors[0].view_state.position
	for cursor in c.cursors[1:] do if position_is_before(cursor.view_state.position, result) do result = cursor.view_state.position
	return result
}

cursor_collection_get_bottom_most_view_position :: proc(c: ^Cursor_Collection) -> Position {
	result := c.cursors[0].view_state.position
	for cursor in c.cursors[1:] do if position_is_before(result, cursor.view_state.position) do result = cursor.view_state.position
	return result
}

cursor_collection_get_selections :: proc(c: ^Cursor_Collection, allocator := context.allocator) -> []Selection {
	result := make([]Selection, len(c.cursors), allocator)
	for cursor, i in c.cursors do result[i] = cursor.model_state.selection
	return result
}

cursor_collection_get_view_selections :: proc(c: ^Cursor_Collection, allocator := context.allocator) -> []Selection {
	result := make([]Selection, len(c.cursors), allocator)
	for cursor, i in c.cursors do result[i] = cursor.view_state.selection
	return result
}

cursor_collection_set_selections :: proc(c: ^Cursor_Collection, selections: []Selection) {
	cursor_collection_set_states(c, cursor_state_from_model_selections(selections, context.temp_allocator))
}

cursor_collection_get_primary_cursor :: proc(c: ^Cursor_Collection) -> Cursor_State {
	return cursor_as_cursor_state(&c.cursors[0])
}

// Creates or removes secondary cursors as necessary to match the number of states. Without states, nothing changes.
cursor_collection_set_states :: proc(c: ^Cursor_Collection, states: []Partial_Cursor_State) {
	if len(states) == 0 do return
	cursor_set_state(&c.cursors[0], &c.ctx, states[0].model_state, states[0].view_state)
	for len(c.cursors) < len(states) {
		append(&c.cursors, cursor_create(&c.ctx))
		c.last_added_cursor_index = len(c.cursors) - 1
	}
	for len(c.cursors) > len(states) do remove_cursor(c, len(c.cursors) - 1)
	for state, i in states[1:] do cursor_set_state(&c.cursors[i + 1], &c.ctx, state.model_state, state.view_state)
}

cursor_collection_kill_secondary_cursors :: proc(c: ^Cursor_Collection) {
	for len(c.cursors) > 1 do remove_cursor(c, len(c.cursors) - 1)
}

cursor_collection_get_last_added_cursor_index :: proc(c: ^Cursor_Collection) -> int {
	return len(c.cursors) == 1 ? 0 : c.last_added_cursor_index
}

@(private = "file")
remove_cursor :: proc(c: ^Cursor_Collection, index: int) {
	if c.last_added_cursor_index >= index do c.last_added_cursor_index -= 1
	cursor_destroy(&c.cursors[index], &c.ctx)
	ordered_remove(&c.cursors, index)
}

// Merges cursors that overlap.
cursor_collection_normalize :: proc(c: ^Cursor_Collection) {
	if len(c.cursors) == 1 || !c.ctx.cursor_config.multi_cursor_merge_overlapping do return

	Sorted_Cursor :: struct {
		index:     int,
		selection: Selection,
	}
	sorted := make([dynamic]Sorted_Cursor, len(c.cursors), context.temp_allocator)
	for cursor, i in c.cursors do sorted[i] = {i, cursor.model_state.selection}
	slice.stable_sort_by(sorted[:], proc(a, b: Sorted_Cursor) -> bool {
		return range_compare_ranges_using_starts(a.selection, b.selection) < 0
	})

	for i := 0; i < len(sorted) - 1; {
		current, next := sorted[i], sorted[i + 1]
		next_start := range_get_start_position(next.selection)
		current_end := range_get_end_position(current.selection)
		should_merge: bool
		if range_is_empty(next.selection) || range_is_empty(current.selection) {
			// Merge touching cursors if one of them is collapsed
			should_merge = position_is_before_or_equal(next_start, current_end)
		} else {
			// Merge only overlapping cursors (i.e. allow touching ranges)
			should_merge = position_is_before(next_start, current_end)
		}
		if !should_merge {
			i += 1
			continue
		}

		winner_sorted := current.index < next.index ? i : i + 1
		looser_sorted := current.index < next.index ? i + 1 : i
		winner, looser := sorted[winner_sorted], sorted[looser_sorted]
		if looser.selection != winner.selection {
			// Give more importance to the last added cursor (think Ctrl-dragging + hitting another cursor)
			direction := selection_direction_of(winner.selection)
			if looser.index == c.last_added_cursor_index {
				direction = selection_direction_of(looser.selection)
				c.last_added_cursor_index = winner.index
			}
			resulting_range := range_plus_range(looser.selection.range, winner.selection.range)
			resulting_selection := selection_from_range(resulting_range, direction)
			sorted[winner_sorted].selection = resulting_selection
			state := cursor_state_from_model_selection(resulting_selection)
			cursor_set_state(&c.cursors[winner.index], &c.ctx, state.model_state, state.view_state)
		}

		for &s in sorted do if s.index > looser.index do s.index -= 1
		ordered_remove(&sorted, looser_sorted)
		remove_cursor(c, looser.index)
	}
}

@(private = "file")
selection_direction_of :: proc(s: Selection) -> Selection_Direction {
	starts_at_start := s.selection_start_line_number == s.start_line_number && s.selection_start_column == s.start_column
	return starts_at_start ? .LTR : .RTL
}
