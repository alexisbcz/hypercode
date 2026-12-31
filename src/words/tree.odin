// Ported from pierre/packages/words/{src/render.wat,html/dom.ts} (Apache-2.0)
package words

import "base:runtime"

// The parsed document as a tree that a native UI walks, without HTML. Nodes live in one pool
// and refer to each other by id. An id stays valid until its node is removed, also when a
// stream updates the document (see document_session.odin), so a UI can key its views by it.

Node_Id :: distinct u32 // 0 is no node

Node_Kind :: enum u8 {
	None, // a free slot
	Document,
	// Blocks. A paragraph, heading or table cell holds inlines, the others hold blocks.
	Paragraph,
	Heading, // `number` is the level
	Quote, // `alert` for GitHub's `[!NOTE]` syntax
	Ordered_List, // `number` is the first number
	Bullet_List,
	List_Item,
	Rule,
	Code_Block, // `text`, of `count` lines that each end with LF; `language`, `meta`
	Math_Block, // `text` is TeX; see math_layout. Show the text as code when that fails.
	Table, // `count` columns; its rows follow, the header first
	Table_Row,
	Table_Cell, // `align`
	Footnotes, // the last child of the document, when a footnote is used
	Footnote, // `number`, and `count` references
	// Inlines.
	Text,
	Soft_Break, // a line feed of the source: a space, or a new line with the `breaks` option
	Hard_Break,
	Emphasis,
	Strong,
	Strikethrough,
	Code_Span, // `text`
	Math, // `text` is TeX
	Link, // `url`, `destination`, `title`; holds inlines
	Image, // `url`, `destination`, `title`; `text` is the alternative text
	Footnote_Ref, // `number`, and `count` when it is a later reference to the same footnote
	Icon, // `$(name~modifier)`: `name`, and the modifier in `meta`
	Island, // `:name[label]{key="value"}`: `name`, `text`, `attributes`
	// A raw HTML element that the allowed list keeps, among blocks or inlines: `name`,
	// `attributes`.
	Element,
}

Node_Flag :: enum u8 {
	Tight, // a list without blank lines between its items, or a paragraph in one
	Task, // a list item that starts with a task marker
	Task_Done,
	Header, // a table row or cell of the header
	Display, // math of its own line
	Incomplete, // a code block, math block or island that the input has not closed yet
	Pending, // a link or image whose destination has not arrived
	Autolink, // the text of the link is its URL
	Blocked, // the URL of a link or image failed the rules, so `url` is empty
	Command, // a `command:` link
	Trusted, // a command link that the options trust
	Void, // an element that cannot have children, such as `br`
}

Node_Flags :: bit_set[Node_Flag;u16]

Alert :: enum u8 {
	None,
	Note,
	Tip,
	Important,
	Warning,
	Caution,
}

Attribute :: struct {
	name, value: string,
}

// The strings are UTF-8 with entities and escapes decoded, never HTML, and belong to the tree.
Node :: struct {
	kind:                            Node_Kind,
	align:                           Alignment,
	alert:                           Alert,
	flags:                           Node_Flags,
	number, count:                   u32,
	width, height:                   u32, // the size hint of an image, 0 for none
	parent, first, last, prev, next: Node_Id,
	text:                            string,
	url:                             string, // percent-encoded and checked
	destination:                     string, // as written
	title:                           string,
	language, meta:                  string,
	name:                            string,
	attributes:                      []Attribute,
	// The byte range of a block in the input, without the last line break. In an input that
	// completion repaired, the end of the last block is not exact. {0, 0} for inlines.
	source:                          [2]int,
}

Tree :: struct {
	allocator: runtime.Allocator,
	nodes:     [dynamic]Node, // index with Node_Id; slot 0 is not used
	free:      Node_Id, // the first free slot, linked by `next`
	root:      Node_Id,
}

tree_init :: proc(t: ^Tree, allocator := context.allocator) {
	t^ = {
		allocator = allocator,
	}
	t.nodes.allocator = allocator
	append(&t.nodes, Node{})
	t.root = tree_new(t, {kind = .Document})
}

tree_destroy :: proc(t: ^Tree) {
	for &n in t.nodes do node_delete_strings(&n, t.allocator)
	delete(t.nodes)
	t^ = {}
}

// Remove every node but the root.
tree_clear :: proc(t: ^Tree) {
	for &n in t.nodes do node_delete_strings(&n, t.allocator)
	clear(&t.nodes)
	append(&t.nodes, Node{})
	t.free = 0
	t.root = tree_new(t, {kind = .Document})
}

