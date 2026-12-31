// Fast construction of subtrees: the replacement for rows that upstream builds as HTML strings. Nodes are linked while they are
// detached, so nothing is invalidated until the finished rows enter the document in one step.
package dom

import "core:strings"

Builder :: struct {
	doc:  ^Document,
	root: ^Node, // fragment that collects the top-level nodes
	at:   ^Node, // open element
}

build_begin :: proc(d: ^Document) -> Builder {
	f := create_fragment(d)
	return {d, f, f}
}

// Opens an element. Keep atoms in hot loops: build_open_atom(&b, div, "view-line").
build_open :: proc(b: ^Builder, tag: string, class := "") -> ^Element {return build_open_atom(b, atom(tag), class)}

build_open_atom :: proc(b: ^Builder, tag: Atom, class := "") -> ^Element {
	n := create_element_atom(b.doc, tag)
	n.class = class_set(class)
	link_before(b.at, n, nil)
	b.at = n
	return n
}

build_close :: proc(b: ^Builder) {
	assert(b.at != b.root)
	b.at = b.at.parent
}

build_id :: proc(b: ^Builder, id: string) {
	a := id_atom(id)
	id_atom_release(b.at.id)
	b.at.id = a
}

build_attr :: proc(b: ^Builder, name, value: string) {
	n := b.at
	plain := strings.has_prefix(name, "data-") || strings.has_prefix(name, "aria-") || name == "role" || name == "title" || name == "tabindex" || name == "draggable"
	if !plain {
		set_attribute(n, name, value)
		return
	}
	a := atom(name)
	for &x in n.attrs do if x.name == a {
		attr_store(b.doc, &x, value)
		x.hash = hash_string(value)
		return
	}
	added := Attr{name = a, hash = hash_string(value)}
	attr_store(b.doc, &added, value)
	append(&n.attrs, added)
}

@(private = "file")
build_decl :: proc(b: ^Builder, d: Decl) {
	n := b.at
	for &x in n.inline do if x.prop == d.prop && x.custom == d.custom {
		buffer_set(b.doc, &x.tokens, &x.capacity, d.tokens)
		x.important, x.var = d.important, d.var
		return
	}
	inline_append(n, d)
}

// style="top:12px"
build_style_px :: proc(b: ^Builder, prop: Prop, value: f64) {
	t := [1]Token{px_token(value)}
	build_decl(b, Decl{prop = prop, tokens = t[:]})
}

// One property; `value` is CSS text.
build_style :: proc(b: ^Builder, prop: Prop, value: string) {
	t := css_tokenize(value)
	if len(t) == 0 do return
	t[0].ws = false
	build_decl(b, Decl{prop = prop, tokens = t, var = has_var(t)})
}

// A custom property: build_var(&b, "--indent", "3")
build_var :: proc(b: ^Builder, name, value: string) {
	t := css_tokenize(value)
	if len(t) > 0 do t[0].ws = false
	build_decl(b, Decl{prop = .Custom, custom = atom(name), tokens = t, var = has_var(t)})
}

build_text :: proc(b: ^Builder, text: string16) -> ^Node {
	t := create_text(b.doc, text)
	link_before(b.at, t, nil)
	return t
}
build_text_utf8 :: proc(b: ^Builder, text: string) -> ^Node {
	t := create_text_utf8(b.doc, text)
	link_before(b.at, t, nil)
	return t
}

// <span class="...">text</span>
build_span :: proc(b: ^Builder, class: string, text: string16) -> ^Element {
	@(static) span: Atom
	if span == 0 do span = atom("span")
	n := build_open_atom(b, span, class)
	if len(text) > 0 do build_text(b, text)
	b.at = n.parent
	return n
}

// An existing detached node becomes a child of the open element.
build_node :: proc(b: ^Builder, n: ^Node) {
	assert(n.parent == nil)
	link_before(b.at, n, nil)
}

// Parses trusted HTML into the open element.
build_html :: proc(b: ^Builder, html: string) {
	f := parse_html(b.doc, html)
	for f.first != nil {
		c := f.first
		unlink(c)
		link_before(b.at, c, nil)
	}
	destroy(f)
}

@(private = "file")
take :: proc(b: ^Builder) -> []^Node {
	assert(b.at == b.root, "unclosed element")
	list := make([]^Node, b.root.child_count, context.temp_allocator)
	for i := 0; b.root.first != nil; i += 1 {
		list[i] = b.root.first
		unlink(b.root.first)
	}
	destroy(b.root)
	b^ = {doc = b.doc}
	return list
}

// Inserts everything before `ref`, nil = at the end. Returns the inserted nodes, in the temp allocator. Ends the builder.
build_insert_before :: proc(b: ^Builder, parent, ref: ^Node) -> []^Node {
	list := take(b)
	for n in list do link_before(parent, n, ref)
	if len(list) > 0 do children_changed(parent, list, nil)
	return list
}

build_append_to :: proc(b: ^Builder, parent: ^Node) -> []^Node {return build_insert_before(b, parent, nil)}

// parent.innerHTML = rows
build_replace_children :: proc(b: ^Builder, parent: ^Node) -> []^Node {
	clear_children(parent)
	return build_insert_before(b, parent, nil)
}

// Replaces one row by the built nodes and destroys it.
build_replace_node :: proc(b: ^Builder, old: ^Node) -> []^Node {
	parent, ref := old.parent, old.next
	destroy(old)
	return build_insert_before(b, parent, ref)
}

// The nodes in a detached fragment that belongs to the caller.
build_finish :: proc(b: ^Builder) -> ^Node {
	assert(b.at == b.root, "unclosed element")
	f := b.root
	b^ = {doc = b.doc}
	return f
}

// Drops everything that was built.
build_abort :: proc(b: ^Builder) {
	destroy(b.root)
	b^ = {doc = b.doc}
}

// Removes and destroys the children `first` ..= `last` in one step.
remove_range :: proc(first, last: ^Node) {
	p := first.parent
	assert(p != nil && last.parent == p)
	prev, next := first.prev, last.next
	list := make([dynamic]^Node, 0, 32, context.temp_allocator)
	for c := first; c != next; c = c.next {
		child_removing(p, c)
		append(&list, c)
	}
	for c in list do unlink(c)
	children_removed(p, list[:], prev, next)
	for c in list do if c.refs <= 0 do destroy_detached(c)
}
