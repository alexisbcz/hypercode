// Ported from vscode/src/vs/editor/common/model/pieceTreeTextBuffer/pieceTreeTextBuffer.ts (MIT)
package editor_common

import "base:runtime"
import "core:slice"
import "hc:base"

@(private = "file")
Validated_Edit_Operation :: struct {
	sort_index:              int,
	identifier:              Maybe(Single_Edit_Operation_Identifier),
	range:                   Range,
	range_offset:            int,
	range_length:            int,
	text:                    string16,
	eol_count:               int,
	first_line_length:       int,
	last_line_length:        int,
	force_move_markers:      bool,
	is_auto_whitespace_edit: bool,
}

Piece_Tree_Text_Buffer :: struct {
	tree:                                    Piece_Tree_Base,
	bom:                                     string16, // static
	might_contain_rtl:                       bool,
	might_contain_unusual_line_terminators:  bool,
	might_contain_non_basic_ascii:           bool,
	on_did_change_content:                   base.Emitter(struct{}),
	allocator:                               runtime.Allocator,
}

// Takes over one reference of every chunk. May run on any thread, with an allocator that all threads may use.
piece_tree_text_buffer_create :: proc(
	chunks: []^String_Buffer,
	bom, eol: string16,
	contains_rtl, contains_unusual_line_terminators, is_basic_ascii, eol_normalized: bool,
	allocator := context.allocator,
) -> ^Piece_Tree_Text_Buffer {
	b := new(Piece_Tree_Text_Buffer, allocator)
	b.allocator = allocator
	b.bom = base.UTF8_BOM_CHARACTER if len(bom) > 0 else ""
	b.might_contain_non_basic_ascii = !is_basic_ascii
	b.might_contain_rtl = contains_rtl
	b.might_contain_unusual_line_terminators = contains_unusual_line_terminators
	piece_tree_base_init(&b.tree, chunks, eol, eol_normalized, allocator)
	return b
}

piece_tree_text_buffer_destroy :: proc(b: ^Piece_Tree_Text_Buffer) {
	if b == nil do return
	piece_tree_base_destroy(&b.tree)
	base.emitter_destroy(&b.on_did_change_content)
	free(b, b.allocator)
}

// #region TextBuffer

piece_tree_text_buffer_equals :: proc(b, other: ^Piece_Tree_Text_Buffer) -> bool {
	return b.bom == other.bom && b.tree.eol == other.tree.eol && piece_tree_base_equal(&b.tree, &other.tree)
}

piece_tree_text_buffer_reset_might_contain_unusual_line_terminators :: proc(b: ^Piece_Tree_Text_Buffer) {
	b.might_contain_unusual_line_terminators = false
}

piece_tree_text_buffer_get_eol :: proc(b: ^Piece_Tree_Text_Buffer) -> string16 {return b.tree.eol}

// Free it with piece_tree_snapshot_destroy, or through the Text_Snapshot of piece_tree_snapshot_as_text_snapshot.
piece_tree_text_buffer_create_snapshot :: proc(b: ^Piece_Tree_Text_Buffer, preserve_bom: bool, allocator := context.allocator) -> ^Piece_Tree_Snapshot {
	return piece_tree_base_create_snapshot(&b.tree, b.bom if preserve_bom else "", allocator)
}

piece_tree_snapshot_as_text_snapshot :: proc(s: ^Piece_Tree_Snapshot) -> Text_Snapshot {
	return {
		data = s,
		read = proc(data: rawptr) -> (string16, bool) {return piece_tree_snapshot_read((^Piece_Tree_Snapshot)(data))},
		destroy = proc(data: rawptr) {piece_tree_snapshot_destroy((^Piece_Tree_Snapshot)(data))},
	}
}

piece_tree_text_buffer_get_offset_at :: proc(b: ^Piece_Tree_Text_Buffer, line_number, column: int) -> int {
	return piece_tree_base_get_offset_at(&b.tree, line_number, column)
}

piece_tree_text_buffer_get_position_at :: proc(b: ^Piece_Tree_Text_Buffer, offset: int) -> Position {
	return piece_tree_base_get_position_at(&b.tree, offset)
}

piece_tree_text_buffer_get_range_at :: proc(b: ^Piece_Tree_Text_Buffer, start, length: int) -> Range {
	from := piece_tree_base_get_position_at(&b.tree, start)
	to := piece_tree_base_get_position_at(&b.tree, start + length)
	return {from.line_number, from.column, to.line_number, to.column}
}