// Borrowed until the tree changes.
tree_node :: #force_inline proc(t: ^Tree, id: Node_Id) -> ^Node {
	return &t.nodes[id]
}

// The node after `id` in document order inside the subtree of `within`, 0 at the end.
tree_next :: proc(t: ^Tree, id, within: Node_Id) -> Node_Id {
	if t.nodes[id].first != 0 do return t.nodes[id].first
	return tree_skip(t, id, within)
}

// The same, but past the children of `id`.
tree_skip :: proc(t: ^Tree, id, within: Node_Id) -> Node_Id {
	for at := id; at != within && at != 0; at = t.nodes[at].parent {
		if t.nodes[at].next != 0 do return t.nodes[at].next
	}
	return 0
}

// The text a reader sees in the subtree of `id`, with a space for each break. The caller owns
// the result.
tree_inline_text :: proc(t: ^Tree, id: Node_Id, allocator := context.allocator) -> string {
	out := make([dynamic]u8, allocator)
	for at := id; at != 0; at = tree_next(t, at, id) {
		n := &t.nodes[at]
		#partial switch n.kind {
		case .Text, .Code_Span, .Math, .Island:
			append(&out, n.text)
		case .Soft_Break, .Hard_Break:
			append(&out, ' ')
		}
	}
	return string(out[:])
}

// An empty string never owns memory, so literals of no length are safe in a node.
@(private)
string_drop :: proc(s: string, allocator: runtime.Allocator) {
	if len(s) != 0 do delete(s, allocator)
}

@(private)
attributes_drop :: proc(attributes: []Attribute, allocator: runtime.Allocator) {
	for a in attributes {
		string_drop(a.name, allocator)
		string_drop(a.value, allocator)
	}
	delete(attributes, allocator)
}

@(private)
node_delete_strings :: proc(n: ^Node, allocator: runtime.Allocator) {
	string_drop(n.text, allocator)
	string_drop(n.url, allocator)
	string_drop(n.destination, allocator)
	string_drop(n.title, allocator)
	string_drop(n.language, allocator)
	string_drop(n.meta, allocator)
	string_drop(n.name, allocator)
	attributes_drop(n.attributes, allocator)
}

// Add an unlinked node. The tree takes over its strings.
@(private)
tree_new :: proc(t: ^Tree, node: Node) -> Node_Id {
	if t.free != 0 {
		id := t.free
		t.free = t.nodes[id].next
		t.nodes[id] = node
		return id
	}
	append(&t.nodes, node)
	return Node_Id(len(t.nodes) - 1)
}

// Link `id` into `parent` before `before`, or at the end for 0.
@(private)
tree_link :: proc(t: ^Tree, id, parent, before: Node_Id) {
	n := &t.nodes[id]
	p := &t.nodes[parent]
	n.parent = parent
	n.next = before
	n.prev = before != 0 ? t.nodes[before].prev : p.last
	if n.prev != 0 {
		t.nodes[n.prev].next = id
	} else {
		p.first = id
	}
	if before != 0 {
		t.nodes[before].prev = id
	} else {
		p.last = id
	}
}

@(private)
tree_add :: proc(t: ^Tree, parent: Node_Id, node: Node) -> Node_Id {
	id := tree_new(t, node)
	tree_link(t, id, parent, 0)
	return id
}

// Remove the subtree of `id` and free its slots.
@(private)
tree_remove :: proc(t: ^Tree, id: Node_Id) {
	n := t.nodes[id]
	if n.prev != 0 {
		t.nodes[n.prev].next = n.next
	} else if n.parent != 0 {
		t.nodes[n.parent].first = n.next
	}
	if n.next != 0 {
		t.nodes[n.next].prev = n.prev
	} else if n.parent != 0 {
		t.nodes[n.parent].last = n.prev
	}
	t.nodes[id].parent = 0
	t.nodes[id].next = 0
	// Free in post order; each freed node goes to the front of the free list.
	for at := id; at != 0; {
		if child := t.nodes[at].first; child != 0 {
			t.nodes[at].first = t.nodes[child].next
			at = child
			continue
		}
		parent := at == id ? 0 : t.nodes[at].parent
		node_delete_strings(&t.nodes[at], t.allocator)
		t.nodes[at] = {
			next = t.free,
		}
		t.free = at
		at = parent
	}
}
