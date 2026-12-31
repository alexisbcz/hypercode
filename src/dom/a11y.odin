// Accessibility: roles, names and descriptions as the ARIA attributes and HTML semantics define them. The attributes themselves live on the
// elements (role, aria-*). The tree that assistive technology sees is in accessibility_tree.odin.
package dom

import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:gfx"

Role :: gfx.Accessible_Role
Tristate :: gfx.Tristate

@(private = "file")
role_names: map[string]Role

// el.role after HTML semantics.
role_of :: proc(el: ^Element) -> Role {
	if v, ok := get_attribute(el, "role"); ok {
		if role_names == nil {
			role_names = make(map[string]Role, 128, heap())
			for r in Role do if r != .None && r != .Text do role_names[strings.clone(enum_css_name(r), heap())] = r
			role_names["none"], role_names["image"] = .Presentation, .Img
		}
		rest := v
		for name in strings.fields_iterator(&rest) do if r, known := role_names[name]; known {
			// A focusable element cannot be taken out of the tree
			if r == .Presentation && is_tab_stop(el) do return .Generic
			return r
		}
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

// Whether Tab reaches the element, as far as its attributes tell.
@(private)
is_tab_stop :: proc(el: ^Element) -> bool {
	index, ok := aria_int(el, "tabindex")
	return ok && index >= 0
}

// Icon fonts use private characters, which nobody can read out.
@(private)
readable_text :: proc(units: []u16, allocator := context.temp_allocator) -> string {
	private := false
	for u in units do if u >= 0xE000 && u <= 0xF8FF || u >= 0xDB80 && u <= 0xDBFF {
		private = true
		break
	}
	if !private do return base.utf16_to_string(string16(units), allocator)
	out := make([dynamic]u16, 0, len(units), context.temp_allocator)
	for i := 0; i < len(units); i += 1 {
		u := units[i]
		if u >= 0xE000 && u <= 0xF8FF do continue
		if u >= 0xDB80 && u <= 0xDBFF { // planes 15 and 16
			i += 1
			continue
		}
		append(&out, u)
	}
	return base.utf16_to_string(string16(out[:]), allocator)
}

@(private = "file")
Name_Builder :: struct { out: strings.Builder, gap: bool, seen: [dynamic]^Node }

@(private = "file")
name_add :: proc(b: ^Name_Builder, s: string) {
	// White space collapses; that at the edges of blocks is dropped.
	for r in s {
		if r == ' ' || r == '\n' || r == '\t' || r == '\r' || r == 0xA0 {
			b.gap = true
			continue
		}
		if b.gap && strings.builder_len(b.out) > 0 do strings.write_byte(&b.out, ' ')
		b.gap = false
		strings.write_rune(&b.out, r)
	}
}

// Steps 2A to 2I of the accessible name computation for one node. `referenced`: the start of a traversal through aria-labelledby, which
// also reads hidden nodes. `top`: the element whose name is computed.
@(private = "file")
name_visit :: proc(b: ^Name_Builder, n: ^Node, top, in_reference: bool, depth := 0) {
	if depth > 64 do return
	if n.kind == .Text {
		name_add(b, readable_text(n.text))
		return
	}
	if n.kind != .Element || .Generated in n.flags do return
	hidden := n.style == nil || n.style.display == .None || n.style.visibility != .Visible || aria_bool(n, "aria-hidden") == .True
	if hidden && !in_reference do return
	for s in b.seen do if s == n do return
	append(&b.seen, n)
	block := false
	if n.style != nil && n.style.display != .Inline && n.style.display != .Contents do block = true
	if p := flat_parent(n); !block && p != nil && p.style != nil {
		block = p.style.display == .Flex || p.style.display == .Grid || p.style.display == .Inline_Flex || p.style.display == .Inline_Grid
	}
	if block do b.gap = true
	defer if block do b.gap = true
	if !top || in_reference && depth == 0 {
		if v := strings.trim_space(get_attribute(n, "aria-label")); v != "" {
			name_add(b, v)
			return
		}
	}
	if !top && n.rare != nil && n.rare.control != nil { // a control inside of a label
		if is_text(n.rare.control) && n.rare.control.kind != .Password do name_add(b, readable_text(n.rare.control.value[:]))
		return
	}
	if v, ok := get_attribute(n, "alt"); ok {
		name_add(b, v)
		return
	}
	before := strings.builder_len(b.out)
	it := flat_iter(n)
	for c in flat_next(&it) do name_visit(b, c, false, in_reference, depth + 1)
	if !top && strings.builder_len(b.out) == before do name_add(b, get_attribute(n, "title"))
}

@(private = "file")
name_builder :: proc(allocator := context.temp_allocator) -> Name_Builder {
	return {out = strings.builder_make(allocator), seen = make([dynamic]^Node, 0, 16, context.temp_allocator)}
}

// The text that `n` shows, as a name would have it.
accessible_content :: proc(n: ^Node, allocator := context.temp_allocator) -> string {
	b := name_builder(allocator)
	name_visit(&b, n, true, false)
	return strings.to_string(b.out)
}

@(private = "file")
text_of_ids :: proc(el: ^Element, ids: string) -> string {
	b := name_builder()
	rest := ids
	for id in strings.fields_iterator(&rest) do if n := get_element_by_id(root_node(el), id); n != nil {
		b.gap = true
		clear(&b.seen)
		name_visit(&b, n, n == el, true)
	}
	return strings.to_string(b.out)
}

// Roles that take their name from their content.
@(private)
names_from_content :: proc(role: Role) -> bool {
	#partial switch role {
	case .Button, .Cell, .Checkbox, .Columnheader, .Gridcell, .Heading, .Link, .Menuitem, .Menuitemcheckbox, .Menuitemradio, .Option, .Radio, .Row,
	     .Rowheader, .Switch, .Tab, .Tooltip, .Treeitem, .Img: // a drawing can have a <title>
		return true
	}
	return false
}

@(private = "file")
Name_Origin :: enum u8 { None, Labelledby, Label, Native_Label, Content, Title, Placeholder }

@(private = "file")
compute_name :: proc(el: ^Element, allocator := context.temp_allocator) -> (name: string, origin: Name_Origin) {
	if ids, ok := get_attribute(el, "aria-labelledby"); ok do if s := text_of_ids(el, ids); s != "" do return strings.clone(s, allocator), .Labelledby
	if v := strings.trim_space(get_attribute(el, "aria-label")); v != "" do return strings.clone(v, allocator), .Label
	if el.rare != nil && el.rare.control != nil {
		root := root_node(el)
		label := atom("label")
		b := name_builder(allocator)
		for n := root; n != nil; n = next_node(n, root) do if n.kind == .Element && n.tag == label {
			if el.id != 0 && get_attribute(n, "for") == atom_string(el.id) || contains(n, el) do name_visit(&b, n, false, false)
		}
		if strings.builder_len(b.out) > 0 do return strings.to_string(b.out), .Native_Label
	}
	if names_from_content(role_of(el)) do if s := accessible_content(el, allocator); s != "" do return s, .Content
	if v := strings.trim_space(get_attribute(el, "title")); v != "" do return strings.clone(v, allocator), .Title
	if v := strings.trim_space(get_attribute(el, "placeholder")); v != "" do return strings.clone(v, allocator), .Placeholder
	return "", .None
}

// The accessible name (WAI-ARIA accname 1.2): aria-labelledby, aria-label, <label>, the content for roles that allow it, title, placeholder.
accessible_name :: proc(el: ^Element, allocator := context.temp_allocator) -> string {
	name, _ := compute_name(el, allocator)
	return name
}

// aria-describedby, aria-description, or the title if that is not the name.
accessible_description :: proc(el: ^Element, allocator := context.temp_allocator) -> string {
	if ids, ok := get_attribute(el, "aria-describedby"); ok do if s := text_of_ids(el, ids); s != "" do return strings.clone(s, allocator)
	if v, ok := get_attribute(el, "aria-description"); ok do return strings.clone(v, allocator)
	title := strings.trim_space(get_attribute(el, "title"))
	if title == "" do return ""
	name, origin := compute_name(el)
	return strings.clone(title, allocator) if origin != .Title && name != title else ""
}

// aria.alert(text) / aria.status(text): the screen reader says it, at once or when the user is idle.
announce :: proc(d: ^Document, text: string, assertive := false) {
	if d.host.announce != nil && strings.trim_space(text) != "" do d.host.announce(d.host.data, text, assertive)
}
