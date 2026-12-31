// The accessibility tree of a document, for gfx.Accessible_Source. It is not stored: every question is answered from the elements as they
// are now. The first question creates the state below, and only from then on changes are collected and reported to the host.
//
// What is in the tree: elements with a role that means something, a name or a place in the tab order, and visible text. Everything between
// them is left out, so an element can move or lose its wrappers without a trace.
package dom

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:gfx"

Accessible_Id :: gfx.Accessible_Id

// Calls a client has made possible: exists once something asked.
@(private)
Accessibility :: struct {
	doc:        ^Document,
	nodes:      map[Accessible_Id]^Node, // those that a client knows
	changes:    [dynamic]Accessible_Change,
	live:       [dynamic]Live_Change,
	timer:      base.Timer,
	focus:      Accessible_Id, // as last reported
	item:       ^Node, // the active descendant as last reported; only compared
	answering:  int,
}

@(private = "file")
Accessible_Change :: struct { id: Accessible_Id, event: gfx.Accessible_Event }

@(private = "file")
Live_Change :: struct { region, part: Accessible_Id }

@(private = "file")
trees: [dynamic]^Accessibility

@(private = "file")
last_id: Accessible_Id

// How long changes are collected before they are reported, in ms.
@(private = "file")
REPORT_DELAY :: 15.0

// The answers for a client. `d` has to stay alive while the source is in use.
accessible_source :: proc(d: ^Document) -> gfx.Accessible_Source {
	return {
		data = d,
		root = proc(data: rawptr, allocator := context.temp_allocator) -> []Accessible_Id {
			d := asked(data)
			defer answered(d)
			return top_elements(d, allocator)
		},
		describe = proc(data: rawptr, id: Accessible_Id) -> (gfx.Accessible, bool) {
			d := asked(data)
			defer answered(d)
			n := node_of(d, id)
			if n == nil do return {}, false
			return describe(n), true
		},
		text_of = proc(data: rawptr, id: Accessible_Id, what: gfx.Accessible_String, allocator := context.temp_allocator) -> string {
			d := asked(data)
			defer answered(d)
			n := node_of(d, id)
			return string_of(n, what, allocator) if n != nil else ""
		},
		parent = proc(data: rawptr, id: Accessible_Id) -> Accessible_Id {
			d := asked(data)
			defer answered(d)
			n := node_of(d, id)
			return id_of(accessible_parent(n)) if n != nil else 0
		},
		related = proc(data: rawptr, id: Accessible_Id, relation: gfx.Accessible_Relation, allocator := context.temp_allocator) -> []Accessible_Id {
			d := asked(data)
			defer answered(d)
			n := node_of(d, id)
			return ids_of(related(n, relation), allocator) if n != nil else nil
		},
		hit = proc(data: rawptr, pos: gfx.Vec2) -> Accessible_Id {
			d := asked(data)
			defer answered(d)
			z := zoom_of(d)
			return id_of(accessible_from_point(d, f64(pos.x) / z, f64(pos.y) / z))
		},
		focus = proc(data: rawptr) -> Accessible_Id {
			d := asked(data)
			defer answered(d)
			return id_of(accessible_focus(d))
		},
		act = proc(data: rawptr, id: Accessible_Id, action: gfx.Accessible_Action) -> bool {
			d := asked(data)
			defer answered(d)
			n := node_of(d, id)
			return n != nil && act(n, action)
		},
		text_info = text_info,
		text_slice = text_slice,
		text_line_at = text_line_at,
		text_line = text_line,
		text_bounds = text_bounds,
		text_offset_at = text_offset_at,
		text_select = text_select,
		text_replace = text_replace,
	}
}

@(private)
asked :: proc(data: rawptr) -> ^Document {
	d := (^Document)(data)
	if d.accessibility == nil {
		a := new(Accessibility, d.allocator)
		a.doc = d
		a.nodes.allocator = d.allocator
		a.changes.allocator = d.allocator
		a.live.allocator = d.allocator
		d.accessibility = a
		if trees.allocator.procedure == nil do trees.allocator = heap()
		append(&trees, a)
		a.focus = id_of(accessible_focus(d))
	}
	d.busy += 1 // nothing is freed while an answer is made
	layout_flush(d)
	return d
}

