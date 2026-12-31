// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/files/common/explorerModel.ts and
// browser/explorerService.ts (MIT)
// The files and folders that the explorer knows, read folder by folder, and how they become rows of package `trees`.
//
// The key of an item is its path in the tree. In a window with one folder it is relative to that folder. In a workspace it begins with a
// name for the folder that is unique. A file that others nest below has a key that ends in '/', like a folder, and theirs begin with it.
package wb_files

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

Explorer_Item :: struct {
	resource:         base.Uri, // owned, like all strings
	name:             string,
	key:              string, // "" for the only folder of a window without a workspace
	id:               string, // for comparing resources
	parent:           ^Explorer_Item, // the folder on the disk; nil for a root
	children:         [dynamic]^Explorer_Item, // of a folder, without those that are hidden
	nested_in:        ^Explorer_Item, // the file that this one shows below
	nest_count:       int,
	was_nest:         bool,
	is_directory:     bool,
	is_symbolic_link: bool,
	readonly:         bool,
	is_excluded:      bool, // by files.exclude, but something in it is not
	is_resolved:      bool, // `children` are known
	failed:           bool, // to read it
	mtime:            i64,
	sort_mtime:       i64, // of the moment when the tree was sorted
	load:             ^Folder_Load,
	request:          ^base.Promise(trees.Child_Page_Result), // the tree waits for the children
	needs_refresh:    bool, // after the edit
	// Of a root:
	index:            int,
	excludes:         ^Exclude_Rules,
	ignore_file:      ^Ignore_File, // also of other folders
}

@(private)
Folder_Load :: struct {
	window:  int,
	item:    ^Explorer_Item, // nil once it is gone
	promise: ^base.Promise(bool),
	again:   bool, // something changed since it began
}

@(private)
item_id :: proc(uri: base.Uri, allocator := context.allocator) -> string {
	return base.ext_uri_get_comparison_key(base.EXT_URI_BIASED_IGNORE_PATH_CASE, uri, allocator = allocator)
}

@(private)
item_root :: proc(item: ^Explorer_Item) -> ^Explorer_Item {
	root := item
	for root.parent != nil do root = root.parent
	return root
}

// Relative to the workspace folder. Borrowed from the item.
@(private)
item_path :: proc(item: ^Explorer_Item) -> string {
	root := item_root(item)
	return strings.trim_prefix(item.resource.path[min(len(strings.trim_suffix(root.resource.path, "/")), len(item.resource.path)):], "/")
}

// The folder that a new neighbour of the item goes to.
@(private)
item_folder :: proc(item: ^Explorer_Item) -> ^Explorer_Item {
	return item if item == nil || item.is_directory else item.parent
}

@(private)
item_is_in :: proc(item, folder: ^Explorer_Item) -> bool {
	for i := item; i != nil; i = i.parent do if i == folder do return true
	return false
}

@(private)
explorer_find :: proc(e: ^Explorer, uri: base.Uri) -> ^Explorer_Item {
	return e.by_id[item_id(uri, temp())]
}

// The item of a path of the tree, with or without the slash at its end.
@(private)
explorer_item :: proc(e: ^Explorer, key: string) -> ^Explorer_Item {
	if key == "" do return nil
	if item, ok := e.by_key[key]; ok do return item
	if strings.has_suffix(key, "/") do return e.by_key[strings.trim_suffix(key, "/")]
	return e.by_key[strings.concatenate({key, "/"}, temp())]
}

// ---------------------------------------------------------------------------------------------------------------------
// Items

@(private = "file")
item_create :: proc(e: ^Explorer, uri: base.Uri, parent: ^Explorer_Item, is_directory: bool) -> ^Explorer_Item {
	item := new(Explorer_Item, heap())
	item.resource, item.parent, item.is_directory = base.uri_clone(uri, heap()), parent, is_directory
	item.name = strings.clone(uri_name(uri), heap())
	item.children.allocator = heap()
	item.id = item_id(uri, heap())
	index_id(e, item)
	return item
}

@(private = "file")
index_id :: proc(e: ^Explorer, item: ^Explorer_Item) {
	delete_key(&e.by_id, item.id) // so that the map has the string of the new item
	e.by_id[item.id] = item
}

@(private = "file")
unindex_id :: proc(e: ^Explorer, item: ^Explorer_Item) {
	if e.by_id[item.id] == item do delete_key(&e.by_id, item.id)
}

