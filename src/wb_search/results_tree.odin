// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/search/browser/{searchResultsView,searchCompare,
// searchView}.ts (MIT)
// The tree of the results on package `trees`. The paths of its items are made up: "d<id>/" is a folder, "f<id>/" a file and "m<index>"
// a match, so that names never have to be escaped and rows keep their state while results arrive.
package wb_search

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:gfx"
import "hc:icons"
import "hc:platform"
import pui "hc:platform_ui"
import "hc:trees"
import wb "hc:workbench"

@(private)
Tree_Item_Kind :: enum u8 {
	None,
	Folder,
	File,
	Match,
}

@(private)
Tree_Item :: struct {
	kind:   Tree_Item_Kind,
	folder: ^Folder_Node,
	file:   ^Result_File, // also of a match
	index:  int, // of a match
}

@(private)
Folder_Node :: struct {
	id:      int,
	path:    string, // like Result_Entry.path; "" for files of no folder
	label:   string,
	files:   []int, // ids of all below it; some may be gone until the tree is rebuilt
	is_real: bool, // a folder on disk
}

@(private)
Open_Kind :: enum u8 {
	Preview, // the focus stays
	Pinned,
	Focus,
	Side,
}

@(private)
Results_Tree :: struct {
	w:             ^wb.Workbench,
	results:       ^Search_Results,
	container:     ^dom.Element, // borrowed
	tree:          ^trees.File_Tree,
	context_keys:  ^platform.Context_Key_Service,
	as_tree:       bool,
	replacement:   ^Replacement, // borrowed; nil shows no replacements
	data:          rawptr,
	on_open:       proc(data: rawptr, item: Tree_Item, kind: Open_Kind),
	on_dismiss:    proc(data: rawptr, items: []Tree_Item),
	on_replace:    proc(data: rawptr, items: []Tree_Item),
	on_focus:      proc(data: rawptr, item: Tree_Item), // the focused item changed
	on_menu:       proc(data: rawptr, item: Tree_Item, x, y: f64),

	// Rebuilt with the paths:
	arena:         runtime.Arena,
	folders:       map[int]^Folder_Node,
	order:         []int, // ids of the files, as shown
	prefixes:      map[int]string, // of a file: what is before "f<id>/"
	ranks:         map[string]int, // of the segments "d1" and "f2"
	// Kept until the next search:
	folder_ids:    map[string]int, // owned keys: the path
	next_folder:   int,
	toggled:       map[string]bool, // owned keys: segments that the user opened or closed
	sorter:        trees.Rank_Sorter,
	rebuild_timer: base.Timer,
	last_cost:     f64, // milliseconds
	last_rebuild:  time.Tick,
	is_resetting:  bool,
	focused:       string, // owned: the last path that was reported
	icon_views:    int,
	registration:  base.Disposable,
	on_did_focus:  base.Emitter(struct{}),
	store:         base.Disposable_Store,
	is_destroyed:  bool,
}

@(private)
results_tree_create :: proc(w: ^wb.Workbench, results: ^Search_Results, context_keys: ^platform.Context_Key_Service, container: ^dom.Element, data: rawptr) -> ^Results_Tree {
	h := heap()
	t := new(Results_Tree, h)
	t.w, t.results, t.context_keys, t.container, t.data = w, results, context_keys, container, data
	t.arena.backing_allocator = h
	t.folder_ids.allocator, t.toggled.allocator, t.store.items.allocator = h, h, h
	t.sorter = {t, proc(data: rawptr, path: string) -> int {
		t := cast(^Results_Tree)data
		segment := last_segment(path)
		if segment != "" && segment[0] == 'm' do return strconv.parse_int(segment[1:], 10) or_else 0
		return t.ranks[segment]
	}}
	tree, err := trees.file_tree_create({
		model = {
			flatten_empty_directories = false,
			sort = trees.rank_sort_comparator(&t.sorter),
			on_expanded_change = {t, on_expanded},
		},
		render = {
			aria_label = "Search",
			item_height = 22,
			sticky_folders = wb.sh_bool(w, "workbench.tree.enableStickyScroll", true),
			rows = {
				data = t, label = row_label, tooltip = row_tooltip, icon = row_icon, decoration = row_decoration, attributes = row_attributes,
				actions = row_actions, on_action = on_row_action, create = row_create, update = row_update, destroy = row_destroy, on_activate = on_row_activate,
			},
		},
		composition = {context_menu = {data = t, on_open = on_context_menu}},
		labels = {},
		unsafe_css = TREE_CSS,
	}, h)
	if err != nil {
		base.on_unexpected_error(err)
		return t
	}
	t.tree = tree
	host := trees.file_tree_render(tree, container)
	dom.style_set(host, .Height, "100%")
	dom.style_set(host, .Width, "100%")
	base.store_add(&t.store, trees.file_tree_controller_subscribe(tree.controller, t, on_tree_change))
	base.store_add(&t.store, dom.add_listener(container, .Focusin, t, proc(data: rawptr, _: ^dom.Event) {
		t := cast(^Results_Tree)data
		base.fire(&t.on_did_focus, struct{}{})
	}))
	if lists := platform.services_get(w.services, pui.List_Service); lists != nil {
		t.registration = pui.list_service_register(lists, {data = t, element = container, on_did_focus = &t.on_did_focus})
	}
	return t
}

