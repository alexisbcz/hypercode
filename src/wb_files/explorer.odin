// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/files/browser/views/explorerView.ts and explorerService.ts
// (MIT)
// The view of the explorer: the tree, what it listens to, its state between sessions, and showing a file in it.
package wb_files

import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import pui "hc:platform_ui"
import "hc:theming"
import "hc:trees"
import wb "hc:workbench"

EXPLORER_CONTAINER_ID :: "workbench.view.explorer"
EXPLORER_VIEW_ID :: "workbench.explorer.fileView"

Explorer :: struct {
	f:                  ^Files,
	w:                  ^wb.Workbench,
	view:               ^wb.View,
	host:               ^dom.Element,
	tree:               ^trees.File_Tree,
	is_multi:           bool, // the folders themselves are rows. The same as long as the window lives
	roots:              [dynamic]^Explorer_Item,
	by_key, by_id:      map[string]^Explorer_Item, // the keys belong to the items
	old_keys:           [dynamic]string, // owned, until explorer_sweep
	dead:               [dynamic]^Explorer_Item, // the same
	shown:              [dynamic]base.Uri, // files in the editors on the screen, owned
	has_postponed:      bool,
	was_editing:        bool,

	// Settings
	order:              Explorer_Order,
	lexicographic:      Lexicographic_Order,
	reverse, compact:   bool,
	exclude_git_ignore: bool,
	expand_nests:       bool,
	nesting:            ^File_Nesting, // nil = off
	colors, badges:     bool,

	closed_nests:       map[string]struct{}, // owned: keys of files that the user closed
	click_toggled:      bool, // the click that runs opened or closed a row
	cut:                [dynamic]base.Uri, // owned
	problems:           map[string]Problem_Count, // by item id, also of folders; keys owned
	pending:            Pending_Changes,
	reveal:             int, // the number of the last request to show a file
	revealed:           base.Uri, // owned: what auto reveal showed last
	focused:            string, // owned: the key that the context keys describe
	message:            string, // owned
	has_focus:          bool,
	is_running:         bool, // an operation; the view has a progress bar
	keys:               Explorer_Keys,
	sort_timer:         base.Timer,
	refresh_timer:      base.Timer,
	problems_timer:     base.Timer,
	on_did_focus:       base.Emitter(struct{}),
	registration:       base.Disposable,
	store:              base.Disposable_Store,
	tree_store:         base.Disposable_Store, // of this tree
}

@(private)
Explorer_Keys :: struct {
	focus, folder, readonly, root, cut, trash, nests, pair: platform.Context_Key,
}

// Folders that the watcher reported, by item id. Keys owned.
@(private = "file")
Pending_Changes :: map[string]struct{}

@(private = "file")
STATE_KEY :: "explorer.treeState"

// nil while the explorer never showed.
explorer_of :: proc(w: ^wb.Workbench) -> ^Explorer {
	f := files_of(w)
	return f.explorer if f != nil else nil
}

