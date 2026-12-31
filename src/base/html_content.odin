// Ported from vscode/src/vs/base/common/htmlContent.ts (MIT)
package base

import "base:runtime"
import "core:fmt"
import "core:strings"

Markdown_String_Trusted_Options :: struct {
	enabled_commands: []string,
}

// nil is `undefined`, which means the same as false.
Markdown_Trust :: union {
	bool,
	Markdown_String_Trusted_Options,
}

Markdown_String_Options :: struct {
	is_trusted:           Markdown_Trust,
	support_theme_icons:  bool,
	support_html:         bool,
	support_alert_syntax: bool,
}

Markdown_String_Text_Newline_Style :: enum u8 {
	Paragraph,
	Break,
}

// Both IMarkdownString and MarkdownString. A literal like `Markdown_String{value = "text"}` borrows everything and needs
// no destroy. After markdown_string_init, _clone or the first append, all fields are owned (`allocator` is set) and must
// be freed with markdown_string_destroy.
Markdown_String :: struct {
	value:         string,
	using options: Markdown_String_Options,
	base_uri:      Maybe(Uri),
	uris:          map[string]Uri, // by href
	allocator:     runtime.Allocator,
}

// Copies its arguments.
markdown_string_init :: proc(
	m: ^Markdown_String,
	value := "",
	options := Markdown_String_Options{},
	allocator := context.allocator,
) {
	m^ = markdown_string_clone({value = value, options = options}, allocator)
}

// Upstream name: `MarkdownString.lift`.
markdown_string_clone :: proc(m: Markdown_String, allocator := context.allocator) -> Markdown_String {
	result := m
	result.allocator = allocator
	result.value = strings.clone(m.value, allocator)
	if trust, ok := m.is_trusted.(Markdown_String_Trusted_Options); ok {
		commands := make([]string, len(trust.enabled_commands), allocator)
		for command, i in trust.enabled_commands do commands[i] = strings.clone(command, allocator)
		result.is_trusted = Markdown_String_Trusted_Options{commands}
	}
	if uri, ok := m.base_uri.?; ok do result.base_uri = uri_clone(uri, allocator)
	result.uris = nil
	if len(m.uris) > 0 {
		result.uris = make(map[string]Uri, allocator)
		for href, uri in m.uris do result.uris[strings.clone(href, allocator)] = uri_clone(uri, allocator)
	}
	return result
}

markdown_string_destroy :: proc(m: ^Markdown_String) {
	if m.allocator.procedure != nil {
		delete(m.value, m.allocator)
		if trust, ok := m.is_trusted.(Markdown_String_Trusted_Options); ok {
			for command in trust.enabled_commands do delete(command, m.allocator)
			delete(trust.enabled_commands, m.allocator)
		}
		if uri, ok := m.base_uri.?; ok do uri_destroy(uri, m.allocator)
		for href, uri in m.uris {
			delete(href, m.allocator)
			uri_destroy(uri, m.allocator)
		}
		delete(m.uris)
	}
	m^ = {}
}

@(private = "file")
ensure_owned :: proc(m: ^Markdown_String) {
	if m.allocator.procedure == nil do m^ = markdown_string_clone(m^, context.allocator)
}

@(private = "file")
append_parts :: proc(m: ^Markdown_String, parts: ..string) {
	ensure_owned(m)
	old := m.value
	buf := text_buffer(u8, len(old), m.allocator)
	text_append(&buf, old)
	for part in parts do text_append(&buf, part)
	m.value = text_finish(buf)
	delete(old, m.allocator)
}

// Appends plain text.
markdown_string_append_text :: proc(
	m: ^Markdown_String,
	value: string,
	newline_style := Markdown_String_Text_Newline_Style.Paragraph,
) {
	ensure_owned(m)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = m.allocator == context.temp_allocator)
	temp := context.temp_allocator
	escaped := escape_markdown_syntax_tokens(escape_icons(value, temp) if m.support_theme_icons else value, temp)
	buf := text_buffer(u8, len(escaped) + 16, temp)
	new_line: string = "\\\n" if newline_style == .Break else "\n\n"
	for i in 0 ..< len(escaped) {
		switch escaped[i] {
		case ' ', '\t': text_append(&buf, "&nbsp;")
		case '>': text_append(&buf, "\\>")
		case '\n': text_append(&buf, new_line)
		case: append(&buf, escaped[i])
		}
	}
	append_parts(m, text_finish(buf))
}

markdown_string_append_markdown :: proc(m: ^Markdown_String, value: string) {append_parts(m, value)}

markdown_string_append_codeblock :: proc(m: ^Markdown_String, lang_id, code: string) {
	ensure_owned(m)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = m.allocator == context.temp_allocator)
	append_parts(m, "\n", append_escaped_markdown_code_block_fence(code, lang_id, context.temp_allocator), "\n")
}