// The old key still finds the item until sweep: the tree compares and draws old rows while it changes.
@(private = "file")
set_key :: proc(e: ^Explorer, item: ^Explorer_Item, key: string) {
	if item.key == key && e.by_key[key] == item do return
	own := strings.clone(key, heap())
	if item.key != "" do append(&e.old_keys, item.key)
	item.key = own
	if own == "" do return
	delete_key(&e.by_key, own)
	e.by_key[own] = item
}

@(private = "file")
key_of_child :: proc(parent_key: string, item: ^Explorer_Item) -> string {
	return strings.concatenate({parent_key, item.name, "/" if item.is_directory || item.nest_count > 0 else ""}, temp())
}

// The item no longer counts. sweep frees it.
@(private)
item_remove :: proc(e: ^Explorer, item: ^Explorer_Item) {
	for child in item.children do item_remove(e, child)
	unindex_id(e, item)
	if item.load != nil do item.load.item = nil
	item.load = nil
	append(&e.dead, item)
}

@(private = "file")
item_free :: proc(item: ^Explorer_Item) {
	base.uri_destroy(item.resource, heap())
	delete(item.name, heap())
	delete(item.id, heap())
	delete(item.key, heap())
	delete(item.children)
	if item.request != nil {
		base.promise_reject(item.request, base.cancellation_error())
		base.promise_release(item.request)
	}
	exclude_rules_release(item.excludes)
	ignore_file_destroy(item.ignore_file)
	free(item, heap())
}

// Forgets old keys and removed items, after the tree has changed.
@(private)
explorer_sweep :: proc(e: ^Explorer) {
	for key in e.old_keys {
		if item, ok := e.by_key[key]; ok && item.key != key do delete_key(&e.by_key, key)
		delete(key, heap())
	}
	clear(&e.old_keys)
	for item in e.dead do if item.key != "" && e.by_key[item.key] == item do delete_key(&e.by_key, item.key)
	for item in e.dead do item_free(item)
	clear(&e.dead)
}

// Gives the item another name and moves everything in it along, before the disk has it. The tree has to move as well.
@(private)
item_rename :: proc(e: ^Explorer, item: ^Explorer_Item, uri: base.Uri) {
	rekey :: proc(e: ^Explorer, item: ^Explorer_Item, from, to: base.Uri, parent_key: string) {
		unindex_id(e, item)
		moved := uri_moved(item.resource, from, to, heap())
		base.uri_destroy(item.resource, heap())
		item.resource = moved
		delete(item.id, heap())
		item.id = item_id(moved, heap())
		index_id(e, item)
		set_key(e, item, key_of_child(parent_key, item))
		for child in item.children do if child.nested_in == nil do rekey(e, child, from, to, item.key)
		for child in item.children do if child.nested_in != nil do rekey(e, child, from, to, child.nested_in.key)
	}
	from := base.uri_clone(item.resource, temp())
	delete(item.name, heap())
	item.name = strings.clone(uri_name(uri), heap())
	parent_key := item.nested_in.key if item.nested_in != nil else item.parent.key if item.parent != nil else ""
	rekey(e, item, from, uri, parent_key)
	if item.nest_count > 0 && item.parent != nil do for other in item.parent.children do if other.nested_in == item {
		set_key(e, other, key_of_child(item.key, other))
	}
}

// An item that the user just made.
@(private)
item_add_new :: proc(e: ^Explorer, parent: ^Explorer_Item, uri: base.Uri, is_directory: bool) -> ^Explorer_Item {
	item := item_create(e, uri, parent, is_directory)
	item.is_resolved = is_directory
	append(&parent.children, item)
	set_key(e, item, key_of_child(parent.key, item))
	return item
}

// ---------------------------------------------------------------------------------------------------------------------
// The folders of the window

