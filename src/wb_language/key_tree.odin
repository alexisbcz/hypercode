// Trees whose rows are not files: a list of nodes with ids, shown by package `trees`. The path of a row is made of numbers that stand for
// the ids, so the selection and the open folders survive when the list is replaced.
package wb_language

import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:theming"
import "hc:trees"
import wb "hc:workbench"

@(private)
Key_Node :: struct {
	id:     string, // stable, unique in the tree; copied
	parent: int, // index of an earlier node, -1 for the root
	item:   int, // for the owner
}

@(private)
Key_Tree_Options :: struct {
	data:      rawptr,
	label:     string, // for screen readers, static
	hooks:     trees.Row_Hooks, // `data` is that of the owner; find the node of a row with key_tree_row
	on_select: proc(data: rawptr, node: int), // -1 = nothing
	on_menu:   proc(data: rawptr, node: int, anchor: base_ui.Context_Menu_Anchor), // call key_tree_close_menu when it ends
	on_toggle: proc(data: rawptr), // the user opened or closed a row
	indent:    f64,
	row_height: f64, // 0 = 22
}

@(private)
Key_Tree :: struct {
	w:          ^wb.Workbench,
	options:    Key_Tree_Options,
	tree:       ^trees.File_Tree,
	host:       ^dom.Element,
	nodes:      [dynamic]Key_Node, // ids owned
	paths:      [dynamic]string, // owned
	children:   [dynamic]bool, // whether the node has some
	index:      map[string]int, // path -> node; the keys are those of `paths`
	numbers:    map[string]int, // id -> number; owned
	next:       int,
	toggled:    map[string]bool, // id -> open; owned. Others follow `closed`
	closed:     bool, // new rows with children start closed
	sorter:     trees.Rank_Sorter,
	updating:   bool,
	store:      base.Disposable_Store,
}