@(private)
answered :: proc(d: ^Document) {
	d.busy -= 1
	graveyard_sweep(d)
}

@(private)
accessibility_destroy :: proc(d: ^Document) {
	a := d.accessibility
	if a == nil do return
	d.accessibility = nil
	base.clear_timeout(a.timer)
	if i, ok := slice.linear_search(trees[:], a); ok do unordered_remove(&trees, i)
	delete(a.nodes)
	delete(a.changes)
	delete(a.live)
	free(a, d.allocator)
}

// ---- ids ----

// The window may show the document larger than its own units: see the zoom of the workbench.
@(private)
zoom_of :: proc(d: ^Document) -> f64 {
	scale := d.host.window_scale != nil ? d.host.window_scale(d.host.data) : 0
	return scale > 0 ? d.scale / scale : 1
}

@(private)
id_of :: proc(n: ^Node) -> Accessible_Id {
	if n == nil do return 0
	if n.accessible_id == 0 {
		last_id += 1
		n.accessible_id = last_id
		n.doc.accessibility.nodes[last_id] = n
	}
	return n.accessible_id
}

@(private = "file")
ids_of :: proc(nodes: []^Node, allocator := context.temp_allocator) -> []Accessible_Id {
	out := make([]Accessible_Id, len(nodes), allocator)
	for n, i in nodes do out[i] = id_of(n)
	return out
}

// nil when the node is gone or not shown at the moment.
@(private)
node_of :: proc(d: ^Document, id: Accessible_Id) -> ^Node {
	n := d.accessibility.nodes[id]
	if n == nil || !is_rendered(n) do return nil
	return n
}

// A known node is about to be freed.
@(private)
accessible_node_gone :: proc(n: ^Node) {
	d := n.doc
	id := n.accessible_id
	n.accessible_id = 0
	if a := d.accessibility; a != nil {
		delete_key(&a.nodes, id)
		if a.item == n do a.item = nil
	}
	if d.host.accessible_gone != nil do d.host.accessible_gone(d.host.data, id)
}

// ---- which nodes are in the tree ----

@(private = "file")
is_hidden :: proc(n: ^Node) -> bool {
	return n.kind == .Element && (n.style == nil || n.style.display == .None || .Generated in n.flags || aria_bool(n, "aria-hidden") == .True ||
	       n.doc.has_inert && has_attribute(n, "inert"))
}

@(private = "file")
is_named_by_author :: proc(el: ^Element) -> bool {
	return get_attribute(el, "aria-label") != "" || has_attribute(el, "aria-labelledby")
}

@(private = "file")
is_exposed :: proc(el: ^Element, role: Role) -> bool {
	if el.style.visibility != .Visible do return false
	#partial switch role {
	case .None, .Presentation: return false
	case .Generic, .Paragraph, .Code, .Rowgroup:
		if el == el.doc.html || el == el.doc.body do return false
		if el.doc.focus == el || is_named_by_author(el) || accessible_text_of(el) != nil do return true
		if !is_tab_stop(el) do return false
		explicit := get_attribute(el, "role") // the li around a menu item
		return explicit != "presentation" && explicit != "none"
	case .Toolbar: return len(accessible_children(el)) > 0
	case .Region, .Form: return is_named_by_author(el) // landmarks only with a name
	case .Img:
		// A drawing inside of a drawing, or one that says nothing
		return .Svg not_in el.flags || atom_string(el.tag) == "svg" && compute_has_name(el)
	}
	return true
}

@(private = "file")
compute_has_name :: proc(el: ^Element) -> bool {return accessible_name(el) != ""}

// Roles whose text is their name: only the controls inside are nodes of their own.
@(private = "file")
hides_text :: proc(role: Role) -> bool {
	#partial switch role {
	case .Button, .Checkbox, .Radio, .Switch, .Option, .Tab, .Menuitem, .Menuitemcheckbox, .Menuitemradio, .Link: return true
	}
	return false
}