@(private)
explorer_in :: proc(window: int) -> ^Explorer {
	return explorer_of(wb.application_get_window(window))
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
explorer_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	f := files_of(w)
	e := new(Explorer, heap())
	e.f, e.w, e.view = f, w, view
	f.explorer = e
	e.is_multi = wb.workbench_state(w) == .Workspace
	for a in ([]^[dynamic]base.Uri{&e.shown, &e.cut}) do a.allocator = heap()
	e.roots.allocator, e.dead.allocator, e.old_keys.allocator = heap(), heap(), heap()
	e.by_key.allocator, e.by_id.allocator, e.closed_nests.allocator = heap(), heap(), heap()
	e.problems.allocator, e.pending.allocator = heap(), heap()
	e.store.items.allocator, e.tree_store.items.allocator = heap(), heap()

	k := view.context_keys
	e.keys = {
		focus    = platform.context_key_service_create_key(k, "filesExplorerFocus", false),
		folder   = platform.context_key_service_create_key(k, "explorerResourceIsFolder", false),
		readonly = platform.context_key_service_create_key(k, "explorerResourceReadonly", false),
		root     = platform.context_key_service_create_key(k, "explorerResourceIsRoot", false),
		trash    = platform.context_key_service_create_key(k, "explorerResourceMoveableToTrash", false),
		nests    = platform.context_key_service_create_key(k, "explorerResourceHasNests", false),
		pair     = platform.context_key_service_create_key(k, "explorerTwoFilesSelected", false),
		cut      = platform.context_key_service_create_key(w.services.context_keys, "explorerResourceCut", false),
	}
	read_settings(e)
	collect_shown(e)
	explorer_count_problems(e)

	body := view.body
	dom.add_class(body, "explorer-folders-view")
	explorer_listen_input(e)
	if lists := platform.services_get(w.services, pui.List_Service); lists != nil {
		e.registration = pui.list_service_register(lists, {data = e, element = body, on_did_focus = &e.on_did_focus})
	}
	listen(e)
	expanded, had_state := restore_state(e)
	tree_create(e, expanded)
	if !had_state && len(e.roots) == 1 && e.is_multi && wb.sh_bool(w, "explorer.expandSingleFolderWorkspaces", true) {
		if handle, ok := trees.file_tree_controller_get_item(e.tree.controller, e.roots[0].key, temp()); ok do trees.item_expand(handle)
	}
	update_empty(e)
	explorer_update_keys(e, nil)
	return {
		data = e,
		focus = proc(data: rawptr) {explorer_focus((^Explorer)(data))},
		set_visible = proc(data: rawptr, visible: bool) {
			if visible do explorer_auto_reveal((^Explorer)(data))
		},
		save_state = proc(data: rawptr) {save_state((^Explorer)(data))},
		destroy = explorer_destroy,
	}
}

@(private = "file")
explorer_destroy :: proc(data: rawptr) {
	e := (^Explorer)(data)
	e.f.explorer = nil
	wb.sh_clear_timer(&e.sort_timer)
	wb.sh_clear_timer(&e.refresh_timer)
	wb.sh_clear_timer(&e.problems_timer)
	base.dispose(&e.registration)
	base.store_destroy(&e.store)
	tree_destroy(e)
	base.store_destroy(&e.tree_store)
	base.emitter_destroy(&e.on_did_focus)
	delete(e.roots)
	delete(e.by_key)
	delete(e.by_id)
	delete(e.old_keys)
	delete(e.dead)
	for list in ([]^[dynamic]base.Uri{&e.shown, &e.cut}) {
		for uri in list do base.uri_destroy(uri, heap())
		delete(list^)
	}
	for set in ([]^map[string]struct{}{&e.closed_nests, &e.pending}) {
		for key in set do delete(key, heap())
		delete(set^)
	}
	explorer_clear_problems(e)
	delete(e.problems)
	file_nesting_destroy(e.nesting)
	base.uri_destroy(e.revealed, heap())
	delete(e.focused, heap())
	delete(e.message, heap())
	free(e, heap())
}

