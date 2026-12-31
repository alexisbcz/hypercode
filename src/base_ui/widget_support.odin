// Ported from vscode/src/vs/base/browser/dom.ts (MIT): idioms shared by the widgets, next to those in dom.odin.
package base_ui

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"

@(private)
w_new :: proc($T: typeid) -> ^T {return new(T, ui_heap())}

@(private)
w_clone :: proc(s: string) -> string {return strings.clone(s, ui_heap())}

@(private)
w_delete :: proc(s: string) {delete(s, ui_heap())}

// Replaces an owned string.
@(private)
w_assign :: proc(dst: ^string, s: string) {
	old := dst^
	dst^ = w_clone(s)
	w_delete(old)
}

// Frees after the running callbacks have returned. A widget may be destroyed by its own listener (an action that closes its
// menu), so `_destroy` ends everything at once but releases the struct with this.
@(private)
w_free_later :: proc(p: rawptr) {
	base.queue_microtask(p, proc(data: rawptr) {free(data, ui_heap())})
}

@(private)
w_utf16 :: proc(s: string) -> string16 {return base.string_to_utf16(s, context.temp_allocator)}

@(private)
w_utf8 :: proc(s: string16) -> string {return base.utf16_to_string(s, context.temp_allocator)}

@(private)
w_set_tab_index :: proc(el: ^dom.Element, index: int) {
	dom.set_attribute(el, "tabindex", fmt.tprint(index))
}

// Sets the property, or removes it when the value is empty.
@(private)
w_style :: proc(el: ^dom.Element, prop: dom.Prop, value: string) {
	if value == "" do dom.style_remove(el, prop)
	else do dom.style_set(el, prop, value)
}

// Sets the attribute, or removes it when the value is empty.
@(private)
w_attr :: proc(el: ^dom.Element, name, value: string) {
	if value == "" do dom.remove_attribute(el, name)
	else do dom.set_attribute(el, name, value)
}

@(private)
w_bool_attr :: proc(el: ^dom.Element, name: string, on: bool) {
	if on do dom.set_attribute(el, name, "")
	else do dom.remove_attribute(el, name)
}

// Text, Markdown or an element kept by a widget: strings are copied, an element is retained.
@(private)
w_content_clone :: proc(content: Hover_Content) -> Hover_Content {
	switch c in content {
	case string: return w_clone(c)
	case base.Markdown_String: return base.markdown_string_clone(c, ui_heap())
	case ^dom.Element: return dom.node_retain(c)
	}
	return nil
}

@(private)
w_content_destroy :: proc(content: ^Hover_Content) {
	old := content^
	content^ = nil
	switch &c in old {
	case string: w_delete(c)
	case base.Markdown_String: base.markdown_string_destroy(&c)
	case ^dom.Element: dom.node_release(c)
	}
}

// A list of actions, or a callback that makes it. Everything is borrowed.
Action_Provider :: struct {
	data:        rawptr,
	get_actions: proc(data: rawptr) -> []^base.Action,
}

Actions_Or_Provider :: union {
	[]^base.Action,
	Action_Provider,
}

resolve_actions :: proc(actions: Actions_Or_Provider) -> []^base.Action {
	switch a in actions {
	case []^base.Action: return a
	case Action_Provider: return a.get_actions(a.data) if a.get_actions != nil else nil
	}
	return nil
}

// A label: text or Markdown.
Label_Text :: union {
	string,
	base.Markdown_String,
}

@(private)
w_label_clone :: proc(label: Label_Text) -> Label_Text {
	switch l in label {
	case string: return w_clone(l)
	case base.Markdown_String: return base.markdown_string_clone(l, ui_heap())
	}
	return nil
}

@(private)
w_label_destroy :: proc(label: ^Label_Text) {
	old := label^
	label^ = nil
	switch &l in old {
	case string: w_delete(l)
	case base.Markdown_String: base.markdown_string_destroy(&l)
	}
}

@(private)
w_label_equal :: proc(a, b: Label_Text) -> bool {
	switch x in a {
	case string:
		y, ok := b.(string)
		return ok && x == y
	case base.Markdown_String:
		y, ok := b.(base.Markdown_String)
		return ok && base.markdown_string_equal(x, y)
	}
	return b == nil
}

