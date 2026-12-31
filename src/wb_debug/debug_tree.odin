// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/baseDebugView.ts (MIT).
// The trees of the debug views: a list of nodes with ids, shown by package `trees`. The path of a row is made of numbers that stand for
// the ids, so the selection and the open rows survive when the list is replaced after each step. A node can be expandable before its
// children are known: the owner loads them when it opens.
package wb_debug

import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform_ui"
import "hc:theming"
import "hc:trees"
import wb "hc:workbench"

@(private)
Tree_Node :: struct {
	id:     string, // stable, unique in the tree; copied
	parent: int, // index of an earlier node, -1 for the root
	item:   int, // for the owner
	expandable: bool, // also without children
	open:   bool, // until the user decides
}

@(private)
Debug_Tree_Options :: struct {
	data:      rawptr,
	label:     string, // for screen readers, static
	actions:   proc(data: rawptr, node: int) -> []trees.Row_Action, // optional, as the following
	on_action: proc(data: rawptr, node: int, action: string),
	on_activate: proc(data: rawptr, node: int, event: trees.Activation_Event),
	tooltip:   proc(data: rawptr, node: int) -> string,
	icon:      proc(data: rawptr, node: int) -> trees.Remapped_Icon,
	on_select: proc(data: rawptr, node: int), // -1 = nothing
	on_menu:   proc(data: rawptr, node: int, anchor: base_ui.Context_Menu_Anchor), // call debug_tree_close_menu when it ends
	on_toggle: proc(data: rawptr, node: int, open: bool), // the user opened or closed a row
	fill:      proc(data: rawptr, node: int, content: ^dom.Element), // makes the content of a row
	css:       string,
	row_height: f64, // 0 = 22
}

@(private)
Debug_Tree :: struct {
	w:          ^wb.Workbench,
	options:    Debug_Tree_Options,
	tree:       ^trees.File_Tree,
	host:       ^dom.Element,
	nodes:      [dynamic]Tree_Node, // ids owned
	paths:      [dynamic]string, // owned
	children:   [dynamic]bool, // whether the node has some
	index:      map[string]int, // path -> node; the keys are those of `paths`
	numbers:    map[string]int, // id -> number; owned
	next:       int,
	toggled:    map[string]bool, // id -> open; owned. Others follow Tree_Node.open
	edit:       ^Tree_Edit, // the input over a row
	sorter:     trees.Rank_Sorter,
	updating:   bool,
	store:      base.Disposable_Store,
}

