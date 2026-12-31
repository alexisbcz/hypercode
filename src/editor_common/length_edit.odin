// Ported from vscode/src/vs/editor/common/core/edits/lengthEdit.ts (MIT)
package editor_common

import "core:slice"

Length_Replacement :: struct {
	replace_range: Offset_Range,
	new_length:    int,
}

// Like String_Edit, but it only knows how long the new texts are. Edits that a procedure returns are owned by the caller: free the
// slice.
Length_Edit :: struct {
	replacements: []Length_Replacement,
}

@(private)
length_replacement_new_length :: proc(r: Length_Replacement) -> int {return r.new_length}

@(private)
length_replacement_join_touching :: proc(a, b: Length_Replacement) -> Length_Replacement {
	return {offset_range_join_right_touching(a.replace_range, b.replace_range), a.new_length + b.new_length}
}

@(private)
length_replacement_slice :: proc(_: Length_Replacement, range, range_in_replacement: Offset_Range) -> Length_Replacement {
	return {range, offset_range_length(range_in_replacement)}
}

// Copies the replacements.
length_edit_create :: proc(replacements: []Length_Replacement, allocator := context.allocator) -> Length_Edit {
	replacements_check(replacements)
	return {slice.clone(replacements, allocator)}
}

length_edit_replace :: proc(range: Offset_Range, new_length: int, allocator := context.allocator) -> Length_Edit {
	return length_edit_create({{range, new_length}}, allocator)
}

// One edit that does all of them in order.
length_edit_compose :: proc(edits: []Length_Edit, allocator := context.allocator) -> Length_Edit {
	result: []Length_Replacement
	for e in edits do result = replacements_compose(result, e.replacements)
	return length_edit_create(result, allocator)
}

length_edit_get_new_data_length :: proc(e: Length_Edit, data_length: int) -> int {
	return data_length + replacements_length_delta(e.replacements)
}

// Applies the edit to a list with one item per unit; new units get `fill_item`. The items are copied by value.
length_edit_apply_array :: proc(e: Length_Edit, items: []$T, fill_item: T, allocator := context.allocator) -> []T {
	result := make([dynamic]T, 0, max(0, length_edit_get_new_data_length(e, len(items))), allocator)
	pos := 0
	for r in e.replacements {
		if r.replace_range.start > pos do append(&result, ..items[pos:r.replace_range.start])
		pos = r.replace_range.end_exclusive
		for _ in 0 ..< r.new_length do append(&result, fill_item)
	}
	if pos < len(items) do append(&result, ..items[pos:])
	return result[:]
}
