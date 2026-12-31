// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/{browser/debugHover,browser/debugEditorContribution,
// common/debugUtils}.ts (MIT).
// The hover that shows the value of the expression under the pointer while the program stands still. Holding Option shows the hover of the
// language instead.
package wb_debug

import "core:strings"
import "core:unicode"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:editor_contrib"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

@(private)
Hover :: struct {
	node:       ^dom.Element, // retained
	value:      ^dom.Element,
	complex:    ^dom.Element,
	title:      ^dom.Element,
	host:       ^dom.Element, // of the tree
	tree:       ^Debug_Tree,
	items:      [dynamic]Handle,
	widget:     eb.Content_Widget,
	added:      bool,
	visible:    bool,
	focus:      bool, // when it shows
	id:         string, // owned
	expression: ^Expression, // evaluated or looked up
	owned:      bool, // the expression belongs to the hover
	name:       string, // what is wanted, owned
	path:       []string, // below the scopes, when the adapter does not evaluate for hovers; owned
	range:      ec.Range, // of the expression
	position:   ec.Position,
	mark:       eb.Editor_Decorations_Collection,
	timer:      base.Timer, // before it shows
	hide_timer: base.Timer,
	refresh_timer: base.Timer,
	wanted:     ec.Position, // by the timer
	locked:     bool, // the hover of the language is off
	alt:        bool,
	mouse_down: bool,
}

@(private)
hover_start :: proc(e: ^Editor_Debug) {
	h := &e.hover
	h.items.allocator = heap()
	h.mark.editor = e.editor
	h.id = wb.sh_clone("debug.hoverWidget")
	editor := e.editor
	base.store_add(&e.store, base.subscribe(&editor.on_mouse_down, e, proc(data: rawptr, event: eb.Editor_Mouse_Event) {
		e := (^Editor_Debug)(data)
		e.hover.mouse_down = true
		if id, ok := event.target.detail.(eb.Mouse_Target_Widget_Id); ok && event.target.type == .Content_Widget && string(id) == e.hover.id do return
		hover_hide(e)
	}))
	base.store_add(&e.store, base.subscribe(&editor.on_mouse_up, e, proc(data: rawptr, _: eb.Editor_Mouse_Event) {(^Editor_Debug)(data).hover.mouse_down = false}))
	base.store_add(&e.store, base.subscribe(&editor.on_mouse_move, e, on_mouse_move))
	base.store_add(&e.store, base.subscribe(&editor.on_mouse_leave, e, proc(data: rawptr, event: eb.Partial_Editor_Mouse_Event) {
		e := (^Editor_Debug)(data)
		wb.sh_clear_timer(&e.hover.timer)
		if e.hover.visible && !inside(e.hover.node, event.event.posx, event.event.posy) do hide_later(e)
	}))
	base.store_add(&e.store, base.subscribe(&editor.on_did_scroll_change, e, proc(data: rawptr, _: ec.Scroll_Event) {hover_hide((^Editor_Debug)(data))}))
	base.store_add(&e.store, base.subscribe(&editor.on_key_down, e, proc(data: rawptr, event: ^base_ui.Standard_Keyboard_Event) {
		e := (^Editor_Debug)(data)
		if event.key_code == .Alt do return
		// Copying and the like must not close it
		if event.key_code != .Ctrl && event.key_code != .Meta && event.key_code != .Shift do hover_hide(e)
	}))
	root := e.d.w.doc.html
	wb.sh_listen(&e.store, root, .Key_Down, e, proc(data: rawptr, event: ^dom.Event) {
		e := (^Editor_Debug)(data)
		if event.key != "Alt" || e.hover.alt || editor_frame(e) == nil do return
		e.hover.alt = true
		was_visible, position := e.hover.visible, e.hover.position
		hover_hide(e)
		hover_follow(e)
		if was_visible do language_hover(e, position, false)
	}, true)
	wb.sh_listen(&e.store, root, .Key_Up, e, proc(data: rawptr, event: ^dom.Event) {
		e := (^Editor_Debug)(data)
		if event.key != "Alt" || !e.hover.alt do return
		e.hover.alt = false
		hover_follow(e)
	}, true)
	base.store_add(&e.store, base.subscribe(&editor.on_did_change_configuration, e, proc(data: rawptr, _: ec.Configuration_Changed_Event) {
		// The settings of the editor were applied again
		e := (^Editor_Debug)(data)
		if e.hover.locked && eb.code_editor_get_options(e.editor).hover.enabled != .Off do lock(e, true)
	}))
	base.store_add(&e.store, base.subscribe(&e.d.on_did_change, e, proc(data: rawptr, c: Change) {
		e := (^Editor_Debug)(data)
		if e.hover.expression == nil && e.hover.path == nil do return
		if c.kinds & {.Variables, .Console} != {} do refresh_later(e)
	}))
}

