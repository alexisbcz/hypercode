// Ported from vscode/src/vs/base/common/linkedText.ts (MIT)
package base

import "core:strings"

// Plain text if `href` is "".
Linked_Text_Node :: struct {
	label: string,
	href:  string,
	title: string,
}

// The text without the link targets, owned by the caller.
linked_text_to_string :: proc(nodes: []Linked_Text_Node, allocator := context.allocator) -> string {
	out := strings.builder_make(allocator)
	for node in nodes do strings.write_string(&out, node.label)
	return strings.to_string(out)
}

// Splits text with links like [label](https://example.com "title") into nodes. Link targets are http, https, command and
// file. The strings borrow from `text`; the slice is owned by the caller.
parse_linked_text :: proc(text: string, allocator := context.allocator) -> []Linked_Text_Node {
	nodes := make([dynamic]Linked_Text_Node, allocator)
	index := 0
	for i := 0; i < len(text); {
		node, length, ok := match_link(text[i:])
		if !ok {
			i += 1
			continue
		}
		if i > index do append(&nodes, Linked_Text_Node{label = text[index:i]})
		append(&nodes, node)
		i += length
		index = i
	}
	if index < len(text) do append(&nodes, Linked_Text_Node{label = text[index:]})
	return nodes[:]
}

// \[([^\]]+)\]\(((?:https?:\/\/|command:|file:)[^\)\s]+)(?: (["'])(.+?)(\3))?\)   at the start of `s`
@(private = "file")
match_link :: proc(s: string) -> (node: Linked_Text_Node, length: int, ok: bool) {
	if s == "" || s[0] != '[' do return
	close := strings.index_byte(s, ']')
	if close < 2 || !strings.has_prefix(s[close:], "](") do return
	node.label = s[1:close]

	start := close + 2
	scheme_length := 0
	for scheme in ([]string{"https://", "http://", "command:", "file:"}) {
		if starts_with_ignore_case(s[start:], scheme) {
			scheme_length = len(scheme)
			break
		}
	}
	if scheme_length == 0 do return
	i := start + scheme_length
	for i < len(s) {
		cp, width := text_code_point_at(s, i)
		if cp == ')' || text_is_white_space(cp) do break
		i += width
	}
	if i == start + scheme_length || i >= len(s) do return
	node.href = s[start:i]
	if s[i] == ')' do return node, i + 1, true

	if s[i] != ' ' || i + 1 >= len(s) do return
	quote := s[i + 1]
	if quote != '"' && quote != '\'' do return
	title := s[i + 2:]
	for j := 0; j < len(title); {
		cp, width := text_code_point_at(title, j)
		if j > 0 && cp == u32(quote) && strings.has_prefix(title[j + 1:], ")") {
			node.title = title[:j]
			return node, i + 2 + j + 2, true
		}
		switch cp {
		case '\n', '\r', 0x2028, 0x2029: return
		}
		j += width
	}
	return
}