@(private)
key_tree_create :: proc(w: ^wb.Workbench, parent: ^dom.Element, options: Key_Tree_Options) -> ^Key_Tree {
	context.allocator = heap()
	t := new(Key_Tree)
	t.w, t.options = w, options
	t.index = make(map[string]int)
	t.numbers = make(map[string]int)
	t.toggled = make(map[string]bool)
	t.nodes.allocator, t.paths.allocator, t.children.allocator = heap(), heap(), heap()
	t.store.items.allocator = heap()
	t.sorter = {t, proc(data: rawptr, path: string) -> int {return (^Key_Tree)(data).index[path] or_else max(int)}}
	o := trees.File_Tree_Options {
		sort = trees.rank_sort_comparator(&t.sorter),
		flatten_empty_directories = false,
		initial_expanded_paths = {},
		density = trees.Density_Keyword.Compact,
		on_selection_change = {t, on_selection},
		on_expanded_change = {t, on_expanded},
	}
	o.rows = options.hooks
	o.aria_label = options.label
	o.item_height = options.row_height if options.row_height != 0 else 22
	o.single_selection = true
	if options.on_menu != nil {
		o.composition.context_menu = {
			data = t,
			enabled = true,
			on_open = proc(data: rawptr, item: trees.Context_Menu_Item, ctx: trees.Context_Menu_Open_Context) {
				t := (^Key_Tree)(data)
				node, ok := key_tree_row(t, item.path)
				if !ok {
					key_tree_close_menu(t)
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
		t := (^Key_Tree)(data)
		if t.tree == nil || wb.application_theme() == nil do return
		trees.apply_theme_to_tree(t.host, wb.application_theme())
		trees.file_tree_refresh_rows(t.tree)
	}))
	return t
}

@(private)
key_tree_destroy :: proc(t: ^Key_Tree) {
	if t == nil do return
	context.allocator = heap()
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
clear_nodes :: proc(t: ^Key_Tree) {
	clear(&t.index)
	for n in t.nodes do delete(n.id, heap())
	for p in t.paths do delete(p, heap())
	clear(&t.nodes)
	clear(&t.paths)
	clear(&t.children)
}

// The node of a row or path.
@(private)
key_tree_row :: proc(t: ^Key_Tree, path: string) -> (node: int, ok: bool) {
	return t.index[path]
}

// Replaces the rows. Parents come before their children; siblings show in the order of the list. With `closed`, rows start closed until the
// user opens them.
@(private)
key_tree_set :: proc(t: ^Key_Tree, nodes: []Key_Node, closed := false) {
	if t.tree == nil do return
	context.allocator = heap()
	t.closed = closed
	// Ids of the past would pile up
	if len(t.numbers) > 4 * len(nodes) + 4096 {
		for id in t.numbers do delete(id)
		clear(&t.numbers)
		for id in t.toggled do delete(id)
		clear(&t.toggled)
	}
	clear_nodes(t)
	for n in nodes {
		append(&t.nodes, Key_Node{strings.clone(n.id), n.parent, n.item})
		append(&t.children, false)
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
	for path, i in t.paths do if !t.children[i] do append(&leaves, path)
	t.updating = true
	err := trees.file_tree_controller_reset_paths(t.tree.controller, {paths = leaves[:], initial_expanded_paths = open[:]})
	t.updating = false
	if err != nil do wb.sh_report(t.w, err)
}

@(private = "file")
is_open :: proc(t: ^Key_Tree, node: int) -> bool {
	return t.toggled[t.nodes[node].id] or_else !t.closed
}

@(private = "file")
remember :: proc(t: ^Key_Tree, node: int, open: bool) {
	id := t.nodes[node].id
	if id in t.toggled do t.toggled[id] = open
	else do t.toggled[strings.clone(id, heap())] = open
}

@(private = "file")
on_expanded :: proc(data: rawptr, path: string, expanded: bool) {
	t := (^Key_Tree)(data)
	if t.updating do return
	node, ok := key_tree_row(t, path)
	if !ok do return
	remember(t, node, expanded)
	if t.options.on_toggle != nil do t.options.on_toggle(t.options.data)
}

@(private = "file")
on_selection :: proc(data: rawptr, paths: []string) {
	t := (^Key_Tree)(data)
	if t.updating || t.options.on_select == nil do return
	node := -1
	if len(paths) > 0 do if n, ok := key_tree_row(t, paths[0]); ok do node = n
	t.options.on_select(t.options.data, node)
}

@(private)
key_tree_set_all_open :: proc(t: ^Key_Tree, open: bool) {
	if t.tree == nil do return
	paths := make([dynamic]string, context.temp_allocator)
	for _, i in t.nodes do if t.children[i] {
		remember(t, i, open)
		if open do append(&paths, t.paths[i])
	}
	t.updating = true
	trees.file_tree_controller_set_expanded_paths(t.tree.controller, paths[:])
	t.updating = false
	if t.options.on_toggle != nil do t.options.on_toggle(t.options.data)
}

@(private)
key_tree_is_open :: proc(t: ^Key_Tree, node: int) -> bool {return is_open(t, node)}

// -1 = nothing.
@(private)
key_tree_selected :: proc(t: ^Key_Tree) -> int {
	if t == nil || t.tree == nil do return -1
	for path in trees.file_tree_controller_get_selected_paths(t.tree.controller) do if node, ok := key_tree_row(t, path); ok do return node
	return -1
}

@(private)
key_tree_focused :: proc(t: ^Key_Tree) -> int {
	if t == nil || t.tree == nil do return -1
	if node, ok := key_tree_row(t, trees.file_tree_controller_get_focused_path(t.tree.controller)); ok do return node
	return key_tree_selected(t)
}

// Selects a row and scrolls to it, without a call of on_select. -1 clears the selection. Rows in closed parents: the closest visible parent.
@(private)
key_tree_reveal :: proc(t: ^Key_Tree, node: int, open_parents := false) {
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
key_tree_refresh :: proc(t: ^Key_Tree) {if t != nil && t.tree != nil do trees.file_tree_refresh_rows(t.tree)}

@(private)
key_tree_focus :: proc(t: ^Key_Tree) {
	if t == nil || t.tree == nil do return
	trees.file_tree_focus(t.tree)
}

@(private)
key_tree_close_menu :: proc(t: ^Key_Tree) {
	if t != nil && t.tree != nil && t.tree.view != nil do trees.file_tree_view_close_context_menu(t.tree.view)
}

// The element of a row, for popups; the host when the row is not on the screen.
@(private)
key_tree_anchor :: proc(t: ^Key_Tree, node: int) -> ^dom.Element {
	if t.tree.view != nil && node >= 0 && node < len(t.paths) {
		if el := trees.file_tree_view_row_element(t.tree.view, t.paths[node]); el != nil do return el
	}
	return t.host
}

@(private)
count_text :: proc(n: int, one, many: string) -> string {
	return fmt.tprintf("%d %s", n, one if n == 1 else many)
}