@(private)
results_tree_destroy :: proc(t: ^Results_Tree) {
	if t == nil || t.is_destroyed do return
	t.is_destroyed = true
	base.clear_timeout(t.rebuild_timer)
	base.dispose(&t.registration)
	base.store_destroy(&t.store)
	if t.tree != nil do trees.file_tree_destroy(t.tree)
	t.tree = nil
	base.emitter_destroy(&t.on_did_focus)
	results_tree_forget(t)
	delete(t.folder_ids)
	delete(t.toggled)
	delete(t.focused, heap())
	runtime.arena_destroy(&t.arena)
	wb.sh_free_later(t)
}

// Before a new search: what was open or closed no longer means anything.
@(private)
results_tree_forget :: proc(t: ^Results_Tree) {
	for key in t.folder_ids do delete(key, heap())
	clear(&t.folder_ids)
	for key in t.toggled do delete(key, heap())
	clear(&t.toggled)
}

@(private = "file")
last_segment :: proc(path: string) -> string {
	p := strings.trim_suffix(path, "/")
	return p[strings.last_index_byte(p, '/') + 1:]
}

// Paths and items -----------------------------------------------------------------------------------------------------

@(private)
results_tree_item :: proc(t: ^Results_Tree, path: string) -> (item: Tree_Item) {
	p := strings.trim_suffix(path, "/")
	if p == "" do return
	segment := last_segment(p)
	number := strconv.parse_int(segment[1:], 10) or_else -1
	switch segment[0] {
	case 'd':
		if folder, ok := t.folders[number]; ok do return {kind = .Folder, folder = folder}
	case 'f':
		if file := results_find_id(t.results, number); file != nil do return {kind = .File, file = file}
	case 'm':
		parent := results_tree_item(t, p[:max(0, len(p) - len(segment))])
		if parent.kind == .File && number >= 0 && number < len(parent.file.dismissed) && !parent.file.dismissed[number] do return {kind = .Match, file = parent.file, index = number}
	}
	return
}

// In the temp allocator; "" when it is not in the tree.
@(private)
results_tree_path :: proc(t: ^Results_Tree, item: Tree_Item) -> string {
	switch item.kind {
	case .None:
	case .Folder:
		for file in item.folder.files {
			prefix := t.prefixes[file]
			segment := fmt.tprintf("d%d/", item.folder.id)
			if at := strings.index(prefix, segment); at >= 0 && (at == 0 || prefix[at - 1] == '/') do return prefix[:at + len(segment)]
		}
	case .File:
		if prefix, ok := t.prefixes[item.file.id]; ok do return fmt.tprintf("%sf%d/", prefix, item.file.id)
	case .Match:
		if prefix, ok := t.prefixes[item.file.id]; ok do return fmt.tprintf("%sf%d/m%d", prefix, item.file.id, item.index)
	}
	return ""
}

@(private)
results_tree_focused :: proc(t: ^Results_Tree) -> Tree_Item {
	if t == nil || t.tree == nil do return {}
	return results_tree_item(t, trees.file_tree_controller_get_focused_path(t.tree.controller))
}

// The selection when `item` is in it, else only the item. Without what is inside of another selected item. Temp allocator.
@(private)
results_tree_targets :: proc(t: ^Results_Tree, item: Tree_Item) -> []Tree_Item {
	out := make([dynamic]Tree_Item, context.temp_allocator)
	path := results_tree_path(t, item)
	if t.tree != nil && path != "" {
		selected := trees.file_tree_controller_get_selected_paths(t.tree.controller, context.temp_allocator)
		is_selected := false
		for s in selected do if strings.trim_suffix(s, "/") == strings.trim_suffix(path, "/") do is_selected = true
		if is_selected do next: for s in selected {
			for other in selected do if other != s && strings.has_suffix(other, "/") && strings.has_prefix(s, other) do continue next
			if found := results_tree_item(t, s); found.kind != .None do append(&out, found)
		}
	}
	if len(out) == 0 && item.kind != .None do append(&out, item)
	return out[:]
}

