// Ported from vscode/src/vs/editor/common/core/edits/textEdit.ts (MIT)
package editor_common

import "core:slice"
import "hc:base"

Text_Replacement :: struct {
	range: Range,
	text:  string16,
}

// Replacements are sorted and do not overlap; all ranges are in the text before the edit. A literal borrows everything. Edits that
// a procedure returns are owned by the caller, with their texts: free them with text_edit_destroy.
Text_Edit :: struct {
	replacements: []Text_Replacement,
}

text_edit_destroy :: proc(e: Text_Edit, allocator := context.allocator) {
	for r in e.replacements do base.text_delete_utf16(r.text, allocator)
	delete(e.replacements, allocator)
}

// Copies the replacements.
text_edit_create :: proc(replacements: []Text_Replacement, allocator := context.allocator) -> Text_Edit {
	for i in 1 ..< max(1, len(replacements)) {
		before, after := range_get_end_position(replacements[i - 1].range), range_get_start_position(replacements[i].range)
		assert(position_is_before_or_equal(before, after), "Edits must be disjoint and sorted")
	}
	result := make([]Text_Replacement, len(replacements), allocator)
	for r, i in replacements do result[i] = {r.range, base.text_clone(r.text, allocator)}
	return {result}
}

text_edit_replace :: proc(original_range: Range, new_text: string16, allocator := context.allocator) -> Text_Edit {
	return text_edit_create({{original_range, new_text}}, allocator)
}

text_edit_delete :: proc(range: Range, allocator := context.allocator) -> Text_Edit {
	return text_edit_create({{range, ""}}, allocator)
}

text_edit_insert :: proc(position: Position, new_text: string16, allocator := context.allocator) -> Text_Edit {
	return text_edit_create({{range_from_positions(position), new_text}}, allocator)
}

text_edit_from_parallel_replacements_unsorted :: proc(replacements: []Text_Replacement, allocator := context.allocator) -> Text_Edit {
	sorted := slice.clone(replacements, context.temp_allocator)
	slice.stable_sort_by(sorted, proc(a, b: Text_Replacement) -> bool {
		return range_compare_ranges_using_starts(a.range, b.range) < 0
	})
	return text_edit_create(sorted, allocator)
}

// Joins touching replacements and drops empty ones.
text_edit_normalize :: proc(e: Text_Edit, allocator := context.allocator) -> Text_Edit {
	result := make([dynamic]Text_Replacement, 0, len(e.replacements), context.temp_allocator)
	for r in e.replacements {
		if len(result) > 0 && range_get_end_position(result[len(result) - 1].range) == range_get_start_position(r.range) {
			last := &result[len(result) - 1]
			last.range = range_plus_range(last.range, r.range)
			last.text = base.text_join([]string16{last.text, r.text}, "", context.temp_allocator)
		} else if !text_replacement_is_empty(r) {
			append(&result, r)
		}
	}
	return text_edit_create(result[:], allocator)
}

// The text after the edit.
text_edit_apply :: proc(e: Text_Edit, text: Abstract_Text, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, 0, 0, allocator)
	last_edit_end := Position{1, 1}
	for r in e.replacements {
		start := range_get_start_position(r.range)
		if last_edit_end != start {
			append(&out, ..base.text_units(abstract_text_get_value_of_range(text, range_from_positions(last_edit_end, start), context.temp_allocator)))
		}
		append(&out, ..base.text_units(r.text))
		last_edit_end = range_get_end_position(r.range)
	}
	end := abstract_text_end_position_exclusive(text)
	if last_edit_end != end {
		append(&out, ..base.text_units(abstract_text_get_value_of_range(text, range_from_positions(last_edit_end, end), context.temp_allocator)))
	}
	return string16(out[:])
}

// The edit that undoes this one. `doc` is the text before the edit.
text_edit_inverse :: proc(e: Text_Edit, doc: Abstract_Text, allocator := context.allocator) -> Text_Edit {
	ranges := text_edit_get_new_ranges(e, context.temp_allocator)
	result := make([]Text_Replacement, len(e.replacements), allocator)
	for r, i in e.replacements do result[i] = {ranges[i], abstract_text_get_value_of_range(doc, r.range, allocator)}
	return {result}
}

// Where the new texts are after the edit.
text_edit_get_new_ranges :: proc(e: Text_Edit, allocator := context.allocator) -> []Range {
	result := make([]Range, len(e.replacements), allocator)
	previous_edit_end_line_number, line_offset, column_offset := 0, 0, 0
	for r, i in e.replacements {
		start := Position {
			r.range.start_line_number + line_offset,
			r.range.start_column + (column_offset if r.range.start_line_number == previous_edit_end_line_number else 0),
		}
		new_range := text_length_create_range(text_length_of_text(r.text), start)
		result[i] = new_range
		line_offset = new_range.end_line_number - r.range.end_line_number
		column_offset = new_range.end_column - r.range.end_column
		previous_edit_end_line_number = r.range.end_line_number
	}
	return result
}

text_edit_equals :: proc(a, b: Text_Edit) -> bool {
	if len(a.replacements) != len(b.replacements) do return false
	for r, i in a.replacements do if !text_replacement_equals(r, b.replacements[i]) do return false
	return true
}

text_replacement_is_empty :: proc(r: Text_Replacement) -> bool {return range_is_empty(r.range) && len(r.text) == 0}

text_replacement_equals :: proc(a, b: Text_Replacement) -> bool {return a.range == b.range && a.text == b.text}

// Borrows the text.
text_replacement_to_single_edit_operation :: proc(r: Text_Replacement) -> Single_Edit_Operation {
	return {range = r.range, text = r.text}
}
