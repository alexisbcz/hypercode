// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/loadedScriptsView.ts (MIT).
// The view "Loaded Scripts": the sources that the sessions reported, below their folders.
package wb_debug

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:trees"
import wb "hc:workbench"

@(private)
LOADED_VIEW :: "workbench.debug.loadedScriptsView"

@(private = "file")
Item :: struct {
	name:    string, // owned
	uri:     string, // of a source; owned, "" for a folder
	session: Handle,
}

@(private)
Loaded_View :: struct {
	d:       ^Debug,
	view:    ^wb.View,
	host:    ^dom.Element, // retained
	tree:    ^Debug_Tree,
	items:   [dynamic]Item,
	timer:   base.Timer,
	visible: bool,
	stale:   bool,
	store:   base.Disposable_Store,
}

@(private)
loaded_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	d := debug_of(w)
	v := wb.sh_new(Loaded_View)
	v.d, v.view, v.stale = d, view, true
	v.items.allocator, v.store.items.allocator = heap(), heap()
	d.views.loaded = v
	v.host = wb.sh_element(w.doc, "debug-pane")
	dom.append_child(view.body, v.host)
	v.tree = debug_tree_create(w, v.host, {
		label = "Debug Loaded Scripts",
		data = v,
		fill = proc(data: rawptr, node: int, content: ^dom.Element) {
			v := (^Loaded_View)(data)
			row := wb.sh_append(content, "debug-row")
			dom.set_text_utf8(wb.sh_append(row, "debug-row-name", "span"), one_line(v.items[v.tree.nodes[node].item].name, 500))
		},
		tooltip = proc(data: rawptr, node: int) -> string {
			v := (^Loaded_View)(data)
			uri, ok := base.uri_parse(v.items[v.tree.nodes[node].item].uri, allocator = context.temp_allocator)
			return clipped(uri.path, 2000) if ok else ""
		},
		icon = proc(data: rawptr, node: int) -> trees.Remapped_Icon {
			v := (^Loaded_View)(data)
			item := v.items[v.tree.nodes[node].item]
			if item.uri != "" do return {codicon = "file"}
			return {codicon = "bug" if v.tree.nodes[node].parent < 0 && item.session != 0 else "folder"}
		},
		on_activate = proc(data: rawptr, node: int, event: trees.Activation_Event) {
			v := (^Loaded_View)(data)
			item := v.items[v.tree.nodes[node].item]
			uri, ok := base.uri_parse(item.uri, allocator = context.temp_allocator)
			if item.uri == "" || !ok do return
			open_at(v.d.w, uri, nil, {preserve_focus = event.kind == .Click, pinned = event.kind != .Click, to_side = event.meta_key || event.ctrl_key || event.alt_key})
		},
	})
	base.store_add(&v.store, base.subscribe(&d.on_did_change, v, proc(data: rawptr, c: Change) {
		if c.kinds & {.Sources, .Sessions} != {} do schedule((^Loaded_View)(data))
	}))
	return {data = v, focus = proc(data: rawptr) {debug_tree_focus((^Loaded_View)(data).tree)}, set_visible = set_visible, destroy = destroy}
}

@(private = "file")
items_clear :: proc(v: ^Loaded_View) {
	for item in v.items {
		wb.sh_drop(item.name)
		wb.sh_drop(item.uri)
	}
	clear(&v.items)
}

@(private = "file")
destroy :: proc(data: rawptr) {
	v := (^Loaded_View)(data)
	v.d.views.loaded = nil
	wb.sh_clear_timer(&v.timer)
	base.store_destroy(&v.store)
	debug_tree_destroy(v.tree)
	items_clear(v)
	delete(v.items)
	wb.sh_release(cast(^^dom.Node)&v.host)
	wb.sh_free_later(v)
}

@(private = "file")
set_visible :: proc(data: rawptr, visible: bool) {
	v := (^Loaded_View)(data)
	v.visible = visible
	if visible && v.stale do refresh(v)
}

