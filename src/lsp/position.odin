// Ported from monaco-editor/monaco-lsp-client/src/adapters/ITextModelBridge.ts (MIT)
// The interface to the text of the editor, and the conversion between its positions and those of the protocol.
package lsp

import "base:runtime"
import "hc:base"

// 1-based, in UTF-16 code units, like Monaco.
Text_Position :: struct {
	line_number: int,
	column:      int,
}

Text_Range :: struct {
	start_line_number: int,
	start_column:      int,
	end_line_number:   int,
	end_column:        int,
}

Text_Change :: struct {
	range:        Text_Range, // that was replaced, in the text before the event
	range_length: int, // UTF-16 code units
	text:         string16,
}

// Like Monaco's IModelContentChangedEvent: the changes do not overlap and go from the end of the document to its start, so that they
// can be applied one after the other.
Text_Change_Event :: struct {
	changes:    []Text_Change,
	version_id: int, // after the change
}

// A document of the editor. `data` identifies it. The struct is copied, so the events and strings must stay valid until
// on_will_dispose fires.
Text_Source :: struct {
	data:                   rawptr,
	uri:                    base.Uri,
	get_language_id:        proc(data: rawptr) -> string,
	get_version_id:         proc(data: rawptr) -> int, // increases with every change
	get_line_count:         proc(data: rawptr) -> int,
	// Without the line ending. May return borrowed text or allocate from `allocator`, an arena; used at once.
	get_line_content:       proc(data: rawptr, line_number: int, allocator: runtime.Allocator) -> string16,
	// The whole text with line endings, on the same terms.
	get_value:              proc(data: rawptr, allocator: runtime.Allocator) -> string16,
	on_did_change_content:  base.Event(Text_Change_Event), // fires right after the change
	on_did_change_language: base.Event(struct {}),
	on_will_dispose:        base.Event(struct {}),
}

Position_Encoding :: enum u8 {
	Utf16,
	Utf8,
	Utf32,
}

@(private)
position_encoding_kind :: proc(encoding: Position_Encoding) -> Position_Encoding_Kind {
	switch encoding {
	case .Utf8: return POSITION_ENCODING_KIND_UTF8
	case .Utf32: return POSITION_ENCODING_KIND_UTF32
	case .Utf16:
	}
	return POSITION_ENCODING_KIND_UTF16
}

// ok is false for an encoding that this client does not know. A server that names none uses UTF-16.
@(private)
position_encoding_from_kind :: proc(kind: Maybe(Position_Encoding_Kind)) -> (encoding: Position_Encoding, ok: bool) {
	switch kind.? or_else POSITION_ENCODING_KIND_UTF16 {
	case POSITION_ENCODING_KIND_UTF16: return .Utf16, true
	case POSITION_ENCODING_KIND_UTF8: return .Utf8, true
	case POSITION_ENCODING_KIND_UTF32: return .Utf32, true
	}
	return
}

@(private = "file")
encoded_length :: proc(code_point: u32, encoding: Position_Encoding) -> int {
	switch encoding {
	case .Utf16: return 2 if code_point > 0xFFFF else 1
	case .Utf8: return 1 if code_point < 0x80 else 2 if code_point < 0x800 else 3 if code_point < 0x10000 else 4
	case .Utf32:
	}
	return 1
}

// 0-based offset in UTF-16 code units -> 0-based character of the protocol. An offset after the end keeps its distance to it.
utf16_offset_to_character :: proc(line: string16, offset: int, encoding: Position_Encoding) -> int {
	if encoding == .Utf16 do return offset
	character, i := 0, 0
	for i < len(line) && i < offset {
		code_point, width := base.text_code_point_at(line, i)
		if i + width > offset do return character // inside a surrogate pair
		character += encoded_length(code_point, encoding)
		i += width
	}
	return character + max(offset - i, 0)
}

// The other way. A character after the end gives the end of the line, as the protocol demands, except in UTF-16, where the
// caller's text model clamps.
character_to_utf16_offset :: proc(line: string16, character: int, encoding: Position_Encoding) -> int {
	if encoding == .Utf16 do return character
	at, i := 0, 0
	for i < len(line) {
		code_point, width := base.text_code_point_at(line, i)
		at += encoded_length(code_point, encoding)
		if at > character do break
		i += width
	}
	return i
}

// Reads a line for the conversion; empty when it does not exist.
@(private)
source_line :: proc(source: Text_Source, line_number: int, allocator: runtime.Allocator) -> string16 {
	if line_number < 1 || line_number > source.get_line_count(source.data) do return ""
	return source.get_line_content(source.data, line_number, allocator)
}

text_position_to_lsp :: proc(source: Text_Source, position: Text_Position, encoding: Position_Encoding) -> Position {
	if encoding == .Utf16 do return {position.line_number - 1, position.column - 1}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	line := source_line(source, position.line_number, context.temp_allocator)
	return {position.line_number - 1, utf16_offset_to_character(line, position.column - 1, encoding)}
}

text_range_to_lsp :: proc(source: Text_Source, range: Text_Range, encoding: Position_Encoding) -> Range {
	return {
		text_position_to_lsp(source, {range.start_line_number, range.start_column}, encoding),
		text_position_to_lsp(source, {range.end_line_number, range.end_column}, encoding),
	}
}

text_position_from_lsp :: proc(source: Text_Source, position: Position, encoding: Position_Encoding) -> Text_Position {
	if encoding == .Utf16 do return {position.line + 1, position.character + 1}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	line := source_line(source, position.line + 1, context.temp_allocator)
	return {position.line + 1, character_to_utf16_offset(line, position.character, encoding) + 1}
}

text_range_from_lsp :: proc(source: Text_Source, range: Range, encoding: Position_Encoding) -> Text_Range {
	start := text_position_from_lsp(source, range.start, encoding)
	end := text_position_from_lsp(source, range.end, encoding)
	return {start.line_number, start.column, end.line_number, end.column}
}
