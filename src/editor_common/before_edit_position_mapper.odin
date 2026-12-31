// Ported from vscode/src/vs/editor/common/model/bracketPairsTextModelPart/bracketPairsTree/beforeEditPositionMapper.ts (MIT)
package editor_common

// The text between two offsets was replaced by text of the given length. Lists are sorted; offsets refer to the text before all
// edits of the list.
Text_Edit_Info :: struct {
	start_offset: Length,
	end_offset:   Length,
	new_length:   Length,
}

text_edit_infos_from_model_content_changes :: proc(changes: []Model_Content_Change, allocator := context.allocator) -> []Text_Edit_Info {
	// Must be sorted in ascending order
	edits := make([]Text_Edit_Info, len(changes), allocator)
	for c, i in changes {
		edits[len(changes) - 1 - i] = {
			position_to_length(range_get_start_position(c.range)),
			position_to_length(range_get_end_position(c.range)),
			length_of_string(c.text),
		}
	}
	return edits
}

// Maps offsets in the text after the edits to offsets before them. Offsets must not decrease from call to call.
Before_Edit_Position_Mapper :: struct {
	edits:                         []Text_Edit_Info, // borrowed
	next_edit:                     int,
	delta_old_to_new_line_count:   int,
	delta_old_to_new_column_count: int,
	delta_line_idx_in_old:         int, // the line that the column delta applies to
}

before_edit_position_mapper_create :: proc(edits: []Text_Edit_Info) -> Before_Edit_Position_Mapper {
	return {edits = edits, delta_line_idx_in_old = -1}
}

before_edit_position_mapper_get_offset_before_change :: proc(m: ^Before_Edit_Position_Mapper, offset: Length) -> Length {
	adjust_next_edit(m, offset)
	// translate the current offset to the old one
	o := length_to_obj(offset)
	line := o.line_count - m.delta_old_to_new_line_count
	return to_length(line, o.column_count - m.delta_old_to_new_column_count if line == m.delta_line_idx_in_old else o.column_count)
}

// ok is false if there is no change behind the offset.
before_edit_position_mapper_get_distance_to_next_change :: proc(m: ^Before_Edit_Position_Mapper, offset: Length) -> (distance: Length, ok: bool) {
	adjust_next_edit(m, offset)
	if m.next_edit >= len(m.edits) do return
	return length_diff_non_negative(offset, translate_old_to_cur(m, m.edits[m.next_edit].start_offset)), true
}

@(private = "file")
translate_old_to_cur :: proc(m: ^Before_Edit_Position_Mapper, old_offset: Length) -> Length {
	o := length_to_obj(old_offset)
	column := o.column_count + m.delta_old_to_new_column_count if o.line_count == m.delta_line_idx_in_old else o.column_count
	return to_length(o.line_count + m.delta_old_to_new_line_count, column)
}

@(private = "file")
adjust_next_edit :: proc(m: ^Before_Edit_Position_Mapper, offset: Length) {
	for m.next_edit < len(m.edits) {
		edit := m.edits[m.next_edit]
		// After applying the edit, what is its end offset (considering all previous edits)?
		end_in_cur := translate_old_to_cur(m, length_add(edit.start_offset, edit.new_length))
		if end_in_cur > offset do break // We are in or before the edit
		// We are after the edit, skip it
		m.next_edit += 1
		// Before applying the edit, what is its end offset (considering all previous edits)?
		after := length_to_obj(end_in_cur)
		before := length_to_obj(translate_old_to_cur(m, edit.end_offset))
		old_line := length_get_line_count(edit.end_offset)
		m.delta_old_to_new_line_count += after.line_count - before.line_count
		previous_column_delta := m.delta_old_to_new_column_count if m.delta_line_idx_in_old == old_line else 0
		m.delta_old_to_new_column_count = previous_column_delta + after.column_count - before.column_count
		m.delta_line_idx_in_old = old_line
	}
}