@(private)
w_key :: proc(e: ^Standard_Keyboard_Event, code: base.Key_Code, mods: u32 = 0) -> bool {
	return standard_keyboard_event_equals(e, u32(code) | mods)
}

@(private)
w_append_text :: proc(parent: ^dom.Node, text: string) {
	if text != "" do dom.append_child(parent, dom.create_text(parent.doc, w_utf16(text)))
}

@(private)
w_append_icon :: proc(parent: ^dom.Node, icon: base.Theme_Icon) -> ^dom.Element {
	node := dom.create_element(parent.doc, "span")
	dom.add_class(node, base.theme_icon_as_class_name(icon, context.temp_allocator))
	dom.append_child(parent, node)
	return node
}

// renderLabelWithIcons: appends the text of a label with its `$(icon)` parts as icons; `\$(icon)` stays text. With `spans`,
// each text is trimmed and gets a <span>.
@(private)
w_append_label_with_icons :: proc(parent: ^dom.Node, text: string, spans := false) {
	put :: proc(parent: ^dom.Node, segment: string, spans: bool) {
		if !spans {
			w_append_text(parent, segment)
			return
		}
		trimmed := strings.trim_space(segment)
		if trimmed == "" do return
		span := dom.create_element(parent.doc, "span")
		dom.set_text_utf8(span, trimmed)
		dom.append_child(parent, span)
	}
	start, i := 0, 0
	for i < len(text) {
		escaped := text[i] == '\\'
		open := i + 1 if escaped else i
		close := strings.index_byte(text[open:], ')') if strings.has_prefix(text[open:], "$(") else -1
		icon: base.Theme_Icon
		ok := false
		if close >= 0 do icon, ok = base.theme_icon_from_string(text[open:open + close + 1])
		if !ok {
			i += 1
			continue
		}
		if start < i do put(parent, text[start:i], spans)
		i = open + close + 1
		if escaped do put(parent, text[open:i], spans)
		else do w_append_icon(parent, icon)
		start = i
	}
	if start < len(text) do put(parent, text[start:], spans)
}

// The state of one shown context menu. A widget can go away while its menu is open, and the menu still calls its delegate; so
// the delegate gets a session, whose `owner` is nil by then. The session ends in on_hide.
@(private)
Menu_Session :: struct {
	owner:   rawptr,
	list:    ^Menu_Sessions,
	next:    ^Menu_Session,
	actions: []^base.Action, // owned slice
	owned:   ^base.Action, // destroyed with the session
}

// The open menus of a widget.
@(private)
Menu_Sessions :: struct {
	first: ^Menu_Session,
}

@(private)
menu_session_begin :: proc(list: ^Menu_Sessions, owner: rawptr, actions: ..[]^base.Action) -> ^Menu_Session {
	s := w_new(Menu_Session)
	n := 0
	for a in actions do n += len(a)
	s^ = {owner = owner, list = list, next = list.first, actions = make([]^base.Action, n, ui_heap())}
	n = 0
	for a in actions do n += copy(s.actions[n:], a)
	list.first = s
	return s
}

@(private)
menu_session_end :: proc(s: ^Menu_Session) {
	if s.list != nil {
		for at := &s.list.first; at^ != nil; at = &at^.next do if at^ == s {
			at^ = s.next
			break
		}
	}
	if s.owned != nil do w_destroy_action_later(s.owned)
	delete(s.actions, ui_heap())
	w_free_later(s)
}

// Ends the tie to the widget. `owned` goes to the newest open menu, or away.
@(private)
menu_sessions_orphan :: proc(list: ^Menu_Sessions, owned: ^base.Action = nil) {
	newest := list.first
	for s := list.first; s != nil; {
		next := s.next
		s.owner, s.list, s.next = nil, nil, nil
		s = next
	}
	list.first = nil
	if owned == nil do return
	if newest != nil do newest.owned = owned
	else do w_destroy_action_later(owned)
}

// An action must outlive its run, which ends in a microtask.
@(private)
w_destroy_action_later :: proc(action: ^base.Action) {
	base.set_timeout(0, action, proc(data: rawptr) {base.action_destroy((^base.Action)(data))})
}
