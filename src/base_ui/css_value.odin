// Ported from vscode/src/vs/base/browser/cssValue.ts (MIT)
// Fragments are plain strings here; `inline` and `Builder` are string concatenation.
package base_ui

import "core:strings"
import "hc:base"

// `value` if it is not nil, with `dflt` as the innermost fallback of its var(). The result uses `allocator` or borrows an argument;
// use the temp allocator.
as_css_value_with_default :: proc(value: Maybe(string), dflt: string, allocator := context.temp_allocator) -> string {
	text, ok := value.?
	if !ok do return dflt
	trimmed := strings.trim_left_space(text)
	if !strings.has_prefix(trimmed, "var(") || !strings.has_suffix(trimmed, ")") || len(trimmed) < 6 do return text
	inner := trimmed[4:len(trimmed) - 1]
	fallback := dflt
	name := inner
	if comma := strings.index_byte(inner, ','); comma >= 0 {
		name = inner[:comma]
		rest := inner[comma + 1:]
		if end := strings.index_byte(rest, ','); end >= 0 do rest = rest[:end] // like split(',', 2)
		fallback = as_css_value_with_default(strings.trim_space(rest), dflt, allocator)
	}
	return strings.concatenate({"var(", name, ", ", fallback, ")"}, allocator)
}

@(private = "file")
keep :: proc(value: string, ok: proc(c: u8) -> bool, allocator := context.allocator) -> string {
	out := make([dynamic]u8, 0, len(value), allocator)
	for i in 0 ..< len(value) do if ok(value[i]) do append(&out, value[i])
	return string(out[:])
}

@(private = "file")
is_word :: proc(c: u8) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_': return true
	}
	return false
}

// These drop the characters that are not safe in such a value.
css_size_value :: proc(value: string, allocator := context.allocator) -> string {
	return keep(value, proc(c: u8) -> bool {return is_word(c) || c == '.' || c == '%' || c == '+' || c == '-'}, allocator)
}

css_hex_color_value :: proc(value: string, allocator := context.allocator) -> string {
	return keep(value, proc(c: u8) -> bool {
		switch c {
		case '0' ..= '9', 'a' ..= 'f', 'A' ..= 'F', '#': return true
		}
		return false
	}, allocator)
}

css_ident_value :: proc(value: string, allocator := context.allocator) -> string {
	return keep(value, proc(c: u8) -> bool {return is_word(c) || c == '-'}, allocator)
}

css_string_value :: proc(value: string, allocator := context.allocator) -> string {
	escaped, _ := strings.replace_all(value, "'", "\\000027", context.temp_allocator)
	return strings.concatenate({"'", escaped, "'"}, allocator)
}

// CSS.escape(value)
css_escape :: proc(value: string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(value) + 8, allocator)

	for r, i in value {
		switch {
		case r == 0:
			strings.write_rune(&b, '\uFFFD')
		case r < 0x20 || r == 0x7f || (r >= '0' && r <= '9' && (i == 0 || (i == 1 && value[0] == '-'))):
			strings.write_byte(&b, '\\')
			strings.write_u64(&b, u64(r), 16)
			strings.write_byte(&b, ' ')
		case r == '-' && len(value) == 1:
			strings.write_string(&b, "\\-")
		case r >= 0x80 || r == '-' || is_word(u8(r)):
			strings.write_rune(&b, r)
		case:
			strings.write_byte(&b, '\\')
			strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}

css_class_name :: proc(value: string, allocator := context.allocator) -> string {return css_escape(value, allocator)}

// url('...')
as_css_url :: proc(uri: Maybe(base.Uri), allocator := context.allocator) -> string {
	u, ok := uri.?
	if !ok do return strings.clone("url('')", allocator)
	text := base.uri_to_string(u, true, context.temp_allocator)
	return strings.concatenate({"url('", css_escape(text, context.temp_allocator), "')"}, allocator)
}
