// Nodes and tree mutation: the Node, Element, Text, DocumentFragment and ShadowRoot interfaces.
package dom

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:gfx"

Node_Kind :: enum u8 { Element, Text, Comment, Document, Window, Fragment, Shadow_Root }

Node_Flag :: enum u8 {
	Generated, // ::before, ::after and the inner parts of text controls: not in the DOM tree
	Destroyed,
	Svg,
	// style
	Style_Self, Style_Subtree, Style_Inherit, Style_Child, Has_Check,
	Entered, // placed into the tree since the last restyle: no transitions
	// how the children were matched, set on the parent
	Dep_First, Dep_Last, Dep_Nth, Dep_Empty, Dep_Adjacent, Dep_General, Dep_Deep, Dep_Has,
	// layout
	Layout_Dirty, Intrinsic_Valid, Laid_Out, Segs_Valid,
	// geometry and paint
	Overflow_Valid, Bounds_Valid, Simple_Known, Simple, Layers_Valid, Chunk_Valid,
}
Node_Flags :: bit_set[Node_Flag; u64]

Attr :: struct {
	name:  Atom,
	hash:  u64,
	value: string, // owned
	capacity: int, // see buffer.odin
}

// Interned class attribute; `atoms` is a set in source order.
Class_Set :: struct { text: string, atoms: []Atom }

// A DOM node. Fields are read-only for users except `user_data`; mutate through the procedures of this package.
Node :: struct {
	doc:            ^Document,
	parent:         ^Node,
	first, last:    ^Node,
	next, prev:     ^Node,
	flags:          Node_Flags,
	kind:           Node_Kind,
	state:          State,
	tag:            Atom,
	refs:           i32, // see node_retain
	child_count:    i32,
	text:           []u16, // Text and Comment, owned
	text_capacity:  int,
	id:             Atom,
	class:          ^Class_Set,
	attrs:          [dynamic]Attr, // without class, id and style
	inline:         [dynamic]Decl, // element.style
	rare:           ^Rare,
	user_data:      rawptr, // for the application; never touched
	accessible_id:  gfx.Accessible_Id, // 0 until a client of the accessibility tree learns of the node
	// computed style
	style:          ^Style,
	before, after:  ^Node,
	style_owned:    bool, // styled by its owner, not by the style pass
	has_known:      u64, // memoized :has() results
	has_bits:       u64,
	using box:      Box_Data,
}
// Elements and other nodes share one type, so ported code needs no casts.
Element :: Node

// Fields few nodes need.
@(private)
Rare :: struct {
	shadow:       ^Node, // of a host
	host:         ^Node, // of a shadow root
	slot:         ^Node, // slot this light child is assigned to
	assigned:     [dynamic]^Node, // of a <slot>
	sheets:       [dynamic]^Sheet, // of a document or shadow root
	rules:        ^Rule_Set,
	listeners:    [dynamic]Listener_Entry,
	data:         map[Atom]rawptr,
	control:      ^Text_Control,
	canvas:       ^Canvas,
	owner_sheet:  ^Sheet, // of <style>
	pseudo:       [Pseudo]^Style, // styles of pseudo elements that generate no box
	highlights:   [dynamic]Highlight_Style,
	animations:   [dynamic]^Animation,
	base_style:   ^Style, // without animations
	svg:          ^Svg_Cache,
	container_w, container_h: f64, // size used by container queries
	sub_rows, sub_cols: []f64, // tracks taken over from the parent grid
	sub_row_gap, sub_col_gap: f64,
	image:        ^Image_Resource,
	image_url:    Atom,
}
@(private)
Highlight_Style :: struct { name: Atom, style: ^Style }

@(private)
rare_get :: proc(n: ^Node) -> ^Rare {
	if n.rare == nil {
		n.rare = new(Rare, n.doc.allocator)
		n.rare.container_w = -1
		n.rare.assigned.allocator = n.doc.allocator
		n.rare.sheets.allocator = n.doc.allocator
		n.rare.listeners.allocator = n.doc.allocator
		n.rare.highlights.allocator = n.doc.allocator
		n.rare.animations.allocator = n.doc.allocator
		n.rare.data.allocator = n.doc.allocator
	}
	return n.rare
}