// Owned by the caller.
piece_tree_text_buffer_get_value_in_range :: proc(
	b: ^Piece_Tree_Text_Buffer,
	range: Range,
	eol := End_Of_Line_Preference.Text_Defined,
	allocator := context.allocator,
) -> string16 {
	return piece_tree_base_get_value_in_range(&b.tree, range, get_end_of_line(b, eol), allocator)
}

piece_tree_text_buffer_get_value_length_in_range :: proc(b: ^Piece_Tree_Text_Buffer, range: Range, eol := End_Of_Line_Preference.Text_Defined) -> int {
	if range_is_empty(range) do return 0
	if range.start_line_number == range.end_line_number do return range.end_column - range.start_column
	start_offset := piece_tree_text_buffer_get_offset_at(b, range.start_line_number, range.start_column)
	end_offset := piece_tree_text_buffer_get_offset_at(b, range.end_line_number, range.end_column)
	// offsets use the text EOL, so we need to compensate for length differences
	// if the requested EOL doesn't match the text EOL
	delta := len(get_end_of_line(b, eol)) - len(b.tree.eol)
	return end_offset - start_offset + delta * (range.end_line_number - range.start_line_number)
}

// Code points instead of UTF-16 units.
piece_tree_text_buffer_get_character_count_in_range :: proc(b: ^Piece_Tree_Text_Buffer, range: Range, eol := End_Of_Line_Preference.Text_Defined) -> int {
	if !b.might_contain_non_basic_ascii do return piece_tree_text_buffer_get_value_length_in_range(b, range, eol)
	// we must count by iterating
	result := 0
	for line_number in range.start_line_number ..= range.end_line_number {
		line := transmute([]u16)piece_tree_text_buffer_get_line_content(b, line_number)
		from := range.start_column - 1 if line_number == range.start_line_number else 0
		to := range.end_column - 1 if line_number == range.end_line_number else len(line)
		for i := from; i < to; i += 1 {
			result += 1
			if i < len(line) && base.is_high_surrogate(int(line[i])) do i += 1
		}
	}
	return result + len(get_end_of_line(b, eol)) * (range.end_line_number - range.start_line_number)
}

// Borrowed until the next edit.
piece_tree_text_buffer_get_nearest_chunk :: proc(b: ^Piece_Tree_Text_Buffer, offset: int) -> string16 {
	return piece_tree_base_get_nearest_chunk(&b.tree, offset)
}

piece_tree_text_buffer_get_length :: proc(b: ^Piece_Tree_Text_Buffer) -> int {return b.tree.length}

piece_tree_text_buffer_get_line_count :: proc(b: ^Piece_Tree_Text_Buffer) -> int {return b.tree.line_cnt}

// The array belongs to the caller, the lines are borrowed until the next edit.
piece_tree_text_buffer_get_lines_content :: proc(b: ^Piece_Tree_Text_Buffer, allocator := context.allocator) -> []string16 {
	return piece_tree_base_get_lines_content(&b.tree, allocator)
}

// Borrowed until the next edit.
piece_tree_text_buffer_get_line_content :: proc(b: ^Piece_Tree_Text_Buffer, line_number: int) -> string16 {
	return piece_tree_base_get_line_content(&b.tree, line_number)
}

piece_tree_text_buffer_get_line_char_code :: proc(b: ^Piece_Tree_Text_Buffer, line_number, index: int) -> int {
	return piece_tree_base_get_line_char_code(&b.tree, line_number, index)
}

piece_tree_text_buffer_get_char_code :: proc(b: ^Piece_Tree_Text_Buffer, offset: int) -> int {
	return piece_tree_base_get_char_code(&b.tree, offset)
}

piece_tree_text_buffer_get_line_length :: proc(b: ^Piece_Tree_Text_Buffer, line_number: int) -> int {
	return piece_tree_base_get_line_length(&b.tree, line_number)
}

piece_tree_text_buffer_get_line_min_column :: proc(b: ^Piece_Tree_Text_Buffer, line_number: int) -> int {return 1}

piece_tree_text_buffer_get_line_max_column :: proc(b: ^Piece_Tree_Text_Buffer, line_number: int) -> int {
	return piece_tree_base_get_line_length(&b.tree, line_number) + 1
}