@(private = "file")
is_control :: proc(role: Role) -> bool {
	#partial switch role {
	case .Button, .Checkbox, .Radio, .Switch, .Link, .Textbox, .Searchbox, .Combobox, .Spinbutton, .Slider: return true
	}
	return false
}

@(private = "file")
is_leaf :: proc(el: ^Element, role: Role) -> bool {
	if el.rare != nil && el.rare.control != nil || accessible_text_of(el) != nil do return true
	#partial switch role {
	case .Img, .Separator, .Slider, .Progressbar, .Scrollbar: return true
	}
	return false
}

@(private = "file")
is_shown_text :: proc(n: ^Node) -> bool {
	if n.ifc == nil || len(n.text) == 0 do return false
	p := flat_parent(n)
	if p == nil || p.style == nil || p.style.visibility != .Visible || .Generated in p.flags do return false
	for u in n.text do if u > ' ' && u != 0xA0 && u != 0x200B && u != 0xFEFF && !(u >= 0xE000 && u <= 0xF8FF) do return true
	return false
}

@(private = "file")
collect :: proc(n: ^Node, no_text: bool, out: ^[dynamic]^Node) {
	it := flat_iter(n)
	for c in flat_next(&it) {
		if c.kind == .Text {
			if !no_text && is_shown_text(c) do append(out, c)
			continue
		}
		if c.kind != .Element || is_hidden(c) do continue
		role := role_of(c)
		if (!no_text || is_control(role)) && is_exposed(c, role) do append(out, c)
		else if role != .None && !is_leaf(c, role) do collect(c, no_text, out)
	}
}

// The nodes below `n`, in reading order. Temp allocator.
@(private)
accessible_children :: proc(n: ^Node) -> []^Node {
	out := make([dynamic]^Node, 0, 16, context.temp_allocator)
	if n.kind != .Element && n.kind != .Document do return nil
	role := n.kind == .Element ? role_of(n) : Role.Document
	if n.kind == .Element && is_leaf(n, role) do return nil
	collect(n, hides_text(role), &out)
	// Lists that recycle their rows keep them in any order
	#partial switch role {
	case .List, .Listbox, .Tree, .Treegrid, .Grid, .Table, .Menu:
		sorted := true
		last := min(int)
		for c in out {
			at, ok := position_in_set(c)
			if !ok do return out[:]
			if at < last do sorted = false
			last = at
		}
		if !sorted do slice.stable_sort_by(out[:], proc(a, b: ^Node) -> bool {
			x, _ := position_in_set(a)
			y, _ := position_in_set(b)
			return x < y
		})
	}
	return out[:]
}

@(private = "file")
position_in_set :: proc(n: ^Node) -> (int, bool) {
	if n.kind != .Element do return 0, false
	if tree := aria_int(n, "aria-rowindex") or_else 0; tree > 0 do return tree, true
	if role_of(n) == .Treeitem { // counted per folder: only its place on the screen gives the order
		return int(n.y * 16) if n.cb != nil else 0, n.cb != nil
	}
	return aria_int(n, "aria-posinset")
}

// `n` itself or the nearest node above it that is in the tree; nil = the window.
@(private)
accessible_nearest :: proc(n: ^Node) -> ^Node {
	found: ^Node
	for p := n; p != nil; p = flat_parent(p) {
		if p.kind == .Text {
			if is_shown_text(p) do found = p
			continue
		}
		if p.kind != .Element do continue
		if is_hidden(p) {
			found = nil
			continue
		}
		role := role_of(p)
		if role == .None {
			found = nil
			continue
		}
		is_in := is_exposed(p, role)
		if found == nil {
			if is_in do found = p
		} else if is_in && (is_leaf(p, role) || hides_text(role) && (found.kind == .Text || !is_control(role_of(found)))) do found = p
	}
	return found
}

@(private = "file")
accessible_parent :: proc(n: ^Node) -> ^Node {
	p := flat_parent(n)
	return p != nil ? accessible_nearest(p) : nil
}