@(private)
node_new :: proc(doc: ^Document, kind: Node_Kind) -> ^Node {
	n := doc.free_nodes
	if n != nil {
		doc.free_nodes = n.next
		n^ = {}
	} else {
		n = new(Node, doc.allocator)
	}
	n.doc = doc
	n.kind = kind
	n.attrs.allocator = doc.allocator
	n.inline.allocator = doc.allocator
	box_init(n)
	return n
}

// Creates a detached element. It belongs to the caller until it is inserted; then to its parent.
create_element :: proc(doc: ^Document, tag: string) -> ^Element {
	return create_element_atom(doc, atom(tag))
}

@(private)
is_svg_tag :: proc(tag: Atom) -> bool {
	switch atom_string(tag) {
	case "svg", "path", "g", "rect", "circle", "ellipse", "line", "polyline", "polygon", "use", "symbol", "defs", "clipPath", "mask", "title",
	     "linearGradient", "stop":
		return true
	}
	return false
}

@(private)
create_element_atom :: proc(doc: ^Document, tag: Atom) -> ^Element {
	n := node_new(doc, .Element)
	n.tag = tag
	switch atom_string(tag) {
	case "input", "textarea": control_attach(n)
	case "canvas": canvas_attach(n)
	case "slot": doc.has_slots = true
	case "span", "div":
	case: if is_svg_tag(tag) do n.flags += {.Svg}
	}
	return n
}

// Same as create_element: SVG elements are recognized by their tag.
create_svg_element :: proc(doc: ^Document, tag: string) -> ^Element {
	n := create_element(doc, tag)
	n.flags += {.Svg}
	return n
}

create_text :: proc(doc: ^Document, text: string16) -> ^Node {
	n := node_new(doc, .Text)
	buffer_set(doc, &n.text, &n.text_capacity, base.text_units(text))
	return n
}

create_text_utf8 :: proc(doc: ^Document, text: string) -> ^Node {
	n := node_new(doc, .Text)
	buffer_set(doc, &n.text, &n.text_capacity, base.text_units(base.string_to_utf16(text, context.temp_allocator)))
	return n
}

create_comment :: proc(doc: ^Document, text: string16) -> ^Node {
	n := node_new(doc, .Comment)
	buffer_set(doc, &n.text, &n.text_capacity, base.text_units(text))
	return n
}

create_fragment :: proc(doc: ^Document) -> ^Node {return node_new(doc, .Fragment)}

// Keeps `n` alive when an ancestor is destroyed or cleared: it is then detached instead of freed.
node_retain :: proc(n: ^Node) -> ^Node {
	n.refs += 1
	return n
}

// Drops a reference; destroys the node when it was the last one and the node is detached.
node_release :: proc(n: ^Node) {
	n.refs -= 1
	if n.refs <= 0 && n.parent == nil do destroy(n)
}

// Removes `n` from its parent and frees it with its subtree, listeners and animations.
// Safe during event dispatch: memory is released after the outermost dispatch.
destroy :: proc(n: ^Node) {
	if n == nil || .Destroyed in n.flags do return
	if n.parent != nil do remove(n)
	destroy_detached(n)
}

@(private)
destroy_detached :: proc(n: ^Node) {
	if .Destroyed in n.flags do return
	n.flags += {.Destroyed}
	doc := n.doc
	for n.first != nil {
		c := n.first
		unlink(c)
		if c.refs <= 0 do destroy_detached(c)
	}
	if n.before != nil do destroy_detached(n.before)
	if n.after != nil do destroy_detached(n.after)
	n.before, n.after = nil, nil
	if n.rare != nil && n.rare.control != nil do control_drop_parts(n)
	forget_node(doc, n)
	if r := n.rare; r != nil {
		if r.shadow != nil do destroy_detached(r.shadow)
		r.shadow = nil
	}
	if doc.busy > 0 {
		append(&doc.graveyard, n)
	} else {
		node_free(n)
	}
}