// 0 if the line has only white space.
piece_tree_text_buffer_get_line_first_non_whitespace_column :: proc(b: ^Piece_Tree_Text_Buffer, line_number: int) -> int {
	return base.first_non_whitespace_index(piece_tree_text_buffer_get_line_content(b, line_number)) + 1
}

// 0 if the line has only white space.
piece_tree_text_buffer_get_line_last_non_whitespace_column :: proc(b: ^Piece_Tree_Text_Buffer, line_number: int) -> int {
	result := base.last_non_whitespace_index(piece_tree_text_buffer_get_line_content(b, line_number))
	return 0 if result == -1 else result + 2
}

@(private = "file")
get_end_of_line :: proc(b: ^Piece_Tree_Text_Buffer, eol: End_Of_Line_Preference) -> string16 {
	switch eol {
	case .LF: return "\n"
	case .CRLF: return "\r\n"
	case .Text_Defined: return b.tree.eol
	}
	unreachable()
}

piece_tree_text_buffer_set_eol :: proc(b: ^Piece_Tree_Text_Buffer, new_eol: string16) {
	piece_tree_base_set_eol(&b.tree, new_eol)
}

// Applies the edits, whose ranges refer to the text before the call and must be valid. ok is false, and nothing changes,
// if two ranges overlap (upstream throws).
// The slices and texts of the result come from allocator and share texts with each other, so free them all at once: use an arena.
piece_tree_text_buffer_apply_edits :: proc(
	b: ^Piece_Tree_Text_Buffer,
	raw_operations: []Valid_Annotated_Edit_Operation,
	record_trim_auto_whitespace, compute_undo_edits: bool,
	allocator := context.allocator,
) -> (result: Apply_Edits_Result, ok: bool) {
	might_contain_rtl := b.might_contain_rtl
	might_contain_unusual_line_terminators := b.might_contain_unusual_line_terminators
	might_contain_non_basic_ascii := b.might_contain_non_basic_ascii
	can_reduce_operations := true

	all := make([]Validated_Edit_Operation, len(raw_operations))
	defer delete(all)
	operations := all
	for op, i in raw_operations {
		if op.is_tracked do can_reduce_operations = false
		if len(op.text) > 0 {
			text_might_contain_non_basic_ascii := true
			if !might_contain_non_basic_ascii {
				text_might_contain_non_basic_ascii = !base.is_basic_ascii(op.text)
				might_contain_non_basic_ascii = text_might_contain_non_basic_ascii
			}
			if !might_contain_rtl && text_might_contain_non_basic_ascii {
				// check if the new inserted text contains RTL
				might_contain_rtl = base.contains_rtl(op.text)
			}
			if !might_contain_unusual_line_terminators && text_might_contain_non_basic_ascii {
				// check if the new inserted text contains unusual line terminators
				might_contain_unusual_line_terminators = base.contains_unusual_line_terminators(op.text)
			}
		}
		operations[i] = {
			sort_index              = i,
			identifier              = op.identifier,
			range                   = op.range,
			range_offset            = piece_tree_text_buffer_get_offset_at(b, op.range.start_line_number, op.range.start_column),
			range_length            = piece_tree_text_buffer_get_value_length_in_range(b, op.range),
			force_move_markers      = op.force_move_markers,
			is_auto_whitespace_edit = op.is_auto_whitespace_edit,
		}
		if len(op.text) > 0 {
			o := &operations[i]
			eol: String_EOL
			o.eol_count, o.first_line_length, o.last_line_length, eol = count_eol(op.text)
			expected: String_EOL = .CRLF if len(b.tree.eol) == 2 else .LF
			// Always a copy: the text may be a borrowed line of this buffer.
			if eol == .Unknown || eol == expected {
				o.text = base.text_clone(op.text, allocator)
			} else {
				converted := make([dynamic]u16, 0, len(op.text) + o.eol_count, allocator)
				prev_cr := false
				append_with_eol(&converted, transmute([]u16)op.text, b.tree.eol, &prev_cr)
				o.text = string16(converted[:])
			}
		}
	}

	// Sort operations ascending
	slice.stable_sort_by(operations, proc(x, y: Validated_Edit_Operation) -> bool {
		if r := range_compare_ranges_using_ends(x.range, y.range); r != 0 do return r < 0
		return x.sort_index < y.sort_index
	})

	has_touching_ranges := false
	for i in 0 ..< len(operations) - 1 {
		range_end := range_get_end_position(operations[i].range)
		next_range_start := range_get_start_position(operations[i + 1].range)
		if position_is_before_or_equal(next_range_start, range_end) {
			if position_is_before(next_range_start, range_end) do return {}, false // overlapping ranges
			has_touching_ranges = true
		}
	}

	if can_reduce_operations && len(operations) >= 1000 {
		// We know from empirical testing that a thousand edits work fine regardless of their shape.
		// At one point, due to how events are emitted and how each operation is handled,
		// some operations can trigger a high amount of temporary string allocations,
		// that will immediately get edited again.
		// e.g. a formatter inserting ridiculous ammounts of \n on a model with a single line
		// Therefore, the strategy is to collapse all the operations into a huge single edit operation
		operations[0] = to_single_edit_operation(b, operations, allocator)
		operations = operations[:1]
	}

	// Delta encode operations
	reverse_ranges := get_inverse_edit_ranges(operations)
	defer delete(reverse_ranges)

	Trim_Candidate :: struct {
		line_number: int,
		old_content: string16,
	}
	candidates: [dynamic]Trim_Candidate
	defer delete(candidates)
	if record_trim_auto_whitespace {
		for op, i in operations {
			if !op.is_auto_whitespace_edit || !range_is_empty(op.range) do continue
			// Record already the future line numbers that might be auto whitespace removal candidates on next edit
			for line_number in reverse_ranges[i].start_line_number ..= reverse_ranges[i].end_line_number {
				current_line_content: string16
				if line_number == reverse_ranges[i].start_line_number {
					current_line_content = piece_tree_text_buffer_get_line_content(b, op.range.start_line_number)
					if base.first_non_whitespace_index(current_line_content) != -1 do continue
				}
				append(&candidates, Trim_Candidate{line_number = line_number, old_content = base.text_clone(current_line_content, allocator)})
			}
		}
	}

	if compute_undo_edits {
		Reverse :: struct {
			using edit: Valid_Edit_Operation,
			sort_index: int,
		}
		reverse := make([]Reverse, len(operations))
		defer delete(reverse)
		reverse_range_delta_offset := 0
		for op, i in operations {
			buffer_text := piece_tree_text_buffer_get_value_in_range(b, op.range, allocator = allocator)
			reverse_range_offset := op.range_offset + reverse_range_delta_offset
			reverse_range_delta_offset += len(op.text) - len(buffer_text)
			reverse[i] = {
				edit = {
					identifier = op.identifier,
					range = reverse_ranges[i],
					text = buffer_text,
					text_change = {op.range_offset, buffer_text, reverse_range_offset, op.text},
				},
				sort_index = op.sort_index,
			}
		}
		// Can only sort reverse operations when the order is not significant
		if !has_touching_ranges {
			slice.stable_sort_by(reverse, proc(x, y: Reverse) -> bool {return x.sort_index < y.sort_index})
		}
		result.reverse_edits = make([]Valid_Edit_Operation, len(reverse), allocator)
		for r, i in reverse do result.reverse_edits[i] = r.edit
	}

	b.might_contain_rtl = might_contain_rtl
	b.might_contain_unusual_line_terminators = might_contain_unusual_line_terminators
	b.might_contain_non_basic_ascii = might_contain_non_basic_ascii

	result.changes = do_apply_edits(b, operations, allocator)

	if record_trim_auto_whitespace && len(candidates) > 0 {
		// sort line numbers auto whitespace removal candidates for next edit descending
		slice.stable_sort_by(candidates[:], proc(x, y: Trim_Candidate) -> bool {return x.line_number > y.line_number})
		line_numbers := make([dynamic]int, allocator)
		for c, i in candidates {
			// Do not have duplicate line numbers
			if i > 0 && candidates[i - 1].line_number == c.line_number do continue
			line_content := piece_tree_text_buffer_get_line_content(b, c.line_number)
			if len(line_content) == 0 || line_content == c.old_content || base.first_non_whitespace_index(line_content) != -1 do continue
			append(&line_numbers, c.line_number)
		}
		result.trim_auto_whitespace_line_numbers = line_numbers[:]
	}

	base.fire(&b.on_did_change_content, struct{}{})
	return result, true
}