@(private)
Entry_Sort :: struct {
	file:     ^Result_File,
	root:     int, // index of the workspace folder; those of no folder come last
	path:     string, // relative to it
	name:     string,
	segments: []string,
}

@(private = "file")
sort_order: string // for the comparison below

@(private = "file")
compare_paths :: proc(a, b: Entry_Sort) -> int {
	if a.root != b.root do return a.root - b.root
	for i in 0 ..< min(len(a.segments), len(b.segments)) {
		a_is_file, b_is_file := i == len(a.segments) - 1, i == len(b.segments) - 1
		if a_is_file != b_is_file do return 1 if a_is_file else -1
		if a.segments[i] != b.segments[i] {
			if c := base.compare_file_names(a.segments[i], b.segments[i]); c != 0 do return c
			return base.compare(a.segments[i], b.segments[i])
		}
	}
	return len(a.segments) - len(b.segments)
}

@(private = "file")
is_before :: proc(a, b: Entry_Sort) -> bool {
	c := 0
	switch sort_order {
	case "fileNames": c = base.compare_file_names(a.name, b.name)
	case "type": c = base.compare(base.path_extname(a.name), base.path_extname(b.name))
	case "modified":
		// Unsaved documents are the newest
		x, y := a.file.data.modified, b.file.data.modified
		if x == 0 do x = max(i64)
		if y == 0 do y = max(i64)
		c = 1 if x < y else -1 if x > y else 0
	case "countDescending": c = b.file.live - a.file.live
	case "countAscending": c = a.file.live - b.file.live
	}
	if c == 0 do c = compare_paths(a, b)
	return c < 0
}

// Shows the current results soon. Often while they stream in, but never so often that nothing else gets done.
@(private)
results_tree_schedule :: proc(t: ^Results_Tree) {
	if t.is_destroyed || t.rebuild_timer != 0 do return
	since := time.duration_milliseconds(time.tick_since(t.last_rebuild)) if t.last_rebuild != {} else max(f64)
	delay := max(0, clamp(8 * t.last_cost, 80, 2000) - since)
	t.rebuild_timer = base.set_timeout(delay, t, proc(data: rawptr) {
		t := cast(^Results_Tree)data
		t.rebuild_timer = 0
		results_tree_rebuild(t)
	})
}

@(private)
results_tree_flush :: proc(t: ^Results_Tree) {
	if t.rebuild_timer == 0 do return
	base.clear_timeout(t.rebuild_timer)
	t.rebuild_timer = 0
	results_tree_rebuild(t)
}

@(private = "file")
is_file_expanded_at_first :: proc(mode: string, file: ^Result_File) -> bool {
	switch mode {
	case "alwaysCollapse": return false
	case "auto": return file.live < 10
	}
	return true
}

@(private)
results_tree_rebuild :: proc(t: ^Results_Tree) {
	if t.tree == nil do return
	started := time.tick_now()
	// Copied: the tree still asks for rows with the old paths until it is reset
	focused := results_tree_focused(t)
	focused_folder := focused.folder.id if focused.folder != nil else -1
	old_arena := t.arena
	t.arena = {backing_allocator = heap()}
	allocator := runtime.arena_allocator(&t.arena)
	t.folders = make(map[int]^Folder_Node, allocator)
	t.prefixes = make(map[int]string, allocator)
	t.ranks = make(map[string]int, allocator)
	defer runtime.arena_destroy(&old_arena)

	// Sort
	scratch := context.temp_allocator
	folders := t.w.workspace.folders
	roots := make([]string, len(folders), scratch)
	for f, i in folders do roots[i] = trim_slash(base.uri_fs_path(f.uri, scratch))
	entries := make([]Entry_Sort, len(t.results.files), scratch)
	for file, i in t.results.files {
		e := Entry_Sort{file = file, root = len(folders), path = strings.trim_prefix(file.data.path, "/")}
		best := 0
		for root, k in roots do if file.uri.scheme == "file" && len(root) > best && is_below(file.data.path, root) {
			best, e.root = len(root), k
			e.path = strings.trim_prefix(file.data.path[len(root):], "/")
		}
		if file.uri.scheme != "file" do e.path = strings.trim_prefix(file.uri.path, "/")
		e.segments = strings.split(e.path, "/", scratch)
		e.name = e.segments[len(e.segments) - 1]
		entries[i] = e
	}
	sort_order = wb.sh_string(t.w, "search.sortOrder", "default") if !t.as_tree else "default"
	slice.sort_by(entries, is_before)
	t.order = make([]int, len(entries), allocator)
	for e, i in entries do t.order[i] = e.file.id

	b := Tree_Build{t = t, allocator = allocator, roots = roots, mode = wb.sh_string(t.w, "search.collapseResults", "alwaysExpand")}
	b.paths.allocator, b.expanded.allocator = scratch, scratch
	if t.as_tree {
		for lo := 0; lo < len(entries); {
			hi := lo + 1
			for hi < len(entries) && entries[hi].root == entries[lo].root do hi += 1
			root := entries[lo].root
			prefix := ""
			if len(folders) > 1 || root == len(folders) {
				// The folders of the workspace are items only when there are several
				label := folders[root].name if root < len(folders) else "Other files"
				prefix = add_folder(&b, "", roots[root] if root < len(folders) else "", label, lo, hi, root < len(folders))
			}
			if root == len(folders) do for e in entries[lo:hi] do add_file(&b, e.file, prefix)
			else do add_level(&b, entries, lo, hi, 0, prefix, roots[root])
			lo = hi
		}
	} else {
		for e in entries do add_file(&b, e.file, "")
	}

	t.is_resetting = true
	err := trees.file_tree_controller_reset_paths(t.tree.controller, {paths = b.paths[:], initial_expanded_paths = b.expanded[:]})
	if err != nil do base.on_unexpected_error(err)
	// The same item may have moved into another folder row
	if focused.kind == .Folder do focused.folder = t.folders[focused_folder] if focused_folder in t.folders else nil
	if focused.file != nil && results_find_id(t.results, focused.file.id) == nil do focused = {}
	if focused.kind != .None && (focused.kind != .Folder || focused.folder != nil) {
		path := results_tree_path(t, focused)
		now := trees.file_tree_controller_get_focused_path(t.tree.controller)
		if path != "" && path != now do if _, ok := trees.file_tree_controller_get_item(t.tree.controller, path, scratch); ok {
			trees.file_tree_controller_focus_path(t.tree.controller, strings.clone(path, scratch))
		}
	}
	t.is_resetting = false
	t.last_rebuild = time.tick_now()
	t.last_cost = time.duration_milliseconds(time.tick_since(started))
	on_tree_change(t, false)
}