@(private)
node_free :: proc(n: ^Node) {
	doc := n.doc
	buffer_drop(doc, &n.text, &n.text_capacity)
	for &a in n.attrs do attr_drop(doc, &a)
	id_atom_release(n.id)
	delete(n.attrs)
	inline_clear(n)
	delete(n.inline)
	style_release(doc, n.style)
	box_free(n)
	if r := n.rare; r != nil {
		if r.control != nil do control_free(n)
		if r.canvas != nil do canvas_free(n)
		if r.svg != nil do svg_free(r.svg)
		if r.owner_sheet != nil do sheet_destroy(r.owner_sheet)
		if r.rules != nil do rule_set_release(doc, r.rules)
		for s in r.sheets do sheet_unuse(doc, s)
		for s in r.pseudo do style_release(doc, s)
		for h in r.highlights do style_release(doc, h.style)
		style_release(doc, r.base_style)
		delete(r.sub_rows, doc.allocator)
		delete(r.sub_cols, doc.allocator)
		delete(r.assigned)
		delete(r.sheets)
		delete(r.listeners)
		delete(r.data)
		delete(r.highlights)
		delete(r.animations)
		free(r, doc.allocator)
	}
	n^ = {}
	n.flags = {.Destroyed}
	n.next = doc.free_nodes
	doc.free_nodes = n
}

// Runs the deferred frees when no callback is active.
@(private)
graveyard_sweep :: proc(doc: ^Document) {
	if doc.busy > 0 do return
	for n in doc.graveyard do node_free(n)
	clear(&doc.graveyard)
}

// ---- links ----

@(private)
unlink :: proc(c: ^Node) {
	p := c.parent
	if p == nil do return
	if c.prev != nil do c.prev.next = c.next
	else do p.first = c.next
	if c.next != nil do c.next.prev = c.prev
	else do p.last = c.prev
	p.child_count -= 1
	c.parent, c.prev, c.next = nil, nil, nil
}

@(private)
link_before :: proc(p, c, ref: ^Node) {
	c.parent = p
	c.next = ref
	c.prev = ref != nil ? ref.prev : p.last
	if c.prev != nil do c.prev.next = c
	else do p.first = c
	if ref != nil do ref.prev = c
	else do p.last = c
	p.child_count += 1
}

// Inserts `child` (or the children of a fragment) before `ref`; nil appends. The child leaves its old parent.
insert_before :: proc(parent, child, ref: ^Node) -> ^Node {
	assert(parent != child)
	if child.kind == .Fragment {
		for child.first != nil do insert_before(parent, child.first, ref)
		return child
	}
	r := ref
	if r == child do r = child.next
	if child.parent == parent && child.next == r && (r != nil || parent.last == child) do return child
	if child.parent != nil do remove(child)
	link_before(parent, child, r)
	child_inserted(parent, child)
	return child
}

append_child :: proc(parent, child: ^Node) -> ^Node {return insert_before(parent, child, nil)}

// append(...nodes)
append_children :: proc(parent: ^Node, children: ..^Node) {for c in children do insert_before(parent, c, nil)}

prepend_child :: proc(parent, child: ^Node) -> ^Node {return insert_before(parent, child, parent.first)}

insert_after :: proc(ref, child: ^Node) -> ^Node {return insert_before(ref.parent, child, ref.next)}

append_text :: proc(parent: ^Node, text: string16) -> ^Node {return append_child(parent, create_text(parent.doc, text))}

// Detaches `n`; the caller owns it afterwards.
remove :: proc(n: ^Node) -> ^Node {
	p := n.parent
	if p == nil do return n
	child_removing(p, n)
	next, prev := n.next, n.prev
	unlink(n)
	child_removed(p, n, prev, next)
	return n
}

remove_child :: proc(parent, child: ^Node) -> ^Node {
	assert(child.parent == parent)
	return remove(child)
}

// Replaces `old` by `new_` and returns the detached `old`.
replace_child :: proc(parent, new_, old: ^Node) -> ^Node {
	ref := old.next
	if ref == new_ do ref = new_.next
	remove(old)
	insert_before(parent, new_, ref)
	return old
}