@(private = "file")
to_single_edit_operation :: proc(b: ^Piece_Tree_Text_Buffer, operations: []Validated_Edit_Operation, allocator := context.allocator) -> Validated_Edit_Operation {
	first, last := operations[0].range, operations[len(operations) - 1].range
	entire := Range{first.start_line_number, first.start_column, last.end_line_number, last.end_column}
	force_move_markers := false
	last_end := range_get_start_position(first)
	text := make([dynamic]u16, allocator)
	for op in operations {
		force_move_markers ||= op.force_move_markers
		// (1) -- Push old text
		piece_tree_base_append_value_in_range(&b.tree, &text, {last_end.line_number, last_end.column, op.range.start_line_number, op.range.start_column})
		// (2) -- Push new text
		append(&text, ..transmute([]u16)op.text)
		last_end = range_get_end_position(op.range)
	}
	o := Validated_Edit_Operation {
		identifier         = operations[0].identifier,
		range              = entire,
		range_offset       = piece_tree_text_buffer_get_offset_at(b, entire.start_line_number, entire.start_column),
		range_length       = piece_tree_text_buffer_get_value_length_in_range(b, entire),
		text               = string16(text[:]),
		force_move_markers = force_move_markers,
	}
	o.eol_count, o.first_line_length, o.last_line_length, _ = count_eol(o.text)
	return o
}

