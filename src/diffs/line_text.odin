// Ported from pierre/packages/diffs/src/utils/{cleanLastNewline,splitWithNewlines,splitFileContents,lineEndings,getLineEndingType,composeCacheKey,endsWithNewline}.ts (Apache-2.0)
// Small helpers for line text.
package diffs

import "core:strings"
import "hc:base"

// Without its last "\n" or "\r\n".
clean_last_newline :: proc(contents: string16) -> string16 #no_bounds_check {
	end := len(contents)
	if end > 0 && contents[end - 1] == '\n' {
		end -= 1
		if end > 0 && contents[end - 1] == '\r' do end -= 1
	}
	return contents[:end]
}

// Splits after each "\n"; every line keeps its line break. Empty contents have no lines. The lines point into `contents`.
split_file_contents :: proc(contents: string16, allocator := context.allocator) -> []string16 {
	units := base.text_units(contents)
	count := 0
	for unit in units do if unit == '\n' do count += 1
	if len(units) > 0 && units[len(units) - 1] != '\n' do count += 1
	lines := make([]string16, count, allocator)
	start, n := 0, 0
	for unit, i in units {
		if unit != '\n' do continue
		lines[n] = contents[start:i + 1]
		n += 1
		start = i + 1
	}
	if start < len(units) do lines[n] = contents[start:]
	return lines
}

Line_Ending :: enum u8 {
	Lf,
	Crlf,
	Cr,
}

LINE_ENDING_TEXT := [Line_Ending]string16 {
	.Lf   = "\n",
	.Crlf = "\r\n",
	.Cr   = "\r",
}

// The line ending a file uses, read from its first line break.
line_ending_of :: proc(text: string16) -> Line_Ending {
	for unit, i in base.text_units(text) {
		switch unit {
		case '\n': return .Lf
		case '\r': return .Crlf if i + 1 < len(text) && text[i + 1] == '\n' else .Cr
		}
	}
	return .Lf
}

// `text` with every line break rewritten to "\n". Always a copy.
normalize_line_breaks :: proc(text: string16, allocator := context.allocator) -> string16 {
	return rewrite_line_breaks(text, "\n", allocator)
}

// `text` with every line break rewritten to the one its first line uses. Always a copy.
uniform_line_endings :: proc(text: string16, allocator := context.allocator) -> string16 {
	return rewrite_line_breaks(text, LINE_ENDING_TEXT[line_ending_of(text)], allocator)
}

@(private = "file")
rewrite_line_breaks :: proc(text, eol: string16, allocator := context.allocator) -> string16 {
	units := base.text_units(text)
	out := make([dynamic]u16, 0, len(units), allocator)
	for i := 0; i < len(units); i += 1 {
		if units[i] != '\n' && units[i] != '\r' {
			append(&out, units[i])
			continue
		}
		if units[i] == '\r' && i + 1 < len(units) && units[i + 1] == '\n' do i += 1
		append(&out, ..base.text_units(eol))
	}
	return string16(out[:])
}

Line_Ending_Type :: enum u8 {
	None,
	Crlf,
	Cr,
	Lf,
}

get_line_ending_type :: proc(content: string16) -> Line_Ending_Type {
	if base.text_includes(content, string16("\r\n")) do return .Crlf
	if base.text_includes(content, string16("\r")) do return .Cr
	if base.text_includes(content, string16("\n")) do return .Lf
	return .None
}

// Whether one side's last line ends with a newline, so an empty line follows it. A partial diff only knows that from the
// "\ No newline at end of file" marker of its last hunk.
ends_with_newline :: proc(diff: ^File_Diff_Metadata, side: Selection_Side) -> bool {
	lines := diff.addition_lines if side == .Additions else diff.deletion_lines
	if len(lines) == 0 do return false
	if diff.is_partial {
		if len(diff.hunks) == 0 do return false
		last := &diff.hunks[len(diff.hunks) - 1]
		return !(last.no_eof_cr_additions if side == .Additions else last.no_eof_cr_deletions)
	}
	last := lines[len(lines) - 1]
	return len(last) > 0 && last[len(last) - 1] == '\n'
}

// Joins caller-controlled segments without delimiter ambiguity: `ck1:["scope","segment",...]`.
compose_cache_key :: proc(scope: string, segments: ..string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "ck1:[")
	write_json_string(&b, scope)
	for segment in segments {
		strings.write_byte(&b, ',')
		write_json_string(&b, segment)
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

@(private = "file")
write_json_string :: proc(b: ^strings.Builder, s: string) {
	HEX := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case c < 0x20:
			strings.write_string(b, "\\u00")
			strings.write_byte(b, HEX[c >> 4])
			strings.write_byte(b, HEX[c & 15])
		case: strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}