// el.replaceWith(node); `old` is returned detached.
replace_with :: proc(old, new_: ^Node) -> ^Node {return replace_child(old.parent, new_, old)}

// Removes and destroys all children except retained ones, which are only detached.
clear_children :: proc(n: ^Node) {
	if n.first == nil do return
	for c := n.first; c != nil; c = c.next do child_removing(n, c)
	list := make([dynamic]^Node, 0, n.child_count, context.temp_allocator)
	for n.first != nil {
		append(&list, n.first)
		unlink(n.first)
	}
	children_changed(n, {}, list[:])
	for c in list do if c.refs <= 0 do destroy_detached(c)
}

// Detaches all children without destroying them.
detach_children :: proc(n: ^Node) {
	for n.last != nil do remove(n.last)
}

// el.replaceChildren(...nodes). Old children that are not in `children` are destroyed unless retained.
replace_children :: proc(parent: ^Node, children: ..^Node) {
	for c in children do if c.parent == parent do remove(c)
	clear_children(parent)
	for c in children do insert_before(parent, c, nil)
}

// node.textContent = text
set_text :: proc(n: ^Node, text: string16) {
	units := base.text_units(text)
	if n.kind == .Text || n.kind == .Comment {
		if slice.equal(n.text, units) do return
		buffer_set(n.doc, &n.text, &n.text_capacity, units)
		if n.kind == .Text do text_changed(n)
		return
	}
	if n.first != nil && n.first == n.last && n.first.kind == .Text && len(units) > 0 && n.first.refs == 0 {
		set_text(n.first, text)
		return
	}
	clear_children(n)
	if len(units) > 0 do append_child(n, create_text(n.doc, text))
}

set_text_utf8 :: proc(n: ^Node, text: string) {
	set_text(n, base.string_to_utf16(text, context.temp_allocator))
}

// node.textContent, concatenated from all descendants.
text_content :: proc(n: ^Node, allocator := context.allocator) -> string16 {
	out := make([dynamic]u16, 0, 32, allocator)
	collect :: proc(n: ^Node, out: ^[dynamic]u16) {
		if n.kind == .Text do append(out, ..n.text)
		for c := n.first; c != nil; c = c.next do collect(c, out)
	}
	collect(n, &out)
	return string16(out[:])
}

// cloneNode(deep). Listeners and shadow trees are not copied.
clone_node :: proc(n: ^Node, deep := false) -> ^Node {
	c: ^Node
	#partial switch n.kind {
	case .Element:
		c = create_element_atom(n.doc, n.tag)
		c.id = id_atom_retain(n.id)
		c.class = n.class
		c.flags += n.flags & {.Svg}
		for a in n.attrs {
			copied := Attr{name = a.name, hash = a.hash}
			attr_store(n.doc, &copied, a.value)
			append(&c.attrs, copied)
		}
		for d in n.inline do inline_append(c, d)
		if n.rare != nil && n.rare.control != nil do control_set_value(c, control_value(n))
	case .Text: c = create_text(n.doc, string16(n.text))
	case .Comment: c = create_comment(n.doc, string16(n.text))
	case: c = create_fragment(n.doc)
	}
	if deep do for k := n.first; k != nil; k = k.next {
		link_before(c, clone_node(k, true), nil)
	}
	return c
}

// Joins adjacent text nodes and removes empty ones below `n`.
normalize :: proc(n: ^Node) {
	c := n.first
	for c != nil {
		following := c.next
		if c.kind == .Text {
			if len(c.text) == 0 {
				destroy(c)
			} else if following != nil && following.kind == .Text {
				joined := slice.concatenate([][]u16{c.text, following.text}, context.temp_allocator)
				set_text(c, string16(joined))
				destroy(following)
				continue
			}
		} else do normalize(c)
		c = following
	}
}

// ---- traversal ----