@(private = "file")
read_settings :: proc(e: ^Explorer) {
	w := e.w
	switch wb.sh_string(w, "explorer.sortOrder", "default") {
	case "mixed": e.order = .Mixed
	case "filesFirst": e.order = .Files_First
	case "type": e.order = .Type
	case "modified": e.order = .Modified
	case "foldersNestsFiles": e.order = .Folders_Nests_Files
	case: e.order = .Default
	}
	switch wb.sh_string(w, "explorer.sortOrderLexicographicOptions", "default") {
	case "upper": e.lexicographic = .Upper
	case "lower": e.lexicographic = .Lower
	case "unicode": e.lexicographic = .Unicode
	case: e.lexicographic = .Default
	}
	e.reverse = wb.sh_bool(w, "explorer.sortOrderReverse")
	e.compact = wb.sh_bool(w, "explorer.compactFolders", true)
	e.exclude_git_ignore = wb.sh_bool(w, "explorer.excludeGitIgnore")
	e.expand_nests = wb.sh_bool(w, "explorer.fileNesting.expand", true)
	e.colors = wb.sh_bool(w, "explorer.decorations.colors", true)
	e.badges = wb.sh_bool(w, "explorer.decorations.badges", true)
	file_nesting_destroy(e.nesting)
	e.nesting = nil
	if wb.sh_bool(w, "explorer.fileNesting.enabled") {
		e.nesting = file_nesting_create(platform.configuration_service_get_value(w.services.configuration, "explorer.fileNesting.patterns"))
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// The tree

@(private = "file")
tree_create :: proc(e: ^Explorer, expanded: []string) {
	drag: Maybe(trees.Drag_And_Drop_Config)
	if wb.sh_bool(e.w, "explorer.enableDragAndDrop", true) do drag = explorer_drag_config(e)
	tree, err := trees.file_tree_create({
		model = {
			flatten_empty_directories = e.compact,
			sort = {e, explorer_compare},
			drag_and_drop = drag,
			renaming = explorer_renaming_config(e),
			on_expanded_change = {e, on_expanded},
		},
		render = {
			aria_label = "Files Explorer",
			rows = explorer_row_hooks(e),
			item_height = 22,
			sticky_folders = wb.sh_bool(e.w, "workbench.tree.enableStickyScroll", true),
			expand_on_chevron_only = true, // a click on a row comes to on_activate
		},
		density = trees.Density_Keyword.Compact,
		composition = {context_menu = {data = e, on_open = explorer_on_context_menu}},
		unsafe_css = EXPLORER_TREE_CSS,
	}, heap())
	if err != nil {
		explorer_check(e, err)
		return
	}
	e.tree = tree
	e.host = trees.file_tree_render(tree, e.view.body)
	dom.style_set(e.host, .Height, "100%")
	dom.style_set(e.host, .Width, "100%")
	apply_theme(e)
	c := tree.controller
	explorer_check(e, trees.file_tree_controller_load_on_expand(c, {e, explorer_load_children}))
	base.store_add(&e.tree_store, trees.file_tree_controller_subscribe(c, e, on_tree_change))
	if len(expanded) > 0 do trees.file_tree_controller_set_expanded_paths(c, expanded)
	explorer_sync_roots(e)
}

@(private = "file")
tree_destroy :: proc(e: ^Explorer) {
	base.store_clear(&e.tree_store)
	tree := e.tree
	e.tree, e.host, e.was_editing = nil, nil, false
	for root in e.roots do item_remove(e, root)
	clear(&e.roots)
	if tree != nil do trees.file_tree_destroy(tree)
	explorer_sweep(e)
}

// After settings that change what every folder shows.
@(private = "file")
tree_rebuild :: proc(e: ^Explorer) {
	if e.tree == nil do return
	expanded := trees.file_tree_controller_get_expanded_paths(e.tree.controller, temp())
	focused := explorer_item(e, trees.file_tree_controller_get_focused_path(e.tree.controller))
	had_focus := trees.file_tree_has_focus(e.tree)
	uri: base.Uri
	if focused != nil do uri = base.uri_clone(focused.resource, temp())
	tree_destroy(e)
	tree_create(e, expanded)
	if focused != nil do explorer_select(e, uri, had_focus)
}

@(private = "file")
apply_theme :: proc(e: ^Explorer) {
	if theme := wb.application_theme(); theme != nil && e.host != nil do trees.apply_theme_to_tree(e.host, theme)
}

@(private = "file")
on_expanded :: proc(data: rawptr, path: string, expanded: bool) {
	e := (^Explorer)(data)
	e.click_toggled = true
	item := explorer_item(e, path)
	if item == nil || item.is_directory do return
	if expanded {
		key, _ := delete_key(&e.closed_nests, path)
		delete(key, heap())
	} else if path not_in e.closed_nests {
		e.closed_nests[strings.clone(path, heap())] = {}
	}
}

@(private = "file")
on_tree_change :: proc(data: rawptr, _: bool) {
	e := (^Explorer)(data)
	if e.tree == nil do return
	editing := explorer_is_editing(e)
	if editing != e.was_editing {
		e.was_editing = editing
		update_focus(e)
		// Not now: the tree still completes the edit
		if !editing && e.has_postponed do schedule_refresh(e)
	}
	focused := trees.file_tree_controller_get_focused_path(e.tree.controller)
	if focused != e.focused {
		wb.sh_assign(&e.focused, focused)
		explorer_update_keys(e, explorer_item(e, focused))
	}
}

// The context keys of the item that commands act on. nil = the empty space.
@(private)
explorer_update_keys :: proc(e: ^Explorer, item: ^Explorer_Item) {
	target := item
	if target == nil && len(e.roots) > 0 do target = e.roots[len(e.roots) - 1]
	platform.context_key_set(e.keys.folder, target == nil || target.is_directory)
	platform.context_key_set(e.keys.root, target == nil || target.parent == nil)
	platform.context_key_set(e.keys.readonly, target != nil && target.readonly)
	targets := explorer_targets(e, item)
	platform.context_key_set(e.keys.pair, len(targets) == 2 && !targets[0].is_directory && !targets[1].is_directory)
	platform.context_key_set(e.keys.nests, target != nil && target.nest_count > 0)
	platform.context_key_set(e.keys.trash, target != nil && target.parent != nil && wb.sh_bool(e.w, "files.enableTrash", true) && has_trash(e.w.services.files, target.resource))
	wb.set_resource_keys(e.w, e.view.context_keys, target.resource if target != nil else base.Uri{})
}

@(private)
explorer_update_focus :: proc(e: ^Explorer, focused: bool) {
	e.has_focus = focused
	update_focus(e)
	if focused do base.fire(&e.on_did_focus, struct{}{})
}

@(private = "file")
update_focus :: proc(e: ^Explorer) {
	platform.context_key_set(e.keys.focus, e.has_focus && !e.was_editing)
}

@(private)
explorer_focus :: proc(e: ^Explorer) {
	if e.tree == nil do return
	c := e.tree.controller
	if trees.file_tree_controller_get_focused_path(c) == "" do trees.file_tree_controller_focus_first_item(c)
	trees.file_tree_focus(e.tree)
}

// "" takes the message away.
@(private)
explorer_show_message :: proc(e: ^Explorer, message: string) {
	if e.message == message do return
	wb.sh_assign(&e.message, message)
	wb.view_set_message(e.view, message)
}

@(private = "file")
update_empty :: proc(e: ^Explorer) {
	wb.view_set_empty(e.view, len(e.w.workspace.folders) == 0)
	title := "No Folder Opened"
	if len(e.w.workspace.folders) > 0 do title = wb.workspace_label(e.w, temp())
	wb.view_set_title(e.view, title)
}

// ---------------------------------------------------------------------------------------------------------------------
// Listening

@(private = "file")
listen :: proc(e: ^Explorer) {
	w := e.w
	s := &e.store
	base.store_add(s, base.subscribe(&w.workspace_info.service.on_did_change_workspace_folders, e, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
		e := (^Explorer)(data)
		if explorer_is_editing(e) do trees.file_tree_controller_cancel_renaming(e.tree.controller)
		explorer_sync_roots(e)
		update_empty(e)
	}))
	base.store_add(s, base.subscribe(&w.services.files.on_did_files_change, e, on_files_change))
	base.store_add(s, base.subscribe(&w.services.files.on_did_run_operation, e, proc(data: rawptr, event: platform.File_Operation_Event) {
		e := (^Explorer)(data)
		explorer_refresh(e, explorer_find(e, base.resources_dirname(event.resource, temp())))
		if event.target != nil do explorer_refresh(e, explorer_find(e, base.resources_dirname(event.target.resource, temp())))
	}))
	base.store_add(s, base.subscribe(&w.services.configuration.on_did_change_configuration, e, on_configuration_change))
	base.store_add(s, base.subscribe(&w.editors.on_did_active_editor_change, e, proc(data: rawptr, _: struct{}) {explorer_auto_reveal((^Explorer)(data))}))
	base.store_add(s, base.subscribe(&w.editors.on_did_visible_editors_change, e, on_visible_editors_change))
	base.store_add(s, platform.marker_service_on_marker_changed(w.services.markers, e, proc(data: rawptr, _: []base.Uri) {
		e := (^Explorer)(data)
		if e.problems_timer != 0 do return
		e.problems_timer = base.set_timeout(150, e, proc(data: rawptr) {
			e := (^Explorer)(data)
			e.problems_timer = 0
			explorer_count_problems(e)
			explorer_redraw(e)
		})
	}))
	explorer_listen_decorations(e)
	base.store_add(s, base.subscribe(&wb.application().themes.on_did_change, e, proc(data: rawptr, _: ^theming.Theme) {
		apply_theme((^Explorer)(data))
		explorer_redraw((^Explorer)(data))
	}))
	base.store_add(s, base.subscribe(&wb.application().themes.on_did_change_icons, e, proc(data: rawptr, _: struct{}) {explorer_redraw((^Explorer)(data))}))
	base.store_add(s, base.subscribe(&e.f.operations.on_did_change_running, e, proc(data: rawptr, running: bool) {
		e := (^Explorer)(data)
		if running == e.is_running do return
		e.is_running = running
		if running do wb.view_progress_begin(e.view)
		else do wb.view_progress_end(e.view)
	}))
}

@(private)
explorer_redraw :: proc(e: ^Explorer) {
	if e.tree != nil do trees.file_tree_refresh_rows(e.tree)
}

@(private = "file")
on_configuration_change :: proc(data: rawptr, event: ^platform.Configuration_Change_Event) {
	e := (^Explorer)(data)
	if !wb.sh_affects(event, "explorer", "files.exclude", "problems.decorations.enabled", "workbench.tree.enableStickyScroll") do return
	read_settings(e)
	switch {
	case wb.sh_affects(event, "explorer.fileNesting", "explorer.compactFolders", "explorer.excludeGitIgnore", "explorer.enableDragAndDrop",
	     "workbench.tree.enableStickyScroll", "explorer.sortOrder"): // the times of files are only read for "modified"
		tree_rebuild(e)
	case wb.sh_affects(event, "files.exclude"):
		for root in e.roots {
			exclude_rules_release(root.excludes)
			root.excludes = exclude_rules_for_folder(e.w, root.resource, "files.exclude")
		}
		explorer_refresh_all(e)
	case wb.sh_affects(event, "explorer.sortOrderReverse", "explorer.sortOrderLexicographicOptions"):
		explorer_sort(e)
	case wb.sh_affects(event, "explorer.decorations", "problems.decorations.enabled"):
		explorer_count_problems(e)
		explorer_redraw(e)
	}
}

// The folder that shows something at or around a uri: itself, or the nearest one that is known.
@(private = "file")
nearest_folder :: proc(e: ^Explorer, uri: base.Uri) -> ^Explorer_Item {
	folder := folder_of(e.w, uri)
	if folder == nil do return nil
	for at := base.resources_dirname(uri, temp()); uri_is_inside(at, folder.uri); at = base.resources_dirname(at, temp()) {
		if item := explorer_find(e, at); item != nil do return item
		if len(at.path) <= 1 do break
	}
	return nil
}

@(private = "file")
on_files_change :: proc(data: rawptr, event: ^platform.File_Changes_Event) {
	e := (^Explorer)(data)
	add :: proc(e: ^Explorer, item: ^Explorer_Item) {
		if item == nil || item.id in e.pending || !item.is_resolved && item.load == nil && !item.failed do return
		e.pending[strings.clone(item.id, heap())] = {}
	}
	for list in ([][]base.Uri{event.added, event.deleted}) do for uri in list {
		add(e, explorer_find(e, base.resources_dirname(uri, temp())))
		// The folder of the window itself came back or went away
		if item := explorer_find(e, uri); item != nil && item.parent == nil do add(e, item)
	}
	for uri in event.updated {
		if e.exclude_git_ignore && uri_name(uri) == ".gitignore" {
			walk :: proc(e: ^Explorer, item: ^Explorer_Item) {
				for child in item.children do walk(e, child)
				if item.is_directory do add(e, item)
			}
			if folder := explorer_find(e, base.resources_dirname(uri, temp())); folder != nil do walk(e, folder)
		} else if e.order == .Modified {
			add(e, explorer_find(e, base.resources_dirname(uri, temp())))
		}
	}
	if len(e.pending) > 0 do schedule_refresh(e)
}

@(private = "file")
schedule_refresh :: proc(e: ^Explorer) {
	if e.refresh_timer != 0 do return
	e.refresh_timer = base.set_timeout(100, e, proc(data: rawptr) {
		e := (^Explorer)(data)
		e.refresh_timer = 0
		if !explorer_is_editing(e) do explorer_run_postponed(e)
		for id in e.pending {
			explorer_refresh(e, e.by_id[id])
			delete(id, heap())
		}
		clear(&e.pending)
	})
}

@(private = "file")
collect_shown :: proc(e: ^Explorer) {
	for uri in e.shown do base.uri_destroy(uri, heap())
	clear(&e.shown)
	if e.w.editors.visible_inputs == nil do return
	for input in e.w.editors.visible_inputs(e.w.editors.data, temp()) do if uri, ok := input.resource.?; ok {
		append(&e.shown, base.uri_clone(uri, heap()))
	}
}

// Hidden files show as long as an editor shows them.
@(private = "file")
on_visible_editors_change :: proc(data: rawptr, _: struct{}) {
	e := (^Explorer)(data)
	before := make([dynamic]base.Uri, temp())
	for uri in e.shown do append(&before, base.uri_clone(uri, temp()))
	collect_shown(e)
	has :: proc(list: []base.Uri, uri: base.Uri) -> bool {
		for other in list do if same_uri(other, uri) do return true
		return false
	}
	is_excluded :: proc(e: ^Explorer, uri: base.Uri) -> bool {
		item := explorer_find(e, uri)
		return item == nil || item.is_excluded || item.parent != nil && item.parent.is_excluded
	}
	for uri in e.shown do if !has(before[:], uri) && is_excluded(e, uri) do explorer_refresh(e, nearest_folder(e, uri))
	for uri in before do if !has(e.shown[:], uri) {
		// The outermost item that only the editor had brought in
		item := explorer_find(e, uri)
		for item != nil && item.parent != nil && (item.is_excluded || item.parent.is_excluded) do item = item.parent
		if item != nil && is_excluded(e, uri) do explorer_refresh(e, item_folder(item))
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// State

@(private = "file")
save_state :: proc(e: ^Explorer) {
	if e.tree == nil || len(e.roots) == 0 do return
	o := base.js_object_create(temp())
	expanded := base.js_array_create(temp())
	for path in trees.file_tree_controller_get_expanded_paths(e.tree.controller, temp()) do append(&expanded.items, base.js_string(path, temp()))
	closed := base.js_array_create(temp())
	for key in e.closed_nests do append(&closed.items, base.js_string(key, temp()))
	base.js_object_set(o, "expanded", expanded)
	base.js_object_set(o, "closedNests", closed)
	platform.storage_service_store(e.w.services.storage, STATE_KEY, base.Js_Value(o), .Workspace, .Machine)
}

@(private = "file")
restore_state :: proc(e: ^Explorer) -> (expanded: []string, ok: bool) {
	o := platform.storage_service_get_object(e.w.services.storage, STATE_KEY, .Workspace, temp()).(^base.Js_Object) or_return
	strings_of :: proc(v: base.Js_Value) -> []string {
		list, is_list := v.(^base.Js_Array)
		if !is_list do return nil
		out := make([dynamic]string, temp())
		for item in list.items do if text := wb.sh_text(item); text != "" do append(&out, text)
		return out[:]
	}
	for key in strings_of(base.js_object_get(o, "closedNests")) do if key not_in e.closed_nests do e.closed_nests[strings.clone(key, heap())] = {}
	return strings_of(base.js_object_get(o, "expanded")), true
}

// ---------------------------------------------------------------------------------------------------------------------
// Showing a file

@(private = "file")
Reveal :: struct {
	window:    int,
	number:    int,
	uri:       base.Uri, // owned
	refreshed: bool,
	data:      rawptr,
	then:      proc(e: ^Explorer, item: ^Explorer_Item, data: rawptr), // nil item: it is not there, or another request came
	drop:      proc(data: rawptr),
}

// Finds the item of a resource, reading the folders on the way. `drop` frees `data` afterwards, in any case.
@(private)
explorer_locate :: proc(e: ^Explorer, uri: base.Uri, data: rawptr, then: proc(e: ^Explorer, item: ^Explorer_Item, data: rawptr), drop: proc(data: rawptr) = nil) {
	r := new(Reveal, heap())
	e.reveal += 1
	r^ = {window = e.w.id, number = e.reveal, uri = base.uri_clone(uri, heap()), data = data, then = then, drop = drop}
	reveal_step(e, r)
}

@(private = "file")
reveal_end :: proc(e: ^Explorer, r: ^Reveal, item: ^Explorer_Item) {
	if e != nil do r.then(e, item, r.data)
	if r.drop != nil do r.drop(r.data)
	base.uri_destroy(r.uri, heap())
	free(r, heap())
}

@(private = "file")
reveal_step :: proc(e: ^Explorer, r: ^Reveal) {
	if e == nil || e.tree == nil || r.number != e.reveal {
		reveal_end(e, r, nil)
		return
	}
	if item := explorer_find(e, r.uri); item != nil {
		reveal_end(e, r, item)
		return
	}
	folder := nearest_folder(e, r.uri)
	if folder == nil || !folder.is_directory || folder.failed || folder.is_resolved && r.refreshed {
		reveal_end(e, r, nil)
		return
	}
	// A folder that was read may be out of date: once more, but only the last one
	if folder.is_resolved do r.refreshed = true
	p := explorer_load(e, folder)
	defer base.promise_release(p)
	_ = base.promise_then(p, r, proc(data: rawptr, _: bool, _: base.Error) {
		r := (^Reveal)(data)
		reveal_step(explorer_in(r.window), r)
	}, proc(data: rawptr) {reveal_end(nil, (^Reveal)(data), nil)})
}

@(private)
Select_Options :: struct {
	focus:     bool, // give the keyboard to the tree
	no_scroll: bool,
}

// Selects the item and opens the folders around it.
@(private)
explorer_select_item :: proc(e: ^Explorer, item: ^Explorer_Item, options: Select_Options) {
	if e.tree == nil || item == nil || item.key == "" do return
	c := e.tree.controller
	key := strings.clone(item.key, temp())
	if options.no_scroll {
		// The folders open, the view stays where it is
		top := key
		for {
			at := strings.last_index_byte(strings.trim_suffix(top, "/"), '/')
			if at < 0 do break
			top = key[:at + 1]
			if handle, ok := trees.file_tree_controller_get_item(c, top, temp()); ok && !trees.item_is_expanded(handle) do trees.item_expand(handle)
		}
		trees.file_tree_controller_select_only_path(c, key)
	} else {
		trees.file_tree_controller_reveal_path(c, key, .Nearest, true, true)
	}
	if options.focus do trees.file_tree_focus(e.tree)
}

@(private)
explorer_select :: proc(e: ^Explorer, uri: base.Uri, focus := false, no_scroll := false) {
	explorer_locate(e, uri, new_clone(Select_Options{focus, no_scroll}, heap()), proc(e: ^Explorer, item: ^Explorer_Item, data: rawptr) {
		explorer_select_item(e, item, (^Select_Options)(data)^)
	}, proc(data: rawptr) {free(data, heap())})
}

// Opens the explorer and selects a file or folder of the workspace in it.
explorer_reveal :: proc(w: ^wb.Workbench, uri: base.Uri, focus := true) {
	wb.views_open_view(w, EXPLORER_VIEW_ID, focus)
	if e := explorer_of(w); e != nil do explorer_select(e, uri, focus)
}

// Follows the active editor.
@(private)
explorer_auto_reveal :: proc(e: ^Explorer) {
	if e.tree == nil || !e.view.visible || explorer_is_editing(e) || e.w.editors.active_input == nil do return
	mode := wb.sh_string(e.w, "explorer.autoReveal")
	value := platform.configuration_service_get_value(e.w.services.configuration, "explorer.autoReveal")
	if on, is_bool := value.(bool); is_bool && !on do return
	input := e.w.editors.active_input(e.w.editors.data)
	if input == nil do return
	uri, ok := input.resource.?
	if !ok || same_uri(uri, e.revealed) do return
	folder := folder_of(e.w, uri)
	if folder == nil do return
	base.uri_destroy(e.revealed, heap())
	e.revealed = base.uri_clone(uri, heap())
	if item := explorer_find(e, uri); item != nil && slice.contains(trees.file_tree_controller_get_selected_paths(e.tree.controller, temp()), item.key) do return

	rules := exclude_rules_for_folder(e.w, folder.uri, "explorer.autoRevealExclude")
	defer exclude_rules_release(rules)
	path := strings.trim_prefix(uri.path[min(len(strings.trim_suffix(folder.uri.path, "/")), len(uri.path)):], "/")
	excluded := false
	for i in 1 ..= len(path) do if i == len(path) || path[i] == '/' {
		part := path[:i]
		excluded, _ = exclude_rules_evaluate(rules, {path = part, name = part[strings.last_index_byte(part, '/') + 1:], is_directory = i < len(path), is_parent_excluded = excluded})
		if excluded do return
	}
	explorer_select(e, uri, false, mode == "focusNoScroll")
}

// The resources that a command would act on: the selection, or the focused item. In the allocator.
explorer_selected_resources :: proc(w: ^wb.Workbench, allocator := context.allocator) -> []base.Uri {
	e := explorer_of(w)
	if e == nil do return nil
	items := explorer_targets(e, nil)
	out := make([]base.Uri, len(items), allocator)
	for item, i in items do out[i] = base.uri_clone(item.resource, allocator)
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Input of the view around the tree

@(private = "file")
explorer_listen_input :: proc(e: ^Explorer) {
	body := e.view.body
	s := &e.store
	wb.sh_listen(s, body, .Focusin, e, proc(data: rawptr, _: ^dom.Event) {explorer_update_focus((^Explorer)(data), true)})
	wb.sh_listen(s, body, .Focusout, e, proc(data: rawptr, event: ^dom.Event) {
		e := (^Explorer)(data)
		if event.related_target == nil || !dom.contains_composed(e.view.body, event.related_target) do explorer_update_focus(e, false)
	})
	wb.sh_listen(s, body, .Click, e, proc(data: rawptr, _: ^dom.Event) {(^Explorer)(data).click_toggled = false}, true)
	wb.sh_listen(s, body, .Dblclick, e, proc(data: rawptr, _: ^dom.Event) {(^Explorer)(data).click_toggled = false}, true)
	wb.sh_listen(s, body, .Key_Down, e, on_key_down, true)
	wb.sh_listen(s, body, .Contextmenu, e, proc(data: rawptr, event: ^dom.Event) {
		if event.default_prevented do return
		dom.prevent_default(event)
		dom.stop_propagation(event)
		explorer_show_menu((^Explorer)(data), nil, base_ui.standard_mouse_event(event), nil)
	})
	explorer_listen_drop(e)
}

@(private = "file")
on_key_down :: proc(data: rawptr, event: ^dom.Event) {
	e := (^Explorer)(data)
	if e.tree == nil || event.is_composing do return
	if explorer_is_editing(e) {
		if event.key == "Enter" && explorer_commit_nested(e) {
			dom.prevent_default(event)
			dom.stop_propagation(event)
		}
		return
	}
	if event.key != "Enter" && event.key != "Escape" || e.tree.view == nil || e.tree.view.menu.open || trees.file_tree_controller_is_search_open(e.tree.controller) do return
	// The tree would open the item, but the key can belong to a command, such as Rename
	std := base_ui.standard_keyboard_event(event)
	if platform.keybinding_service_dispatch_event(e.w.services.keybindings, pui.to_keyboard_event(&std), event.target) {
		dom.prevent_default(event)
		dom.stop_propagation(event)
	}
}