@(private = "file")
Tree_Build :: struct {
	t:         ^Results_Tree,
	allocator: runtime.Allocator,
	roots:     []string,
	mode:      string,
	paths:     [dynamic]string,
	expanded:  [dynamic]string,
	rank:      int,
}

@(private = "file")
add_segment :: proc(b: ^Tree_Build, prefix, segment: string, is_open: bool) -> string {
	b.rank += 1
	b.t.ranks[segment] = b.rank
	path := strings.concatenate({prefix, segment, "/"}, b.allocator)
	open := is_open
	if choice, ok := b.t.toggled[segment]; ok do open = choice
	if open do append(&b.expanded, path)
	return path
}

@(private = "file")
add_folder :: proc(b: ^Tree_Build, prefix, path, label: string, lo, hi: int, is_real: bool) -> string {
	t := b.t
	id, known := t.folder_ids[path]
	if !known {
		t.next_folder += 1
		id = t.next_folder
		t.folder_ids[strings.clone(path, heap())] = id
	}
	node := new(Folder_Node, b.allocator)
	node^ = {id = id, path = strings.clone(path, b.allocator), label = strings.clone(label, b.allocator), files = t.order[lo:hi], is_real = is_real}
	t.folders[id] = node
	return add_segment(b, prefix, fmt.aprintf("d%d", id, allocator = b.allocator), true)
}

@(private = "file")
add_file :: proc(b: ^Tree_Build, file: ^Result_File, prefix: string) {
	b.t.prefixes[file.id] = prefix
	path := add_segment(b, prefix, fmt.aprintf("f%d", file.id, allocator = b.allocator), is_file_expanded_at_first(b.mode, file))
	for is_dismissed, i in file.dismissed do if !is_dismissed do append(&b.paths, fmt.tprintf("%sm%d", path, i))
}

// The files [lo, hi) have the first `depth` segments in common. Folders with nothing but one folder join it.
@(private = "file")
add_level :: proc(b: ^Tree_Build, entries: []Entry_Sort, first, end, depth: int, prefix, path: string) {
	for lo := first; lo < end; {
		e := entries[lo]
		if len(e.segments) == depth + 1 {
			add_file(b, e.file, prefix)
			lo += 1
			continue
		}
		hi := lo + 1
		for hi < end && len(entries[hi].segments) > depth + 1 && entries[hi].segments[depth] == e.segments[depth] do hi += 1
		next := depth + 1
		joined: for len(e.segments) > next + 1 {
			for other in entries[lo:hi] do if len(other.segments) <= next + 1 || other.segments[next] != e.segments[next] do break joined
			next += 1
		}
		label := strings.join(e.segments[depth:next], "/", context.temp_allocator)
		full := strings.concatenate({path, "/", label}, context.temp_allocator)
		child := add_folder(b, prefix, full, label, lo, hi, true)
		add_level(b, entries, lo, hi, next, child, full)
		lo = hi
	}
}