// While a modal dialog has the focus, it is all there is.
@(private = "file")
top_elements :: proc(d: ^Document, allocator := context.temp_allocator) -> []Accessible_Id {
	modal: ^Node
	for p := d.focus; p != nil; p = flat_parent(p) do if p.kind == .Element && aria_bool(p, "aria-modal") == .True && accessible_nearest(p) == p do modal = p
	if modal != nil do return ids_of({modal}, allocator)
	return ids_of(accessible_children(d.root), allocator)
}

@(private)
accessible_from_point :: proc(d: ^Document, x, y: f64) -> ^Node {
	el := element_from_point(d, x, y)
	if el == nil do return nil
	n := accessible_nearest(el)
	// Text areas that draw their text somewhere else know their place
	for t in accessible_texts do if t.doc == d && t.parent != nil && contains_composed(t.parent, el) && (n == nil || contains_composed(n, t)) {
		if is_rendered(t) && accessible_nearest(t) == t && box_contains(frame_of(t), x, y) do return t
	}
	it := flat_iter(el)
	for c in flat_next(&it) do if c.kind == .Text && is_shown_text(c) && box_contains(get_range_bounding_rect(range_of_text(c, 0, len(c.text))), x, y) do return accessible_nearest(c)
	return n
}

// ---- focus ----

@(private = "file")
active_descendant :: proc(el: ^Element) -> ^Element {
	id := get_attribute(el, "aria-activedescendant")
	if id == "" do return nil
	n := get_element_by_id(root_node(el), id)
	if n == nil && root_node(el) != el.doc.root do n = get_element_by_id(el.doc.root, id)
	return n != nil && is_rendered(n) && accessible_nearest(n) == n ? n : nil
}

@(private)
takes_text :: proc(n: ^Node) -> bool {
	return n.kind == .Element && (accessible_text_of(n) != nil || n.rare != nil && n.rare.control != nil && is_text(n.rare.control))
}

// The item of a list that has the focus stands for the list. A text field keeps it, also while it moves through a list of suggestions.
@(private = "file")
accessible_focus :: proc(d: ^Document) -> ^Node {
	el := d.focus
	if el == nil do return nil
	if !takes_text(el) do if item := active_descendant(el); item != nil do return item
	return accessible_nearest(el)
}

// ---- description ----

@(private = "file")
frame_of :: proc(n: ^Node) -> Box {
	if n.kind == .Text do return get_range_bounding_rect(range_of_text(n, 0, len(n.text)))
	if t := accessible_text_of(n); t != nil && t.frame != nil do return t.frame(t.data)
	r := get_bounding_client_rect(n)
	if r.w <= 0 || r.h <= 0 { // a wrapper without a size of its own
		for c in accessible_children(n) {
			b := frame_of(c)
			if b.w <= 0 || b.h <= 0 do continue
			if r.w <= 0 || r.h <= 0 do r = b
			else {
				x, y := min(r.x, b.x), min(r.y, b.y)
				r = {x, y, max(r.x + r.w, b.x + b.w) - x, max(r.y + r.h, b.y + b.h) - y}
			}
		}
	}
	return r
}

@(private)
to_window :: proc(d: ^Document, b: Box) -> gfx.Rect {
	z := zoom_of(d)
	return {f32(b.x * z), f32(b.y * z), f32(b.w * z), f32(b.h * z)}
}

@(private = "file")
number_attribute :: proc(el: ^Element, name: string, fallback: f64) -> f64 {
	v, ok := get_attribute(el, name)
	return css_parse_number(v) if ok && v != "" else fallback
}

@(private = "file")
is_row :: proc(role: Role) -> bool {return role == .Row || role == .Treeitem || role == .Option || role == .Listitem}