@(private)
debug_tree_create :: proc(w: ^wb.Workbench, parent: ^dom.Element, options: Debug_Tree_Options) -> ^Debug_Tree {
	context.allocator = heap()
	t := new(Debug_Tree)
	t.w, t.options = w, options
	t.index = make(map[string]int)
	t.numbers = make(map[string]int)
	t.toggled = make(map[string]bool)
	t.nodes.allocator, t.paths.allocator, t.children.allocator = heap(), heap(), heap()
	t.store.items.allocator = heap()
	t.sorter = {t, proc(data: rawptr, path: string) -> int {return (^Debug_Tree)(data).index[path] or_else max(int)}}
	o := trees.File_Tree_Options {
		sort = trees.rank_sort_comparator(&t.sorter),
		flatten_empty_directories = false,
		initial_expanded_paths = {},
		density = trees.Density_Keyword.Compact,
		on_selection_change = {t, on_selection},
		on_expanded_change = {t, on_expanded},
	}
	o.aria_label = options.label
	o.item_height = options.row_height if options.row_height != 0 else 22
	o.single_selection = true
	o.expand_on_chevron_only = false
	o.unsafe_css = strings.concatenate({ROW_CSS, options.css}, context.temp_allocator)
	if options.fill != nil {
		o.rows.data = t
		o.rows.create = proc(data: rawptr, content: ^dom.Element) -> rawptr {return content}
		o.rows.update = proc(data: rawptr, state: rawptr, content: ^dom.Element, row: ^trees.Visible_Row) -> bool {
			t := (^Debug_Tree)(data)
			dom.clear_children(content)
			if node, ok := debug_tree_row(t, row.path); ok do t.options.fill(t.options.data, node, content)
			return true
		}
		o.rows.destroy = proc(data: rawptr, state: rawptr) {}
		o.rows.actions = proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Action {
			t := (^Debug_Tree)(data)
			node, ok := debug_tree_row(t, row.path)
			return t.options.actions(t.options.data, node) if ok && t.options.actions != nil else nil
		}
		o.rows.on_action = proc(data: rawptr, row: ^trees.Visible_Row, action_id: string, button: ^dom.Element) {
			t := (^Debug_Tree)(data)
			if node, ok := debug_tree_row(t, row.path); ok && t.options.on_action != nil do t.options.on_action(t.options.data, node, action_id)
		}
		o.rows.on_activate = proc(data: rawptr, row: ^trees.Visible_Row, event: trees.Activation_Event) {
			t := (^Debug_Tree)(data)
			if node, ok := debug_tree_row(t, row.path); ok && t.options.on_activate != nil do t.options.on_activate(t.options.data, node, event)
		}
		o.rows.tooltip = proc(data: rawptr, row: ^trees.Visible_Row) -> string {
			t := (^Debug_Tree)(data)
			node, ok := debug_tree_row(t, row.path)
			return t.options.tooltip(t.options.data, node) if ok && t.options.tooltip != nil else ""
		}
		o.rows.icon = proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Remapped_Icon, bool) {
			t := (^Debug_Tree)(data)
			node, ok := debug_tree_row(t, row.path)
			return t.options.icon(t.options.data, node) if ok && t.options.icon != nil else {}, true
		}
	}
	if options.on_menu != nil {
		o.composition.context_menu = {
			data = t,
			enabled = true,
			on_open = proc(data: rawptr, item: trees.Context_Menu_Item, ctx: trees.Context_Menu_Open_Context) {
				t := (^Debug_Tree)(data)
				node, ok := debug_tree_row(t, item.path)
				if !ok {
					debug_tree_close_menu(t)
					return
				}
				r := ctx.anchor_rect
				t.options.on_menu(t.options.data, node, base.Anchor{x = r.x, y = r.y, width = r.w, height = r.h})
			},
		}
	}
	err: trees.Error
	t.tree, err = trees.file_tree_create(o, heap())
	if err != nil {
		// Only options that contradict each other can do this
		wb.sh_report(w, err)
		return t
	}
	t.host = trees.file_tree_render(t.tree, parent)
	dom.style_set(t.host, .Height, "100%")
	theme := wb.application_theme()
	if theme != nil do trees.apply_theme_to_tree(t.host, theme)
	base.store_add(&t.store, base.subscribe(&wb.application().themes.on_did_change, t, proc(data: rawptr, _: ^theming.Theme) {
		t := (^Debug_Tree)(data)
		if t.tree == nil || wb.application_theme() == nil do return
		trees.apply_theme_to_tree(t.host, wb.application_theme())
		trees.file_tree_refresh_rows(t.tree)
	}))
	return t
}

@(private)
debug_tree_destroy :: proc(t: ^Debug_Tree) {
	if t == nil do return
	context.allocator = heap()
	debug_tree_edit_end(t)
	base.store_destroy(&t.store)
	if t.tree != nil do trees.file_tree_destroy(t.tree)
	clear_nodes(t)
	delete(t.nodes)
	delete(t.paths)
	delete(t.children)
	delete(t.index)
	for id in t.numbers do delete(id)
	delete(t.numbers)
	for id in t.toggled do delete(id)
	delete(t.toggled)
	wb.sh_free_later(t)
}

@(private = "file")
clear_nodes :: proc(t: ^Debug_Tree) {
	clear(&t.index)
	for n in t.nodes do delete(n.id, heap())
	for p in t.paths do delete(p, heap())
	clear(&t.nodes)
	clear(&t.paths)
	clear(&t.children)
}