first_element :: proc(n: ^Node) -> ^Element {
	c := n.first
	for c != nil && c.kind != .Element do c = c.next
	return c
}
last_element :: proc(n: ^Node) -> ^Element {
	c := n.last
	for c != nil && c.kind != .Element do c = c.prev
	return c
}
next_element :: proc(n: ^Node) -> ^Element {
	c := n.next
	for c != nil && c.kind != .Element do c = c.next
	return c
}
previous_element :: proc(n: ^Node) -> ^Element {
	c := n.prev
	for c != nil && c.kind != .Element do c = c.prev
	return c
}
// parentElement: nil when the parent is a document, fragment or shadow root.
parent_element :: proc(n: ^Node) -> ^Element {return n.parent != nil && n.parent.kind == .Element ? n.parent : nil}

// el.children[index]
child_at :: proc(n: ^Node, index: int) -> ^Element {
	i := index
	for c := first_element(n); c != nil; c = next_element(c) {
		if i == 0 do return c
		i -= 1
	}
	return nil
}
child_element_count :: proc(n: ^Node) -> (count: int) {
	for c := first_element(n); c != nil; c = next_element(c) do count += 1
	return
}
// Position among the element siblings, or -1.
element_index :: proc(n: ^Node) -> int {
	if n.parent == nil do return -1
	i := 0
	for c := n.prev; c != nil; c = c.prev do if c.kind == .Element do i += 1
	return i
}

// a.contains(b): true for a == b; does not look into shadow trees.
contains :: proc(a, b: ^Node) -> bool {
	for n := b; n != nil; n = n.parent do if n == a do return true
	return false
}

// Like contains, but follows shadow roots to their hosts.
contains_composed :: proc(a, b: ^Node) -> bool {
	for n := b; n != nil; n = composed_parent(n) do if n == a do return true
	return false
}

@(private)
composed_parent :: proc(n: ^Node) -> ^Node {
	if n.kind == .Shadow_Root do return n.rare.host
	return n.parent
}

// getRootNode(): the document, shadow root or topmost detached node.
root_node :: proc(n: ^Node) -> ^Node {
	r := n
	for r.parent != nil do r = r.parent
	return r
}

is_connected :: proc(n: ^Node) -> bool {
	r := n
	for composed_parent(r) != nil do r = composed_parent(r)
	return r == n.doc.root
}

// -1 when `a` precedes `b` in document order, 1 when it follows, 0 when equal. A parent precedes its children.
compare_position :: proc(a, b: ^Node) -> int {
	if a == b do return 0
	depth :: proc(n: ^Node) -> (d: int) {
		for p := n; p != nil; p = composed_parent(p) do d += 1
		return
	}
	x, y := a, b
	da, db := depth(a), depth(b)
	for i := da; i > db; i -= 1 do x = composed_parent(x)
	for i := db; i > da; i -= 1 do y = composed_parent(y)
	if x == y do return da < db ? -1 : 1
	for composed_parent(x) != composed_parent(y) {
		x, y = composed_parent(x), composed_parent(y)
	}
	for n := x; n != nil; n = n.next do if n == y do return -1
	return 1
}

// Next node in document order inside `root`; for TreeWalker loops.
next_node :: proc(n, root: ^Node) -> ^Node {
	if n.first != nil do return n.first
	for c := n; c != nil && c != root; c = c.parent do if c.next != nil do return c.next
	return nil
}

// ---- attributes ----

@(private = "file")
attr_index :: proc(n: ^Node, name: Atom) -> int {
	for a, i in n.attrs do if a.name == name do return i
	return -1
}

@(private)
attr_id: Atom
@(private)
attr_class: Atom
@(private)
attr_style: Atom

get_attribute :: proc(el: ^Element, name: string) -> (value: string, ok: bool) #optional_ok {
	a, known := atom_find(name)
	if !known do return
	return get_attribute_atom(el, a)
}

// The value is borrowed until the attribute changes; `style` and `class` use the temp allocator.
get_attribute_atom :: proc(el: ^Element, name: Atom) -> (value: string, ok: bool) #optional_ok {
	switch name {
	case attr_id: return atom_string(el.id), el.id != 0
	case attr_class: return class_name(el), el.class != nil
	case attr_style: return style_css_text(el), len(el.inline) > 0
	}
	if i := attr_index(el, name); i >= 0 do return el.attrs[i].value, true
	return
}