@(private)
hover_stop :: proc(e: ^Editor_Debug) {
	h := &e.hover
	hover_hide(e)
	eb.code_editor_decorations_collection_destroy(&h.mark)
	if h.added do eb.code_editor_remove_content_widget(e.editor, &h.widget)
	debug_tree_destroy(h.tree)
	wb.sh_release(cast(^^dom.Node)&h.node)
	delete(h.items)
	wb.sh_drop(h.id)
}

// While the frame is in this editor, the hover of the language would cover ours.
@(private)
hover_follow :: proc(e: ^Editor_Debug) {
	f := editor_frame(e)
	if f == nil {
		hover_hide(e)
		e.hover.alt = false
	} else if e.hover.visible && e.hover.expression != nil && e.hover.expression.frame != 0 && e.hover.expression.frame != f.handle do hover_hide(e)
	wanted := f != nil && !e.hover.alt
	if wanted != e.hover.locked do lock(e, wanted)
}

@(private = "file")
lock :: proc(e: ^Editor_Debug, off: bool) {
	if off {
		if c := editor_contrib.content_hover_controller_get(e.editor); c != nil do editor_contrib.content_hover_controller_hide_content_hover(c)
	}
	e.hover.locked = off
	options: ec.Editor_Options
	hover := base.js_object_create(context.temp_allocator)
	enabled := wb.sh_string(e.d.w, "editor.hover.enabled", "on")
	base.js_object_set(hover, "enabled", base.js_string("off" if off else enabled, context.temp_allocator))
	for name in ([?]string{"delay", "sticky", "hidingDelay", "above"}) {
		value := platform.configuration_service_get_value(e.d.w.services.configuration, strings.concatenate({"editor.hover.", name}, context.temp_allocator))
		if value != nil do base.js_object_set(hover, name, base.js_value_clone(value, context.temp_allocator))
	}
	options.values[.Hover] = hover
	eb.code_editor_update_options(e.editor, &options)
}

@(private = "file")
language_hover :: proc(e: ^Editor_Debug, p: ec.Position, focus: bool) {
	c := editor_contrib.content_hover_controller_get(e.editor)
	if c == nil do return
	lock(e, false)
	editor_contrib.content_hover_controller_show_content_hover(c, {p.line_number, p.column, p.line_number, p.column}, .Immediate, .Mouse, focus)
}

@(private = "file")
inside :: proc(el: ^dom.Element, x, y: f64) -> bool {
	if el == nil do return false
	r := dom.get_bounding_client_rect(el)
	return x >= r.x && x <= r.x + r.w && y >= r.y && y <= r.y + r.h
}

@(private = "file")
hide_later :: proc(e: ^Editor_Debug) {
	if e.hover.hide_timer != {} do return
	e.hover.hide_timer = base.set_timeout(f64(max(eb.code_editor_get_options(e.editor).hover.hiding_delay, 100)), e, proc(data: rawptr) {
		e := (^Editor_Debug)(data)
		e.hover.hide_timer = {}
		hover_hide(e)
	})
}

