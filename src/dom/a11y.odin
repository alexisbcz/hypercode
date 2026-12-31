// Accessibility: roles, names and states as the ARIA attributes and HTML semantics define them, and a tree snapshot for a native
// accessibility bridge. The attributes themselves live on the elements (role, aria-*).
package dom

import "core:strconv"
import "core:strings"
import "hc:base"

Role :: enum u8 {
	None, Generic, Alert, Alertdialog, Application, Article, Banner, Button, Cell, Checkbox, Code, Columnheader, Combobox, Complementary,
	Contentinfo, Dialog, Document, Form, Grid, Gridcell, Group, Heading, Img, Link, List, Listbox, Listitem, Log, Main, Menu, Menubar,
	Menuitem, Menuitemcheckbox, Menuitemradio, Navigation, Note, Option, Paragraph, Presentation, Progressbar, Radio, Radiogroup, Region, Row,
	Rowgroup, Rowheader, Scrollbar, Search, Searchbox, Separator, Slider, Spinbutton, Status, Switch, Tab, Table, Tablist, Tabpanel, Textbox,
	Timer, Toolbar, Tooltip, Tree, Treegrid, Treeitem, Text,
}

Tristate :: enum u8 { Undefined, False, True, Mixed }

// el.role after HTML semantics.
role_of :: proc(el: ^Element) -> Role {
	if v, ok := get_attribute(el, "role"); ok do for name in strings.fields(v, context.temp_allocator) {
		if name == "none" do return .Presentation
		if name == "image" do return .Img
		for r in Role do if r != .None && r != .Text && enum_css_name(r) == name do return r
	}
	switch atom_string(el.tag) {
	case "a": return has_attribute(el, "href") ? .Link : .Generic
	case "article": return .Article
	case "aside": return .Complementary
	case "button", "summary": return .Button
	case "code": return .Code
	case "dialog": return .Dialog
	case "fieldset", "details", "optgroup": return .Group
	case "footer": return .Contentinfo
	case "form": return .Form
	case "h1", "h2", "h3", "h4", "h5", "h6": return .Heading
	case "header": return .Banner
	case "hr": return .Separator
	case "img", "svg": return .Img
	case "li": return .Listitem
	case "main": return .Main
	case "nav": return .Navigation
	case "ol", "ul": return .List
	case "option": return .Option
	case "p": return .Paragraph
	case "section": return .Region
	case "table": return .Table
	case "tbody", "thead", "tfoot": return .Rowgroup
	case "td": return .Cell
	case "th": return .Columnheader
	case "tr": return .Row
	case "textarea": return .Textbox
	case "input":
		switch get_attribute(el, "type") {
		case "checkbox": return .Checkbox
		case "radio": return .Radio
		case "button", "submit", "reset": return .Button
		case "search": return .Searchbox
		case "hidden": return .None
		}
		return .Textbox
	}
	return .Generic
}

aria_bool :: proc(el: ^Element, name: string) -> Tristate {
	switch get_attribute(el, name) {
	case "true": return .True
	case "false": return .False
	case "mixed": return .Mixed
	}
	return .Undefined
}

aria_int :: proc(el: ^Element, name: string) -> (int, bool) {
	v, ok := get_attribute(el, name)
	if !ok do return 0, false
	return strconv.parse_int(v, 10)
}

// el.setAttribute('aria-...', String(bool))
set_aria_bool :: proc(el: ^Element, name: string, value: bool) {set_attribute(el, name, value ? "true" : "false")}

set_aria_int :: proc(el: ^Element, name: string, value: int) {
	buf: [32]u8
	set_attribute(el, name, strconv.write_int(buf[:], i64(value), 10))
}

@(private = "file")
append_name :: proc(out: ^strings.Builder, n: ^Node, depth: int) {
	if depth > 32 do return
	add :: proc(out: ^strings.Builder, s: string) {
		t := strings.trim_space(s)
		if t == "" do return
		if strings.builder_len(out^) > 0 do strings.write_byte(out, ' ')
		strings.write_string(out, t)
	}
	if n.kind == .Text {
		add(out, base.utf16_to_string(string16(n.text), context.temp_allocator))
		return
	}
	if n.kind != .Element || .Generated in n.flags || n.style != nil && (n.style.display == .None || n.style.visibility != .Visible) do return
	if aria_bool(n, "aria-hidden") == .True do return
	if depth > 0 do if v, ok := get_attribute(n, "aria-label"); ok && v != "" {
		add(out, v)
		return
	}
	if v, ok := get_attribute(n, "alt"); ok {
		add(out, v)
		return
	}
	it := flat_iter(n)
	for c in flat_next(&it) do append_name(out, c, depth + 1)
}