// The node of a row or path.
@(private)
debug_tree_row :: proc(t: ^Debug_Tree, path: string) -> (node: int, ok: bool) {
	return t.index[path]
}

// Replaces the rows. Parents come before their children; siblings show in the order of the list.
@(private)
debug_tree_set :: proc(t: ^Debug_Tree, nodes: []Tree_Node) {
	if t.tree == nil do return
	context.allocator = heap()
	// Ids of the past would pile up
	if len(t.numbers) > 4 * len(nodes) + 4096 {
		for id in t.numbers do delete(id)
		clear(&t.numbers)
		for id in t.toggled do delete(id)
		clear(&t.toggled)
	}
	clear_nodes(t)
	for n in nodes {
		append(&t.nodes, Tree_Node{strings.clone(n.id), n.parent, n.item, n.expandable, n.open})
		append(&t.children, n.expandable)
		if n.parent >= 0 do t.children[n.parent] = true
	}
	for n, i in t.nodes {
		number, known := t.numbers[n.id]
		if !known {
			number = t.next
			t.next += 1
			t.numbers[strings.clone(n.id)] = number
		}
		buf: [24]u8
		name := strconv.write_int(buf[:], i64(number), 10)
		path := strings.concatenate({t.paths[n.parent] if n.parent >= 0 else "", name, "/" if t.children[i] else ""})
		append(&t.paths, path)
		t.index[path] = i
	}
	open := make([dynamic]string, context.temp_allocator)
	for _, i in t.nodes do if t.children[i] && is_open(t, i) do append(&open, t.paths[i])
	// Only rows without children and empty folders are named; the others follow from their children
	leaves := make([dynamic]string, 0, len(t.paths), context.temp_allocator)
	has := make([]bool, len(t.nodes), context.temp_allocator)
	for n in t.nodes do if n.parent >= 0 do has[n.parent] = true
	for path, i in t.paths do if !has[i] do append(&leaves, path)
	t.updating = true
	err := trees.file_tree_controller_reset_paths(t.tree.controller, {paths = leaves[:], initial_expanded_paths = open[:]})
	t.updating = false
	if err != nil do wb.sh_report(t.w, err)
}

@(private = "file")
is_open :: proc(t: ^Debug_Tree, node: int) -> bool {
	return t.toggled[t.nodes[node].id] or_else t.nodes[node].open
}

@(private = "file")
remember :: proc(t: ^Debug_Tree, node: int, open: bool) {
	id := t.nodes[node].id
	if id in t.toggled do t.toggled[id] = open
	else do t.toggled[strings.clone(id, heap())] = open
}

@(private = "file")
on_expanded :: proc(data: rawptr, path: string, expanded: bool) {
	t := (^Debug_Tree)(data)
	if t.updating do return
	node, ok := debug_tree_row(t, path)
	if !ok do return
	remember(t, node, expanded)
	if t.options.on_toggle != nil do t.options.on_toggle(t.options.data, node, expanded)
}

@(private = "file")
on_selection :: proc(data: rawptr, paths: []string) {
	t := (^Debug_Tree)(data)
	if t.updating || t.options.on_select == nil do return
	node := -1
	if len(paths) > 0 do if n, ok := debug_tree_row(t, paths[0]); ok do node = n
	t.options.on_select(t.options.data, node)
}

@(private)
debug_tree_set_all_open :: proc(t: ^Debug_Tree, open: bool) {
	if t.tree == nil do return
	paths := make([dynamic]string, context.temp_allocator)
	for _, i in t.nodes do if t.children[i] {
		remember(t, i, open)
		if open do append(&paths, t.paths[i])
	}
	t.updating = true
	trees.file_tree_controller_set_expanded_paths(t.tree.controller, paths[:])
	t.updating = false
}

@(private)
debug_tree_is_open :: proc(t: ^Debug_Tree, node: int) -> bool {return is_open(t, node)}

// -1 = nothing.
@(private)
debug_tree_selected :: proc(t: ^Debug_Tree) -> int {
	if t == nil || t.tree == nil do return -1
	for path in trees.file_tree_controller_get_selected_paths(t.tree.controller) do if node, ok := debug_tree_row(t, path); ok do return node
	return -1
}