markdown_string_append_link_string :: proc(m: ^Markdown_String, target, label: string, title := "") {
	ensure_owned(m)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = m.allocator == context.temp_allocator)
	temp := context.temp_allocator
	append_parts(m, "[", escape_delimiter(label, ']', temp), "](", escape_markdown_link_destination(target, temp))
	if title != "" do append_parts(m, " \"", escape_markdown_link_title(title, temp), "\"")
	append_parts(m, ")")
}
markdown_string_append_link_uri :: proc(m: ^Markdown_String, target: Uri, label: string, title := "") {
	ensure_owned(m)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = m.allocator == context.temp_allocator)
	markdown_string_append_link_string(m, uri_to_string(target, allocator = context.temp_allocator), label, title)
}
// Appends a link.
//
// `target` is used literally: it cannot end the link or add Markdown. It is not validated, so check the scheme of
// untrusted targets before using them in trusted Markdown. `label` is the link text as Markdown. `title` is used
// literally.
markdown_string_append_link :: proc {
	markdown_string_append_link_string,
	markdown_string_append_link_uri,
}

@(private = "file")
escape_delimiter :: proc(value: string, ch: u8, allocator: runtime.Allocator) -> string {
	// A delimiter is already escaped only if it follows an odd number of backslashes:
	// in `\\]` the first backslash escapes the second one, which leaves `]` unescaped.
	// A trailing odd run of backslashes is completed as well, so that it cannot escape
	// the delimiter that is appended after the value.
	buf := text_buffer(u8, len(value) + 1, allocator)
	odd := false
	for i in 0 ..< len(value) {
		c := value[i]
		if c == ch && !odd do append(&buf, '\\')
		odd = c == '\\' && !odd
		append(&buf, c)
	}
	if odd do append(&buf, '\\')
	return text_finish(buf)
}

// `encodeURIComponent` for the bytes of `s`.
@(private = "file")
percent_encode :: proc(buf: ^[dynamic]u8, s: string, keep_unreserved: bool) {
	HEX := "0123456789ABCDEF"
	for i in 0 ..< len(s) {
		c := s[i]
		if keep_unreserved {
			switch c {
			case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', '!', '~', '*', '\'', '(', ')':
				append(buf, c)
				continue
			}
		}
		append(buf, '%', HEX[c >> 4], HEX[c & 15])
	}
}

// Escapes a string for use as a Markdown link destination: whitespace and control characters, which would end the
// destination, are percent-encoded and Markdown syntax is backslash-escaped.
@(private = "file")
escape_markdown_link_destination :: proc(target: string, allocator: runtime.Allocator) -> string {
	buf := text_buffer(u8, len(target), allocator)
	for i := 0; i < len(target); {
		cp, width := text_code_point_at(target, i)
		if cp < 0x20 || cp == 0x7F || text_is_white_space(cp) {
			percent_encode(&buf, target[i:i + width], false)
		} else {
			switch cp {
			case '\\', '(', ')', '<', '>': append(&buf, '\\')
			}
			text_append(&buf, target[i:i + width])
		}
		i += width
	}
	return text_finish(buf)
}

// Escapes a string for use as a double-quoted Markdown link title. Line breaks are replaced, because an empty line would
// end the paragraph and with it the link. Characters that the Markdown parser interprets in titles are written as
// character references, not backslash escapes: marked reads `\\"` as an escaped quote, so a title ending in a backslash
// would otherwise extend into the following text.
@(private = "file")
escape_markdown_link_title :: proc(title: string, allocator: runtime.Allocator) -> string {
	buf := text_buffer(u8, len(title), allocator)
	for i in 0 ..< len(title) {
		c := title[i]
		switch c {
		case '\r', '\n':
			if c == '\r' || i == 0 || title[i - 1] != '\r' do append(&buf, ' ')
		case 0: text_append(&buf, "\uFFFD") // HTML cannot represent NUL
		case '&', '\\', '"', '(', ')', '\t':
			digits: [8]u8
			text_append(&buf, fmt.bprintf(digits[:], "&#%d;", c))
		case: append(&buf, c)
		}
	}
	return text_finish(buf)
}

is_empty_markdown_string_single :: proc(m: Markdown_String) -> bool {return m.value == ""}
is_empty_markdown_string_many :: proc(many: []Markdown_String) -> bool {
	for m in many do if m.value != "" do return false
	return true
}
// Pass an empty slice for upstream's null and undefined, which are empty.
is_empty_markdown_string :: proc {
	is_empty_markdown_string_single,
	is_empty_markdown_string_many,
}