@(private = "file")
text_of_ids :: proc(el: ^Element, ids: string) -> string {
	out := strings.builder_make(context.temp_allocator)
	for id in strings.fields(ids, context.temp_allocator) do if n := get_element_by_id(root_node(el), id); n != nil {
		if v, ok := get_attribute(n, "aria-label"); ok {
			if strings.builder_len(out) > 0 do strings.write_byte(&out, ' ')
			strings.write_string(&out, v)
		} else do append_name(&out, n, 0)
	}
	return strings.to_string(out)
}

// Accessible name: aria-labelledby, aria-label, <label>, content for roles that allow it, title, placeholder.
accessible_name :: proc(el: ^Element, allocator := context.temp_allocator) -> string {
	if ids, ok := get_attribute(el, "aria-labelledby"); ok do if s := text_of_ids(el, ids); s != "" do return strings.clone(s, allocator)
	if v, ok := get_attribute(el, "aria-label"); ok && v != "" do return strings.clone(v, allocator)
	if el.rare != nil && el.rare.control != nil {
		root := root_node(el)
		for n := root; n != nil; n = next_node(n, root) do if n.kind == .Element && atom_string(n.tag) == "label" {
			if el.id != 0 && get_attribute(n, "for") == atom_string(el.id) || contains(n, el) {
				out := strings.builder_make(allocator)
				append_name(&out, n, 0)
				return strings.to_string(out)
			}
		}
	}
	#partial switch role_of(el) {
	case .Button, .Cell, .Checkbox, .Columnheader, .Gridcell, .Heading, .Link, .Menuitem, .Menuitemcheckbox, .Menuitemradio, .Option, .Radio, .Row,
	     .Rowheader, .Switch, .Tab, .Tooltip, .Treeitem, .Img:
		out := strings.builder_make(allocator)
		append_name(&out, el, 0)
		if strings.builder_len(out) > 0 do return strings.to_string(out)
	}
	if v, ok := get_attribute(el, "title"); ok do return strings.clone(v, allocator)
	return strings.clone(get_attribute(el, "placeholder"), allocator)
}

accessible_description :: proc(el: ^Element, allocator := context.temp_allocator) -> string {
	if ids, ok := get_attribute(el, "aria-describedby"); ok do return strings.clone(text_of_ids(el, ids), allocator)
	return strings.clone(get_attribute(el, "aria-description"), allocator)
}

// One node of the snapshot. Strings belong to the allocator of accessibility_tree.
A11y_Node :: struct {
	node:        ^Node, // element or, for role Text, text node; do not keep it over mutations
	parent:      int, // index, -1 for the root
	role:        Role,
	name:        string,
	description: string,
	value:       string, // text controls, sliders (aria-valuetext or aria-valuenow)
	bounds:      Box, // viewport coordinates
	level:       int, // headings and tree items
	pos_in_set, set_size: int,
	expanded, selected, checked, pressed, current: Tristate,
	disabled, focused, focusable, modal, multiline, read_only: bool,
	active_descendant: ^Element,
}