@(private = "file")
on_mouse_move :: proc(data: rawptr, event: eb.Editor_Mouse_Event) {
	e := (^Editor_Debug)(data)
	h := &e.hover
	if h.mouse_down || h.alt || editor_frame(e) == nil || debug_state(e.d) != .Stopped do return
	if h.visible && inside(h.node, event.event.posx, event.event.posy) {
		wb.sh_clear_timer(&h.hide_timer)
		wb.sh_clear_timer(&h.timer)
		return
	}
	// Coming back from the hover of the language
	if !h.locked do lock(e, true)
	range, ok := event.target.range.?
	position, has_position := event.target.position.?
	if event.target.type != .Content_Text || !ok || !has_position {
		wb.sh_clear_timer(&h.timer)
		if h.visible do hide_later(e)
		return
	}
	if h.visible && ec.range_contains_position(h.range, position) {
		wb.sh_clear_timer(&h.hide_timer)
		return
	}
	if h.visible do hide_later(e)
	if h.timer != {} && h.wanted == position do return
	wb.sh_clear_timer(&h.timer)
	h.wanted = position
	_ = range
	delay := f64(eb.code_editor_get_options(e.editor).hover.delay) * 2
	h.timer = base.set_timeout(delay, e, proc(data: rawptr) {
		e := (^Editor_Debug)(data)
		e.hover.timer = {}
		hover_show(e, e.hover.wanted, false)
	})
}

// The expression at a column, as [start, end) of the line.
@(private)
expression_at_column :: proc(line: string16, column: int) -> (start, end: int) {
	units := transmute([]u16)line
	at := column - 1
	breaks :: proc(units: []u16, i: int) -> bool {
		switch units[i] {
		case '-': return !(i + 1 < len(units) && units[i + 1] == '>')
		case '>': return !(i > 0 && units[i - 1] == '-')
		case '(', ')', '[', ']', '{', '}', '<', '+', '/', '%', '~', '#', '^', ';', '=', '|', ',', '`', '!', ' ', '\t', '\r', '\n', 0xa0: return true
		}
		return false
	}
	is_word :: proc(c: u16) -> bool {
		return (c >= '0' && c <= '9') || c == '_' || (c >= 0xd800 && c < 0xe000) || unicode.is_letter(rune(c)) || c == '$'
	}
	if at < 0 || at >= len(units) || breaks(units, at) do return
	start, end = at, at
	for start > 0 && !breaks(units, start - 1) do start -= 1
	for end < len(units) && !breaks(units, end) do end += 1
	// "...rest"
	if end - start > 3 && units[start] == '.' && units[start + 1] == '.' && units[start + 2] == '.' do start += 3
	for start < end && (units[start] == '*' || units[start] == '&') do start += 1
	// Not further than the word under the pointer
	word := max(at, start)
	for word < end && !is_word(units[word]) do word += 1
	for word < end && is_word(units[word]) do word += 1
	end = word
	if end <= start do return 0, 0
	return
}

// Shows the value at a place, or the hover of the language when there is none.
@(private)
hover_show :: proc(e: ^Editor_Debug, position: ec.Position, focus: bool) {
	h := &e.hover
	d := e.d
	f := editor_frame(e)
	model := eb.code_editor_get_model(e.editor)
	s := focused_session(d)
	if f == nil || model == nil || s == nil || position.line_number > ec.text_model_get_line_count(model) {
		language_hover(e, position, focus)
		return
	}
	line := ec.text_model_get_line_content(model, position.line_number)
	start, end := expression_at_column(line, position.column)
	if start == end {
		hover_hide(e)
		if focus do language_hover(e, position, focus)
		return
	}
	range := ec.Range{position.line_number, start + 1, position.line_number, end + 1}
	if h.visible && h.range == range do return
	hover_hide(e)
	h.range, h.position, h.focus = range, position, focus
	h.name = wb.sh_clone(base.utf16_to_string(string16((transmute([]u16)line)[start:end]), context.temp_allocator))
	if s.caps.supports_evaluate_for_hovers {
		h.expression = expression_create(d, .Result, h.name, s.handle)
		h.owned = true
		expression_evaluate(h.expression, s, f, "hover", position)
		return
	}
	// The names of the path, one below the other in the scopes
	parts := make([dynamic]string, heap())
	dotted, _ := strings.replace_all(h.name, "->", ".", context.temp_allocator)
	for part in strings.split(dotted, ".", context.temp_allocator) do if text := strings.trim_space(part); text != "" do append(&parts, wb.sh_clone(text))
	h.path = parts[:]
	refresh_later(e)
}

