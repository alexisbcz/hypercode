// Ported from vscode/src/vs/editor/common/services/textModelSync/{textModelSync.impl,textModelSync.protocol}.ts (MIT)
//
// Upstream keeps a mirror of every model in the web worker, updated by messages. Threads share memory, so a job gets a copy of
// the text instead, taken when it starts: one allocation, no protocol, no mirrors to keep up to date.
package editor_common

import "base:runtime"
import "core:slice"

import "hc:base"
import "hc:regex"

// `ICommonModel`: the text of a model at one version. Immutable, any thread may read it.
Worker_Text_Model :: struct {
	text:        string16, // owned, with the line endings of the document
	eol:         string16, // static
	version_id:  int,
	line_starts: []int, // owned; the offset of each line
	allocator:   runtime.Allocator,
}

// Copies the text.
worker_text_model_create :: proc(text, eol: string16, version_id: int, allocator := context.allocator) -> ^Worker_Text_Model {
	return worker_text_model_create_owned(base.text_clone(text, allocator), eol, version_id, allocator)
}

// Takes over `text`, which must come from `allocator`.
worker_text_model_create_owned :: proc(text, eol: string16, version_id: int, allocator := context.allocator) -> ^Worker_Text_Model {
	units := base.text_units(text)
	count := 1
	for i := 0; i < len(units); i += 1 {
		if units[i] == '\n' || (units[i] == '\r' && (i + 1 == len(units) || units[i + 1] != '\n')) do count += 1
	}
	starts := make([]int, count, allocator)
	line := 1
	for i := 0; i < len(units); i += 1 {
		if units[i] == '\n' || (units[i] == '\r' && (i + 1 == len(units) || units[i + 1] != '\n')) {
			starts[line] = i + 1
			line += 1
		}
	}
	m := new(Worker_Text_Model, allocator)
	m^ = {
		text        = text,
		eol         = "\r\n" if len(eol) == 2 else "\n",
		version_id  = version_id,
		line_starts = starts,
		allocator   = allocator,
	}
	return m
}

worker_text_model_destroy :: proc(m: ^Worker_Text_Model) {
	if m == nil do return
	base.text_delete_utf16(m.text, m.allocator)
	delete(m.line_starts, m.allocator)
	free(m, m.allocator)
}

worker_text_model_get_line_count :: proc(m: ^Worker_Text_Model) -> int {return len(m.line_starts)}

// Without its line ending. Borrowed. "" for a line that does not exist.
worker_text_model_get_line_content :: proc(m: ^Worker_Text_Model, line_number: int) -> string16 {
	if line_number < 1 || line_number > len(m.line_starts) do return ""
	start := m.line_starts[line_number - 1]
	end := m.line_starts[line_number] if line_number < len(m.line_starts) else len(m.text)
	if line_number < len(m.line_starts) {
		if end > start && m.text[end - 1] == '\n' do end -= 1
		if end > start && m.text[end - 1] == '\r' do end -= 1
	}
	return m.text[start:end]
}

// Clamps to the document.
worker_text_model_validate_position :: proc(m: ^Worker_Text_Model, position: Position) -> Position {
	if position.line_number < 1 do return {1, 1}
	if position.line_number > len(m.line_starts) {
		last := len(m.line_starts)
		return {last, len(worker_text_model_get_line_content(m, last)) + 1}
	}
	max_column := len(worker_text_model_get_line_content(m, position.line_number)) + 1
	return {position.line_number, clamp(position.column, 1, max_column)}
}

worker_text_model_validate_range :: proc(m: ^Worker_Text_Model, range: Range) -> Range {
	start := worker_text_model_validate_position(m, {range.start_line_number, range.start_column})
	end := worker_text_model_validate_position(m, {range.end_line_number, range.end_column})
	return {start.line_number, start.column, end.line_number, end.column}
}

worker_text_model_offset_at :: proc(m: ^Worker_Text_Model, position: Position) -> int {
	p := worker_text_model_validate_position(m, position)
	return m.line_starts[p.line_number - 1] + p.column - 1
}

// An offset inside a CRLF gives the end of the line.
worker_text_model_position_at :: proc(m: ^Worker_Text_Model, offset: int) -> Position {
	o := clamp(offset, 0, len(m.text))
	line, exact := slice.binary_search(m.line_starts, o)
	if !exact do line -= 1
	column := o - m.line_starts[line] + 1
	return {line + 1, min(column, len(worker_text_model_get_line_content(m, line + 1)) + 1)}
}

// Borrowed: a part of the text.
worker_text_model_get_value_in_range :: proc(m: ^Worker_Text_Model, range: Range) -> string16 {
	r := worker_text_model_validate_range(m, range)
	start := m.line_starts[r.start_line_number - 1] + r.start_column - 1
	end := m.line_starts[r.end_line_number - 1] + r.end_column - 1
	return m.text[start:max(start, end)]
}

// Calls `visit` for each word of the line, `start` and `end` are offsets in the line. Stops when `visit` returns false.
worker_text_model_visit_words :: proc(
	m: ^Worker_Text_Model,
	line_number: int,
	word_definition: ^regex.Program,
	matcher: ^regex.Matcher,
	data: rawptr,
	visit: proc(data: rawptr, word: string16, start, end: int) -> bool,
) -> bool {
	content := worker_text_model_get_line_content(m, line_number)
	last_index := 0
	for {
		match, status := regex.exec(matcher, word_definition, regex.input(content), last_index, false)
		if status != .Match do return true
		c := match.captures[0]
		if c.start == c.end do return true // it did match an empty text
		if !visit(data, content[c.start:c.end], c.start, c.end) do return false
		last_index = c.end
	}
}