// Flat, preorder snapshot of the exposed nodes below `root`. Generic containers without a name are skipped.
accessibility_tree :: proc(root: ^Node, allocator := context.allocator) -> []A11y_Node {
	layout_flush(root.doc)
	out := make([dynamic]A11y_Node, 0, 128, allocator)
	visit :: proc(n: ^Node, parent: int, out: ^[dynamic]A11y_Node, leaf: bool) {
		it := flat_iter(n)
		for c in flat_next(&it) {
			if c.kind == .Text {
				if leaf || c.parent == nil do continue
				text := strings.trim_space(base.utf16_to_string(string16(c.text), context.temp_allocator))
				if text == "" || c.ifc == nil do continue
				append(out, A11y_Node{node = c, parent = parent, role = .Text, name = strings.clone(text, out.allocator), bounds = get_range_bounding_rect(range_of_text(c, 0, len(c.text)))})
				continue
			}
			if c.kind != .Element || c.style == nil || c.style.display == .None || aria_bool(c, "aria-hidden") == .True do continue
			if .Generated in c.flags do continue
			role := role_of(c)
			at := parent
			hidden := c.style.visibility != .Visible
			live := has_attribute(c, "aria-live") || has_attribute(c, "aria-label") || has_attribute(c, "aria-labelledby")
			if !hidden && role != .None && role != .Presentation && (role != .Generic || live || is_focusable(c, false)) {
				append(out, describe(c, role, parent, out.allocator))
				at = len(out) - 1
			}
			// The name of these roles already covers their content.
			covers := role == .Button || role == .Checkbox || role == .Radio || role == .Switch || role == .Option || role == .Tab || role == .Menuitem ||
			          role == .Menuitemcheckbox || role == .Menuitemradio || role == .Img
			visit(c, at, out, leaf || covers || hidden)
		}
	}
	if root.kind == .Element do append(&out, describe(root, role_of(root), -1, allocator))
	visit(root, len(out) - 1, &out, false)
	return out[:]
}

@(private = "file")
describe :: proc(c: ^Element, role: Role, parent: int, allocator := context.allocator) -> A11y_Node {
	a := A11y_Node{
		node = c, parent = parent, role = role, name = accessible_name(c, allocator), description = accessible_description(c, allocator),
		bounds = get_bounding_client_rect(c), expanded = aria_bool(c, "aria-expanded"), selected = aria_bool(c, "aria-selected"),
		checked = aria_bool(c, "aria-checked"), pressed = aria_bool(c, "aria-pressed"), disabled = .Disabled in c.state || aria_bool(c, "aria-disabled") == .True,
		focused = c.doc.focus == c, focusable = is_focusable(c, false), modal = aria_bool(c, "aria-modal") == .True,
		multiline = aria_bool(c, "aria-multiline") == .True, read_only = aria_bool(c, "aria-readonly") == .True,
	}
	if v, ok := get_attribute(c, "aria-current"); ok do a.current = v == "false" ? .False : .True
	a.level, _ = aria_int(c, "aria-level")
	tag := atom_string(c.tag)
	if a.level == 0 && role == .Heading && len(tag) == 2 && tag[0] == 'h' do a.level = int(tag[1] - '0')
	a.pos_in_set, _ = aria_int(c, "aria-posinset")
	a.set_size, _ = aria_int(c, "aria-setsize")
	if id, ok := get_attribute(c, "aria-activedescendant"); ok do a.active_descendant = get_element_by_id(root_node(c), id)
	if v, ok := get_attribute(c, "aria-valuetext"); ok do a.value = strings.clone(v, allocator)
	else if w, has := get_attribute(c, "aria-valuenow"); has do a.value = strings.clone(w, allocator)
	if c.rare != nil && c.rare.control != nil {
		k := c.rare.control
		if k.kind == .Text do a.value = base.utf16_to_string(string16(k.value[:]), allocator)
		if k.kind == .Checkbox || k.kind == .Radio do a.checked = .Checked in c.state ? .True : .False
		a.multiline = k.multiline
		a.read_only = k.read_only || a.read_only
	}
	return a
}

accessibility_tree_destroy :: proc(tree: []A11y_Node, allocator := context.allocator) {
	for n in tree {
		delete(n.name, allocator)
		delete(n.description, allocator)
		delete(n.value, allocator)
	}
	delete(tree, allocator)
}

@(private = "file")
Announcement :: struct { doc: ^Document, call: proc(data: rawptr, text: string, assertive: bool), data: rawptr }

@(private = "file")
announcers: [dynamic]Announcement

// Receives texts for the screen reader. One receiver per document; nil removes it.
set_announcer :: proc(d: ^Document, data: rawptr, call: proc(data: rawptr, text: string, assertive: bool)) {
	if announcers.allocator.procedure == nil do announcers.allocator = heap()
	for a, i in announcers do if a.doc == d {
		unordered_remove(&announcers, i)
		break
	}
	if call != nil do append(&announcers, Announcement{d, call, data})
}

// aria.alert(text) / aria.status(text)
announce :: proc(d: ^Document, text: string, assertive := false) {
	for a in announcers do if a.doc == d {
		a.call(a.data, text, assertive)
		return
	}
}