// Upstream compares `isTrusted` objects by identity; here equal command lists are equal.
markdown_string_equal :: proc(a, b: Markdown_String) -> bool {
	if a.value != b.value do return false
	if a.support_theme_icons != b.support_theme_icons do return false
	if a.support_html != b.support_html || a.support_alert_syntax != b.support_alert_syntax do return false

	a_options, a_has_options := a.is_trusted.(Markdown_String_Trusted_Options)
	b_options, b_has_options := b.is_trusted.(Markdown_String_Trusted_Options)
	if a_has_options != b_has_options do return false
	if a_has_options {
		if len(a_options.enabled_commands) != len(b_options.enabled_commands) do return false
		for command, i in a_options.enabled_commands do if command != b_options.enabled_commands[i] do return false
	} else if (a.is_trusted.(bool) or_else false) != (b.is_trusted.(bool) or_else false) {
		return false
	}

	a_uri, a_has_uri := a.base_uri.?
	b_uri, b_has_uri := b.base_uri.?
	return a_has_uri == b_has_uri && (!a_has_uri || resources_is_equal(a_uri, b_uri))
}

// The width of the line terminator (of JS regular expressions) at `i`, or 0.
@(private = "file")
line_terminator_width :: proc(s: string, i: int) -> int {
	if s[i] == '\n' || s[i] == '\r' do return 1
	if s[i] != 0xE2 do return 0
	cp, width := text_code_point_at(s, i)
	return width if cp == 0x2028 || cp == 0x2029 else 0
}

// escape markdown syntax tokens: http://daringfireball.net/projects/markdown/syntax#backslash
escape_markdown_syntax_tokens :: proc(text: string, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(text) + 8, allocator)
	line_start := true // only blanks since the start of the line
	for i := 0; i < len(text); {
		if width := line_terminator_width(text, i); width > 0 {
			text_append(&buf, text[i:i + width])
			i += width
			line_start = true
			continue
		}
		c := text[i]
		switch c {
		case '\\', '`', '*', '_', '{', '}', '[', ']', '(', ')', '#', '+', '!', '~': append(&buf, '\\')
		case '-': if line_start do append(&buf, '\\')
		}
		append(&buf, c)
		if c != ' ' && c != '\t' do line_start = false
		i += 1
	}
	return text_finish(buf)
}

// Escapes plain text for use as the text of a Markdown link, for example the label of markdown_string_append_link, so that
// it renders literally. This also prevents autolinks, emphasis, code spans and character references: every ASCII
// punctuation character is backslash-escaped. Line breaks are replaced with spaces, because an empty line would end the
// paragraph and with it the link.
escape_markdown_link_text :: proc(text: string, allocator := context.allocator) -> string {
	buf := text_buffer(u8, len(text) + 8, allocator)
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '\r', '\n':
			if c == '\r' || i == 0 || text[i - 1] != '\r' do append(&buf, ' ')
			continue
		case '!' ..= '/', ':' ..= '@', '[' ..= '`', '{' ..= '~':
			append(&buf, '\\')
		}
		append(&buf, c)
	}
	return text_finish(buf)
}

// Wraps code in a fenced code block. A line that starts with at least as many backticks as the fence, after up to three
// spaces of indentation, would close it, so the fence is made longer than any such run.
//
// See https://github.com/microsoft/vscode/issues/193746
append_escaped_markdown_code_block_fence :: proc(code, lang_id: string, allocator := context.allocator) -> string {
	longest := 0
	for i := 0; i < len(code); {
		// at the start of a line
		start := i
		for i < len(code) && i - start < 3 && code[i] == ' ' do i += 1
		run := i
		for i < len(code) && code[i] == '`' do i += 1
		longest = max(longest, i - run)
		for i < len(code) {
			if width := line_terminator_width(code, i); width > 0 {
				i += width
				break
			}
			i += 1
		}
	}
	fence := longest + 1 if longest >= 3 else 3

	// the markdown result
	buf := text_buffer(u8, len(code) + len(lang_id) + 2 * fence + 2, allocator)
	for _ in 0 ..< fence do append(&buf, '`')
	text_append(&buf, lang_id)
	append(&buf, '\n')
	text_append(&buf, code)
	append(&buf, '\n')
	for _ in 0 ..< fence do append(&buf, '`')
	return text_finish(buf)
}

// The uri that runs a command when its link is opened. Borrows the arguments; the uri is owned by the caller.
create_command_uri :: proc(command_id: string, command_args: ..Js_Value, allocator := context.allocator) -> Uri {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	temp := context.temp_allocator
	query := ""
	if len(command_args) > 0 {
		array := js_array_create(temp)
		append(&array.items, ..command_args)
		json := js_value_stringify(array, allocator = temp)
		buf := text_buffer(u8, 2 * len(json), temp)
		percent_encode(&buf, json, true)
		query = text_finish(buf)
	}
	uri, _ := uri_from(SCHEMAS_COMMAND, path = command_id, query = query, allocator = allocator)
	return uri
}