@(private = "file")
describe :: proc(n: ^Node) -> (a: gfx.Accessible) {
	d := n.doc
	a.row, a.column = -1, -1
	a.frame = to_window(d, frame_of(n))
	if n.kind == .Text {
		a.role = .Text
		return
	}
	role := role_of(n)
	a.role = role
	flag :: proc(a: ^gfx.Accessible, state: gfx.Accessible_State, on: bool) {if on do a.states += {state}}
	disabled := .Disabled in n.state || aria_bool(n, "aria-disabled") == .True
	flag(&a, .Disabled, disabled)
	flag(&a, .Focusable, !disabled && is_focusable(n, false))
	flag(&a, .Focused, d.window_focused && accessible_focus(d) == n)
	flag(&a, .Modal, aria_bool(n, "aria-modal") == .True)
	flag(&a, .Required, aria_bool(n, "aria-required") == .True)
	flag(&a, .Invalid, aria_bool(n, "aria-invalid") == .True)
	flag(&a, .Busy, aria_bool(n, "aria-busy") == .True)
	flag(&a, .Multiline, aria_bool(n, "aria-multiline") == .True)
	flag(&a, .Read_Only, aria_bool(n, "aria-readonly") == .True)
	flag(&a, .Has_Text, takes_text(n))
	popup := get_attribute(n, "aria-haspopup")
	flag(&a, .Has_Popup, popup != "" && popup != "false")
	a.expanded, a.selected = aria_bool(n, "aria-expanded"), aria_bool(n, "aria-selected")
	a.checked, a.pressed = aria_bool(n, "aria-checked"), aria_bool(n, "aria-pressed")
	a.level, _ = aria_int(n, "aria-level")
	tag := atom_string(n.tag)
	if a.level == 0 && role == .Heading do a.level = len(tag) == 2 && tag[0] == 'h' ? int(tag[1] - '0') : 2
	a.pos_in_set, _ = aria_int(n, "aria-posinset")
	a.set_size, _ = aria_int(n, "aria-setsize")
	a.row_count, _ = aria_int(n, "aria-rowcount")
	a.column_count, _ = aria_int(n, "aria-colcount")
	if n.rare != nil && n.rare.control != nil {
		k := n.rare.control
		if k.kind == .Checkbox || k.kind == .Radio do a.checked = .Checked in n.state ? .True : .False
		flag(&a, .Multiline, k.multiline)
		flag(&a, .Read_Only, k.read_only)
		flag(&a, .Password, k.kind == .Password)
	}
	#partial switch role {
	case .Slider, .Progressbar, .Scrollbar, .Spinbutton, .Separator:
		a.value, a.minimum, a.maximum = number_attribute(n, "aria-valuenow", 0), number_attribute(n, "aria-valuemin", 0), number_attribute(n, "aria-valuemax", 100)
		flag(&a, .Has_Value, has_attribute(n, "aria-valuenow"))
		flag(&a, .Vertical, get_attribute(n, "aria-orientation") == "vertical")
	case .Listbox, .Tree, .Menu, .List, .Radiogroup: flag(&a, .Vertical, get_attribute(n, "aria-orientation") != "horizontal")
	case .Tablist, .Toolbar, .Menubar: flag(&a, .Vertical, get_attribute(n, "aria-orientation") == "vertical")
	case .Button, .Link, .Checkbox, .Radio, .Switch, .Tab, .Option, .Treeitem, .Menuitem, .Menuitemcheckbox, .Menuitemradio, .Combobox:
		flag(&a, .Pressable, !disabled)
	case .Row, .Listitem, .Img, .Generic, .Heading, .Gridcell, .Cell: flag(&a, .Pressable, !disabled && (is_tab_stop(n) || a.selected != .Undefined || has_click_listener(n)))
	}
	if role == .Row || role == .Treeitem {
		if index, ok := aria_int(n, "aria-rowindex"); ok do a.row = index - 1
	}
	if role == .Cell || role == .Gridcell || role == .Columnheader || role == .Rowheader {
		if index, ok := aria_int(n, "aria-colindex"); ok do a.column = index - 1
		if row := accessible_parent(n); row != nil && row.kind == .Element {
			if a.column < 0 do for c in accessible_children(row) {
				a.column += 1
				if c == n do break
			}
			if index, ok := aria_int(row, "aria-rowindex"); ok do a.row = index - 1
			else if table := accessible_parent(row); table != nil do for r in rows_of(table) {
				a.row += 1
				if r == row do break
			}
		}
	}
	return
}

