// Ported from pierre/packages/words/html/dom.ts (Apache-2.0)
package words

import "core:strings"

// Updates a tree to match a newer parse of the same document, keeps the nodes that stay, and
// lists what changed. A UI that shows the tree applies the list to its views in order.

// How new text can appear. New text is the text of Text, Code_Span and Code_Block nodes, but
// not of the header of a code block; math, icons and islands show at once.
Fade :: enum u8 {
	None, // the text was there before, or replaces other text
	Text, // each run of text fades in
	Blocks, // completed blocks: each paragraph, heading and code block fades in as a whole
}

// How long upstream fades text in.
FADE_MILLISECONDS :: 180

// A subtree is new. It stands before `before`, or last for 0.
Node_Inserted :: struct {
	node, parent, before: Node_Id,
	fade:                 Fade,
}

// A subtree is gone. A later edit of the same list can use its ids again.
Node_Removed :: struct {
	node, parent: Node_Id,
}

// The bytes [at, at+removed) of `text` became [at, at+inserted). A growing text or code block
// has no removed bytes, and a code block grows before its last LF.
Text_Changed :: struct {
	node:                  Node_Id,
	at, removed, inserted: int,
	line:                  int, // of a code block: the first line that changed, from 0
	fade:                  Fade,
}

Node_Field :: enum u8 {
	Flags,
	Align,
	Alert,
	Number,
	Count, // not of code blocks, whose text change tells
	Size,
	Url, // `url` or `destination`
	Title,
	Language, // `language` or `meta`
	Name,
	Attributes,
}

Node_Fields :: bit_set[Node_Field;u16]

// Fields other than `text` changed. `source` ranges change without an edit.
Node_Changed :: struct {
	node:   Node_Id,
	fields: Node_Fields,
}

Tree_Edit :: union {
	Node_Inserted,
	Node_Removed,
	Text_Changed,
	Node_Changed,
}

@(private = "file")
Frame :: struct {
	parent:  Node_Id,
	current: Node_Id, // the next old child
	target:  Node_Id, // the next new child, in the other tree
}

// Make the children of the root of `t` from `first` on equal the children of the root of `s`,
// and append the edits. `first` 0 adds after the last child. Both trees must use the same
// allocator, because nodes move out of `s`, which is only good for tree_clear afterwards.
//
// Blocks of `s` up to `completed`, 0 for none, cannot change any more. Returns the first block
// after it in `t`, 0 for none. With `revising` the whole document was parsed again, so text
// that was visible before does not fade in again.
tree_patch :: proc(
	t: ^Tree,
	first: Node_Id,
	s: ^Tree,
	completed: Node_Id,
	revising: bool,
	edits: ^[dynamic]Tree_Edit,
) -> (
	first_pending: Node_Id,
) {
	assert(t.allocator == s.allocator)
	root_text, block_text: string
	if revising do root_text = tree_text_content(t, t.root, context.temp_allocator)
	pending := completed == 0
	stack := make([dynamic]Frame, context.temp_allocator)
	append(&stack, Frame{t.root, first, s.nodes[s.root].first})
	for len(stack) > 0 {
		depth := len(stack)
		f := &stack[depth - 1]
		if f.target == 0 {
			for f.current != 0 {
				next := t.nodes[f.current].next
				remove_node(t, f.current, edits)
				f.current = next
			}
			pop(&stack)
			continue
		}
		target := f.target
		current := f.current
		f.target = s.nodes[target].next
		is_text := s.nodes[target].kind == .Text
		old_text := revising ? (depth == 1 ? root_text : block_text) : ""
		id := current
		if current != 0 && same_node(&t.nodes[current], &s.nodes[target]) {
			f.current = t.nodes[current].next
			if revising && depth == 1 do block_text = tree_text_content(t, current, context.temp_allocator)
			update_node(t, current, s, target, edits)
			append(&stack, Frame{current, t.nodes[current].first, s.nodes[target].first})
		} else {
			parent := f.parent
			id = move_subtree(t, s, target, parent, current)
			// New text before an element is an addition. Anything else replaces the old node.
			if current != 0 && !is_text {
				f.current = t.nodes[current].next
				remove_node(t, current, edits)
			}
			fade := depth == 1 && !pending ? Fade.Blocks : Fade.Text
			if revising {
				text := tree_text_content(t, id, context.temp_allocator)
				if strings.contains(old_text, text) do fade = .None
			}
			append(edits, Node_Inserted{id, parent, f.current, fade})
		}
		if depth == 1 {
			if pending && first_pending == 0 do first_pending = id
			if target == completed do pending = true
		}
	}
	return
}

// Whether an old node can become the new one, as an element with the same tag can.
@(private = "file")
same_node :: proc(a, b: ^Node) -> bool {
	if a.kind != b.kind do return false
	#partial switch a.kind {
	case .Heading:
		return a.number == b.number
	case .Element:
		return a.name == b.name
	case .Island:
		if a.name != b.name || (.Incomplete in a.flags) != (.Incomplete in b.flags) do return false
		key_a, _ := island_key(a, context.temp_allocator)
		key_b, _ := island_key(b, context.temp_allocator)
		return key_a == key_b
	case .Code_Block:
		// An island fence keeps its view while its name and id stay.
		_, island_a := island_name(a.language)
		_, island_b := island_name(b.language)
		if !island_a && !island_b do return true
		if a.language != b.language || (.Incomplete in a.flags) != (.Incomplete in b.flags) do return false
		if a.text == b.text || .Incomplete in a.flags do return true
		_, id_a, ok_a := island_parse_data(a.text, context.temp_allocator)
		_, id_b, ok_b := island_parse_data(b.text, context.temp_allocator)
		return ok_a == ok_b && id_a == id_b
	}
	return true
}

