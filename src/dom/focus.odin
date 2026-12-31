// Focus, tab order and window activation.
package dom

import "core:slice"
import "core:strconv"

// Whether the element can take the focus. `sequential`: also reachable with Tab.
is_focusable :: proc(el: ^Element, sequential: bool) -> bool {
	if el == nil || el.kind != .Element || .Destroyed in el.flags || .Disabled in el.state do return false
	index, has := tab_index_attr(el)
	native := false
	switch atom_string(el.tag) {
	case "button", "input", "textarea", "summary": native = true
	case "a": native = has_attribute(el, "href")
	}
	if !native && !has && !has_attribute(el, "contenteditable") do return false
	if native && el.rare != nil && el.rare.control != nil && el.rare.control.kind == .Hidden do return false
	if has && index < 0 && sequential do return false
	return can_show_focus(el)
}

@(private = "file")
tab_index_attr :: proc(el: ^Element) -> (int, bool) {
	v, ok := get_attribute(el, "tabindex")
	if !ok do return 0, false
	return strconv.parse_int(v, 10)
}

// el.tabIndex
tab_index :: proc(el: ^Element) -> int {
	if i, ok := tab_index_attr(el); ok do return i
	return is_focusable(el, true) ? 0 : -1
}

@(private = "file")
can_show_focus :: proc(el: ^Element) -> bool {
	style_flush(el.doc)
	if el.style == nil || el.style.visibility != .Visible do return false
	for p := el; p != nil; p = flat_parent(p) {
		if p.kind == .Document do return true
		if p.kind != .Element do continue
		if p.style == nil || p.style.display == .None || el.doc.has_inert && has_attribute(p, "inert") do return false
	}
	return false
}

// el.focus({preventScroll}). No effect when the element cannot be focused.
focus :: proc(el: ^Element, prevent_scroll := false) {
	if !is_focusable(el, false) do return
	focus_element(el, el.doc.focus_visible, !prevent_scroll)
	checkpoint(el.doc)
}

// el.blur()
blur :: proc(el: ^Element) {
	if el.doc.focus != el do return
	focus_element(nil, false, false, el.doc)
	checkpoint(el.doc)
}

// document.activeElement, looking into shadow trees. nil when nothing has the focus.
active_element :: proc(d: ^Document) -> ^Element {return d.focus}

// document.activeElement or shadowRoot.activeElement: the element of that tree which has or contains the focus.
active_element_in :: proc(root: ^Node) -> ^Element {
	for n := root.doc.focus; n != nil; {
		r := root_node(n)
		if r == root do return n
		if r.kind != .Shadow_Root do return nil
		n = r.rare.host
	}
	return nil
}

@(private = "file")
set_focus_states :: proc(el: ^Element, on, visible: bool) {
	set_state(el, .Focus, on)
	set_state(el, .Focus_Visible, on && visible)
	for p := el; p != nil; p = flat_parent(p) do if p.kind == .Element do set_state(p, .Focus_Within, on)
}

// Clears the focus without events.
@(private)
focus_forget :: proc(d: ^Document) {
	el := d.focus
	if el == nil do return
	d.focus = nil
	d.composing = false
	d.composition_target = nil
	if .Destroyed not_in el.flags do set_focus_states(el, false, false)
	control_focus_changed(el, false)
	accessible_focus_moved(d)
}

@(private)
focus_element :: proc(el: ^Element, visible, scroll: bool, doc: ^Document = nil) {
	d := el != nil ? el.doc : doc
	old := d.focus
	if old == el do return
	if old != nil {
		if d.composing && d.host.cancel_composition != nil do d.host.cancel_composition(d.host.data)
		focus_forget(d)
		send :: proc(n: ^Node, t: Event_Type, related: ^Node) {
			if .Destroyed in n.flags do return
			e := Event{type = t, related_target = related}
			dispatch(n, &e)
		}
		if d.window_focused {
			control_commit_change(old)
			send(old, .Blur, el)
			send(old, .Focusout, el)
		}
		if d.focus != nil || el == nil || .Destroyed in el.flags do return // a listener moved the focus
	}
	d.focus = el
	accessible_focus_moved(d)
	keyboard := visible || el.rare != nil && el.rare.control != nil
	set_focus_states(el, d.window_focused, keyboard)
	control_focus_changed(el, true)
	if scroll do scroll_into_view(el, .Nearest, .Nearest)
	if d.window_focused {
		e := Event{type = .Focus, related_target = old != nil && .Destroyed not_in old.flags ? old : nil}
		dispatch(el, &e)
		if d.focus == el {
			i := Event{type = .Focusin, related_target = old != nil && .Destroyed not_in old.flags ? old : nil}
			dispatch(el, &i)
		}
	}
	request_frame(d)
}

// The window became active or inactive: the focused element keeps its place but loses :focus.
@(private)
window_focus_changed :: proc(d: ^Document, focused: bool) {
	if d.window_focused == focused do return
	d.window_focused = focused
	accessible_focus_moved(d)
	el := d.focus
	if el != nil {
		set_focus_states(el, focused, focused && (.Focus_Visible in el.state || d.focus_visible || el.rare != nil && el.rare.control != nil))
		control_focus_changed(el, focused)
		e := Event{type = focused ? .Focus : .Blur}
		dispatch(el, &e)
		if .Destroyed not_in el.flags {
			i := Event{type = focused ? .Focusin : .Focusout}
			dispatch(el, &i)
		}
	}
	w := Event{type = focused ? .Focus : .Blur}
	dispatch(d.window, &w)
	if !focused {
		d.mouse.inside = false
		set_hover(d, nil)
	}
}

// document.hasFocus()
has_focus :: proc(d: ^Document) -> bool {return d.window_focused}

// All elements reachable with Tab below `root`, in order.
tabbable_elements :: proc(root: ^Node, allocator := context.temp_allocator) -> []^Element {
	Entry :: struct { n: ^Element, index: int }
	list := make([dynamic]Entry, 0, 32, context.temp_allocator)
	walk :: proc(n: ^Node, list: ^[dynamic]Entry) {
		it := flat_iter(n)
		for c in flat_next(&it) do if c.kind == .Element && .Generated not_in c.flags {
			if c.style == nil || c.style.display == .None do continue
			if is_focusable(c, true) {
				i, _ := tab_index_attr(c)
				append(list, Entry{c, i})
			}
			walk(c, list)
		}
	}
	style_flush(root.doc)
	walk(root, &list)
	// Positive values come first, in ascending order.
	slice.stable_sort_by(list[:], proc(a, b: Entry) -> bool {return (a.index > 0 ? a.index : max(int)) < (b.index > 0 ? b.index : max(int))})
	out := make([]^Element, len(list), allocator)
	for e, i in list do out[i] = e.n
	return out
}

// Tab and Shift+Tab. Wraps around.
focus_next :: proc(d: ^Document, backwards: bool) -> bool {
	list := tabbable_elements(d.root)
	if len(list) == 0 do return false
	at := -1
	if d.focus != nil {
		if i, ok := slice.linear_search(list, d.focus); ok do at = i
		else {
			// The focus is on something Tab cannot reach: continue from its place in the tree.
			for n, k in list do if compare_position(d.focus, n) < 0 {
				at = backwards ? k : k - 1
				break
			}
		}
	}
	n := len(list)
	i := backwards ? (at <= 0 ? n - 1 : at - 1) : (at + 1) % n
	focus_element(list[i], true, true)
	if list[i].rare != nil && list[i].rare.control != nil do control_select_all_if_input(list[i])
	return true
}