@(private = "file")
has_click_listener :: proc(n: ^Node) -> bool {
	if n.rare != nil do for l in n.rare.listeners do if l.type == .Click || l.type == .Mouse_Down || l.type == .Pointer_Down do return true
	return false
}

@(private = "file")
string_of :: proc(n: ^Node, what: gfx.Accessible_String, allocator := context.temp_allocator) -> string {
	if n.kind == .Text do return strings.clone(strings.trim_space(readable_text(n.text)), allocator) if what == .Value || what == .Name else ""
	switch what {
	case .Name: return accessible_name(n, allocator)
	case .Description: return accessible_description(n, allocator)
	case .Value:
		if v, ok := get_attribute(n, "aria-valuetext"); ok && !takes_text(n) do return strings.clone(v, allocator)
		#partial switch role_of(n) {
		case .Combobox: return accessible_content(n, allocator)
		}
	case .Placeholder:
		if v, ok := get_attribute(n, "aria-placeholder"); ok do return strings.clone(v, allocator)
		return strings.clone(get_attribute(n, "placeholder"), allocator)
	case .Role_Description: return strings.clone(get_attribute(n, "aria-roledescription"), allocator)
	case .Keys: return strings.clone(get_attribute(n, "aria-keyshortcuts"), allocator)
	case .Identifier: return strings.clone(atom_string(n.id), allocator)
	case .Url: return strings.clone(get_attribute(n, "href"), allocator) if role_of(n) == .Link else ""
	}
	return ""
}

// ---- relations ----

@(private = "file")
rows_of :: proc(n: ^Node) -> []^Node {
	out := make([dynamic]^Node, 0, 32, context.temp_allocator)
	for c in accessible_children(n) do if c.kind == .Element && is_row(role_of(c)) do append(&out, c)
	return out[:]
}

@(private = "file")
related :: proc(n: ^Node, relation: gfx.Accessible_Relation) -> []^Node {
	out := make([dynamic]^Node, 0, 8, context.temp_allocator)
	if n.kind != .Element do return nil
	switch relation {
	case .Children: return accessible_children(n)
	case .Rows: return rows_of(n)
	case .Selected:
		if takes_text(n) || role_of(n) == .Combobox {
			if item := active_descendant(n); item != nil do append(&out, item)
			break
		}
		for c in accessible_children(n) do if c.kind == .Element && (aria_bool(c, "aria-selected") == .True || role_of(c) == .Radio && aria_bool(c, "aria-checked") == .True) do append(&out, c)
	case .Cells:
		for c in accessible_children(n) do if c.kind == .Element do #partial switch role_of(c) {
		case .Cell, .Gridcell, .Columnheader, .Rowheader: append(&out, c)
		}
	case .Column_Headers:
		for r in rows_of(n) {
			for c in accessible_children(r) do if c.kind == .Element && role_of(c) == .Columnheader do append(&out, c)
			if len(out) > 0 do break
		}
	case .Disclosed_Rows, .Disclosing_Row:
		tree := accessible_parent(n)
		level := aria_int(n, "aria-level") or_break
		if tree == nil do break
		rows := rows_of(tree)
		at := slice.linear_search(rows, n) or_break
		if relation == .Disclosing_Row {
			#reverse for r in rows[:at] do if (aria_int(r, "aria-level") or_else 0) < level {
				append(&out, r)
				break
			}
		} else do for r in rows[at + 1:] {
			l := aria_int(r, "aria-level") or_else 0
			if l <= level do break
			if l == level + 1 do append(&out, r)
		}
	}
	return out[:]
}

// ---- actions ----

@(private = "file")
Pending_Action :: struct { id: Accessible_Id, action: gfx.Accessible_Action }

