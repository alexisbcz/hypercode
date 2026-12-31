// Ported from vscode/src/vs/base/common/jsonFormatter.ts (MIT)
package base

import "base:runtime"
import "core:strings"

Json_Formatting_Options :: struct {
	tab_size:      int, // number of spaces that make an indent if insert_spaces is set; 0 means 4
	insert_spaces: bool,
	eol:           string16, // used if the document has no line break; "" means '\n'
}

// Represents a text modification. An empty length is an insert, an empty content a remove.
Json_Edit :: struct {
	offset, length: int,
	content:        string16, // owned by the owner of the edit
}

Json_Range :: struct {
	offset, length: int,
}

json_edits_destroy :: proc(edits: []Json_Edit, allocator := context.allocator) {
	for e in edits do text_delete_utf16(e.content, allocator)
	delete(edits, allocator)
}

@(private = "file")
Formatter :: struct {
	scanner:              Json_Scanner,
	document:             string16,
	eol:                  string16,
	indent_value:         string16,
	initial_indent_level: int,
	indent_level:         int,
	line_break:           bool,
	has_error:            bool,
	range_start:          int,
	range_end:            int,
	edits:                [dynamic]Json_Edit,
	allocator:            runtime.Allocator,
}

@(private = "file")
append_repeated :: proc(buf: ^[dynamic]u16, s: string16, count: int) {for _ in 0 ..< count do text_append(buf, s)}

// Temporary memory.
@(private = "file")
new_line_and_indent :: proc(f: ^Formatter) -> string16 {
	buf := text_buffer(u16, 16, context.temp_allocator)
	text_append(&buf, f.eol)
	append_repeated(&buf, f.indent_value, f.initial_indent_level + f.indent_level)
	return text_finish(buf)
}

@(private = "file")
next_token :: proc(f: ^Formatter) -> Json_Syntax_Kind {
	token := json_scanner_scan(&f.scanner)
	f.line_break = false
	for token == .Trivia || token == .Line_Break_Trivia {
		f.line_break ||= token == .Line_Break_Trivia
		token = json_scanner_scan(&f.scanner)
	}
	f.has_error = token == .Unknown || f.scanner.token_error != .None
	return token
}

@(private = "file")
add_edit :: proc(f: ^Formatter, text: string16, start_offset, end_offset: int) {
	if f.has_error || start_offset >= f.range_end || end_offset <= f.range_start || start_offset > end_offset do return
	if f.document[start_offset:min(end_offset, len(f.document))] == text do return
	append(&f.edits, Json_Edit{start_offset, end_offset - start_offset, text_clone_utf16(text, f.allocator)})
}

// The edits that format `range` (default: everything). Free with json_edits_destroy.
json_format :: proc(
	document_text: string16,
	range: Maybe(Json_Range),
	options: Json_Formatting_Options,
	allocator := context.allocator,
) -> []Json_Edit {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	f := Formatter{document = document_text, range_end = len(document_text), allocator = allocator}
	f.edits.allocator = allocator
	format_text := document_text
	format_text_start := 0
	if r, ok := range.?; ok {
		f.range_start = r.offset
		f.range_end = r.offset + r.length
		format_text_start = f.range_start
		for format_text_start > 0 && !json_is_eol(document_text, format_text_start - 1) do format_text_start -= 1
		end_offset := f.range_end
		for end_offset < len(document_text) && !json_is_eol(document_text, end_offset) do end_offset += 1
		format_text = document_text[format_text_start:min(end_offset, len(document_text))]
		f.initial_indent_level = compute_indent_level(format_text, options)
	}
	f.eol = json_get_eol(options, document_text)
	f.indent_value = "\t"
	if options.insert_spaces {
		spaces := text_buffer(u16, 8, context.temp_allocator)
		append_repeated(&spaces, " ", options.tab_size if options.tab_size != 0 else 4)
		f.indent_value = text_finish(spaces)
	}
	f.scanner = json_scanner_create(format_text)
	defer json_scanner_destroy(&f.scanner)

	first_token := next_token(&f)
	if first_token != .EOF {
		initial_indent := text_buffer(u16, 16, context.temp_allocator)
		append_repeated(&initial_indent, f.indent_value, f.initial_indent_level)
		add_edit(&f, text_finish(initial_indent), format_text_start, f.scanner.token_offset + format_text_start)
	}

	for first_token != .EOF {
		first_token_end := f.scanner.pos + format_text_start
		second_token := next_token(&f)
		replace_content: string16 = ""
		for !f.line_break && (second_token == .Line_Comment_Trivia || second_token == .Block_Comment_Trivia) {
			// comments on the same line: keep them on the same line, but ignore them otherwise
			add_edit(&f, " ", first_token_end, f.scanner.token_offset + format_text_start)
			first_token_end = f.scanner.pos + format_text_start
			replace_content = new_line_and_indent(&f) if second_token == .Line_Comment_Trivia else ""
			second_token = next_token(&f)
		}

		is_comment := second_token == .Line_Comment_Trivia || second_token == .Block_Comment_Trivia
		if second_token == .Close_Brace_Token {
			if first_token != .Open_Brace_Token {
				f.indent_level -= 1
				replace_content = new_line_and_indent(&f)
			}
		} else if second_token == .Close_Bracket_Token {
			if first_token != .Open_Bracket_Token {
				f.indent_level -= 1
				replace_content = new_line_and_indent(&f)
			}
		} else {
			#partial switch first_token {
			case .Open_Bracket_Token, .Open_Brace_Token:
				f.indent_level += 1
				replace_content = new_line_and_indent(&f)
			case .Comma_Token, .Line_Comment_Trivia:
				replace_content = new_line_and_indent(&f)
			case .Block_Comment_Trivia:
				// symbol following comment on the same line: keep on same line, separate with ' '
				replace_content = new_line_and_indent(&f) if f.line_break else " "
			case .Colon_Token:
				replace_content = " "
			case .String_Literal,
			     .Null_Keyword,
			     .True_Keyword,
			     .False_Keyword,
			     .Numeric_Literal,
			     .Close_Brace_Token,
			     .Close_Bracket_Token:
				if first_token == .String_Literal && second_token == .Colon_Token do replace_content = ""
				else if is_comment do replace_content = " "
				else if second_token != .Comma_Token && second_token != .EOF do f.has_error = true
			case .Unknown:
				f.has_error = true
			}
			if f.line_break && is_comment do replace_content = new_line_and_indent(&f)
		}
		add_edit(&f, replace_content, first_token_end, f.scanner.token_offset + format_text_start)
		first_token = second_token
	}
	return f.edits[:]
}