// Events --------------------------------------------------------------------------------------------------------------

@(private = "file")
on_expanded :: proc(data: rawptr, path: string, expanded: bool) {
	t := cast(^Results_Tree)data
	if t.is_resetting do return
	remember_toggle(t, last_segment(path), expanded)
}

@(private = "file")
remember_toggle :: proc(t: ^Results_Tree, segment: string, expanded: bool) {
	if segment in t.toggled do t.toggled[segment] = expanded
	else do t.toggled[strings.clone(segment, heap())] = expanded
}

@(private = "file")
on_tree_change :: proc(data: rawptr, _: bool) {
	t := cast(^Results_Tree)data
	if t.is_resetting || t.tree == nil do return
	path := trees.file_tree_controller_get_focused_path(t.tree.controller)
	if path == t.focused && path != "" do return
	wb.sh_assign(&t.focused, path)
	if t.on_focus != nil do t.on_focus(t.data, results_tree_item(t, path))
}

@(private = "file")
on_row_activate :: proc(data: rawptr, row: ^trees.Visible_Row, e: trees.Activation_Event) {
	t := cast(^Results_Tree)data
	item := results_tree_item(t, row.path)
	if item.kind != .Match do return
	to_side := e.alt_key || e.ctrl_key || e.meta_key && e.kind != .Click
	switch e.kind {
	case .Click: if !e.meta_key && !e.shift_key do t.on_open(t.data, item, .Side if to_side else .Preview)
	case .Double_Click, .Middle_Click: t.on_open(t.data, item, .Side if to_side else .Pinned)
	case .Enter: t.on_open(t.data, item, .Side if to_side else .Focus)
	}
}

@(private = "file")
on_context_menu :: proc(data: rawptr, entry: trees.Context_Menu_Item, ctx: trees.Context_Menu_Open_Context) {
	t := cast(^Results_Tree)data
	trees.file_tree_view_close_context_menu(ctx.view, false, ctx.token)
	if t.on_menu != nil do t.on_menu(t.data, results_tree_item(t, entry.path), f64(ctx.anchor_rect.x), f64(ctx.anchor_rect.y + ctx.anchor_rect.h))
}

@(private = "file")
on_row_action :: proc(data: rawptr, row: ^trees.Visible_Row, action_id: string, _: ^dom.Element) {
	t := cast(^Results_Tree)data
	items := [1]Tree_Item{results_tree_item(t, row.path)}
	if items[0].kind == .None do return
	switch action_id {
	case "dismiss": t.on_dismiss(t.data, items[:])
	case "replace": t.on_replace(t.data, items[:])
	}
}

// Rows ----------------------------------------------------------------------------------------------------------------

@(private = "file")
row_item :: proc(data: rawptr, row: ^trees.Visible_Row) -> (^Results_Tree, Tree_Item) {
	t := cast(^Results_Tree)data
	return t, results_tree_item(t, row.path)
}

@(private = "file")
one_line :: proc(text: string) -> string {
	if strings.index_byte(text, '\n') < 0 do return text
	out, _ := strings.replace_all(text, "\n", "⏎", context.temp_allocator)
	return out
}

// What a row of a match shows. Temp allocator.
@(private)
Match_Text :: struct {
	before, inside, replacement, after: string,
}

@(private)
match_text :: proc(t: ^Results_Tree, item: Tree_Item) -> (out: Match_Text) {
	m := &item.file.data.matches[item.index]
	before := strings.trim_left_space(m.preview[:m.highlight[0]])
	// Upstream shows 26 characters, so that the match is always visible
	units := base.utf16_length(before)
	if units > 26 {
		skip := units - 26
		at := 0
		for r, i in before {
			at = i
			if skip <= 0 do break
			skip -= 2 if r >= 0x10000 else 1
		}
		before = strings.concatenate({"…", before[at:]}, context.temp_allocator)
	}
	out.before = before
	out.inside = one_line(m.preview[m.highlight[0]:m.highlight[1]])
	if m.range.end_line_number > m.range.start_line_number do out.inside = strings.concatenate({out.inside, "⏎"}, context.temp_allocator)
	out.after = m.preview[m.highlight[1]:]
	if t.replacement != nil && t.results.pattern != nil {
		out.replacement = one_line(replacement_preview(t.replacement, t.results.pattern, m))
	}
	return
}

@(private = "file")
folder_of :: proc(t: ^Results_Tree, file: ^Result_File) -> string {
	if file.uri.scheme != "file" do return ""
	parent := base.resources_dirname(file.uri, context.temp_allocator)
	label := platform.label_service_get_uri_label(t.w.services.labels, parent, {relative = true}, context.temp_allocator)
	return "" if label == "." else label
}