has_attribute :: proc(el: ^Element, name: string) -> bool {
	_, ok := get_attribute(el, name)
	return ok
}

set_attribute :: proc(el: ^Element, name, value: string) {set_attribute_atom(el, atom(name), value)}

set_attribute_atom :: proc(el: ^Element, name: Atom, value: string) {
	switch name {
	case attr_id:
		set_id(el, value)
		return
	case attr_class:
		set_class_name(el, value)
		return
	case attr_style:
		style_set_css_text(el, value)
		return
	}
	h := hash_string(value)
	i := attr_index(el, name)
	old: u64
	if i >= 0 {
		if el.attrs[i].hash == h && el.attrs[i].value == value do return
		old = el.attrs[i].hash
		saved := ""
		if len(el.doc.mutation_observers) > 0 do saved = strings.clone(el.attrs[i].value, context.temp_allocator)
		attr_store(el.doc, &el.attrs[i], value)
		el.attrs[i].hash = h
		attribute_changed(el, name, old, h, saved, true)
		return
	}
	added := Attr{name = name, hash = h}
	attr_store(el.doc, &added, value)
	append(&el.attrs, added)
	attribute_changed(el, name, 0, h, "", false)
}

remove_attribute :: proc(el: ^Element, name: string) {
	a, known := atom_find(name)
	if !known do return
	switch a {
	case attr_id:
		set_id(el, "")
		return
	case attr_class:
		set_class_name(el, "")
		return
	case attr_style:
		style_set_css_text(el, "")
		return
	}
	i := attr_index(el, a)
	if i < 0 do return
	old := el.attrs[i]
	ordered_remove(&el.attrs, i)
	attribute_changed(el, a, old.hash, 0, old.value, true)
	attr_drop(el.doc, &old)
}

// toggleAttribute(name, force)
toggle_attribute :: proc(el: ^Element, name: string, force: Maybe(bool) = nil) -> bool {
	want := force.? or_else !has_attribute(el, name)
	if want {
		if !has_attribute(el, name) do set_attribute(el, name, "")
	} else do remove_attribute(el, name)
	return want
}

@(private)
data_attr_name :: proc(key: string) -> Atom {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "data-")
	for i in 0 ..< len(key) {
		c := key[i]
		if c >= 'A' && c <= 'Z' {
			strings.write_byte(&b, '-')
			c += 32
		}
		strings.write_byte(&b, c)
	}
	return atom(strings.to_string(b))
}

// el.dataset.fooBar; `key` is camelCase.
dataset_get :: proc(el: ^Element, key: string) -> (value: string, ok: bool) #optional_ok {return get_attribute_atom(el, data_attr_name(key))}
dataset_set :: proc(el: ^Element, key, value: string) {set_attribute_atom(el, data_attr_name(key), value)}
dataset_delete :: proc(el: ^Element, key: string) {remove_attribute(el, atom_string(data_attr_name(key)))}

set_id :: proc(el: ^Element, id: string) {
	if id == atom_string(el.id) do return
	a := id_atom(id)
	old := el.id
	el.id = a
	id_changed(el, old, a)
	id_atom_release(old)
}

// ---- classes ----

@(private = "file")
class_sets: map[string]^Class_Set

// Interned set for a class attribute; nil for no classes.
@(private)
class_set :: proc(text: string) -> ^Class_Set {
	if text == "" do return nil
	if s, ok := class_sets[text]; ok do return s
	if class_sets == nil do class_sets = make(map[string]^Class_Set, 1024, heap())
	list := make([dynamic]Atom, 0, 4, context.temp_allocator)
	for w in strings.fields(text, context.temp_allocator) {
		a := atom(w)
		if !slice.contains(list[:], a) do append(&list, a)
	}
	s := new(Class_Set, heap())
	s.text = strings.clone(text, heap())
	s.atoms = intern_list(list[:])
	class_sets[s.text] = s
	return s
}