@(private)
debug_tree_focused :: proc(t: ^Debug_Tree) -> int {
	if t == nil || t.tree == nil do return -1
	if node, ok := debug_tree_row(t, trees.file_tree_controller_get_focused_path(t.tree.controller)); ok do return node
	return debug_tree_selected(t)
}

// Selects a row and scrolls to it, without a call of on_select. -1 clears the selection. Rows in closed parents: the closest visible parent.
@(private)
debug_tree_reveal :: proc(t: ^Debug_Tree, node: int, open_parents := false) {
	if t.tree == nil do return
	t.updating = true
	defer t.updating = false
	c := t.tree.controller
	if node < 0 {
		for path in trees.file_tree_controller_get_selected_paths(c) do trees.file_tree_controller_deselect_path(c, path)
		return
	}
	at := node
	if open_parents {
		for p := t.nodes[node].parent; p >= 0; p = t.nodes[p].parent do remember(t, p, true)
	} else {
		for p := t.nodes[node].parent; p >= 0; p = t.nodes[p].parent do if !is_open(t, p) do at = p
	}
	path := t.paths[at]
	if trees.file_tree_controller_is_selected(c, path) do return
	trees.file_tree_controller_reveal_path(c, path, .Nearest, true, false)
}

@(private)
debug_tree_refresh :: proc(t: ^Debug_Tree) {if t != nil && t.tree != nil do trees.file_tree_refresh_rows(t.tree)}

@(private)
debug_tree_focus :: proc(t: ^Debug_Tree) {
	if t == nil || t.tree == nil do return
	trees.file_tree_focus(t.tree)
}

@(private)
debug_tree_close_menu :: proc(t: ^Debug_Tree) {
	if t != nil && t.tree != nil && t.tree.view != nil do trees.file_tree_view_close_context_menu(t.tree.view)
}

// The element of a row, for popups; the host when the row is not on the screen.
@(private)
debug_tree_anchor :: proc(t: ^Debug_Tree, node: int) -> ^dom.Element {
	if t.tree.view != nil && node >= 0 && node < len(t.paths) {
		if el := trees.file_tree_view_row_element(t.tree.view, t.paths[node]); el != nil do return el
	}
	return t.host
}

// ---- Editing in place

@(private)
Tree_Edit :: struct {
	t:      ^Debug_Tree,
	box:    ^base_ui.Input_Box,
	holder: ^dom.Element,
	data:   rawptr,
	done:   proc(data: rawptr, value: string, ok: bool),
	store:  base.Disposable_Store,
	over:   bool,
}

// Shows an input over a row. `done` runs once: with the text after Enter or when the focus leaves, not ok after Escape.
@(private)
debug_tree_edit :: proc(t: ^Debug_Tree, node: int, text, label: string, data: rawptr, done: proc(data: rawptr, value: string, ok: bool)) {
	debug_tree_edit_end(t)
	parent := dom.parent_element(t.host)
	if parent == nil {
		done(data, "", false)
		return
	}
	e := wb.sh_new(Tree_Edit)
	e.t, e.data, e.done = t, data, done
	e.store.items.allocator = heap()
	e.holder = wb.sh_append(parent, "debug-tree-edit")
	row := base_ui.get_dom_node_page_position(debug_tree_anchor(t, node))
	outer := base_ui.get_dom_node_page_position(parent)
	indent := 0.0
	for p := t.nodes[node].parent; p >= 0; p = t.nodes[p].parent do indent += 8
	dom.style_set_px(e.holder, .Top, row.top - outer.top)
	dom.style_set_px(e.holder, .Left, 16 + indent)
	dom.style_set(e.holder, .Right, "4px")
	e.box = base_ui.input_box_create(e.holder, platform_ui.context_view_provider(t.w.services), {aria_label = label, input_box_styles = platform_ui.DEFAULT_INPUT_BOX_STYLES})
	base_ui.input_box_set_value(e.box, text)
	t.edit = e
	input := base_ui.input_box_input_element(e.box)
	wb.sh_listen(&e.store, input, .Key_Down, e, proc(data: rawptr, event: ^dom.Event) {
		e := (^Tree_Edit)(data)
		if event.is_composing do return
		switch event.key {
		case "Enter": edit_finish(e, true)
		case "Escape": edit_finish(e, false)
		case:
			// The commands of the view must not see what is typed
			if !event.meta_key && !event.ctrl_key do dom.stop_propagation(event)
			return
		}
		dom.prevent_default(event)
		dom.stop_propagation(event)
	})
	wb.sh_listen(&e.store, input, .Blur, e, proc(data: rawptr, _: ^dom.Event) {edit_finish((^Tree_Edit)(data), true, false)})
	base_ui.input_box_focus(e.box)
	base_ui.input_box_select(e.box)
}