@(private = "file")
do_apply_edits :: proc(b: ^Piece_Tree_Text_Buffer, operations: []Validated_Edit_Operation, allocator := context.allocator) -> []Internal_Model_Content_Change {
	slice.stable_sort_by(operations, proc(x, y: Validated_Edit_Operation) -> bool {
		if r := range_compare_ranges_using_ends(x.range, y.range); r != 0 do return r > 0
		return x.sort_index > y.sort_index
	})
	content_changes := make([dynamic]Internal_Model_Content_Change, 0, len(operations), allocator)
	// operations are from bottom to top
	for op in operations {
		if range_is_empty(op.range) && len(op.text) == 0 do continue // no-op
		piece_tree_base_delete(&b.tree, op.range_offset, op.range_length)
		if len(op.text) > 0 do piece_tree_base_insert(&b.tree, op.range_offset, op.text, true)
		append(&content_changes, Internal_Model_Content_Change{
			change = {range = op.range, range_offset = op.range_offset, range_length = op.range_length, text = op.text},
			force_move_markers = op.force_move_markers,
		})
	}
	return content_changes[:]
}

// The matches of a search without line breaks. Owned by the caller.
piece_tree_text_buffer_find_matches_line_by_line :: proc(
	b: ^Piece_Tree_Text_Buffer,
	search_range: Range,
	search_data: Search_Data,
	capture_matches: bool,
	limit_result_count: int,
	allocator := context.allocator,
) -> []Find_Match {
	return piece_tree_base_find_matches_line_by_line(&b.tree, search_range, search_data, capture_matches, limit_result_count, allocator)
}

// #endregion

// The range that `text` covers when it is inserted at the start of `range`.
piece_tree_text_buffer_get_inverse_edit_range :: proc(range: Range, text: string16) -> Range {
	eol_count, first_line_length, last_line_length, _ := count_eol(text)
	return inverse_range(range_get_start_position(range), len(text), eol_count, first_line_length, last_line_length)
}

@(private = "file")
inverse_range :: proc(start: Position, length, eol_count, first_line_length, last_line_length: int) -> Range {
	if length == 0 do return range_from_positions(start) // There is nothing to insert
	if eol_count == 0 do return {start.line_number, start.column, start.line_number, start.column + first_line_length} // single line insert
	return {start.line_number, start.column, start.line_number + eol_count, last_line_length + 1} // multi line insert
}

// Assumes operations are validated and sorted ascending.
@(private = "file")
get_inverse_edit_ranges :: proc(operations: []Validated_Edit_Operation, allocator := context.allocator) -> []Range {
	result := make([]Range, len(operations), allocator)
	for op, i in operations {
		start := range_get_start_position(op.range)
		if i > 0 {
			prev, prev_new := operations[i - 1].range, result[i - 1]
			if prev.end_line_number == start.line_number {
				start = {prev_new.end_line_number, prev_new.end_column + (start.column - prev.end_column)}
			} else {
				start.line_number = prev_new.end_line_number + (start.line_number - prev.end_line_number)
			}
		}
		result[i] = inverse_range(start, len(op.text), op.eol_count, op.first_line_length, op.last_line_length)
	}
	return result
}