// Presses run in a later turn: they can open menus or dialogs, which would keep the client waiting.
@(private = "file")
act :: proc(n: ^Node, action: gfx.Accessible_Action) -> bool {
	el := n.kind == .Text ? flat_parent(n) : n
	switch action {
	case .Focus:
		if !is_focusable(el, false) do return false
		focus(el)
		return el.doc.focus == el
	case .Scroll_Into_View:
		scroll_into_view(el, .Nearest)
		return true
	case .Press, .Show_Menu, .Increment, .Decrement, .Cancel:
		if .Disabled in el.state || aria_bool(el, "aria-disabled") == .True do return false
		p := new(Pending_Action, heap())
		p^ = {id_of(el), action}
		base.set_timeout(0, p, proc(data: rawptr) {
			p := (^Pending_Action)(data)^
			free(data, heap())
			for a in trees do if n := a.nodes[p.id]; n != nil {
				if is_rendered(n) do perform(n, p.action)
				break
			}
		})
		return true
	}
	return false
}

@(private = "file")
perform :: proc(el: ^Element, action: gfx.Accessible_Action) {
	d := el.doc
	key :: proc(d: ^Document, name: string) {
		e := gfx.Key_Event{down = true, code = name, key = name}
		document_handle_event(d, e)
		e.down = false
		document_handle_event(d, e)
	}
	switch action {
	case .Increment, .Decrement:
		if is_focusable(el, false) do focus(el)
		key(d, action == .Increment ? "ArrowUp" : "ArrowDown")
	case .Cancel: key(d, "Escape")
	case .Press, .Show_Menu:
		// The mouse does it, as many widgets only listen to that; in the middle, unless something covers it.
		scroll_into_view(el, .Nearest)
		r := get_bounding_client_rect(el)
		x, y := r.x + r.w / 2, r.y + r.h / 2
		at := element_from_point(d, x, y)
		if at != nil && contains_composed(el, at) && accessible_nearest(at) == el {
			button: gfx.Mouse_Button = action == .Press ? .Left : .Right
			pos := gfx.Vec2{f32(x), f32(y)}
			document_handle_event(d, gfx.Mouse_Event{kind = .Move, pos = pos})
			document_handle_event(d, gfx.Mouse_Event{kind = .Down, pos = pos, button = button, buttons = {button}, clicks = 1})
			document_handle_event(d, gfx.Mouse_Event{kind = .Up, pos = pos, button = button, clicks = 1})
		} else if action == .Press do click(el)
		else {
			e := Event{type = .Contextmenu, client_x = x, client_y = y, button = 2}
			dispatch(el, &e)
			document_checkpoint(d)
		}
	case .Focus, .Scroll_Into_View:
	}
}

// ---- changes ----

// Something about `n` changed. Free of cost as long as nothing asked, and for nodes that no client knows.
accessible_changed :: proc(n: ^Node, event: gfx.Accessible_Event) {
	a := n.doc.accessibility
	if a == nil || n.accessible_id == 0 do return
	#reverse for c in a.changes do if c == {n.accessible_id, event} do return
	if len(a.changes) > 200 do return
	append(&a.changes, Accessible_Change{n.accessible_id, event})
	report_soon(a)
}

@(private)
report_soon :: proc(a: ^Accessibility) {
	if a.timer == 0 do a.timer = base.set_timeout(REPORT_DELAY, a, report)
}

@(private)
accessible_focus_moved :: proc(d: ^Document) {
	if d.accessibility != nil do report_soon(d.accessibility)
}

@(private)
accessible_attribute_changed :: proc(n: ^Node, name: Atom) {
	switch atom_string(name) {
	case "aria-selected":
		if n.accessible_id != 0 do for p := flat_parent(n); p != nil; p = flat_parent(p) do if p.accessible_id != 0 {
			accessible_changed(p, .Selected_Items)
			break
		}
	case "aria-checked", "aria-pressed": accessible_changed(n, .State)
	case "aria-expanded": accessible_changed(n, aria_bool(n, "aria-expanded") == .True ? .Expanded : .Collapsed)
	case "aria-valuenow", "aria-valuetext": accessible_changed(n, .Value)
	case "aria-label", "aria-labelledby":
		accessible_changed(n, .Name)
		accessible_live_change(n, n)
	case "aria-activedescendant": if n == n.doc.focus do report_soon(n.doc.accessibility)
	case "aria-hidden", "role": accessible_changed(n, .Layout)
	}
}