// el.className; borrowed, valid forever.
class_name :: proc(el: ^Element) -> string {return el.class == nil ? "" : el.class.text}

// The interned class names, in order. Borrowed, valid forever.
class_list :: proc(el: ^Element) -> []Atom {return el.class == nil ? nil : el.class.atoms}

set_class_name :: proc(el: ^Element, names: string) {
	s := class_set(names)
	if s == el.class do return
	old := el.class
	el.class = s
	class_changed(el, old, s)
}

has_class_atom :: proc(el: ^Element, name: Atom) -> bool {
	if el.class == nil do return false
	for a in el.class.atoms do if a == name do return true
	return false
}

has_class :: proc(el: ^Element, name: string) -> bool {
	a, ok := atom_find(name)
	return ok && has_class_atom(el, a)
}

@(private = "file")
classes_join :: proc(atoms: []Atom, extra: []Atom, skip: []Atom) -> string {
	b := strings.builder_make(context.temp_allocator)
	put :: proc(b: ^strings.Builder, a: Atom) {
		if strings.builder_len(b^) > 0 do strings.write_byte(b, ' ')
		strings.write_string(b, atom_string(a))
	}
	for a in atoms do if !slice.contains(skip, a) do put(&b, a)
	for a, i in extra do if !slice.contains(atoms, a) && !slice.contains(extra[:i], a) do put(&b, a)
	return strings.to_string(b)
}

@(private = "file")
split_classes :: proc(names: []string) -> []Atom {
	out := make([dynamic]Atom, 0, 4, context.temp_allocator)
	for n in names do for w in strings.fields(n, context.temp_allocator) do append(&out, atom(w))
	return out[:]
}

// classList.add(...); a name may contain several classes separated by spaces.
add_class :: proc(el: ^Element, names: ..string) {
	if len(names) == 1 && has_class(el, names[0]) do return
	set_class_name(el, classes_join(class_list(el), split_classes(names), nil))
}

remove_class :: proc(el: ^Element, names: ..string) {
	if el.class == nil do return
	if len(names) == 1 && strings.index_byte(names[0], ' ') < 0 && !has_class(el, names[0]) do return
	set_class_name(el, classes_join(class_list(el), nil, split_classes(names)))
}

// classList.toggle(name, force); returns whether the class is set afterwards.
toggle_class :: proc(el: ^Element, name: string, force: Maybe(bool) = nil) -> bool {
	want := force.? or_else !has_class(el, name)
	if want do add_class(el, name)
	else do remove_class(el, name)
	return want
}

replace_class :: proc(el: ^Element, old, new_: string) -> bool {
	if !has_class(el, old) do return false
	list := make([dynamic]Atom, 0, 8, context.temp_allocator)
	o, w := atom(old), atom(new_)
	for a in class_list(el) do append(&list, a == o ? w : a)
	set_class_name(el, classes_join(nil, list[:], nil))
	return true
}

// ---- expandos ----

// Per-node application data, like a WeakMap<Node, T>. The value is not owned.
set_data :: proc(n: ^Node, key: string, value: rawptr) {
	r := rare_get(n)
	if value == nil do delete_key(&r.data, atom(key))
	else do r.data[atom(key)] = value
}
get_data :: proc(n: ^Node, key: string) -> rawptr {
	if n.rare == nil do return nil
	a, ok := atom_find(key)
	return ok ? n.rare.data[a] : nil
}

// ---- shadow trees ----

// el.attachShadow({mode: 'open'}); returns the existing root when there is one.
attach_shadow :: proc(host: ^Element) -> ^Node {
	r := rare_get(host)
	if r.shadow != nil do return r.shadow
	s := node_new(host.doc, .Shadow_Root)
	rare_get(s).host = host
	r.shadow = s
	host.doc.has_shadow = true
	assign_slots(host)
	mark_style(host, {.Style_Self, .Style_Subtree})
	mark_children_layout(host)
	return s
}
shadow_root :: proc(host: ^Element) -> ^Node {return host.rare == nil ? nil : host.rare.shadow}
shadow_host :: proc(root: ^Node) -> ^Element {return root.kind == .Shadow_Root ? root.rare.host : nil}
// Shadow root containing `n`, or nil.
containing_shadow_root :: proc(n: ^Node) -> ^Node {
	r := root_node(n)
	return r.kind == .Shadow_Root ? r : nil
}

