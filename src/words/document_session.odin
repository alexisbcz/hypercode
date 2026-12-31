// Ported from pierre/packages/words/{lib/core.ts,html/dom.ts,html/islands.ts} (Apache-2.0)
package words

import "core:strings"
import "hc:base"

// Keeps the tree of a growing input. Each update parses only the end that can still change,
// patches the tree, and reports the edits, so a UI can keep its views, selections and scroll
// position.

Document_Update :: struct {
	tree:     ^Tree,
	// What changed since the last update, in order. Borrowed until the next update.
	edits:    []Tree_Edit,
	// The first top-level block that can still change, 0 for none.
	pending:  Node_Id,
	// Everything was parsed again. The edits are still complete.
	reset:    bool,
	revision: u64, // grows only when something was parsed
}

Document_Session :: struct {
	tree:     Tree, // read only; valid until the next update
	stream:   Stream,
	scratch:  Tree,
	edits:    [dynamic]Tree_Edit,
	pending:  Node_Id,
	revision: u64,
	meta:     [dynamic]u8,
	has_meta: bool,
}

document_session_init :: proc(s: ^Document_Session, allocator := context.allocator) {
	s^ = {}
	tree_init(&s.tree, allocator)
	tree_init(&s.scratch, allocator)
	stream_init(&s.stream, allocator)
	s.edits.allocator = allocator
	s.meta.allocator = allocator
}

document_session_destroy :: proc(s: ^Document_Session) {
	tree_destroy(&s.tree)
	tree_destroy(&s.scratch)
	stream_destroy(&s.stream)
	delete(s.edits)
	delete(s.meta)
	s^ = {}
}

// Update the tree to the whole input so far. An input that does not extend the last one, or
// other options, parse everything again and still keep the nodes that match. A new hook
// function or `uris` map only applies to later blocks; see document_session_invalidate.
//
// `c` only does the work, so sessions of one thread can share it. After an error the session
// keeps its state.
document_session_update :: proc(
	s: ^Document_Session,
	c: ^Context,
	input: string,
	options: ^Tree_Options,
) -> (
	update: Document_Update,
	err: Error,
) {
	config := tree_config(options) or_return
	config.boundary = true
	mode := make([dynamic]u8, context.temp_allocator)
	append_tree_mode(&mode, options)
	reset, unchanged := stream_parse(&s.stream, c, input, config, string(mode[:])) or_return
	if unchanged do return {tree = &s.tree, pending = s.pending, revision = s.revision}, .None
	if s.stream.offset == 0 {
		json, has_meta := frontmatter_json(c)
		clear(&s.meta)
		append(&s.meta, json)
		s.has_meta = has_meta
	}
	tree_clear(&s.scratch)
	completed, boundary := tree_build(c, &s.scratch, options, s.stream.offset)
	if !stream_finish(&s.stream, c, boundary ? c.boundary_in : 0) do completed = 0
	clear(&s.edits)
	first := reset ? s.tree.nodes[s.tree.root].first : s.pending
	s.pending = tree_patch(&s.tree, first, &s.scratch, completed, reset && s.revision != 0, &s.edits)
	s.revision += 1
	return {&s.tree, s.edits[:], s.pending, reset, s.revision}, .None
}

// Make the next update parse everything again.
document_session_invalidate :: proc(s: ^Document_Session) {
	s.stream.started = false
}

// The frontmatter as JSON, with the `frontmatter` option. Borrowed until the next update.
document_session_frontmatter :: proc(s: ^Document_Session) -> (json: string, ok: bool) {
	return string(s.meta[:]), s.has_meta
}