@(private = "file")
remove_node :: proc(t: ^Tree, id: Node_Id, edits: ^[dynamic]Tree_Edit) {
	append(edits, Node_Removed{id, t.nodes[id].parent})
	tree_remove(t, id)
}

// Move the content of a subtree of `s` to new nodes of `t`.
@(private = "file")
move_subtree :: proc(t, s: ^Tree, from, parent, before: Node_Id) -> (result: Node_Id) {
	move :: proc(t, s: ^Tree, from, parent, before: Node_Id) -> Node_Id {
		n := &s.nodes[from]
		node := n^
		node.parent, node.first, node.last, node.prev, node.next = 0, 0, 0, 0, 0
		// The strings belong to `t` now.
		n.text, n.url, n.destination, n.title, n.language, n.meta, n.name = "", "", "", "", "", "", ""
		n.attributes = nil
		id := tree_new(t, node)
		tree_link(t, id, parent, before)
		return id
	}
	result = move(t, s, from, parent, before)
	at := from
	id := result
	for {
		if child := s.nodes[at].first; child != 0 {
			at = child
			id = move(t, s, at, id, 0)
			continue
		}
		for at != from && s.nodes[at].next == 0 {
			at = s.nodes[at].parent
			id = t.nodes[id].parent
		}
		if at == from do return
		at = s.nodes[at].next
		id = move(t, s, at, t.nodes[id].parent, 0)
	}
}

// Give an old node the fields of the new one.
@(private = "file")
update_node :: proc(t: ^Tree, id: Node_Id, s: ^Tree, from: Node_Id, edits: ^[dynamic]Tree_Edit) {
	a := &t.nodes[id]
	b := &s.nodes[from]
	fields: Node_Fields
	take :: proc(a, b: ^string) -> bool {
		if a^ == b^ do return false
		// The old string goes away with the other tree.
		a^, b^ = b^, a^
		return true
	}
	if a.flags != b.flags do fields += {.Flags}
	if a.align != b.align do fields += {.Align}
	if a.alert != b.alert do fields += {.Alert}
	if a.number != b.number do fields += {.Number}
	if a.count != b.count && a.kind != .Code_Block do fields += {.Count}
	if a.width != b.width || a.height != b.height do fields += {.Size}
	a.flags, a.align, a.alert, a.number, a.count = b.flags, b.align, b.alert, b.number, b.count
	a.width, a.height, a.source = b.width, b.height, b.source
	if take(&a.url, &b.url) do fields += {.Url}
	if take(&a.destination, &b.destination) do fields += {.Url}
	if take(&a.title, &b.title) do fields += {.Title}
	if take(&a.language, &b.language) do fields += {.Language}
	if take(&a.meta, &b.meta) do fields += {.Language}
	if take(&a.name, &b.name) do fields += {.Name}
	same := len(a.attributes) == len(b.attributes)
	if same do for attribute, i in a.attributes do same &= attribute == b.attributes[i]
	if !same {
		a.attributes, b.attributes = b.attributes, a.attributes
		fields += {.Attributes}
	}
	if fields != {} do append(edits, Node_Changed{id, fields})
	if a.text == b.text do return
	edit := text_change(a.text, b.text)
	edit.node = id
	#partial switch a.kind {
	case .Text, .Code_Span:
	case .Code_Block:
		edit.line = strings.count(a.text[:edit.at], "\n")
	case:
		edit.fade = .None
	}
	take(&a.text, &b.text)
	append(edits, edit)
}

// The change from one text to another. Only text that grows at its end, or before its final
// LF, fades in.
@(private = "file")
text_change :: proc(old, new: string) -> (edit: Text_Changed) {
	if strings.has_prefix(new, old) {
		return {at = len(old), inserted = len(new) - len(old), fade = .Text}
	}
	if strings.has_suffix(old, "\n") && strings.has_suffix(new, "\n") {
		if strings.has_prefix(new[:len(new) - 1], old[:len(old) - 1]) {
			return {at = len(old) - 1, inserted = len(new) - len(old), fade = .Text}
		}
	}
	at := 0
	for at < len(old) && at < len(new) && old[at] == new[at] do at += 1
	// Start at a whole character.
	for at > 0 && ((at < len(old) && old[at] & 0xc0 == 0x80) || (at < len(new) && new[at] & 0xc0 == 0x80)) do at -= 1
	return {at = at, removed = len(old) - at, inserted = len(new) - at}
}

// All text in the subtree of `id`, with LF for each break. The caller owns the result.
@(private)
tree_text_content :: proc(t: ^Tree, id: Node_Id, allocator := context.allocator) -> string {
	out := make([dynamic]u8, allocator)
	for at := id; at != 0; at = tree_next(t, at, id) {
		n := &t.nodes[at]
		#partial switch n.kind {
		case .Text, .Code_Span, .Code_Block:
			append(&out, n.text)
		case .Soft_Break, .Hard_Break:
			append(&out, '\n')
		}
	}
	return string(out[:])
}
