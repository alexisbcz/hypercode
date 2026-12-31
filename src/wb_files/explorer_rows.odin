// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/files/browser/views/{explorerViewer,
// explorerDecorationsProvider}.ts and contrib/markers/browser/markersFileDecorations.ts (MIT)
// What a row of the explorer shows, what a click on it does, and its context menu.
package wb_files

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"
import "hc:platform"
import "hc:trees"
import wb "hc:workbench"

// ---------------------------------------------------------------------------------------------------------------------
// Decorations from other packages

// What version control says about a file or folder. The strings are borrowed until the next event.
File_Decoration :: struct {
	badge:         string, // one letter
	tooltip:       string,
	color_id:      string, // of the theme: one of the gitDecoration.* colors, or list.errorForeground and list.warningForeground
	strikethrough: bool,
	is_ignored:    bool,
}

File_Decoration_Provider :: struct {
	data:     rawptr,
	// `path` is absolute. Called for every row that is drawn: it must be fast.
	decorate: proc(data: rawptr, w: ^wb.Workbench, path: string, is_directory: bool) -> (File_Decoration, bool),
	// Fires when the answers may be different. Optional, may return nil.
	changed:  proc(data: rawptr, w: ^wb.Workbench) -> ^base.Emitter(struct{}),
}

@(private = "file")
decoration_provider: File_Decoration_Provider

// Once at the start, before a window opens. Version control fills this.
set_file_decoration_provider :: proc(provider: File_Decoration_Provider) {decoration_provider = provider}

// Also for the open editors.
@(private)
file_decoration_of :: proc(w: ^wb.Workbench, uri: base.Uri, is_directory: bool) -> (d: File_Decoration, ok: bool) {
	if decoration_provider.decorate == nil || uri.scheme != base.SCHEMAS_FILE do return
	return decoration_provider.decorate(decoration_provider.data, w, base.uri_fs_path(uri, temp()), is_directory)
}

// Tells when file_decoration_of may answer something else. The result can be zero.
@(private)
listen_decorations :: proc(w: ^wb.Workbench, data: rawptr, call: proc(data: rawptr, _: struct{})) -> base.Disposable {
	if decoration_provider.changed == nil do return {}
	emitter := decoration_provider.changed(decoration_provider.data, w)
	return base.subscribe(emitter, data, call) if emitter != nil else {}
}

@(private)
explorer_listen_decorations :: proc(e: ^Explorer) {
	if d := listen_decorations(e.w, e, proc(data: rawptr, _: struct{}) {explorer_redraw((^Explorer)(data))}); d != {} do base.store_add(&e.store, d)
}

// ---------------------------------------------------------------------------------------------------------------------
// Problems

@(private)
Problem_Count :: struct {
	errors, warnings: int,
}

@(private)
explorer_clear_problems :: proc(e: ^Explorer) {
	for key in e.problems do delete(key, heap())
	clear(&e.problems)
}