@(private = "file")
row_label :: proc(data: rawptr, row: ^trees.Visible_Row) -> (string, bool) {
	t, item := row_item(data, row)
	switch item.kind {
	case .None: return "", true
	case .Folder: return item.folder.label, true
	case .File: return base.resources_basename(item.file.uri), true
	case .Match:
		text := match_text(t, item)
		return strings.concatenate({text.before, text.inside if t.replacement == nil else text.replacement, text.after}, context.temp_allocator), true
	}
	return "", true
}

@(private = "file")
row_tooltip :: proc(data: rawptr, row: ^trees.Visible_Row) -> string {
	t, item := row_item(data, row)
	switch item.kind {
	case .None:
	case .Folder: return item.folder.path
	case .File: return platform.label_service_get_uri_label(t.w.services.labels, item.file.uri, {}, context.temp_allocator)
	case .Match: return strings.trim_space(item.file.data.matches[item.index].preview)
	}
	return ""
}

@(private = "file")
row_icon :: proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Remapped_Icon, bool) {
	_, item := row_item(data, row)
	return {}, item.kind == .Match || item.kind == .None // files and folders keep the chevron
}

@(private)
folder_match_count :: proc(r: ^Search_Results, folder: ^Folder_Node) -> (count: int) {
	for id in folder.files do if f := results_find_id(r, id); f != nil do count += f.live
	return
}

@(private = "file")
row_decoration :: proc(data: rawptr, row: ^trees.Visible_Row) -> (out: trees.Row_Decoration, ok: bool) {
	t, item := row_item(data, row)
	count := 0
	switch item.kind {
	case .None: return
	case .Folder: count = folder_match_count(t.results, item.folder)
	case .File: count = item.file.live
	case .Match:
		range := item.file.data.matches[item.index].range
		more := range.end_line_number - range.start_line_number
		if wb.sh_bool(t.w, "search.showLineNumbers", false) {
			out.text = fmt.tprintf(":%d", range.start_line_number)
		} else if more > 0 {
			out.text = fmt.tprintf("+%d", more)
		}
		out.title = fmt.tprintf("%d more line%s", more, "" if more == 1 else "s") if more > 0 else fmt.tprintf("From column %d of line %d", range.start_column, range.start_line_number)
		return out, out.text != ""
	}
	return {text = fmt.tprint(count), title = fmt.tprintf("%d match%s found", count, "" if count == 1 else "es")}, true
}

@(private = "file")
row_attributes :: proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Attribute {
	KINDS := [Tree_Item_Kind]string{.None = "", .Folder = "folder", .File = "file", .Match = "match"}
	_, item := row_item(data, row)
	out := make([]trees.Row_Attribute, 1, context.temp_allocator)
	out[0] = {"data-search-kind", KINDS[item.kind]}
	return out
}

@(private = "file")
row_actions :: proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Action {
	t, item := row_item(data, row)
	if item.kind == .None do return nil
	out := make([dynamic]trees.Row_Action, context.temp_allocator)
	if t.replacement != nil {
		if item.kind == .Match do append(&out, trees.Row_Action{id = "replace", label = wb.sh_with_keybinding(t.w, "Replace", "search.action.replace"), icon = {codicon = "replace"}})
		else do append(&out, trees.Row_Action{id = "replace", label = wb.sh_with_keybinding(t.w, "Replace All", "search.action.replaceAllInFile" if item.kind == .File else "search.action.replaceAllInFolder"), icon = {codicon = "replace-all"}})
	}
	append(&out, trees.Row_Action{id = "dismiss", label = wb.sh_with_keybinding(t.w, "Dismiss", "search.action.remove"), icon = {codicon = "close"}})
	return out[:]
}

@(private = "file")
Row_State :: struct {
	icon:                               ^dom.Element,
	file_icon:                          ^icons.File_Icon,
	name, folder:                       ^dom.Element,
	before, inside, replacement, after: ^dom.Element,
}

@(private = "file")
row_create :: proc(data: rawptr, content: ^dom.Element) -> rawptr {
	s := new(Row_State, heap())
	add :: proc(parent: ^dom.Element, class: string) -> ^dom.Element {
		el := dom.append_child(parent, dom.create_element(parent.doc, "span"))
		dom.set_class_name(el, class)
		return el
	}
	s.icon = dom.create_element(content.doc, "canvas")
	dom.set_class_name(s.icon, "file-icon")
	dom.set_attribute(s.icon, "aria-hidden", "true")
	dom.canvas_set_painter(s.icon, s, paint_file_icon)
	dom.append_child(content, s.icon)
	s.name, s.folder = add(content, "file-name"), add(content, "file-folder")
	line := add(content, "match")
	s.before, s.inside, s.replacement, s.after = add(line, "before"), add(line, "inside"), add(line, "replacement"), add(line, "after")
	return s
}

