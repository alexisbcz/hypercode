// Ported from vscode/src/vs/editor/common/core/edits/stringEdit.ts (MIT)
package editor_common

import "hc:base"

String_Replacement :: struct {
	replace_range: Offset_Range,
	new_text:      string16,
}

// Replacements are sorted and do not overlap; all ranges are in the text before the edit. A literal borrows everything. Edits that
// a procedure returns are owned by the caller, with their texts: free them with string_edit_destroy.
String_Edit :: struct {
	replacements: []String_Replacement,
}

@(private)
string_replacement_new_length :: proc(r: String_Replacement) -> int {return len(r.new_text)}

@(private)
string_replacement_join_touching :: proc(a, b: String_Replacement) -> String_Replacement {
	return {
		offset_range_join_right_touching(a.replace_range, b.replace_range),
		base.text_join([]string16{a.new_text, b.new_text}, "", context.temp_allocator),
	}
}

@(private)
string_replacement_slice :: proc(r: String_Replacement, range, range_in_replacement: Offset_Range) -> String_Replacement {
	return {range, offset_range_substring(range_in_replacement, r.new_text)}
}

// Copies the replacements.
string_edit_create :: proc(replacements: []String_Replacement, allocator := context.allocator) -> String_Edit {
	replacements_check(replacements)
	result := make([]String_Replacement, len(replacements), allocator)
	for r, i in replacements do result[i] = {r.replace_range, base.text_clone(r.new_text, allocator)}
	return {result}
}

string_edit_destroy :: proc(e: String_Edit, allocator := context.allocator) {
	for r in e.replacements do base.text_delete_utf16(r.new_text, allocator)
	delete(e.replacements, allocator)
}

string_edit_replace :: proc(range: Offset_Range, replacement: string16, allocator := context.allocator) -> String_Edit {
	return string_edit_create({{range, replacement}}, allocator)
}

string_edit_insert :: proc(offset: int, replacement: string16, allocator := context.allocator) -> String_Edit {
	return string_edit_create({{offset_range_empty_at(offset), replacement}}, allocator)
}

string_edit_delete :: proc(range: Offset_Range, allocator := context.allocator) -> String_Edit {
	return string_edit_create({{range, ""}}, allocator)
}

string_edit_is_empty :: proc(e: String_Edit) -> bool {return len(e.replacements) == 0}

string_edit_equals :: proc(a, b: String_Edit) -> bool {
	if len(a.replacements) != len(b.replacements) do return false
	for r, i in a.replacements do if r.replace_range != b.replacements[i].replace_range || r.new_text != b.replacements[i].new_text do return false
	return true
}

// Joins touching replacements and drops empty ones.
string_edit_normalize :: proc(e: String_Edit, allocator := context.allocator) -> String_Edit {
	return string_edit_create(replacements_normalize(e.replacements), allocator)
}

// One edit that does `first` and then `second`.
string_edit_compose :: proc(first, second: String_Edit, allocator := context.allocator) -> String_Edit {
	return string_edit_create(replacements_compose(first.replacements, second.replacements), allocator)
}

// Where the new texts are after the edit.
string_edit_get_new_ranges :: proc(e: String_Edit, allocator := context.allocator) -> []Offset_Range {
	return replacements_new_ranges(e.replacements, allocator)
}

string_edit_get_new_data_length :: proc(e: String_Edit, data_length: int) -> int {
	return data_length + replacements_length_delta(e.replacements)
}

// The text after the edit.
string_edit_apply :: proc(e: String_Edit, text: string16, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, 0, max(0, string_edit_get_new_data_length(e, len(text))), allocator)
	pos := 0
	for r in e.replacements {
		if r.replace_range.start > pos do append(&out, ..base.text_units(offset_range_substring({pos, r.replace_range.start}, text)))
		append(&out, ..base.text_units(r.new_text))
		pos = r.replace_range.end_exclusive
	}
	if pos < len(text) do append(&out, ..base.text_units(text[pos:]))
	return string16(out[:])
}

// The edit that undoes this one. `original` is the text before the edit.
string_edit_inverse :: proc(e: String_Edit, original: string16, allocator := context.allocator) -> String_Edit {
	ranges := string_edit_get_new_ranges(e, context.temp_allocator)
	result := make([]String_Replacement, len(e.replacements), allocator)
	for r, i in e.replacements do result[i] = {ranges[i], base.text_clone(offset_range_substring(r.replace_range, original), allocator)}
	return {result}
}

// `getStringEdit` of the position/offset transformer.
position_offset_transformer_get_string_edit :: proc(t: ^Position_Offset_Transformer, edit: Text_Edit, allocator := context.allocator) -> String_Edit {
	result := make([]String_Replacement, len(edit.replacements), context.temp_allocator)
	for r, i in edit.replacements do result[i] = {position_offset_transformer_get_offset_range(t, r.range), r.text}
	return string_edit_create(result, allocator)
}