// Creates a formatted string out of the value passed as argument, using the given formatting options. Owned by the caller.
json_to_formatted_string :: proc(
	obj: Js_Value,
	options: Json_Formatting_Options,
	allocator := context.allocator,
) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	indent := "\t"
	// JSON.stringify uses at most 10 spaces
	if options.insert_spaces do indent = strings.repeat(" ", clamp(options.tab_size if options.tab_size != 0 else 4, 0, 10), context.temp_allocator)
	eol := "\n"
	if options.eol != "" do eol = utf16_to_string(options.eol, context.temp_allocator)

	new_line :: proc(out: ^strings.Builder, eol, indent: string, level: int) {
		if indent == "" do return // JSON.stringify without a gap is compact
		strings.write_string(out, eol)
		for _ in 0 ..< level do strings.write_string(out, indent)
	}
	write :: proc(out: ^strings.Builder, value: Js_Value, eol, indent: string, level: int) {
		#partial switch x in value {
		case ^Js_Array:
			strings.write_byte(out, '[')
			for item, i in x.items {
				if i > 0 do strings.write_byte(out, ',')
				new_line(out, eol, indent, level + 1)
				if item == nil do strings.write_string(out, "null")
				else do write(out, item, eol, indent, level + 1)
			}
			if len(x.items) > 0 do new_line(out, eol, indent, level)
			strings.write_byte(out, ']')
		case ^Js_Object:
			strings.write_byte(out, '{')
			first := true
			cursor: Js_Map_Cursor
			for key, item in js_map_next(&x.props, &cursor) {
				if item == nil do continue
				if !first do strings.write_byte(out, ',')
				first = false
				new_line(out, eol, indent, level + 1)
				strings.write_string(out, js_value_stringify(key, allocator = context.temp_allocator))
				strings.write_string(out, ":" if indent == "" else ": ")
				write(out, item, eol, indent, level + 1)
			}
			if !first do new_line(out, eol, indent, level)
			strings.write_byte(out, '}')
		case:
			strings.write_string(out, js_value_stringify(value, allocator = context.temp_allocator))
		}
	}
	out := strings.builder_make(allocator)
	write(&out, obj, eol, indent, 0)
	return strings.to_string(out)
}

@(private = "file")
compute_indent_level :: proc(content: string16, options: Json_Formatting_Options) -> int {
	n_chars := 0
	tab_size := options.tab_size if options.tab_size != 0 else 4
	loop: for i in 0 ..< len(content) {
		switch content[i] {
		case ' ': n_chars += 1
		case '\t': n_chars += tab_size
		case: break loop
		}
	}
	return n_chars / tab_size
}

// The first line break of the text, else the one of the options, else '\n'. Static or borrowed from `options`.
json_get_eol :: proc(options: Json_Formatting_Options, text: string16) -> string16 {
	for i in 0 ..< len(text) {
		if text[i] == '\r' do return "\r\n" if i + 1 < len(text) && text[i + 1] == '\n' else "\r"
		if text[i] == '\n' do return "\n"
	}
	return options.eol if options.eol != "" else "\n"
}

// Like upstream, an offset outside of the text counts as a line break.
json_is_eol :: proc(text: string16, offset: int) -> bool {
	if offset < 0 || offset >= len(text) do return true
	return text[offset] == '\r' || text[offset] == '\n'
}
