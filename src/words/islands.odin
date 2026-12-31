// Ported from pierre/packages/words/html/islands.ts (Apache-2.0)
package words

import "core:encoding/json"
import "core:strings"

// Islands are parts of a document that the app draws with a view of its own: a fenced block
// whose language is `island-NAME` and whose body is a JSON object with an `id`, or an inline
// directive `:name[label]{key="value"}`. The tree reports the first as a code block and the
// second as an island node.

ISLAND_PREFIX :: "island-"

// The island name of a code block's language.
island_name :: proc(language: string) -> (name: string, ok: bool) {
	if !strings.has_prefix(language, ISLAND_PREFIX) do return "", false
	return language[len(ISLAND_PREFIX):], true
}

// The payload of a closed island fence: a JSON object with a string `id` that is not blank.
// Destroy it with json.destroy_value.
island_parse_data :: proc(code: string, allocator := context.allocator) -> (data: json.Object, id: string, ok: bool) {
	value, err := json.parse_string(code, .JSON, false, allocator)
	if err != .None {
		json.destroy_value(value, allocator)
		return
	}
	object, is_object := value.(json.Object)
	if is_object {
		name, is_string := object["id"].(json.String)
		if is_string && strings.trim_space(name) != "" do return object, name, true
	}
	json.destroy_value(value, allocator)
	return
}

// Whether `name` can name an inline island: a letter, then up to 254 letters, digits, `_` or `-`.
is_inline_island_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > 255 || !is_alpha(name[0]) do return false
	for ch in transmute([]u8)name do if !is_alnum(ch) && ch != '_' && ch != '-' do return false
	return true
}

// The key that keeps an inline island's view across edits: its `id` attribute, or its content.
// Number identical keys without an `id` in document order. The caller owns the result.
island_key :: proc(node: ^Node, allocator := context.allocator) -> (key: string, explicit: bool) {
	for a in node.attributes do if a.name == "id" do return strings.clone(a.value, allocator), true
	out := strings.builder_make(allocator)
	strings.write_quoted_string(&out, node.name)
	strings.write_byte(&out, ',')
	strings.write_quoted_string(&out, node.text)
	for a in node.attributes {
		strings.write_byte(&out, ',')
		strings.write_quoted_string(&out, a.name)
		strings.write_byte(&out, ':')
		strings.write_quoted_string(&out, a.value)
	}
	return strings.to_string(out), false
}

// Remove the backslashes that escape ASCII punctuation.
@(private)
unescape_punctuation :: proc(text: string, allocator := context.allocator) -> string {
	out := make([dynamic]u8, 0, len(text), allocator)
	for i := 0; i < len(text); i += 1 {
		if text[i] == '\\' && i + 1 < len(text) && is_ascii_punct(text[i + 1]) do i += 1
		append(&out, text[i])
	}
	return string(out[:])
}

// Parse `{key="value" other=word flag}`, or nothing. A repeated key, the key `label`, a blank
// `id` and anything else fail.
@(private)
parse_island_attributes :: proc(source: string, allocator := context.allocator) -> (result: []Attribute, ok: bool) {
	if len(source) < 2 do return nil, true
	attributes := make([dynamic]Attribute, allocator)
	defer if !ok {
		attributes_drop(attributes[:], allocator)
		result = nil
	}
	body := strings.trim_space(source[1:len(source) - 1])
	for at := 0; at < len(body); {
		at = skip_blank(body, at)
		start := at
		if at >= len(body) || !(is_alpha(body[at]) || body[at] == '_') do return
		for at < len(body) && (is_name_byte(body[at]) || body[at] == '-') do at += 1
		name := body[start:at]
		value := ""
		if equals := skip_blank(body, at); equals < len(body) && body[equals] == '=' {
			at = skip_blank(body, equals + 1)
			quote: u8 = at < len(body) && (body[at] == '"' || body[at] == '\'') ? body[at] : 0
			if quote != 0 do at += 1
			start = at
			for at < len(body) {
				ch := body[at]
				if ch == '\\' {
					if at + 1 >= len(body) || body[at + 1] == '\n' do return
					at += 2
					continue
				}
				if quote != 0 {
					if ch == quote do break
				} else if is_white_byte(ch) || strings.index_byte("\"'={}`", ch) >= 0 do break
				at += 1
			}
			value = body[start:at]
			if quote != 0 {
				if at >= len(body) do return
				at += 1
			} else if value == "" do return
		}
		if at < len(body) && body[at] != ' ' && body[at] != '\t' do return
		if name == "label" do return
		for a in attributes do if a.name == name do return
		text := unescape_punctuation(value, context.temp_allocator)
		if name == "id" && strings.trim_space(text) == "" do return
		append(
			&attributes,
			Attribute{strings.clone(name, allocator), text == "" ? "" : strings.clone(text, allocator)},
		)
	}
	return attributes[:], true
}

@(private = "file")
skip_blank :: proc(s: string, start: int) -> int {
	at := start
	for at < len(s) && (s[at] == ' ' || s[at] == '\t') do at += 1
	return at
}