@(private)
hover_hide :: proc(e: ^Editor_Debug) {
	h := &e.hover
	wb.sh_clear_timer(&h.timer)
	wb.sh_clear_timer(&h.hide_timer)
	wb.sh_clear_timer(&h.refresh_timer)
	if h.expression != nil && h.owned do expression_destroy(h.expression)
	h.expression, h.owned = nil, false
	wb.sh_drop(h.name)
	h.name = ""
	for part in h.path do wb.sh_drop(part)
	delete(h.path, heap())
	h.path = nil
	if !h.visible do return
	h.visible = false
	e.busy = true
	eb.editor_decorations_collection_clear(&h.mark)
	e.busy = false
	focused := h.node != nil && dom.contains(h.node, dom.active_element(e.d.w.doc))
	eb.code_editor_layout_content_widget(e.editor, &h.widget)
	if focused do eb.code_editor_focus(e.editor)
}

@(private = "file")
refresh_later :: proc(e: ^Editor_Debug) {
	if e.hover.refresh_timer != {} do return
	e.hover.refresh_timer = base.set_timeout(0, e, proc(data: rawptr) {
		e := (^Editor_Debug)(data)
		e.hover.refresh_timer = {}
		refresh(e)
	})
}

// The variable with this path. `waiting` while children are on their way.
@(private = "file")
find :: proc(f: ^Frame, path: []string) -> (out: ^Expression, waiting: bool) {
	scopes := frame_scopes_at(f, f.range)
	if f.scopes.load == .Loading do return nil, true
	for scope in scopes {
		at := scope
		for name, i in path {
			expression_load(at)
			if at.load == .Loading do return nil, true
			next: ^Expression
			for c in at.children do if c.kind == .Variable && c.name == name {
				next = c
				break
			}
			if next == nil do break
			at = next
			if i == len(path) - 1 do return at, false
		}
	}
	return nil, false
}

@(private = "file")
refresh :: proc(e: ^Editor_Debug) {
	h := &e.hover
	f := editor_frame(e)
	if f == nil {
		hover_hide(e)
		return
	}
	if h.path != nil {
		waiting: bool
		h.expression, waiting = find(f, h.path)
		if waiting do return
	}
	x := h.expression
	if x != nil && x.busy do return
	if x == nil || !x.available {
		position, focus := h.position, h.focus
		hover_hide(e)
		// The language may know more about it
		language_hover(e, position, focus)
		return
	}
	if h.node == nil do build(e)
	has := expression_has_children(x)
	wb.sh_show(h.value, !has)
	wb.sh_show(h.complex, has)
	if has {
		dom.clear_children(h.title)
		value := wb.sh_append(h.title, strings.concatenate({"value", VALUE_CLASSES[value_style(x)]}, context.temp_allocator), "span")
		dom.set_text_utf8(value, one_line(x.value, 500))
		expression_load(x)
		if h.tree == nil do make_tree(e)
		nodes := make([dynamic]Tree_Node, context.temp_allocator)
		items := make([dynamic]Handle, context.temp_allocator)
		expression_nodes(h.tree, &nodes, &items, x, -1)
		if x.load == .Loading && len(nodes) == 0 do return
		clear(&h.items)
		append(&h.items, ..items[:])
		rows := clamp(len(nodes), 1, 15)
		dom.style_set_px(h.host, .Height, f64(rows) * 22)
		debug_tree_set(h.tree, nodes[:])
		debug_tree_refresh(h.tree)
	} else {
		dom.clear_children(h.value)
		value := wb.sh_append(h.value, strings.concatenate({"value", VALUE_CLASSES[value_style(x)]}, context.temp_allocator), "span")
		dom.set_text_utf8(value, clipped(x.value, 20_000))
	}
	first := !h.visible
	h.visible = true
	if !h.added {
		h.added = true
		eb.code_editor_add_content_widget(e.editor, &h.widget)
	} else do eb.code_editor_layout_content_widget(e.editor, &h.widget)
	if !first do return
	o := ec.model_decoration_options_create_dynamic({description = "debug-hover-highlight", class_name = "hoverHighlight"})
	e.busy = true
	eb.editor_decorations_collection_set(&h.mark, {{h.range, o}})
	e.busy = false
	ec.model_decoration_options_release(o)
	if h.focus {
		eb.code_editor_render(e.editor)
		if has do debug_tree_focus(h.tree)
		else do dom.focus(h.value)
	}
}

