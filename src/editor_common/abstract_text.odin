// Ported from vscode/src/vs/editor/common/core/text/abstractText.ts (MIT)
package editor_common

import "hc:base"

// A read-only text: a string or a model.
Abstract_Text :: struct {
	data:               rawptr,
	get_value_of_range: proc(data: rawptr, range: Range, allocator := context.allocator) -> string16, // always owned by the caller
	get_length:         proc(data: rawptr) -> Text_Length,
}

abstract_text_get_value_of_range :: proc(t: Abstract_Text, range: Range, allocator := context.allocator) -> string16 {
	return t.get_value_of_range(t.data, range, allocator)
}

abstract_text_end_position_exclusive :: proc(t: Abstract_Text) -> Position {
	return text_length_add_to_position(t.get_length(t.data), {1, 1})
}

abstract_text_line_range :: proc(t: Abstract_Text) -> Line_Range {
	return text_length_to_line_range(t.get_length(t.data))
}

abstract_text_get_value :: proc(t: Abstract_Text, allocator := context.allocator) -> string16 {
	return t.get_value_of_range(t.data, text_length_to_range(t.get_length(t.data)), allocator)
}

abstract_text_get_line_at :: proc(t: Abstract_Text, line_number: int, allocator := context.allocator) -> string16 {
	return t.get_value_of_range(t.data, {line_number, 1, line_number, 1 << 53 - 1}, allocator)
}

// `StringText`. The value is borrowed.
String_Text :: struct {
	value:       string16,
	transformer: Position_Offset_Transformer,
}

string_text_init :: proc(t: ^String_Text, value: string16, allocator := context.allocator) {
	t.value = value
	position_offset_transformer_init(&t.transformer, value, allocator)
}

string_text_destroy :: proc(t: ^String_Text) {
	position_offset_transformer_destroy(&t.transformer)
	t^ = {}
}

// The lines borrow from the value; free the slice.
string_text_get_lines :: proc(t: ^String_Text, allocator := context.allocator) -> []string16 {
	return base.split_lines(t.value, allocator)
}

// Valid while `t` stays in place.
string_text_as_abstract_text :: proc(t: ^String_Text) -> Abstract_Text {
	return {
		data = t,
		get_value_of_range = proc(data: rawptr, range: Range, allocator := context.allocator) -> string16 {
			text := cast(^String_Text)data
			offsets := position_offset_transformer_get_offset_range(&text.transformer, range)
			return base.text_clone(offset_range_substring(offsets, text.value), allocator)
		},
		get_length = proc(data: rawptr) -> Text_Length {
			return position_offset_transformer_text_length(&(cast(^String_Text)data).transformer)
		},
	}
}