@(private = "file")
schedule :: proc(v: ^Loaded_View) {
	if !v.visible {
		v.stale = true
		return
	}
	if v.timer != {} do return
	// A program reports hundreds of them when it starts
	v.timer = base.set_timeout(300, v, proc(data: rawptr) {
		v := (^Loaded_View)(data)
		v.timer = {}
		refresh(v)
	})
}

@(private = "file")
Place :: struct {
	parts:  []string, // folders and the name
	source: ^Source,
}

// The path as the user knows it: below a workspace folder, the home folder or a host.
@(private = "file")
place_of :: proc(d: ^Debug, s: ^Source) -> Place {
	path := s.uri.path
	out := make([dynamic]string, context.temp_allocator)
	raw := s.raw.path if s.raw.path != "" else s.raw.name
	if strings.has_prefix(raw, "http://") || strings.has_prefix(raw, "https://") {
		at := strings.index_byte(raw[8:], '/')
		if at > 0 {
			append(&out, raw[:8 + at])
			path = raw[8 + at:]
		}
	} else if s.uri.scheme == "file" {
		label := relative_label(d.w, s.uri)
		if folder := folder_of_path(d.w, path); folder != nil {
			if len(d.w.workspace.folders) == 1 do append(&out, folder.name)
			path = label
		} else do path = label
	} else do path = raw
	for part in strings.split(path, "/", context.temp_allocator) do if part != "" do append(&out, one_line(part, 300))
	return {out[:], s}
}

@(private = "file")
refresh :: proc(v: ^Loaded_View) {
	v.stale = false
	d := v.d
	items_clear(v)
	nodes := make([dynamic]Tree_Node, context.temp_allocator)
	sessions := make([dynamic]^Session, context.temp_allocator)
	for s in d.sessions do if len(s.loaded) > 0 && !s.ended do append(&sessions, s)
	for s in sessions {
		root := -1
		if len(sessions) > 1 {
			root = len(nodes)
			append(&nodes, Tree_Node{id = s.id, parent = -1, item = len(v.items)})
			append(&v.items, Item{name = wb.sh_clone(session_label(s)), uri = wb.sh_clone(""), session = s.handle})
		}
		places := make([]Place, len(s.loaded), context.temp_allocator)
		for source, i in s.loaded do places[i] = place_of(d, source)
		slice.sort_by(places, proc(a, b: Place) -> bool {
			for part, i in a.parts {
				if i >= len(b.parts) do return false
				if part != b.parts[i] do return part < b.parts[i]
			}
			return len(a.parts) < len(b.parts)
		})
		folders := make(map[string]int, context.temp_allocator)
		for p in places {
			parent := root
			id := s.id
			for part, i in p.parts {
				last := i == len(p.parts) - 1
				id = fmt.tprintf("%s/%s", id, part)
				if !last do if node, known := folders[id]; known {
					parent = node
					continue
				}
				append(&nodes, Tree_Node{id = fmt.tprintf("%s#%s", id, p.source.key) if last else id, parent = parent, item = len(v.items)})
				append(&v.items, Item{name = wb.sh_clone(part), uri = wb.sh_clone(p.source.key if last else ""), session = s.handle})
				parent = len(nodes) - 1
				if !last do folders[id] = parent
			}
		}
	}
	debug_tree_set(v.tree, nodes[:])
	debug_tree_refresh(v.tree)
}

@(private)
loaded_collapse :: proc(v: ^Loaded_View) {debug_tree_set_all_open(v.tree, false)}

// "Open Loaded Script...": a list to choose from.
@(private)
loaded_pick :: proc(d: ^Debug) {
	list := pick_list_create()
	for s in d.sessions do if !s.ended && len(s.loaded) > 0 {
		pick_list_separator(list, session_label(s))
		for source in s.loaded do pick_list_add(list, source.key, one_line(source_name(source), 300), one_line(base.path_dirname(source_label(d, source)), 500))
	}
	pick_show(d.w, list, {placeholder = "Search loaded scripts by name", match_on_description = true}, nil, proc(_: rawptr, w: ^wb.Workbench, item: ^Pick_Item) {
		if item == nil do return
		if uri, ok := base.uri_parse(item.id, allocator = context.temp_allocator); ok do open_at(w, uri, nil, {pinned = true})
	})
}