@(private = "file")
ABOVE_OR_BELOW := [?]eb.Content_Widget_Position_Preference{.Above, .Below}

@(private = "file")
build :: proc(e: ^Editor_Debug) {
	h := &e.hover
	h.node = wb.sh_element(e.d.w.doc, "debug-hover-widget")
	eb.code_editor_apply_font_info(e.editor, h.node)
	h.complex = wb.sh_append(h.node, "complex-value")
	h.title = wb.sh_append(h.complex, "title")
	h.host = wb.sh_append(h.complex, "debug-hover-tree")
	tip := wb.sh_append(h.complex, "tip")
	dom.set_text_utf8(tip, "Hold Option key to switch to editor language hover")
	h.value = wb.sh_append(h.node, "simple-value")
	dom.set_attribute(h.value, "tabindex", "0")
	dom.set_attribute(h.value, "role", "tooltip")
	wb.sh_listen(&e.store, h.node, .Key_Down, e, proc(data: rawptr, event: ^dom.Event) {
		if event.key != "Escape" do return
		dom.prevent_default(event)
		dom.stop_propagation(event)
		hover_hide((^Editor_Debug)(data))
	})
	wb.sh_listen(&e.store, h.node, .Mouse_Leave, e, proc(data: rawptr, _: ^dom.Event) {
		e := (^Editor_Debug)(data)
		if e.hover.visible && !dom.contains(e.hover.node, dom.active_element(e.d.w.doc)) do hide_later(e)
	})
	wb.sh_listen(&e.store, h.node, .Mouse_Enter, e, proc(data: rawptr, _: ^dom.Event) {wb.sh_clear_timer(&(^Editor_Debug)(data).hover.hide_timer)})
	h.widget = {
		data = e, allow_editor_overflow = true,
		get_id = proc(data: rawptr) -> string {return (^Editor_Debug)(data).hover.id},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (^Editor_Debug)(data).hover.node},
		get_position = proc(data: rawptr) -> Maybe(eb.Content_Widget_Position) {
			h := &(^Editor_Debug)(data).hover
			if !h.visible do return nil
			return eb.Content_Widget_Position{position = h.position, secondary_position = ec.Position{h.range.start_line_number, h.range.start_column}, preference = ABOVE_OR_BELOW[:]}
		},
	}
}

@(private = "file")
make_tree :: proc(e: ^Editor_Debug) {
	at :: proc(data: rawptr, node: int) -> ^Expression {
		h := &(^Editor_Debug)(data).hover
		if node < 0 || node >= len(h.tree.nodes) do return nil
		return get_expression(h.items[h.tree.nodes[node].item])
	}
	e.hover.tree = debug_tree_create(e.d.w, e.hover.host, {
		label = "Debug Hover",
		data = e,
		fill = proc(data: rawptr, node: int, content: ^dom.Element) {
			if x := at(data, node); x != nil do expression_fill(content, x)
		},
		tooltip = proc(data: rawptr, node: int) -> string {
			x := at(data, node)
			return expression_tooltip(x) if x != nil else ""
		},
		on_activate = proc(data: rawptr, node: int, event: trees.Activation_Event) {
			if x := at(data, node); x != nil && x.lazy && event.kind == .Click do expression_evaluate_lazy(x)
		},
		on_toggle = proc(data: rawptr, node: int, open: bool) {
			x := at(data, node)
			if x == nil || !open do return
			expression_load(x)
			refresh_later((^Editor_Debug)(data))
		},
		on_menu = proc(data: rawptr, node: int, anchor: base_ui.Context_Menu_Anchor) {
			e := (^Editor_Debug)(data)
			x := at(data, node)
			if x != nil && x.kind == .Variable do value_menu(e.d, x, platform.MENU_DEBUG_HOVER_CONTEXT, e.editor.context_key_service, anchor)
			debug_tree_close_menu(e.hover.tree)
		},
	})
}
