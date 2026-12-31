// Written for Hypercode; behaviour follows vscode/extensions/git/src/statusbar.ts and scm/browser/activity.ts (MIT)
// The branch and the button that synchronizes it, in the status bar, and the number of changes at the icon of the view.
package wb_scm

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:platform"
import wb "hc:workbench"

Scm_Status_Bar :: struct {
	s:          ^Scm,
	branch:     ^wb.Status_Bar_Item,
	sync:       ^wb.Status_Bar_Item,
	store:      base.Disposable_Store,
}

@(private)
status_bar_start :: proc(s: ^Scm) {
	b := &s.status_bar
	b.s = s
	b.store.items.allocator = wb.sh_heap()
	base.store_add(&b.store, base.subscribe(&s.on_did_change_state, b, proc(data: rawptr, _: struct{}) {update(cast(^Scm_Status_Bar)data)}))
	base.store_add(&b.store, base.subscribe(&s.on_did_change_busy, b, proc(data: rawptr, _: struct{}) {update(cast(^Scm_Status_Bar)data)}))
	base.store_add(&b.store, base.subscribe(&s.on_did_change, b, proc(data: rawptr, _: ^Repository) {update(cast(^Scm_Status_Bar)data)}))
	base.store_add(&b.store, base.subscribe(&s.w.editors.on_did_active_editor_change, b, proc(data: rawptr, _: struct{}) {update(cast(^Scm_Status_Bar)data)}))
	base.store_add(&b.store, base.subscribe(&s.w.services.configuration.on_did_change_configuration, b, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(e, "git", "scm") do update(cast(^Scm_Status_Bar)data)
	}))
}

@(private)
status_bar_stop :: proc(s: ^Scm) {
	b := &s.status_bar
	base.store_destroy(&b.store)
	show(b, &b.branch, nil, "", 0)
	show(b, &b.sync, nil, "", 0)
}

// The repository of the active file, or else the one of the view.
@(private)
scm_current :: proc(s: ^Scm) -> ^Repository {
	if path := active_file(s.w); path != "" do if r := scm_repository_of_path(s, path); r != nil do return r
	return s.selected
}

@(private = "file")
show :: proc(b: ^Scm_Status_Bar, item: ^^wb.Status_Bar_Item, entry: Maybe(wb.Status_Bar_Entry), id: string, priority: f64) {
	e, ok := entry.?
	switch {
	case !ok:
		if item^ != nil do wb.status_bar_remove_entry(item^)
		item^ = nil
	case item^ == nil: item^ = wb.status_bar_add_entry(b.s.w, e, id, .Left, priority)
	case: wb.status_bar_update_entry(item^, e)
	}
}

@(private = "file")
update :: proc(b: ^Scm_Status_Bar) {
	s := b.s
	update_badge(s)
	r := scm_current(s)
	if s.state != .Ready || r == nil || r.status == nil {
		show(b, &b.branch, nil, "", 0)
		show(b, &b.sync, nil, "", 0)
		return
	}
	status := r.status
	head := status.head
	running := scm_running_title(s, r)

	text := strings.builder_make(context.temp_allocator)
	protected := head.name != "" && git_name_is_protected(head.name, setting_texts(s.w, "git.branchProtection", context.temp_allocator))
	icon := "git-commit" if head.name == "" && head.oid != "" else "lock" if protected else "git-branch"
	fmt.sbprintf(&text, "$(%s) ", icon)
	if len(s.repos) > 1 do fmt.sbprintf(&text, "%s: ", plain(r.name))
	switch {
	case head.name != "": strings.write_string(&text, plain(head.name))
	case head.oid != "": strings.write_string(&text, head.oid[:min(len(head.oid), 8)])
	case: strings.write_string(&text, "No Branch")
	}
	if len(status.changes[.Working_Tree]) + len(status.changes[.Untracked]) > 0 do strings.write_byte(&text, '*')
	if len(status.changes[.Index]) > 0 do strings.write_byte(&text, '+')
	if len(status.changes[.Merge]) > 0 do strings.write_byte(&text, '!')
	words := [Operation_State]string{.None = "", .Merge = "Merging", .Rebase = "Rebasing", .Cherry_Pick = "Cherry-picking", .Revert = "Reverting", .Apply_Mailbox = "Applying"}
	if status.state != .None do fmt.sbprintf(&text, " (%s)", words[status.state])
	show(b, &b.branch, wb.Status_Bar_Entry {
		name     = "Git Branch",
		text     = strings.to_string(text),
		tooltip  = fmt.tprintf("%s, Checkout Branch/Tag...", r.name),
		command  = "git.checkout",
		argument = r.root,
	}, "status.scm.branch", 100)

	e := wb.Status_Bar_Entry{name = "Git Synchronization", argument = r.root, compact = true}
	switch {
	case running != "":
		e.text = "$(sync~spin)"
		if head.has_counts && (head.ahead > 0 || head.behind > 0) do e.text = fmt.tprintf("$(sync~spin) %d↓ %d↑", head.behind, head.ahead)
		e.tooltip = fmt.tprintf("%s... Click to cancel", running)
		e.command = "git.cancelOperation"
	case head.name == "" || head.oid == "" || !wb.sh_bool(s.w, "git.enableStatusBarSync", true):
		show(b, &b.sync, nil, "", 0)
		return
	case len(status.remotes) == 0 || head.upstream == "" || !head.has_counts:
		e.text = "$(cloud-upload)"
		e.tooltip = "Publish Branch"
		e.command = "git.publish"
	case:
		e.text = fmt.tprintf("$(sync) %d↓ %d↑", head.behind, head.ahead) if head.ahead > 0 || head.behind > 0 else "$(sync)"
		e.tooltip = sync_tooltip(head)
		e.command = "git.sync"
	}
	e.aria_label = e.tooltip
	show(b, &b.sync, e, "status.scm.sync", 99.9)
}

// A name must not become an icon.
@(private = "file")
plain :: proc(name: string) -> string {
	out, _ := strings.replace_all(name, "$(", "$ (", context.temp_allocator)
	return out
}

@(private = "file")
update_badge :: proc(s: ^Scm) {
	count := 0
	mode := wb.sh_string(s.w, "git.countBadge", "all")
	if s.state == .Ready && mode != "off" && wb.sh_string(s.w, "scm.countBadge", "all") != "off" {
		only_selected := wb.sh_string(s.w, "scm.countBadge", "all") == "focused"
		for r in s.repos {
			if r.status == nil || only_selected && r != s.selected do continue
			untracked := len(r.status.changes[.Untracked])
			if mode == "tracked" || wb.sh_string(s.w, "git.untrackedChanges", "mixed") == "hidden" do untracked = 0
			count += len(r.status.changes[.Index]) + len(r.status.changes[.Working_Tree]) + len(r.status.changes[.Merge]) + untracked
		}
	}
	badge: Maybe(wb.View_Badge)
	if count > 0 do badge = wb.View_Badge{count = count, tooltip = fmt.tprintf("%d pending change%s", count, "" if count == 1 else "s")}
	wb.view_container_set_badge(s.w, CONTAINER, badge)
}