// el.assignedSlot
assigned_slot :: proc(n: ^Node) -> ^Element {return n.rare == nil ? nil : n.rare.slot}
// slot.assignedNodes(); borrowed until the next mutation.
assigned_nodes :: proc(slot: ^Element) -> []^Node {return slot.rare == nil ? nil : slot.rare.assigned[:]}

// Distributes the light children of `host` over the slots of its shadow tree.
@(private)
assign_slots :: proc(host: ^Node) {
	shadow := host.rare.shadow
	if shadow == nil do return
	slots := make([dynamic]^Node, 0, 8, context.temp_allocator)
	slot_tag := atom("slot")
	for n := shadow.first; n != nil; n = next_node(n, shadow) do if n.tag == slot_tag && n.kind == .Element {
		append(&slots, n)
	}
	lists := make([][dynamic]^Node, len(slots), context.temp_allocator)
	for &l in lists do l.allocator = context.temp_allocator
	for c := host.first; c != nil; c = c.next {
		if c.kind != .Element && c.kind != .Text do continue
		want := c.kind == .Element ? get_attribute(c, "slot") : ""
		target := -1
		for s, i in slots do if get_attribute(s, "name") == want {
			target = i
			break
		}
		new_slot := target < 0 ? nil : slots[target]
		if target >= 0 do append(&lists[target], c)
		if new_slot != nil || c.rare != nil {
			r := rare_get(c)
			if r.slot != new_slot {
				r.slot = new_slot
				mark_style(c, {.Style_Self, .Style_Subtree})
			}
		}
	}
	for s, i in slots {
		r := rare_get(s)
		if slice.equal(r.assigned[:], lists[i][:]) do continue
		clear(&r.assigned)
		append(&r.assigned, ..lists[i][:])
		mark_style(s, {.Style_Self, .Style_Subtree})
		mark_children_layout(s)
		queue_event(s, .Slot_Change)
	}
}

// Children in the flat tree: generated content, shadow trees and slots resolved. This is what is styled, laid out and painted.
@(private)
Flat_Iter :: struct { n, cur: ^Node, list: []^Node, i: int, stage: u8 }

@(private)
flat_iter :: proc(n: ^Node) -> Flat_Iter {return {n = n}}

@(private)
flat_next :: proc(it: ^Flat_Iter) -> (c: ^Node, ok: bool) {
	for {
		switch it.stage {
		case 0:
			it.stage = 1
			n := it.n
			if r := n.rare; r != nil {
				if r.shadow != nil do it.cur = r.shadow.first
				else if r.control != nil {
					it.list = control_parts(n)
					it.stage = 2
				} else if len(r.assigned) > 0 {
					it.list = r.assigned[:]
					it.stage = 2
				} else do it.cur = n.first
			} else do it.cur = n.first
			if n.before != nil do return n.before, true
		case 1:
			if it.cur == nil {
				it.stage = 3
				continue
			}
			c = it.cur
			it.cur = c.next
			if c.kind == .Element || c.kind == .Text do return c, true
		case 2:
			if it.i >= len(it.list) {
				it.stage = 3
				continue
			}
			it.i += 1
			return it.list[it.i - 1], true
		case 3:
			it.stage = 4
			if it.n.after != nil do return it.n.after, true
		case: return nil, false
		}
	}
}

@(private)
flat_parent :: proc(n: ^Node) -> ^Node {
	p := n.parent
	if p == nil do return nil
	if p.kind == .Shadow_Root do return p.rare.host
	if .Generated in n.flags do return p
	if p.rare != nil && p.rare.shadow != nil do return n.rare == nil ? nil : n.rare.slot
	return p
}