@(private = "file")
row_destroy :: proc(data: rawptr, state: rawptr) {
	free(state, heap())
}

@(private = "file")
shapes: map[^icons.Icon]^icons.Icon_Shape // for 16 pixels; as many as there are icons

@(private = "file")
paint_file_icon :: proc(data: rawptr, c: ^dom.Canvas_Context) {
	s := cast(^Row_State)data
	style := c.el.style
	if s.file_icon == nil || style == nil do return
	drawing := icons.icon_get(s.file_icon.icon)
	if drawing == nil do return
	if shapes.allocator.procedure == nil do shapes.allocator = heap()
	shape, known := shapes[drawing]
	if !known {
		shape = new(icons.Icon_Shape, heap())
		shape^ = icons.icon_flatten(drawing, 16, allocator = heap())
		shapes[drawing] = shape
	}
	dark := style.scheme_dark && (!style.scheme_light || c.el.doc.dark)
	append(c.out, gfx.Cmd_Push_Transform{{1, 0, 0, 1, c.x, c.y}})
	for path in shape.paths {
		append(c.out, gfx.Cmd_Path{points = path.points, contours = path.contours, color = gfx.Color(icons.file_icon_path_color(s.file_icon, path, dark)), even_odd = path.even_odd})
	}
	append(c.out, gfx.Cmd_Pop_Transform{})
}

@(private = "file")
row_update :: proc(data: rawptr, state: rawptr, _: ^dom.Element, row: ^trees.Visible_Row) -> bool {
	t, item := row_item(data, row)
	s := cast(^Row_State)state
	if item.kind != .File && item.kind != .Match do return false
	is_file := item.kind == .File
	wb.sh_show(s.icon, is_file)
	wb.sh_show(s.name, is_file)
	wb.sh_show(s.folder, is_file)
	wb.sh_show(s.before.parent, !is_file)
	if is_file {
		icon := ec.get_file_icon(t.w.editor_services.models, t.w.editor_services.languages, item.file.uri)
		if icon != s.file_icon {
			s.file_icon = icon
			dom.canvas_commit(s.icon)
		}
		dom.set_text_utf8(s.name, base.resources_basename(item.file.uri))
		dom.set_text_utf8(s.folder, folder_of(t, item.file) if !t.as_tree || item.file.uri.scheme == "file" && t.w.workspace != nil && platform.workspace_get_folder(t.w.workspace, item.file.uri) == nil else "")
		return true
	}
	text := match_text(t, item)
	dom.set_text_utf8(s.before, text.before)
	dom.set_text_utf8(s.inside, text.inside)
	dom.set_text_utf8(s.replacement, text.replacement)
	dom.set_text_utf8(s.after, text.after)
	dom.toggle_class(s.inside, "replaced", t.replacement != nil)
	wb.sh_show(s.replacement, t.replacement != nil && text.replacement != "")
	return true
}

@(private = "file")
TREE_CSS :: `
[data-file-tree-search-container]:not([data-open='true']) {
	display: none;
}
[data-item-custom] {
	white-space: pre;
}
.file-icon {
	display: block;
	flex: 0 0 auto;
	width: 16px;
	height: 16px;
	margin-right: 6px;
}
.file-name {
	flex: 0 1 auto;
	min-width: 40px;
	overflow: hidden;
	text-overflow: ellipsis;
}
.file-folder {
	flex: 1 1000 auto;
	min-width: 0;
	margin-left: 6px;
	overflow: hidden;
	color: var(--trees-fg-muted);
	font-size: 0.9em;
	text-overflow: ellipsis;
}
.match {
	flex: 1 1 auto;
	min-width: 0;
	overflow: hidden;
	text-overflow: ellipsis;
}
.match > .inside {
	background-color: var(--vscode-editor-findMatchHighlightBackground);
	color: var(--vscode-editor-findMatchHighlightForeground, inherit);
	border: var(--search-match-border, none);
	box-sizing: border-box;
}
.match > .inside.replaced {
	background-color: var(--vscode-diffEditor-removedTextBackground);
	color: inherit;
	text-decoration: line-through;
}
.match > .replacement {
	background-color: var(--vscode-diffEditor-insertedTextBackground);
}
[data-item-section='decoration'] {
	margin-left: 6px;
}
[data-search-kind='file'] > [data-item-section='content'] > [data-item-section='decoration'] > span,
[data-search-kind='folder'] > [data-item-section='content'] > [data-item-section='decoration'] > span {
	padding: 3px 5px;
	border-radius: 11px;
	font-size: 11px;
	min-width: 18px;
	min-height: 18px;
	line-height: 11px;
	font-weight: normal;
	justify-content: center;
	box-sizing: border-box;
	background-color: var(--vscode-badge-background);
	color: var(--vscode-badge-foreground);
}
[data-search-kind='match'] > [data-item-section='content'] > [data-item-section='decoration'] {
	color: var(--trees-fg-muted);
	font-size: 0.9em;
}
`