@(private)
accessible_children_changed :: proc(p: ^Node, added: []^Node) {
	n := p
	for n != nil && n.accessible_id == 0 {
		if n.kind == .Element && aria_bool(n, "aria-hidden") == .True do return // such as the lines of an editor
		n = flat_parent(n)
	}
	if n != nil && (n.kind != .Element || !hides_text(role_of(n))) do accessible_changed(n, .Layout)
	for c in added {
		accessible_live_change(p, c)
		// An alert that comes with its text
		find :: proc(n: ^Node, depth: int) {
			if n.kind != .Element || depth > 4 do return
			if v, ok := get_attribute(n, "role"); ok && (v == "alert" || v == "alertdialog") {
				if v == "alert" do accessible_live_change(n, n)
				return
			}
			for c := n.first; c != nil; c = c.next do find(c, depth + 1)
		}
		find(c, 0)
	}
}

// `part` below or at `n` has a new text: queues it if a live region is around it.
@(private)
accessible_live_change :: proc(n, part: ^Node) {
	a := n.doc.accessibility
	for p := n; p != nil; p = flat_parent(p) {
		if p.kind != .Element do continue
		if aria_bool(p, "aria-hidden") == .True do return
		live, explicit := get_attribute(p, "aria-live")
		if explicit && live == "off" do return
		if !explicit do #partial switch role_of(p) {
		case .Alert, .Status, .Log:
		case: continue
		}
		// The nodes may be gone when the text is read out, so they get ids
		c := Live_Change{id_of(p), id_of(part)}
		for x in a.live do if x == c do return
		if len(a.live) < 100 do append(&a.live, c)
		report_soon(a)
		return
	}
}

@(private = "file")
report :: proc(data: rawptr) {
	a := (^Accessibility)(data)
	a.timer = 0
	d := a.doc
	d.busy += 1
	defer {
		d.busy -= 1
		graveyard_sweep(d)
	}
	layout_flush(d)
	send :: proc(d: ^Document, id: Accessible_Id, event: gfx.Accessible_Event) {
		if d.host.accessible_event != nil do d.host.accessible_event(d.host.data, id, event)
	}
	changes := slice.clone(a.changes[:], context.temp_allocator)
	clear(&a.changes)
	focus := accessible_focus(d)
	focus_id := id_of(focus)
	for c in changes do if n := node_of(d, c.id); n != nil && accessible_nearest(n) == n do send(d, c.id, c.event)
	if !d.window_focused do a.focus = 0
	else if focus_id != a.focus {
		a.focus = focus_id
		send(d, focus_id, .Focus)
	}
	// Suggestions: the text field keeps the focus, so the item has to be read out
	item: ^Element
	if d.focus != nil && takes_text(d.focus) do item = active_descendant(d.focus)
	if item != a.item {
		a.item = item
		if item != nil {
			id_of(item)
			send(d, id_of(accessible_nearest(d.focus)), .Selected_Items)
			announce(d, accessible_name(item), true)
		}
	}

	live := slice.clone(a.live[:], context.temp_allocator)
	clear(&a.live)
	said := make([dynamic]string, 0, 4, context.temp_allocator)
	for c in live {
		region, part := node_of(d, c.region), node_of(d, c.part)
		if region == nil || part == nil && accessible_content(region) == "" do continue
		politeness := get_attribute(region, "aria-live")
		role := role_of(region)
		atomic := aria_bool(region, "aria-atomic")
		whole := atomic == .True || atomic == .Undefined && (role == .Alert || role == .Status)
		text: string
		if whole || part == nil || part == region {
			text = accessible_content(region)
			if text == "" do text = accessible_name(region)
		} else do text = accessible_content(part)
		if text == "" || slice.contains(said[:], text) do continue
		append(&said, text)
		announce(d, text, politeness == "assertive" || politeness == "" && role == .Alert)
	}
}