// Files with problems, and the folders above them.
@(private)
explorer_count_problems :: proc(e: ^Explorer) {
	explorer_clear_problems(e)
	if !wb.sh_bool(e.w, "problems.decorations.enabled", true) do return
	add :: proc(e: ^Explorer, uri: base.Uri, count: Problem_Count) {
		id := item_id(uri, temp())
		if id not_in e.problems do e.problems[strings.clone(id, heap())] = {}
		total := &e.problems[id]
		total.errors += count.errors
		total.warnings += count.warnings
	}
	cursor: base.Js_Map_Cursor
	for uri, statistics in base.resource_map_next(&e.w.services.markers.stats_by_resource, &cursor) {
		if statistics.errors + statistics.warnings == 0 do continue
		folder := folder_of(e.w, uri)
		if folder == nil do continue
		count := Problem_Count{statistics.errors, statistics.warnings}
		add(e, uri, count)
		at := uri
		for !same_uri(at, folder.uri) && len(at.path) > 1 {
			at = base.resources_dirname(at, temp())
			add(e, at, count)
		}
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Rows

@(private)
explorer_row_hooks :: proc(e: ^Explorer) -> trees.Row_Hooks {
	return {data = e, attributes = row_attributes, decoration = row_decoration, label = row_label, tooltip = row_tooltip, icon = row_icon, create = row_create, update = row_update, destroy = row_destroy, on_activate = on_activate}
}

@(private = "file")
row_label :: proc(data: rawptr, row: ^trees.Visible_Row) -> (string, bool) {
	e := (^Explorer)(data)
	if !e.is_multi do return "", false
	// The key of a workspace folder is not always its name
	if !row.is_flattened {
		item := explorer_item(e, row.path)
		if item == nil || item.parent != nil do return "", false
		return item.name, true
	}
	first := explorer_item(e, row.flattened_segments[0].path)
	if first == nil || first.parent != nil do return "", false
	b := strings.builder_make(temp())
	strings.write_string(&b, first.name)
	for segment in row.flattened_segments[1:] {
		strings.write_string(&b, " / ")
		strings.write_string(&b, segment.name)
	}
	return strings.to_string(b), true
}

@(private = "file")
row_icon :: proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Remapped_Icon, bool) {
	e := (^Explorer)(data)
	item := explorer_item(e, row.path)
	info := wb.application_icon_theme()
	if item == nil do return {}, false
	if !info.built_in && (item.is_directory || item.nest_count > 0) do return {}, info.hides_explorer_arrows
	if !info.built_in do return {}, true // see row_update
	// Folders and files with others below them keep the arrow
	if item.is_directory || item.nest_count > 0 do return {}, false
	icon := ec.get_file_icon(e.w.editor_services.models, e.w.editor_services.languages, item.resource)
	if icon == nil do return {}, false
	return {name = icon.name}, true
}

// Rows with an icon of an installed theme have content of their own: the icon and the name.
@(private = "file")
Themed_Row :: struct {
	icon, name: ^dom.Element,
}

@(private = "file")
row_create :: proc(_: rawptr, content: ^dom.Element) -> rawptr {
	r := new(Themed_Row, heap())
	r.icon, r.name = wb.sh_append(content, "", "span"), wb.sh_append(content, "", "span")
	dom.set_attribute(r.icon, "data-explorer-icon", "")
	dom.set_attribute(r.icon, "aria-hidden", "true")
	dom.set_attribute(r.name, "data-explorer-name", "")
	return r
}

@(private = "file")
row_destroy :: proc(_: rawptr, state: rawptr) {free(state, heap())}

@(private = "file")
row_update :: proc(data: rawptr, state: rawptr, _: ^dom.Element, row: ^trees.Visible_Row) -> bool {
	e, r := (^Explorer)(data), (^Themed_Row)(state)
	info := wb.application_icon_theme()
	if info.built_in do return false
	item := explorer_item(e, row.path)
	if item == nil do return false
	has_icon := info.has_folder_icons if item.is_directory else info.has_file_icons
	wb.sh_show(r.icon, has_icon)
	kind := wb.File_Icon_Kind.File
	if item.is_directory do kind = .Root_Folder if item.parent == nil else .Folder
	if has_icon do themed_icon_show(r.icon, e.w, item.resource, kind, row.is_expanded)
	name, has_label := row_label(e, row)
	if !has_label {
		name = item.name
		if row.is_flattened {
			names := make([]string, len(row.flattened_segments), temp())
			for segment, i in row.flattened_segments do names[i] = segment.name
			name = strings.join(names, " / ", temp())
		}
	}
	dom.set_text_utf8(r.name, name)
	return true
}

@(private = "file")
row_problems :: proc(e: ^Explorer, item: ^Explorer_Item) -> Problem_Count {return e.problems[item.id]}

@(private = "file")
row_tooltip :: proc(data: rawptr, row: ^trees.Visible_Row) -> string {
	e := (^Explorer)(data)
	item := explorer_item(e, row.path)
	if item == nil do return ""
	b := strings.builder_make(temp())
	strings.write_string(&b, platform.label_service_get_uri_label(e.w.services.labels, item.resource, {}, temp()))
	add :: proc(b: ^strings.Builder, text: string) {
		if text == "" do return
		strings.write_string(b, " \u2022 ")
		strings.write_string(b, text)
	}
	if item.is_symbolic_link do add(&b, "Symbolic Link")
	if item.readonly do add(&b, "Read-only")
	if item.failed do add(&b, "Unable to read this folder")
	if d, ok := file_decoration_of(e.w, item.resource, item.is_directory); ok do add(&b, d.tooltip)
	problems := row_problems(e, item)
	if n := problems.errors + problems.warnings; n > 0 {
		if item.is_directory do add(&b, "Contains emphasized items")
		else do add(&b, fmt.tprintf("%d problem%s in this file", n, "" if n == 1 else "s"))
	}
	return strings.to_string(b)
}

// "gitDecoration.addedResourceForeground" -> the variable of the theme
@(private)
color_variable :: proc(id: string) -> string {
	if id == "" do return ""
	name, _ := strings.replace_all(id, ".", "-", temp())
	return fmt.tprintf("var(--vscode-%s)", name)
}

@(private = "file")
row_decoration :: proc(data: rawptr, row: ^trees.Visible_Row) -> (out: trees.Row_Decoration, ok: bool) {
	e := (^Explorer)(data)
	item := explorer_item(e, row.path)
	if item == nil || !e.badges do return
	parts := make([dynamic]trees.Row_Decoration_Part, temp())
	add :: proc(e: ^Explorer, parts: ^[dynamic]trees.Row_Decoration_Part, text, color_id: string) {
		if text == "" do return
		if len(parts) > 0 do append(parts, trees.Row_Decoration_Part{", ", ""})
		append(parts, trees.Row_Decoration_Part{text, color_variable(color_id) if e.colors else ""})
	}
	problems := row_problems(e, item)
	color := platform.LIST_ERROR_FOREGROUND if problems.errors > 0 else platform.LIST_WARNING_FOREGROUND
	count := problems.errors + problems.warnings
	if item.is_directory {
		if count > 0 do add(e, &parts, "\u2022", color)
	} else if count > 0 do add(e, &parts, "9+" if count > 9 else fmt.tprint(count), color)
	if d, found := file_decoration_of(e.w, item.resource, item.is_directory); found {
		badge := d.badge
		if badge == "" && item.is_directory && !d.is_ignored && count == 0 do badge = "\u2022"
		add(e, &parts, badge, d.color_id)
	}
	if len(parts) == 0 do return
	b := strings.builder_make(temp())
	for p in parts do strings.write_string(&b, p.text)
	return {text = strings.to_string(b), parts = parts[:]}, true
}

@(private = "file")
row_attributes :: proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Attribute {
	e := (^Explorer)(data)
	out := make([dynamic]trees.Row_Attribute, temp())
	item := explorer_item(e, row.path)
	if item == nil do return nil
	problems := row_problems(e, item)
	color := ""
	d, found := file_decoration_of(e.w, item.resource, item.is_directory)
	switch {
	case problems.errors > 0: color = platform.LIST_ERROR_FOREGROUND
	case problems.warnings > 0: color = platform.LIST_WARNING_FOREGROUND
	case found: color = d.color_id
	}
	if e.colors && color != "" do append(&out, trees.Row_Attribute{"data-explorer-color", color})
	if found && d.strikethrough do append(&out, trees.Row_Attribute{"data-explorer-deleted", "true"})
	for uri in e.cut do if uri_is_inside(item.resource, uri) {
		append(&out, trees.Row_Attribute{"data-explorer-cut", "true"})
		break
	}
	if item.parent == nil do append(&out, trees.Row_Attribute{"data-explorer-root", "true"})
	return out[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Clicks

@(private = "file")
on_activate :: proc(data: rawptr, row: ^trees.Visible_Row, event: trees.Activation_Event) {
	e := (^Explorer)(data)
	item := explorer_item(e, row.path)
	if item == nil || e.tree == nil do return
	toggled := e.click_toggled // the arrow did it
	if item.is_directory {
		on_double := wb.sh_string(e.w, "workbench.tree.expandMode", "singleClick") == "doubleClick"
		if !toggled && event.kind == (.Double_Click if on_double else trees.Activation.Click) {
			trees.file_tree_controller_toggle_directory(e.tree.controller, strings.clone(row.path, temp()))
		}
		return
	}
	if toggled && (event.kind == .Click || event.kind == .Double_Click) do return
	if event.kind == .Click && wb.sh_string(e.w, "workbench.list.openMode", "singleClick") == "doubleClick" do return
	options: platform.Text_Editor_Options
	target := wb.Open_Editor_Target.Active_Group
	switch event.kind {
	case .Click: options.preserve_focus = !wb.sh_bool(e.w, "explorer.focusEditorOnSingleClick")
	case .Double_Click: options.pinned = true
	case .Middle_Click: options.pinned, options.preserve_focus = true, true
	case .Enter: if event.ctrl_key || event.meta_key do target = .Side_Group
	}
	// So that following the active editor does not scroll the tree
	base.uri_destroy(e.revealed, heap())
	e.revealed = base.uri_clone(item.resource, heap())
	open_resource(e.w, item.resource, options, target)
	open_editors_refresh_later(e.f.open_editors)
}

// ---------------------------------------------------------------------------------------------------------------------
// What commands act on

// The selection when `item` (nil: the focused one) is in it, else the item alone; the only folder of the window when there is nothing.
@(private)
explorer_targets :: proc(e: ^Explorer, item: ^Explorer_Item) -> []^Explorer_Item {
	out := make([dynamic]^Explorer_Item, temp())
	if e.tree == nil do return nil
	c := e.tree.controller
	at := item
	if at == nil do at = explorer_item(e, trees.file_tree_controller_get_focused_path(c))
	if at == nil {
		if !e.is_multi && len(e.roots) > 0 do append(&out, e.roots[0])
		return out[:]
	}
	selected := trees.file_tree_controller_get_selected_paths(c, temp())
	if slice.contains(selected, at.key) {
		for key in selected do if i := explorer_item(e, key); i != nil do append(&out, i)
	} else do append(&out, at)
	return out[:]
}

// For operations on the disk: without what is in another one, and with the files that a closed row hides.
@(private)
explorer_operation_targets :: proc(e: ^Explorer, item: ^Explorer_Item) -> []^Explorer_Item {
	targets := explorer_targets(e, item)
	out := make([dynamic]^Explorer_Item, temp())
	next: for i in targets {
		for other in targets do if other != i && other.is_directory && item_is_in(i, other) do continue next
		if !slice.contains(out[:], i) do append(&out, i)
		if i.nest_count == 0 || i.parent == nil do continue
		if handle, ok := trees.file_tree_controller_get_item(e.tree.controller, i.key, temp()); ok && trees.item_is_expanded(handle) do continue
		for other in i.parent.children do if other.nested_in == i && !slice.contains(out[:], other) do append(&out, other)
	}
	return out[:]
}

@(private)
item_resources :: proc(items: []^Explorer_Item, allocator := context.temp_allocator) -> []base.Uri {
	out := make([]base.Uri, len(items), allocator)
	for item, i in items do out[i] = base.uri_clone(item.resource, allocator)
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Context menu

@(private = "file")
Menu_Session :: struct {
	window: int,
	uri:    string, // owned
	args:   [1]any,
	token:  int, // of the tree; 0 = the empty space
}

@(private)
explorer_on_context_menu :: proc(data: rawptr, target: trees.Context_Menu_Item, ctx: trees.Context_Menu_Open_Context) {
	e := (^Explorer)(data)
	item := explorer_item(e, target.path)
	if item == nil {
		trees.file_tree_view_close_context_menu(ctx.view, true, ctx.token)
		return
	}
	r := ctx.anchor_rect
	explorer_show_menu(e, item, base.Anchor{x = r.x, y = r.y, width = r.w, height = r.h}, ctx.token)
}

// `item` nil: a click on the empty space.
@(private)
explorer_show_menu :: proc(e: ^Explorer, item: ^Explorer_Item, anchor: base_ui.Context_Menu_Anchor, token: Maybe(int)) {
	explorer_update_keys(e, item)
	s := new(Menu_Session, heap())
	s.window, s.token = e.w.id, token.? or_else 0
	target := item
	if target == nil && len(e.roots) > 0 do target = e.roots[len(e.roots) - 1]
	if target != nil do s.uri = base.uri_to_string(target.resource, false, heap())
	s.args = {any{&s.uri, typeid_of(string)}}
	wb.popup_menu_show(e.w, {
		menu = platform.MENU_EXPLORER_CONTEXT, context_keys = e.view.context_keys, args = s.args[:] if target != nil else nil, anchor = anchor, data = s,
		on_hide = proc(data: rawptr) {
			s := (^Menu_Session)(data)
			if e := explorer_in(s.window); e != nil && e.tree != nil && e.tree.view != nil && s.token != 0 {
				trees.file_tree_view_close_context_menu(e.tree.view, true, s.token)
			}
			// The chosen command still runs after the menu has gone
			base.set_timeout(0, s, proc(data: rawptr) {
				s := (^Menu_Session)(data)
				// The keys may still be those of the empty space
				if e := explorer_in(s.window); e != nil && e.tree != nil {
					explorer_update_keys(e, explorer_item(e, trees.file_tree_controller_get_focused_path(e.tree.controller)))
				}
				delete(s.uri, heap())
				free(s, heap())
			})
		},
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Styles inside of the tree

@(private = "file")
LABEL :: " > [data-item-section='content'] > [data-item-label]"

@(private)
EXPLORER_TREE_CSS :: `
[data-file-tree-search-container]:not([data-open='true']) {
	display: none;
}
[data-item-custom] {
	display: flex;
	align-items: center;
	min-width: 0;
	overflow: hidden;
}
[data-explorer-icon] {
	flex: 0 0 16px;
	width: 16px;
	height: 16px;
	line-height: 16px;
	margin-right: 6px;
	text-align: center;
}
[data-explorer-name] {
	min-width: 0;
	overflow: hidden;
	white-space: nowrap;
	text-overflow: ellipsis;
}
[data-explorer-cut]` + LABEL + `,
[data-explorer-cut] > [data-item-section='icon'] {
	opacity: 0.5;
}
[data-explorer-deleted]` + LABEL + ` {
	text-decoration: line-through;
}
[data-explorer-root]` + LABEL + ` {
	font-weight: bold;
}
[data-item-section='decoration'] {
	flex: 0 0 auto;
	margin-left: 6px;
	padding-right: 4px;
	font-size: 0.9em;
}
[data-item-section='content'] > [data-item-label] {
	flex: 1 1 auto;
}
[data-explorer-color='gitDecoration.addedResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-addedResourceForeground);
}
[data-explorer-color='gitDecoration.modifiedResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-modifiedResourceForeground);
}
[data-explorer-color='gitDecoration.deletedResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-deletedResourceForeground);
}
[data-explorer-color='gitDecoration.renamedResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-renamedResourceForeground);
}
[data-explorer-color='gitDecoration.stageModifiedResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-stageModifiedResourceForeground);
}
[data-explorer-color='gitDecoration.stageDeletedResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-stageDeletedResourceForeground);
}
[data-explorer-color='gitDecoration.untrackedResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-untrackedResourceForeground);
}
[data-explorer-color='gitDecoration.ignoredResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-ignoredResourceForeground);
}
[data-explorer-color='gitDecoration.conflictingResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-conflictingResourceForeground);
}
[data-explorer-color='gitDecoration.submoduleResourceForeground']` + LABEL + ` {
	color: var(--vscode-gitDecoration-submoduleResourceForeground);
}
[data-explorer-color='list.errorForeground']` + LABEL + ` {
	color: var(--vscode-list-errorForeground);
}
[data-explorer-color='list.warningForeground']` + LABEL + ` {
	color: var(--vscode-list-warningForeground);
}
`