// Makes the roots the same as the folders of the window. Items of folders that stay are kept.
@(private)
explorer_sync_roots :: proc(e: ^Explorer) {
	folders := e.w.workspace.folders
	old := slice.clone(e.roots[:], temp())
	clear(&e.roots)
	for folder, i in folders {
		root: ^Explorer_Item
		for &r in old do if r != nil && same_uri(r.resource, folder.uri) {
			root, r = r, nil
			break
		}
		if root == nil do root = item_create(e, folder.uri, nil, true)
		append(&e.roots, root)
		root.index = i
		if root.name != folder.name {
			delete(root.name, heap())
			root.name = strings.clone(folder.name, heap())
		}
		if root.excludes == nil do root.excludes = exclude_rules_for_folder(e.w, folder.uri, "files.exclude")
	}
	for r in old do if r != nil do item_remove(e, r)
	if e.tree == nil do return

	c := e.tree.controller
	if !e.is_multi {
		if len(e.roots) > 0 && !e.roots[0].is_resolved do base.promise_release(explorer_load(e, e.roots[0]))
		explorer_sweep(e)
		return
	}
	paths, unloaded := make([dynamic]string, temp()), make([dynamic]string, temp())
	for root in e.roots {
		if root.key == "" {
			// The path would not survive as one segment, the name does
			name, _ := strings.replace_all(root.name if root.name != "" else "folder", "/", ":", temp())
			key := strings.concatenate({name, "/"}, temp())
			for n := 2; (key in e.by_key); n += 1 do key = fmt.tprintf("%s (%d)/", name, n)
			set_key(e, root, key)
		}
		append(&paths, root.key)
		if !root.is_resolved do append(&unloaded, root.key)
	}
	explorer_check(e, trees.file_tree_controller_replace_children(c, "", {paths[:], unloaded[:]}))
	explorer_sweep(e)
	// The order may be another one now
	explorer_check(e, trees.file_tree_controller_set_sort(c, {e, explorer_compare}))
}