// Write the tree options that are not in the parser's Config. Hooks count by presence only.
@(private = "file")
append_tree_mode :: proc(dst: ^[dynamic]u8, o: ^Tree_Options) {
	append(
		dst,
		u8(o.breaks),
		u8(o.icons),
		u8(o.alerts),
		u8(o.image_sizes),
		u8(o.editor_rules),
		u8(o.tags_as_text),
		u8(o.url_hook.transform != nil),
		u8(o.image_filter.allowed != nil),
	)
	switch trust in o.trust {
	case bool:
		append(dst, u8(trust))
	case base.Markdown_String_Trusted_Options:
		append(dst, 2)
		append_names(dst, trust.enabled_commands)
	case:
		append(dst, 0)
	}
	append_names(dst, o.link_schemes)
	append_names(dst, o.image_schemes)
	append_names(dst, o.image_filter.schemes)
	if uri, ok := o.base_uri.?; ok {
		append(dst, 1)
		append_mode_string(dst, base.uri_to_string(uri, allocator = context.temp_allocator))
	}

	append_names :: proc(dst: ^[dynamic]u8, names: []string) {
		for name in names do append_mode_string(dst, name)
		append_mode_string(dst, "")
	}
}

// Where a streaming caret goes: in `parent`, after the child `after`, 0 for the start. In a
// code block, `parent` is the block, and `offset` the place in its text: before the final LF.
Caret_Place :: struct {
	parent, after: Node_Id,
	offset:        int,
}

// The place after the last text of the document, inside its deepest last block. Footnotes do
// not count.
tree_caret_place :: proc(t: ^Tree) -> (place: Caret_Place) {
	place.parent = t.root
	for at := t.nodes[t.root].last; at != 0; {
		n := &t.nodes[at]
		blank := n.kind == .Text && strings.trim_space(n.text) == ""
		if blank || n.kind == .Footnotes || n.kind == .Soft_Break {
			at = n.prev
			continue
		}
		if n.kind == .Code_Block {
			return {parent = at, offset = len(strings.trim_suffix(n.text, "\n"))}
		}
		if !holds_caret(n) {
			place.after = at
			return
		}
		place = {
			parent = at,
		}
		at = n.last
	}
	return
}

@(private = "file")
holds_caret :: proc(n: ^Node) -> bool {
	#partial switch n.kind {
	case .Paragraph, .Heading, .Quote, .Ordered_List, .Bullet_List, .List_Item, .Table, .Table_Row, .Table_Cell:
		return true
	case .Element:
		switch n.name {
		case "blockquote", "div", "h1", "h2", "h3", "h4", "h5", "h6", "li", "ol", "p", "pre", "section", "table",
		     "tbody", "td", "th", "thead", "tr", "ul":
			return true
		}
	}
	return false
}

// An island of a document, for views that the app keeps by key.
Island_Ref :: struct {
	node: Node_Id,
	key:  string,
	name: string, // borrowed from the tree
}

// The complete islands in document order: inline ones, and closed code blocks whose data has an
// id. When two have the same id, only the first counts. Two equal inline islands without an
// id are separate. `keys` of the result and the slice belong to the caller.
tree_islands :: proc(t: ^Tree, allocator := context.allocator) -> []Island_Ref {
	islands := make([dynamic]Island_Ref, allocator)
	seen := make(map[string]int, context.temp_allocator)
	for at := t.root; at != 0; at = tree_next(t, at, t.root) {
		n := &t.nodes[at]
		if .Incomplete in n.flags do continue
		name, key: string
		explicit := true
		#partial switch n.kind {
		case .Island:
			name = n.name
			key, explicit = island_key(n, context.temp_allocator)
		case .Code_Block:
			name = island_name(n.language) or_continue
			ok: bool
			_, key, ok = island_parse_data(n.text, context.temp_allocator)
			if !ok do continue
		case:
			continue
		}
		// An id and generated content never make the same key.
		key = strings.concatenate({explicit ? "#" : "", key}, context.temp_allocator)
		count := seen[key]
		seen[key] = count + 1
		if explicit {
			if count != 0 do continue
			key = strings.clone(key, allocator)
		} else {
			digits := make([dynamic]u8, context.temp_allocator)
			append_number(&digits, u32(count))
			key = strings.concatenate({key, ":", string(digits[:])}, allocator)
		}
		append(&islands, Island_Ref{at, key, name})
	}
	return islands[:]
}