@(private = "file")
edit_finish :: proc(e: ^Tree_Edit, ok: bool, focus := true) {
	if e.over do return
	e.over = true
	value := strings.clone(base_ui.input_box_value(e.box), context.temp_allocator)
	t, data, done := e.t, e.data, e.done
	t.edit = nil
	// The listeners of the input are still on the stack
	base.set_timeout(0, e, edit_free)
	wb.sh_show(e.holder, false)
	if focus do debug_tree_focus(t)
	done(data, value, ok)
}

@(private = "file")
edit_free :: proc(data: rawptr) {
	e := (^Tree_Edit)(data)
	base.store_destroy(&e.store)
	base_ui.input_box_destroy(e.box)
	dom.destroy(e.holder)
	free(e, heap())
}

@(private)
debug_tree_edit_end :: proc(t: ^Debug_Tree) {
	if t.edit != nil do edit_finish(t.edit, false, false)
}

// ---- Values

@(private = "file")
ROW_CSS :: `
.expression { display: flex; overflow: hidden; font-family: var(--monaco-monospace-font); font-size: 11px; white-space: pre; }
.expression .name { flex: none; max-width: 70%; overflow: hidden; text-overflow: ellipsis; color: var(--vscode-debugTokenExpression-name); }
.expression .type { flex: none; color: var(--vscode-debugTokenExpression-type); }
.expression .value { margin-left: 6px; overflow: hidden; text-overflow: ellipsis; color: var(--vscode-debugTokenExpression-value); }
.expression .value.unavailable { font-style: italic; opacity: 0.8; }
.expression .value.error { color: var(--vscode-debugTokenExpression-error); }
.expression .value.boolean { color: var(--vscode-debugTokenExpression-boolean); }
.expression .value.number { color: var(--vscode-debugTokenExpression-number); }
.expression .value.string { color: var(--vscode-debugTokenExpression-string); }
.expression .value.changed { border-radius: 4px; padding: 0 2px; background-color: color-mix(in srgb, var(--vscode-debugView-valueChangedHighlight) 30%, transparent); animation: debug-value-changed 1s forwards; }
@keyframes debug-value-changed {
	0% { background-color: transparent; }
	5% { background-color: color-mix(in srgb, var(--vscode-debugView-valueChangedHighlight) 90%, transparent); }
	100% { background-color: color-mix(in srgb, var(--vscode-debugView-valueChangedHighlight) 30%, transparent); }
}
.expression .name.virtual, .expression .name.internal { opacity: 0.5; }
.debug-scope { font-weight: 600; font-size: 11px; overflow: hidden; text-overflow: ellipsis; }
.debug-row { display: flex; align-items: center; overflow: hidden; width: 100%; }
.debug-row > .debug-row-name { flex: 0 1 auto; overflow: hidden; text-overflow: ellipsis; white-space: pre; }
.debug-row > .debug-row-detail { flex: 1 1 0; margin-left: 0.8em; opacity: 0.7; overflow: hidden; text-overflow: ellipsis; white-space: pre; }
.debug-row > .debug-row-place { flex: none; margin-left: 0.8em; padding: 0 4px; font-size: 11px; opacity: 0.8; }
.debug-row > .debug-row-state { flex: none; max-width: 60%; margin-left: auto; padding: 0 4px; border-radius: 3px; font-size: 9px; text-transform: uppercase; overflow: hidden; text-overflow: ellipsis; background-color: var(--vscode-debugView-stateLabelBackground); color: var(--vscode-debugView-stateLabelForeground); }
.debug-row > .debug-row-state.exception { background-color: var(--vscode-debugView-exceptionLabelBackground); color: var(--vscode-debugView-exceptionLabelForeground); }
.debug-row.subtle, .debug-row.disabled { opacity: 0.65; }
.debug-row.label { justify-content: center; font-style: italic; }
.debug-row.more { justify-content: center; opacity: 0.7; }
.debug-row.error { font-style: italic; }
`

