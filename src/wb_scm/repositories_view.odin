// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/scm/browser/scmRepositoriesViewPane.ts (MIT)
// The view "Repositories": all repositories, submodules and worktrees of the window. The selected one is shown by the other views.
package wb_scm

import "core:fmt"
import "core:strconv"
import "hc:base"
import "hc:dom"
import "hc:platform"
import wb "hc:workbench"

Repositories_View :: struct {
	s:     ^Scm,
	view:  ^wb.View,
	root:  ^dom.Element, // retained
	store: base.Disposable_Store,
}

@(private = "file")
Item :: enum int {
	Open_Window,
	Copy_Path,
	Reveal,
	Close,
}

@(private)
repositories_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	s := scm_of(w)
	v := wb.sh_new(Repositories_View)
	v.s, v.view = s, view
	v.store.items.allocator = wb.sh_heap()
	s.repositories = v
	v.root = wb.sh_element(w.doc, "scm-repositories")
	dom.set_attribute(v.root, "role", "listbox")
	dom.append_child(view.body, v.root)
	base.store_add(&v.store, base.subscribe(&s.on_did_change_state, v, proc(data: rawptr, _: struct{}) {fill(cast(^Repositories_View)data)}))
	base.store_add(&v.store, base.subscribe(&s.on_did_change, v, proc(data: rawptr, _: ^Repository) {fill(cast(^Repositories_View)data)}))
	wb.sh_listen(&v.store, v.root, .Click, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^Repositories_View)data
		if r := repository_at(v, e); r != nil do scm_select(v.s, r)
	})
	wb.sh_listen(&v.store, v.root, .Key_Down, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^Repositories_View)data
		row := dom.closest(e.target, ".scm-repositories-row") if e.target != nil else nil
		if row == nil do return
		switch e.key {
		case "Enter", " ": if r := repository_at(v, e); r != nil do scm_select(v.s, r)
		case "ArrowDown": if row.next != nil do dom.focus(row.next)
		case "ArrowUp": if row.prev != nil do dom.focus(row.prev)
		case: return
		}
		dom.prevent_default(e)
	})
	wb.sh_listen(&v.store, v.root, .Contextmenu, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^Repositories_View)data
		r := repository_at(v, e)
		if r == nil do return
		dom.prevent_default(e)
		dom.stop_propagation(e)
		menu_show(v.s.w, base.Anchor{x = e.client_x, y = e.client_y}, {
			{label = "Open in New Window", id = int(Item.Open_Window)},
			{},
			{label = "Copy Path", id = int(Item.Copy_Path)},
			{label = platform.REVEAL_LABEL, id = int(Item.Reveal)},
			{},
			{label = "Close Repository", id = int(Item.Close)},
		}, repository_retain(r), proc(data: rawptr, id: int) {
			r := cast(^Repository)data
			if r.scm == nil do return
			switch Item(id) {
			case .Open_Window: wb.application_open_paths({{path = r.root}}, {new_window = true})
			case .Copy_Path: copy_text(r.scm.w, r.root)
			case .Reveal: wb.run_command_by_id(r.scm.w, "revealFileInOS", r.root)
			case .Close: scm_close_repository(r.scm, r)
			}
		}, proc(data: rawptr) {repository_release(cast(^Repository)data)})
	})
	fill(v)
	return {data = v, layout = proc(_: rawptr, _, _: f64) {}, destroy = proc(data: rawptr) {
		v := cast(^Repositories_View)data
		v.s.repositories = nil
		base.store_destroy(&v.store)
		wb.sh_release(cast(^^dom.Node)&v.root)
		wb.sh_free_later(v)
	}}
}

@(private = "file")
repository_at :: proc(v: ^Repositories_View, e: ^dom.Event) -> ^Repository {
	if e.target == nil do return nil
	row := dom.closest(e.target, ".scm-repositories-row")
	if row == nil do return nil
	i, ok := strconv.parse_int(dom.get_attribute(row, "data-index"), 10)
	return v.s.repos[i] if ok && i >= 0 && i < len(v.s.repos) else nil
}

@(private = "file")
fill :: proc(v: ^Repositories_View) {
	// Keep the focus where it was
	focused := -1
	active := dom.active_element(v.s.w.doc)
	for row, i := v.root.first, 0; row != nil; row, i = row.next, i + 1 do if active != nil && dom.contains(row, active) do focused = i
	dom.clear_children(v.root)
	for r, i in v.s.repos {
		row := wb.sh_append(v.root, "scm-repositories-row selected" if r == v.s.selected else "scm-repositories-row")
		dom.set_attribute(row, "role", "option")
		dom.set_attribute(row, "aria-selected", "true" if r == v.s.selected else "false")
		dom.set_attribute(row, "tabindex", "0" if r == v.s.selected || v.s.selected == nil && i == 0 else "-1")
		dom.set_attribute(row, "data-index", fmt.tprint(i))
		dom.set_attribute(row, "title", r.root)
		icons := [Repository_Kind]string{.Repository = "repo", .Submodule = "archive", .Worktree = "worktree"}
		wb.sh_icon(row, {id = icons[r.kind]})
		dom.set_text_utf8(wb.sh_append(row, "scm-repositories-name", "span"), r.name)
		if r.status == nil do continue
		head := r.status.head
		branch := head.name if head.name != "" else head.oid[:min(8, len(head.oid))]
		dom.set_text_utf8(wb.sh_append(row, "scm-repositories-branch", "span"), branch)
		if head.has_counts && (head.ahead > 0 || head.behind > 0) do dom.set_text_utf8(wb.sh_append(row, "scm-repositories-branch", "span"), fmt.tprintf("%d↓ %d↑", head.behind, head.ahead))
		n := 0
		for group in Group do n += repository_change_count(r, group)
		if n > 0 do dom.set_text_utf8(wb.sh_append(row, "scm-repositories-count", "span"), fmt.tprint(n))
		if i == focused do dom.focus(row)
	}
	wb.view_set_empty(v.view, len(v.s.repos) == 0)
}