// For commands --------------------------------------------------------------------------------------------------------

@(private)
results_tree_set_all_expanded :: proc(t: ^Results_Tree, expanded: bool) {
	if t.tree == nil do return
	results_tree_flush(t)
	for id in t.folders do remember_toggle(t, fmt.tprintf("d%d", id), expanded)
	for id in t.order do remember_toggle(t, fmt.tprintf("f%d", id), expanded)
	results_tree_rebuild(t)
}

// Like the button of upstream: first the files, then the folders.
@(private)
results_tree_collapse :: proc(t: ^Results_Tree) {
	if t.tree == nil do return
	results_tree_flush(t)
	any_open := false
	for path in trees.file_tree_controller_get_expanded_paths(t.tree.controller, context.temp_allocator) {
		if s := last_segment(path); s != "" && s[0] == 'f' do any_open = true
	}
	for id in t.order do remember_toggle(t, fmt.tprintf("f%d", id), false)
	if !any_open do for id in t.folders do remember_toggle(t, fmt.tprintf("d%d", id), false)
	results_tree_rebuild(t)
}

@(private)
results_tree_has_expanded :: proc(t: ^Results_Tree) -> bool {
	return t.tree != nil && len(trees.file_tree_controller_get_expanded_paths(t.tree.controller, context.temp_allocator)) > 0
}

// Opens the folders around an item and focuses it.
@(private)
results_tree_reveal :: proc(t: ^Results_Tree, item: Tree_Item, dom_focus := false) {
	if t.tree == nil do return
	// Rebuilding frees the folders, but keeps their paths
	path := results_tree_path(t, item) if item.kind == .Folder else ""
	results_tree_flush(t)
	if item.kind != .Folder do path = results_tree_path(t, item)
	if path == "" do return
	c := t.tree.controller
	for i in 0 ..< len(path) - 1 do if path[i] == '/' {
		if handle, ok := trees.file_tree_controller_get_item(c, path[:i + 1], context.temp_allocator); ok do trees.item_expand(handle)
	}
	trees.file_tree_controller_reveal_path(c, path, .Nearest, true, true)
	trees.file_tree_controller_select_only_path(c, path)
	if dom_focus do trees.file_tree_focus(t.tree)
}

// Call results_tree_flush before. The match after or before the focused item, in the order of the tree; around the end when there is none.
@(private)
results_tree_neighbour :: proc(t: ^Results_Tree, from: Tree_Item, forward: bool) -> (item: Tree_Item, ok: bool) {
	first_live :: proc(f: ^Result_File, from: int, forward: bool) -> int {
		if forward {
			for i in max(from, 0) ..< len(f.dismissed) do if !f.dismissed[i] do return i
		} else {
			for i := min(from, len(f.dismissed) - 1); i >= 0; i -= 1 do if !f.dismissed[i] do return i
		}
		return -1
	}
	if len(t.order) == 0 do return
	at := -1 if forward else len(t.order)
	index := -1
	switch from.kind {
	case .None:
	case .Folder:
		for f, i in t.order do if len(from.folder.files) > 0 && f == from.folder.files[0] do at = i - 1 if forward else i
	case .File, .Match:
		for id, i in t.order do if id == from.file.id {
			at = i
			if from.kind == .Match {
				index = first_live(from.file, from.index + (1 if forward else -1), forward)
				if index >= 0 do return {kind = .Match, file = from.file, index = index}, true
			} else if forward {
				at = i - 1
			}
			break
		}
	}
	for step in 1 ..= len(t.order) + 1 {
		i := (at + step if forward else at - step) %% len(t.order)
		file := results_find_id(t.results, t.order[i])
		if file == nil do continue
		index = first_live(file, 0 if forward else max(int), forward)
		if index >= 0 do return {kind = .Match, file = file, index = index}, true
	}
	return
}

@(private)
results_tree_expand_folder :: proc(t: ^Results_Tree, folder: ^Folder_Node) {
	if t.tree == nil do return
	remember_toggle(t, fmt.tprintf("d%d", folder.id), true)
	for id, other in t.folders do if is_below(other.path, folder.path) do remember_toggle(t, fmt.tprintf("d%d", id), true)
	for id in folder.files do remember_toggle(t, fmt.tprintf("f%d", id), true)
	results_tree_rebuild(t)
}