@(private)
explorer_check :: proc(e: ^Explorer, err: base.Error) {
	if err == nil do return
	wb.sh_report(e.w, err)
	base.error_destroy(err)
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading folders

// Reads a folder, or joins the reading that runs. Resolves with false when it cannot be read. The promise belongs to the caller.
@(private)
explorer_load :: proc(e: ^Explorer, item: ^Explorer_Item) -> ^base.Promise(bool) {
	if item.load == nil {
		l := new(Folder_Load, heap())
		l^ = {window = e.w.id, item = item, promise = base.promise_create(bool)}
		item.load = l
		load_start(e, l)
	}
	return base.promise_retain(item.load.promise)
}

@(private = "file")
load_start :: proc(e: ^Explorer, l: ^Folder_Load) {
	l.again = false
	p := platform.file_service_resolve(e.w.services.files, l.item.resource, {resolve_metadata = e.order == .Modified})
	defer base.promise_release(p)
	_ = base.promise_then(p, l, proc(data: rawptr, stat: platform.File_Stat, err: base.Error) {
		l := (^Folder_Load)(data)
		e := explorer_in(l.window)
		switch {
		case e == nil || l.item == nil: load_end(l, false)
		case l.again: load_start(e, l)
		case explorer_is_editing(e):
			// The row of the edit would go away
			l.item.needs_refresh = true
			e.has_postponed = true
			item := l.item
			item.load = nil
			load_end(l, true)
		case err != nil:
			load_failed(e, l, err)
		case:
			item := l.item
			item.load = nil
			item_merge(e, item, stat)
			load_end(l, true)
		}
	}, proc(data: rawptr) {
		l := (^Folder_Load)(data)
		if l.item != nil do l.item.load = nil
		load_end(l, false)
	})
}

@(private = "file")
load_end :: proc(l: ^Folder_Load, ok: bool) {
	base.promise_resolve(l.promise, ok)
	base.promise_release(l.promise)
	free(l, heap())
}

@(private = "file")
load_failed :: proc(e: ^Explorer, l: ^Folder_Load, err: base.Error) {
	item := l.item
	item.load = nil
	item.failed = true
	message := (err.? or_else {}).message
	if item.request != nil {
		base.promise_reject(item.request, base.error_clone(err))
		base.promise_release(item.request)
		item.request = nil
	} else if item.is_resolved && item.parent != nil {
		// Its folder knows whether it still exists
		explorer_refresh(e, item.parent)
	}
	if item.parent == nil && !e.is_multi {
		explorer_show_message(e, fmt.tprintf("Unable to read the folder '%s': %s", item.name, message))
	}
	load_end(l, false)
}

// Reads a folder again if it was read before.
@(private)
explorer_refresh :: proc(e: ^Explorer, item: ^Explorer_Item) {
	switch {
	case item == nil || !item.is_directory:
	case item.load != nil: item.load.again = true
	case explorer_is_editing(e): item.needs_refresh, e.has_postponed = true, true
	case item.is_resolved || item.failed: base.promise_release(explorer_load(e, item))
	}
}

// Reads every folder that was read before.
@(private)
explorer_refresh_all :: proc(e: ^Explorer) {
	walk :: proc(e: ^Explorer, item: ^Explorer_Item) {
		if !item.is_directory do return
		explorer_refresh(e, item)
		for child in item.children do walk(e, child)
	}
	for root in e.roots do walk(e, root)
}

// What had to wait for the end of an edit.
@(private)
explorer_run_postponed :: proc(e: ^Explorer) {
	if !e.has_postponed do return
	e.has_postponed = false
	walk :: proc(e: ^Explorer, item: ^Explorer_Item) {
		if item.needs_refresh {
			item.needs_refresh = false
			base.promise_release(explorer_load(e, item))
		}
		for child in item.children do walk(e, child)
	}
	for root in e.roots do walk(e, root)
}

// The tree opened a folder that was not read yet.
@(private)
explorer_load_children :: proc(data: rawptr, directory: string, _: Maybe(string), _: base.Cancellation_Token) -> ^base.Promise(trees.Child_Page_Result) {
	e := (^Explorer)(data)
	item := explorer_item(e, directory)
	if item == nil || !item.is_directory do return base.promise_resolved(trees.Child_Page_Result{})
	if item.request != nil {
		base.promise_reject(item.request, base.cancellation_error())
		base.promise_release(item.request)
	}
	// item_merge replaces the children, which completes the request of the tree. Only failures use this promise
	p := base.promise_create(trees.Child_Page_Result)
	item.request = base.promise_retain(p)
	base.promise_release(explorer_load(e, item))
	return p
}

// ---------------------------------------------------------------------------------------------------------------------
// Exclusion

@(private = "file")
MAX_IGNORE_FILE :: 1 << 20

@(private = "file")
read_ignore_file :: proc(item: ^Explorer_Item, ignore_case: bool) {
	ignore_file_destroy(item.ignore_file)
	item.ignore_file = nil
	if item.resource.scheme != base.SCHEMAS_FILE do return
	path := strings.concatenate({base.uri_fs_path(item.resource, temp()), "/.gitignore"}, temp())
	// A pipe with this name would block
	if disk_kind_of(path, true) != .File do return
	if size := disk_file_size(path); size <= 0 || size > MAX_IGNORE_FILE do return
	data, err := os.read_entire_file(path, heap())
	defer delete(data, heap())
	if err == nil do item.ignore_file = ignore_file_parse(string(data), ignore_case)
}

// The nearest .gitignore that says something decides.
@(private = "file")
is_git_ignored :: proc(e: ^Explorer, parent: ^Explorer_Item, path: string, is_directory: bool) -> bool {
	if !e.exclude_git_ignore do return false
	for folder := parent; folder != nil; folder = folder.parent {
		if folder.ignore_file == nil do continue
		start := len(item_path(folder))
		if start > 0 do start += 1
		switch ignore_file_match(folder.ignore_file, path[start:], is_directory) {
		case .None:
		case .Ignored: return true
		case .Included: return false
		}
	}
	return false
}

// Whether an editor on the screen shows the resource or something in it.
@(private = "file")
is_in_editor :: proc(e: ^Explorer, uri: base.Uri) -> bool {
	for shown in e.shown do if uri_is_inside(shown, uri) do return true
	return false
}

@(private = "file")
is_hidden :: proc(e: ^Explorer, root, parent: ^Explorer_Item, stat: ^platform.File_Stat, siblings: ^map[string]struct{}) -> (hidden, excluded: bool) {
	path := item_path(parent)
	path = strings.concatenate({path, "/", stat.name}, temp()) if path != "" else stat.name
	is_excluded, is_visited := exclude_rules_evaluate(root.excludes, {
		path = path, name = stat.name, is_directory = stat.is_directory, is_parent_excluded = parent.is_excluded,
		is_ignored = is_git_ignored(e, parent, path, stat.is_directory),
		siblings = {siblings, proc(data: rawptr, name: string) -> bool {return name in (^map[string]struct{})(data)^}},
	})
	return is_excluded && !is_visited && !is_in_editor(e, stat.resource), is_excluded
}

// ---------------------------------------------------------------------------------------------------------------------
// Merging

// Takes over what the disk has. Items that stay keep their own children.
@(private = "file")
item_merge :: proc(e: ^Explorer, item: ^Explorer_Item, stat: platform.File_Stat) {
	c := e.tree.controller
	is_first := !item.is_resolved
	item.is_resolved, item.failed, item.needs_refresh = true, false, false
	root := item_root(item)
	if item.parent == nil && !e.is_multi do explorer_show_message(e, "")
	if e.exclude_git_ignore do read_ignore_file(item, !platform.file_service_has_capability(e.w.services.files, item.resource, .Path_Case_Sensitive))

	known := make(map[string]^Explorer_Item, temp())
	for child in item.children do known[child.name] = child
	siblings := make(map[string]struct{}, temp())
	for child in stat.children do siblings[child.name] = {}

	selected := trees.file_tree_controller_get_selected_paths(c, temp())
	selected_items := make([]^Explorer_Item, len(selected), temp())
	for &key, i in selected {
		selected_items[i] = explorer_item(e, key)
		key = strings.clone(key, temp()) // the tree frees them when it changes
	}
	focused := explorer_item(e, trees.file_tree_controller_get_focused_path(c))
	focused_key := strings.clone(focused.key, temp()) if focused != nil else ""

	next := make([dynamic]^Explorer_Item, 0, len(stat.children), heap())
	times_changed := false
	for &child in stat.children {
		hidden, excluded := is_hidden(e, root, item, &child, &siblings)
		if hidden do continue
		own, found := known[child.name]
		if found && own.is_directory == child.is_directory do delete_key(&known, child.name)
		else {
			own = item_create(e, child.resource, item, child.is_directory)
			own.sort_mtime = child.mtime
		}
		own.is_symbolic_link, own.readonly, own.is_excluded = child.is_symbolic_link, child.readonly, excluded
		own.mtime = child.mtime
		if own.sort_mtime != own.mtime do times_changed = true
		append(&next, own)
	}
	gone := make([dynamic]^Explorer_Item, temp())
	for _, child in known do append(&gone, child)
	delete(item.children)
	item.children = next
	assign_keys(e, item)
	for child in gone do item_remove(e, child)
	sync_children(e, item)

	// The tree forgets the rows whose key changed
	for i, n in selected_items do if i != nil && i.key != selected[n] && !slice.contains(e.dead[:], i) {
		keys := make([dynamic]string, temp())
		for s in selected_items do if s != nil && !slice.contains(e.dead[:], s) do append(&keys, s.key)
		trees.file_tree_controller_restore_selection(c, keys[:])
		break
	}
	if focused != nil && focused.key != focused_key && !slice.contains(e.dead[:], focused) do trees.file_tree_controller_focus_path(c, focused.key)
	if item.request != nil {
		base.promise_release(item.request)
		item.request = nil
	}
	explorer_sweep(e)
	if times_changed && e.order == .Modified do explorer_sort_later(e)

	// A folder that has only one folder shows as one row with it, so open that one as well
	if is_first && e.compact && len(item.children) == 1 && item.children[0].is_directory && !item.children[0].is_resolved && item.key != "" && item.parent != nil {
		if handle, ok := trees.file_tree_controller_get_item(c, item.key, temp()); ok && trees.item_is_expanded(handle) do expand(e, item.children[0])
	}
}

@(private = "file")
expand :: proc(e: ^Explorer, item: ^Explorer_Item) {
	if handle, ok := trees.file_tree_controller_get_item(e.tree.controller, item.key, temp()); ok do trees.item_expand(handle)
}

// Decides what nests where.
@(private = "file")
assign_keys :: proc(e: ^Explorer, folder: ^Explorer_Item) {
	files := make([dynamic]^Explorer_Item, temp())
	names := make([dynamic]string, temp())
	for child in folder.children {
		child.nested_in, child.nest_count = nil, 0
		if child.is_directory do continue
		append(&files, child)
		append(&names, child.name)
	}
	if e.nesting != nil && len(files) > 1 {
		nested := 0
		for parent, i in file_nesting_compute(e.nesting, names[:], folder.name, temp()) do if parent >= 0 && parent != i {
			files[i].nested_in = files[parent]
			files[parent].nest_count += 1
			nested += 1
		}
		// The tree would join the folder and its only row
		if e.compact && len(folder.children) - nested == 1 && folder.key != "" do for file in files do file.nested_in, file.nest_count = nil, 0
	}
	for child in folder.children do if child.nested_in == nil do set_key(e, child, key_of_child(folder.key, child))
	for child in folder.children do if child.nested_in != nil do set_key(e, child, key_of_child(child.nested_in.key, child))
}

// Tells the tree about the children of a folder.
@(private = "file")
sync_children :: proc(e: ^Explorer, folder: ^Explorer_Item) {
	c := e.tree.controller
	paths, unloaded := make([dynamic]string, temp()), make([dynamic]string, temp())
	for child in folder.children do if child.nested_in == nil {
		append(&paths, child.key)
		if child.is_directory && !child.is_resolved do append(&unloaded, child.key)
	}
	explorer_check(e, trees.file_tree_controller_replace_children(c, folder.key, {paths[:], unloaded[:]}))
	for child in folder.children {
		if child.is_directory do continue
		if child.nest_count == 0 {
			child.was_nest = false
			continue
		}
		clear(&paths)
		for other in folder.children do if other.nested_in == child do append(&paths, other.key)
		explorer_check(e, trees.file_tree_controller_replace_children(c, child.key, {paths = paths[:]}))
		if !child.was_nest && e.expand_nests && child.key not_in e.closed_nests do expand(e, child)
		child.was_nest = true
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Order

Explorer_Order :: enum u8 {
	Default,
	Mixed,
	Files_First,
	Type,
	Modified,
	Folders_Nests_Files,
}

@(private)
explorer_compare :: proc(data: rawptr, left, right: ^trees.Sort_Entry) -> int {
	e := (^Explorer)(data)
	// The row of a new item is always the first
	if left.basename == "\x01" || right.basename == "\x01" do return int(right.basename == "\x01") - int(left.basename == "\x01")
	a, b := e.by_key[left.path], e.by_key[right.path]
	if e.is_multi && left.depth == right.depth && a != nil && b != nil && a.parent == nil && b.parent == nil do return a.index - b.index
	one, other := left, right
	if e.reverse do a, b, one, other = b, a, right, left
	a_folder := a.is_directory if a != nil else one.is_directory
	b_folder := b.is_directory if b != nil else other.is_directory
	a_nests, b_nests := one.is_directory && !a_folder, other.is_directory && !b_folder

	folders := int(b_folder) - int(a_folder)
	switch e.order {
	case .Mixed:
	case .Files_First: if folders != 0 do return -folders
	case .Default, .Modified, .Type: if folders != 0 do return folders
	case .Folders_Nests_Files:
		if folders != 0 do return folders
		if a_nests != b_nests do return -1 if a_nests else 1
	}
	result := 0
	#partial switch e.order {
	case .Type: if !a_folder do result = compare_file_extensions(one.basename, other.basename, e.lexicographic)
	case .Modified:
		x := a.sort_mtime if a != nil else max(i64)
		y := b.sort_mtime if b != nil else max(i64)
		if x != y do return 1 if x < y else -1
	}
	if result == 0 do result = compare_file_names(one.basename, other.basename, e.lexicographic)
	// Never equal, or the order would depend on the past
	return result if result != 0 else strings.compare(one.basename, other.basename)
}

// The times of files changed. All rows sort again, at most twice in a second.
@(private = "file")
explorer_sort_later :: proc(e: ^Explorer) {
	if e.sort_timer != 0 do return
	e.sort_timer = base.set_timeout(500, e, proc(data: rawptr) {
		e := (^Explorer)(data)
		e.sort_timer = 0
		if explorer_is_editing(e) {
			explorer_sort_later(e)
			return
		}
		explorer_sort(e)
	})
}

@(private)
explorer_sort :: proc(e: ^Explorer) {
	walk :: proc(item: ^Explorer_Item) {
		item.sort_mtime = item.mtime
		for child in item.children do walk(child)
	}
	if e.tree == nil do return
	for root in e.roots do walk(root)
	c := e.tree.controller
	selected := make([dynamic]string, temp())
	for key in trees.file_tree_controller_get_selected_paths(c, temp()) do append(&selected, strings.clone(key, temp()))
	focused := strings.clone(trees.file_tree_controller_get_focused_path(c), temp())
	explorer_check(e, trees.file_tree_controller_set_sort(c, {e, explorer_compare}))
	trees.file_tree_controller_restore_selection(c, selected[:])
	if focused != "" do trees.file_tree_controller_focus_path(c, focused)
}