// "name: type = value", for a row, a hover or the console.
@(private)
expression_fill :: proc(parent: ^dom.Element, e: ^Expression, limit := 1024, linked := false) {
	el := wb.sh_append(parent, "expression")
	if e.kind == .Problem {
		value := wb.sh_append(el, "value error", "span")
		dom.set_text_utf8(value, one_line(e.value, limit))
		return
	}
	if e.name != "" && e.kind != .Result {
		name := wb.sh_append(el, "name", "span")
		if e.hint_kind == "virtual" do dom.add_class(name, "virtual")
		else if e.visibility == "internal" do dom.add_class(name, "internal")
		separator := "" if e.kind == .Range || (e.value == "" && e.kind == .Variable) else ":" if e.type == "" || !wb.sh_bool(e.d.w, "debug.showVariableTypes") else ": "
		dom.set_text_utf8(name, strings.concatenate({one_line(e.name, 500), separator}, context.temp_allocator))
		if separator == ": " {
			type := wb.sh_append(el, "type", "span")
			dom.set_text_utf8(type, strings.concatenate({one_line(e.type, 300), " ="}, context.temp_allocator))
		}
	}
	if e.kind == .Range do return
	value := wb.sh_append(el, strings.concatenate({"value", VALUE_CLASSES[value_style(e)]}, context.temp_allocator), "span")
	if e.value_changed && e.available && e.kind != .Result do dom.add_class(value, "changed")
	text := e.value
	if e.busy && text == "" do text = "…"
	else if e.lazy && text == "" do text = "(...)"
	shown := one_line(text, limit) if e.kind != .Result else clipped(text, limit)
	if linked do ansi_append(value, shown)
	else do dom.set_text_utf8(value, shown)
}

@(private)
expression_tooltip :: proc(e: ^Expression) -> string {
	if e.kind == .Range || e.kind == .Scope do return ""
	if e.type != "" do return clipped(strings.concatenate({e.type, "\n", e.value}, context.temp_allocator), 4000)
	return clipped(e.value, 4000)
}

// Appends the rows of the children of an expression, and of theirs as far as they are open, which also loads them.
@(private)
expression_nodes :: proc(t: ^Debug_Tree, nodes: ^[dynamic]Tree_Node, items: ^[dynamic]Handle, e: ^Expression, parent: int, depth := 0) {
	if depth > 64 do return
	for c in e.children {
		has := expression_has_children(c)
		at := len(nodes)
		append(nodes, Tree_Node{id = c.id, parent = parent, item = len(items), expandable = has, open = c.kind == .Scope && !c.expensive && c == first_scope(e)})
		append(items, c.handle)
		if !has || !debug_tree_would_open(t, nodes[at]) do continue
		expression_load(c)
		expression_nodes(t, nodes, items, c, at, depth + 1)
	}
}

@(private = "file")
first_scope :: proc(e: ^Expression) -> ^Expression {
	for c in e.children do if c.kind == .Scope && !c.expensive do return c
	return nil
}

@(private)
debug_tree_would_open :: proc(t: ^Debug_Tree, n: Tree_Node) -> bool {return t.toggled[n.id] or_else n.open}
