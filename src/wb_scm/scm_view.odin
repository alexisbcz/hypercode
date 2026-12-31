// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/scm/browser/{scmViewPane,scmInput,util}.ts and
// vscode/extensions/git/src/actionButton.ts (MIT)
// The view "Changes": the message of the next commit, a button for what makes sense next, and the changes in groups.
//
// The tree gets made-up paths: "<group>/" and below it the path of a file. The folders that a row joins, and in a list the whole folder
// of a file, are joined with JOINT in place of '/'.
package wb_scm

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import pui "hc:platform_ui"
import "hc:trees"
import wb "hc:workbench"

@(private)
JOINT :: "\x01"

@(private = "file")
GROUP_KEYS := [Group]string{.Merge = "m", .Index = "i", .Working_Tree = "w", .Untracked = "u"}
@(private = "file")
GROUP_LABELS := [Group]string{.Merge = "Merge Changes", .Index = "Staged Changes", .Working_Tree = "Changes", .Untracked = "Untracked Changes"}

@(private)
Primary_Action :: enum u8 {
	Commit,
	Continue,
	Publish,
	Sync,
}

Scm_View :: struct {
	s:              ^Scm,
	view:           ^wb.View,
	root:           ^dom.Element, // retained
	repository_row: ^dom.Element,
	repository_name: ^dom.Element,
	input_row:      ^dom.Element,
	input:          ^base_ui.Input_Box,
	hint:           ^dom.Element,
	button_row:     ^dom.Element,
	button:         ^base_ui.Button,
	more_button:    ^base_ui.Button,
	notice:         ^dom.Element, // about an interrupted merge, too many files or a failure
	notice_text:    ^dom.Element,
	tree_container: ^dom.Element,
	tree:           ^trees.File_Tree,
	primary:        Primary_Action,
	repo:           ^Repository, // the one on the screen; a reference
	visible:        bool,
	stale:          bool, // something changed while it was hidden
	as_tree:        bool,
	is_setting:     bool, // the input
	is_resetting:   bool, // the tree
	has_progress:   bool,
	items:          map[string]^Change, // row path -> change of repo.status; keys owned
	counts:         [Group]int,
	toggled:        map[string]bool, // rows that the user opened or closed; keys owned
	sorter:         trees.Rank_Sorter,
	ranks:          map[string]int, // of the rows without a '/' at the end; borrows the keys of `rank_keys`
	rank_keys:      [dynamic]string,
	registration:   base.Disposable,
	on_did_focus:   base.Emitter(struct{}),
	store:          base.Disposable_Store,
}

@(private)
scm_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	s := scm_of(w)
	h := wb.sh_heap()
	v := wb.sh_new(Scm_View)
	v.s, v.view = s, view
	v.items.allocator, v.toggled.allocator, v.ranks.allocator, v.rank_keys.allocator, v.store.items.allocator = h, h, h, h, h
	v.as_tree = platform.storage_service_get_boolean(w.services.storage, "scm.viewAsTree", .Workspace, wb.sh_string(w, "scm.defaultViewMode", "list") == "tree")
	v.stale = true
	s.view = v

	v.root = wb.sh_element(w.doc, "scm-view")
	dom.append_child(view.body, v.root)

	v.repository_row = wb.sh_append(v.root, "scm-repository")
	dom.set_attribute(v.repository_row, "role", "button")
	dom.set_attribute(v.repository_row, "tabindex", "0")
	wb.sh_icon(v.repository_row, {id = "repo"})
	v.repository_name = wb.sh_append(v.repository_row, "scm-repository-name", "span")
	wb.sh_icon(v.repository_row, {id = "chevron-down"})
	wb.sh_listen(&v.store, v.repository_row, .Click, v, proc(data: rawptr, _: ^dom.Event) {show_repository_menu(cast(^Scm_View)data)})
	wb.sh_listen(&v.store, v.repository_row, .Key_Down, v, proc(data: rawptr, e: ^dom.Event) {
		if e.key != "Enter" && e.key != " " do return
		dom.prevent_default(e)
		show_repository_menu(cast(^Scm_View)data)
	})

	v.input_row = wb.sh_append(v.root, "scm-input")
	v.input = base_ui.input_box_create(v.input_row, context_provider(w), {
		placeholder         = "Message",
		aria_label          = "Commit message",
		flexible_height     = true,
		flexible_max_height = 134,
		input_box_styles    = pui.DEFAULT_INPUT_BOX_STYLES,
	})
	v.hint = wb.sh_append(v.input_row, "scm-hint")
	base.store_add(&v.store, base.subscribe(&v.input.on_did_change, v, on_message))
	wb.sh_listen(&v.store, base_ui.input_box_input_element(v.input), .Key_Down, v, proc(data: rawptr, e: ^dom.Event) {
		v := cast(^Scm_View)data
		if e.key != "Enter" || !(e.meta_key || e.ctrl_key) || e.is_composing do return
		dom.prevent_default(e)
		dom.stop_propagation(e)
		if v.repo != nil do commit(v.s, v.repo, {})
	})

	v.button_row = wb.sh_append(v.root, "scm-buttons")
	options := base_ui.Button_Options{styles = pui.DEFAULT_BUTTON_STYLES, support_icons = true}
	v.button = base_ui.button_create(v.button_row, options)
	v.more_button = base_ui.button_create(v.button_row, options)
	dom.add_class(v.more_button.element, "scm-more")
	base_ui.button_set_label(v.more_button, "$(chevron-down)")
	base_ui.button_set_aria_label(v.more_button, "More Commit Actions...")
	base.store_add(&v.store, base.subscribe(&v.button.on_did_click, v, proc(data: rawptr, _: ^dom.Event) {
		v := cast(^Scm_View)data
		if v.repo == nil do return
		switch v.primary {
		case .Commit: commit(v.s, v.repo, {})
		case .Continue:
			if v.repo.status == nil || v.counts[.Index] == 0 do operation_continue(v.s, v.repo)
			else do commit(v.s, v.repo, {})
		case .Publish: publish_branch(v.s, v.repo)
		case .Sync: sync_changes(v.s, v.repo)
		}
	}))
	base.store_add(&v.store, base.subscribe(&v.more_button.on_did_click, v, proc(data: rawptr, _: ^dom.Event) {show_commit_menu(cast(^Scm_View)data)}))

	v.notice = wb.sh_append(v.root, "scm-notice")
	v.notice_text = wb.sh_append(v.notice, "scm-notice-text", "span")
	v.tree_container = wb.sh_append(v.root, "scm-tree")
	make_tree(v)

	base.store_add(&v.store, base.subscribe(&s.on_did_change_state, v, proc(data: rawptr, _: struct{}) {scm_view_update(cast(^Scm_View)data)}))
	base.store_add(&v.store, base.subscribe(&s.on_did_change, v, proc(data: rawptr, r: ^Repository) {
		v := cast(^Scm_View)data
		if r == v.repo do scm_view_update(v)
	}))
	base.store_add(&v.store, base.subscribe(&s.on_did_change_busy, v, proc(data: rawptr, _: struct{}) {update_progress(cast(^Scm_View)data)}))
	base.store_add(&v.store, base.subscribe(&w.services.configuration.on_did_change_configuration, v, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if wb.sh_affects(e, "scm", "git") do scm_view_update(cast(^Scm_View)data)
	}))
	return {data = v, layout = layout, focus = proc(data: rawptr) {scm_view_focus_input(cast(^Scm_View)data)}, set_visible = set_visible, destroy = destroy}
}

@(private = "file")
destroy :: proc(data: rawptr) {
	v := cast(^Scm_View)data
	v.s.view = nil
	h := wb.sh_heap()
	base.dispose(&v.registration)
	base.store_destroy(&v.store)
	if v.tree != nil do trees.file_tree_destroy(v.tree)
	base_ui.input_box_destroy(v.input)
	base_ui.button_destroy(v.button)
	base_ui.button_destroy(v.more_button)
	base.emitter_destroy(&v.on_did_focus)
	for key in v.items do delete(key, h)
	delete(v.items)
	for key in v.toggled do delete(key, h)
	delete(v.toggled)
	for key in v.rank_keys do delete(key, h)
	delete(v.rank_keys)
	delete(v.ranks)
	repository_release(v.repo)
	wb.sh_release(cast(^^dom.Node)&v.root)
	wb.sh_free_later(v)
}

@(private = "file")
set_visible :: proc(data: rawptr, visible: bool) {
	v := cast(^Scm_View)data
	v.visible = visible
	if visible && v.stale do scm_view_update(v)
}

@(private = "file")
layout :: proc(data: rawptr, width, height: f64) {
	v := cast(^Scm_View)data
	base_ui.input_box_layout(v.input)
}

@(private)
scm_view_focus_input :: proc(v: ^Scm_View) {
	if v.repo != nil do base_ui.input_box_focus(v.input)
	else do dom.focus(v.view.body)
}

@(private)
scm_view_set_as_tree :: proc(s: ^Scm, as_tree: bool) {
	platform.storage_service_store(s.w.services.storage, "scm.viewAsTree", as_tree, .Workspace, .User)
	if s.view == nil || s.view.as_tree == as_tree do return
	s.view.as_tree = as_tree
	scm_view_update(s.view)
}

@(private)
scm_view_collapse_all :: proc(s: ^Scm) {
	if s.view != nil && s.view.tree != nil do trees.file_tree_controller_set_expanded_recursively(s.view.tree.controller, "", false)
}

// The message was changed by something else than typing.
@(private)
scm_view_message_changed :: proc(s: ^Scm, r: ^Repository) {
	v := s.view
	if v == nil || v.repo != r do return
	v.is_setting = true
	if base_ui.input_box_value(v.input) != r.message do base_ui.input_box_set_value(v.input, r.message)
	v.is_setting = false
	update_hint(v)
}

// ---------------------------------------------------------------------------------------------------------------------
// Filling it

@(private)
scm_view_update :: proc(v: ^Scm_View) {
	s := v.s
	r := s.selected
	wb.view_set_empty(v.view, s.state != .Ready || r == nil)
	if !v.visible {
		v.stale = true
		return
	}
	v.stale = false
	if v.repo != r {
		repository_release(v.repo)
		v.repo = repository_retain(r) if r != nil else nil
		for key in v.toggled do delete(key, wb.sh_heap())
		clear(&v.toggled)
	}
	wb.sh_show(v.root, s.state == .Ready && r != nil)
	wb.sh_show(v.repository_row, len(s.repos) > 1)
	if r == nil {
		fill_tree(v)
		update_progress(v)
		return
	}
	dom.set_text_utf8(v.repository_name, r.name)
	status := r.status
	wb.sh_show(v.input_row, wb.sh_bool(s.w, "git.showCommitInput", true))
	branch := status.head.name if status != nil else ""
	KEYS :: "⌘⏎" when ODIN_OS == .Darwin else "Ctrl+Enter"
	placeholder := fmt.tprintf("Message (%s to commit on \"%s\")", KEYS, branch) if branch != "" else "Message (" + KEYS + " to commit)"
	base_ui.input_box_set_placeholder(v.input, placeholder)
	scm_view_message_changed(s, r)
	update_button(v)
	update_notice(v)
	fill_tree(v)
	update_progress(v)
}

@(private = "file")
update_progress :: proc(v: ^Scm_View) {
	busy := v.repo != nil && scm_is_busy(v.s, v.repo) && wb.sh_bool(v.s.w, "git.showProgress", true)
	if busy != v.has_progress {
		v.has_progress = busy
		if busy do wb.view_progress_begin(v.view)
		else do wb.view_progress_end(v.view)
	}
	update_button(v)
}

@(private = "file")
update_button :: proc(v: ^Scm_View) {
	r := v.repo
	if r == nil || r.status == nil {
		wb.sh_show(v.button_row, false)
		return
	}
	status := r.status
	head := status.head
	busy := scm_is_busy(v.s, r)
	changes := len(status.changes[.Index]) + len(status.changes[.Working_Tree]) + len(status.changes[.Untracked]) + len(status.changes[.Merge])
	label, title := "$(check) Commit", "Commit Changes"
	enabled := !busy && changes > 0 && len(status.changes[.Merge]) == 0
	v.primary = .Commit
	switch {
	case status.state != .None:
		v.primary = .Continue
		label = "$(check) Continue"
		title = fmt.tprintf("Continue the %s", operation_words[status.state])
		enabled = !busy && len(status.changes[.Merge]) == 0
	case changes > 0:
		if head.name != "" do title = fmt.tprintf("Commit Changes on \"%s\"", head.name)
	case head.oid != "" && head.name != "" && len(status.remotes) > 0 && (head.upstream == "" || !head.has_counts):
		v.primary = .Publish
		label = "$(cloud-upload) Publish Branch"
		title = fmt.tprintf("Publish Branch \"%s\"", head.name)
		enabled = !busy
	case head.has_counts && (head.ahead > 0 || head.behind > 0):
		v.primary = .Sync
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "$(sync~spin) Sync Changes" if busy else "$(sync) Sync Changes")
		if head.behind > 0 do fmt.sbprintf(&b, " %d$(arrow-down)", head.behind)
		if head.ahead > 0 do fmt.sbprintf(&b, " %d$(arrow-up)", head.ahead)
		label = strings.to_string(b)
		title = sync_tooltip(head)
		enabled = !busy
	}
	wb.sh_show(v.button_row, true)
	base_ui.button_set_label(v.button, label)
	base_ui.button_set_title(v.button, title)
	base_ui.button_set_enabled(v.button, enabled)
	base_ui.button_set_enabled(v.more_button, !busy)
}

@(private)
sync_tooltip :: proc(head: Head) -> string {
	switch {
	case head.ahead > 0 && head.behind > 0: return fmt.tprintf("Pull %d and push %d commits between %s", head.behind, head.ahead, head.upstream)
	case head.behind > 0: return fmt.tprintf("Pull %d commits from %s", head.behind, head.upstream)
	case head.ahead > 0: return fmt.tprintf("Push %d commits to %s", head.ahead, head.upstream)
	}
	return "Synchronize Changes"
}

@(private = "file")
update_notice :: proc(v: ^Scm_View) {
	status := v.repo.status
	text := ""
	if status == nil {
		text = "Reading the repository..."
	} else if status.failure != "" {
		text = status.failure
	} else if status.state != .None {
		names := [Operation_State]string{.None = "", .Merge = "Merging", .Rebase = "Rebasing", .Cherry_Pick = "Cherry-picking", .Revert = "Reverting", .Apply_Mailbox = "Applying patches"}
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, names[status.state])
		if status.state_name != "" do fmt.sbprintf(&b, " %s", status.state_name)
		if status.progress != "" do fmt.sbprintf(&b, " (%s)", status.progress)
		if n := len(status.changes[.Merge]); n > 0 do fmt.sbprintf(&b, ": %d file%s with conflicts", n, "" if n == 1 else "s")
		text = strings.to_string(b)
	} else if status.too_many {
		text = "There are too many changes to show all of them. Add folders such as build output to .gitignore."
	}
	wb.sh_show(v.notice, text != "")
	dom.set_text_utf8(v.notice_text, text)
}

@(private = "file")
on_message :: proc(data: rawptr, value: string) {
	v := cast(^Scm_View)data
	if v.is_setting || v.repo == nil do return
	repository_set_message(v.repo, value)
	update_hint(v)
}

// How long the line with the cursor is: subject and body have a limit of their own.
@(private = "file")
update_hint :: proc(v: ^Scm_View) {
	text := base_ui.input_box_value_utf16(v.input)
	limit := int(wb.sh_number(v.s.w, "git.inputValidationLength", 72))
	subject_limit := int(wb.sh_number(v.s.w, "git.inputValidationSubjectLength", 50))
	if text == "" || !wb.sh_bool(v.s.w, "git.inputValidation", true) {
		dom.set_text_utf8(v.hint, "")
		dom.remove_class(v.hint, "warning")
		return
	}
	units := transmute([]u16)text
	cursor := clamp(base_ui.input_box_get_selection(v.input).end, 0, len(units))
	start, end, line := 0, len(units), 0
	for unit, i in units {
		if unit != '\n' do continue
		if i < cursor {
			start = i + 1
			line += 1
		} else {
			end = i
			break
		}
	}
	length := 0
	for unit in units[start:end] do if unit < 0xDC00 || unit > 0xDFFF do length += 1
	most := subject_limit if line == 0 && subject_limit > 0 else limit
	if most <= 0 do return
	over := length - most
	dom.toggle_class(v.hint, "warning", over > 0)
	switch {
	case over > 0: dom.set_text_utf8(v.hint, fmt.tprintf("%d characters over %d in current line", over, most))
	case over > -15: dom.set_text_utf8(v.hint, fmt.tprintf("%d characters left in current line", -over))
	case: dom.set_text_utf8(v.hint, "")
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// The tree

@(private = "file")
make_tree :: proc(v: ^Scm_View) {
	w := v.s.w
	v.sorter = {v, proc(data: rawptr, path: string) -> int {return (cast(^Scm_View)data).ranks[strings.trim_suffix(path, "/")]}}
	tree, err := trees.file_tree_create({
		model = {
			flatten_empty_directories = false,
			sort = trees.rank_sort_comparator(&v.sorter),
			on_expanded_change = {v, proc(data: rawptr, path: string, expanded: bool) {
				v := cast(^Scm_View)data
				if v.is_resetting do return
				if path in v.toggled do v.toggled[path] = expanded
				else do v.toggled[wb.sh_clone(path)] = expanded
			}},
		},
		render = {
			aria_label = "Source Control Management",
			item_height = 22,
			rows = {data = v, label = row_label, detail = row_detail, tooltip = row_tooltip, icon = row_icon, decoration = row_decoration, attributes = row_attributes, actions = row_actions, on_action = on_row_action, on_activate = on_row_activate},
		},
		composition = {context_menu = {data = v, on_open = on_context_menu}},
		unsafe_css = TREE_CSS,
	}, wb.sh_heap())
	if err != nil {
		base.on_unexpected_error(err)
		return
	}
	v.tree = tree
	host := trees.file_tree_render(tree, v.tree_container)
	dom.style_set(host, .Height, "100%")
	dom.style_set(host, .Width, "100%")
	wb.sh_listen(&v.store, v.tree_container, .Focusin, v, proc(data: rawptr, _: ^dom.Event) {base.fire(&(cast(^Scm_View)data).on_did_focus, struct{}{})})
	if lists := platform.services_get(w.services, pui.List_Service); lists != nil {
		v.registration = pui.list_service_register(lists, {data = v, element = v.tree_container, on_did_focus = &v.on_did_focus})
	}
}

@(private = "file")
Folder_Info :: struct {
	files, folders: int,
}

@(private = "file")
fill_tree :: proc(v: ^Scm_View) {
	if v.tree == nil do return
	h := wb.sh_heap()
	old_items, old_ranks := v.items, v.rank_keys
	v.items = make(map[string]^Change, h)
	v.rank_keys = make([dynamic]string, h)
	clear(&v.ranks)
	defer {
		for key in old_items do delete(key, h)
		delete(old_items)
		for key in old_ranks do delete(key, h)
		delete(old_ranks)
	}
	v.counts = {}
	paths := make([dynamic]string, context.temp_allocator)
	expanded := make([dynamic]string, context.temp_allocator)
	compact := wb.sh_bool(v.s.w, "scm.compactFolders", true)
	mode := wb.sh_string(v.s.w, "git.untrackedChanges", "mixed")
	order := wb.sh_string(v.s.w, "scm.defaultViewSortKey", "path")

	add_rank :: proc(v: ^Scm_View, row: string) {
		if row in v.ranks do return
		key := wb.sh_clone(row)
		append(&v.rank_keys, key)
		v.ranks[key] = len(v.rank_keys)
	}
	open :: proc(v: ^Scm_View, expanded: ^[dynamic]string, row: string, at_first := true) {
		is_open, known := v.toggled[row]
		if is_open || !known && at_first do append(expanded, row)
	}

	status := v.repo.status if v.repo != nil else nil
	if status != nil do for group in ([4]Group{.Merge, .Index, .Working_Tree, .Untracked}) {
		list := make([dynamic]^Change, context.temp_allocator)
		for &c in status.changes[group] do append(&list, &c)
		if group == .Working_Tree && mode == "mixed" do for &c in status.changes[.Untracked] do append(&list, &c)
		if group == .Untracked && mode != "separate" do clear(&list)
		v.counts[group] = len(list)
		always := group == .Working_Tree || group == .Index && wb.sh_bool(v.s.w, "git.alwaysShowStagedChangesResourceGroup")
		if len(list) == 0 && !always do continue
		sort_changes(list[:], v.as_tree, order)
		root := strings.concatenate({GROUP_KEYS[group], "/"}, context.temp_allocator)
		add_rank(v, GROUP_KEYS[group])
		append(&paths, root)
		open(v, &expanded, root)

		folders: map[string]Folder_Info
		folders.allocator = context.temp_allocator
		if v.as_tree do for c in list {
			path := strings.trim_suffix(c.path, "/")
			is_file := true
			for at := strings.last_index_byte(path, '/'); ; at = strings.last_index_byte(path[:at], '/') {
				folder := path[:max(at, 0)]
				info, known := folders[folder]
				if is_file do info.files += 1
				else do info.folders += 1
				is_file = false
				folders[folder] = info
				if known || at <= 0 do break
			}
		}
		for c in list {
			path := strings.trim_suffix(c.path, "/")
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, root)
			if v.as_tree {
				start := 0
				for i in 0 ..< len(path) do if path[i] == '/' {
					info := folders[path[:i]]
					strings.write_string(&b, path[start:i])
					// A folder with nothing but one other folder shares its row
					joined := compact && info.files == 0 && info.folders == 1
					strings.write_string(&b, JOINT if joined else "/")
					start = i + 1
					if joined do continue
					row := strings.clone(strings.to_string(b), context.temp_allocator)
					key := row[:len(row) - 1]
					if key not_in v.ranks {
						add_rank(v, key)
						open(v, &expanded, row)
					}
				}
				strings.write_string(&b, path[start:])
			} else {
				flat, _ := strings.replace_all(path, "/", JOINT, context.temp_allocator)
				strings.write_string(&b, flat)
			}
			row := wb.sh_clone(strings.to_string(b))
			if row in v.items {
				delete(row, h)
				continue
			}
			v.items[row] = c
			append(&paths, row)
			add_rank(v, row)
		}
	}
	v.is_resetting = true
	err := trees.file_tree_controller_reset_paths(v.tree.controller, {paths = paths[:], initial_expanded_paths = expanded[:]})
	if err != nil do base.on_unexpected_error(err)
	trees.file_tree_refresh_rows(v.tree)
	v.is_resetting = false
}

@(private = "file")
sort_changes :: proc(list: []^Change, as_tree: bool, order: string) {
	if as_tree {
		// Folders come before files at every level
		slice.stable_sort_by(list, proc(a, b: ^Change) -> bool {
			x, y := strings.trim_suffix(a.path, "/"), strings.trim_suffix(b.path, "/")
			for {
				i, j := strings.index_byte(x, '/'), strings.index_byte(y, '/')
				if (i < 0) != (j < 0) do return i >= 0
				if i < 0 do return base.compare_file_names(x, y) < 0
				if x[:i] != y[:j] {
					if c := base.compare_file_names(x[:i], y[:j]); c != 0 do return c < 0
					return x[:i] < y[:j]
				}
				x, y = x[i + 1:], y[j + 1:]
			}
		})
		return
	}
	switch order {
	case "name": slice.stable_sort_by(list, proc(a, b: ^Change) -> bool {
			x, _ := split_path(a.path)
			y, _ := split_path(b.path)
			return base.compare_file_names(x, y) < 0
		})
	case "status": slice.stable_sort_by(list, proc(a, b: ^Change) -> bool {return a.kind < b.kind})
	case: slice.stable_sort_by(list, proc(a, b: ^Change) -> bool {return a.path < b.path})
	}
}

// What a row stands for: a group, a folder of it, or a change.
@(private = "file")
row_target :: proc(v: ^Scm_View, row: string) -> (group: Group, folder: string, change: ^Change, ok: bool) {
	if len(row) < 2 do return
	found := false
	for key, g in GROUP_KEYS do if key[0] == row[0] do group, found = g, true
	if !found do return
	if c, is_change := v.items[row]; is_change do return group, "", c, true
	if !strings.has_suffix(row, "/") do return
	folder, _ = strings.replace_all(strings.trim_suffix(row[2:], "/"), JOINT, "/", context.temp_allocator)
	return group, folder, nil, true
}

// The changes of the rows. When the row is selected, those of the whole selection; each only once.
@(private = "file")
row_changes :: proc(v: ^Scm_View, row: string) -> []Change {
	rows := make([dynamic]string, context.temp_allocator)
	selected := trees.file_tree_controller_get_selected_paths(v.tree.controller)
	if slice.contains(selected, row) do append(&rows, ..selected)
	else do append(&rows, row)
	list := make([dynamic]Change, context.temp_allocator)
	for path, c in v.items {
		for wanted in rows do if path == wanted || strings.has_suffix(wanted, "/") && strings.has_prefix(path, wanted) {
			append(&list, c^)
			break
		}
	}
	slice.sort_by(list[:], proc(a, b: Change) -> bool {return a.path < b.path || a.path == b.path && a.group < b.group})
	return list[:]
}

@(private = "file")
row_label :: proc(data: rawptr, row: ^trees.Visible_Row) -> (string, bool) {
	v := cast(^Scm_View)data
	group, folder, change, ok := row_target(v, row.path)
	if !ok do return "", true
	if change != nil {
		name, _ := split_path(change.path)
		return name, true
	}
	if folder == "" do return GROUP_LABELS[group], true
	name, _ := strings.replace_all(row.name, JOINT, "/", context.temp_allocator)
	return strings.trim_suffix(name, "/"), true
}

@(private = "file")
row_detail :: proc(data: rawptr, row: ^trees.Visible_Row) -> string {
	v := cast(^Scm_View)data
	_, _, change, _ := row_target(v, row.path)
	if change == nil do return ""
	if change.original != "" do return fmt.tprintf("← %s", change.original)
	if v.as_tree do return ""
	_, folder := split_path(change.path)
	return folder
}

@(private = "file")
row_tooltip :: proc(data: rawptr, row: ^trees.Visible_Row) -> string {
	v := cast(^Scm_View)data
	group, folder, change, ok := row_target(v, row.path)
	if !ok do return ""
	if change == nil do return folder if folder != "" else GROUP_LABELS[group]
	_, text := change_letter(change.kind, change.group)
	return fmt.tprintf("%s • %s", repository_absolute(v.repo, change.path), text)
}

@(private = "file")
row_icon :: proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Remapped_Icon, bool) {
	v := cast(^Scm_View)data
	_, _, change, _ := row_target(v, row.path)
	if change != nil && (change.is_submodule || change.is_folder) do return {codicon = "repo"}, true
	return {}, false
}

@(private = "file")
row_decoration :: proc(data: rawptr, row: ^trees.Visible_Row) -> (d: trees.Row_Decoration, ok: bool) {
	v := cast(^Scm_View)data
	group, folder, change, found := row_target(v, row.path)
	if !found do return
	if change == nil {
		if folder != "" do return
		return {text = fmt.tprint(v.counts[group]), title = fmt.tprintf("%d changes", v.counts[group])}, true
	}
	letter, text := change_letter(change.kind, change.group)
	color := css_color(change_color({kind = change.kind, group = change.group, is_submodule = change.is_submodule}))
	parts := make([]trees.Row_Decoration_Part, 1, context.temp_allocator)
	parts[0] = {"S" if change.is_submodule else letter, color}
	return {text = parts[0].text, title = text, parts = parts}, true
}

@(private = "file")
row_attributes :: proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Attribute {
	v := cast(^Scm_View)data
	_, folder, change, ok := row_target(v, row.path)
	if !ok do return nil
	out := make([]trees.Row_Attribute, 1, context.temp_allocator)
	if change != nil do out[0] = {"data-scm-change", "deleted" if change_is_deletion(change.kind) else "changed"}
	else do out[0] = {"data-scm-group", "folder" if folder != "" else "group"}
	return out
}

@(private = "file")
row_actions :: proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Action {
	v := cast(^Scm_View)data
	group, folder, change, ok := row_target(v, row.path)
	if !ok do return nil
	out := make([dynamic]trees.Row_Action, context.temp_allocator)
	is_group := change == nil && folder == ""
	all := change == nil
	if is_group && v.counts[group] == 0 do return nil
	if change != nil && !change_is_deletion(change.kind) && wb.sh_bool(v.s.w, "git.showInlineOpenFileAction", true) do append(&out, trees.Row_Action{id = "open", label = "Open File", icon = {codicon = "go-to-file"}})
	if is_group && group != .Merge do append(&out, trees.Row_Action{id = "review", label = "Open Changes", icon = {codicon = "diff-multiple"}})
	switch group {
	case .Merge: append(&out, trees.Row_Action{id = "stage", label = "Stage All Merge Changes" if all else "Stage Changes", icon = {codicon = "add"}})
	case .Index: append(&out, trees.Row_Action{id = "unstage", label = "Unstage All Changes" if all else "Unstage Changes", icon = {codicon = "remove"}})
	case .Working_Tree, .Untracked:
		append(&out, trees.Row_Action{id = "discard", label = "Discard All Changes" if all else "Discard Changes", icon = {codicon = "discard"}})
		append(&out, trees.Row_Action{id = "stage", label = "Stage All Changes" if all else "Stage Changes", icon = {codicon = "add"}})
	}
	return out[:]
}

@(private = "file")
on_row_action :: proc(data: rawptr, row: ^trees.Visible_Row, action_id: string, _: ^dom.Element) {
	v := cast(^Scm_View)data
	group, _, change, ok := row_target(v, row.path)
	if !ok || v.repo == nil do return
	switch action_id {
	case "open": if change != nil do open_file(v.s.w, repository_absolute(v.repo, change.path))
	case "review": review_open(v.s, v.repo, .Index if group == .Index else .Working_Tree)
	case "stage": stage_changes(v.s, v.repo, row_changes(v, row.path))
	case "unstage": unstage_paths(v.s, v.repo, change_paths(row_changes(v, row.path)))
	case "discard": discard_changes(v.s, v.repo, row_changes(v, row.path))
	}
}

// Of a rename both names, so that both sides leave the index.
@(private)
change_paths :: proc(changes: []Change) -> []string {
	list := make([dynamic]string, context.temp_allocator)
	for c in changes {
		append(&list, c.path)
		if c.original != "" && c.kind == .Renamed do append(&list, c.original)
	}
	return list[:]
}

@(private = "file")
on_row_activate :: proc(data: rawptr, row: ^trees.Visible_Row, e: trees.Activation_Event) {
	v := cast(^Scm_View)data
	_, _, change, ok := row_target(v, row.path)
	if !ok || change == nil || v.repo == nil do return
	pinned := e.kind == .Double_Click || e.kind == .Middle_Click
	keep_focus := e.kind == .Click
	if !wb.sh_bool(v.s.w, "git.openDiffOnClick", true) && !change_is_deletion(change.kind) {
		open_file(v.s.w, repository_absolute(v.repo, change.path), {pinned = pinned, preserve_focus = keep_focus})
		return
	}
	open_change(v.s, v.repo, change^, pinned, keep_focus)
}

// The best view of one change: the conflict, or the review with its buttons for hunks and lines.
@(private)
open_change :: proc(s: ^Scm, r: ^Repository, c: Change, pinned := false, keep_focus := false) {
	switch {
	case c.is_folder || c.is_submodule: wb.application_open_paths({{path = strings.trim_suffix(repository_absolute(r, c.path), "/")}}, {new_window = true})
	case c.group == .Merge && !change_is_deletion(c.kind): merge_open(s, r, c.path, pinned, keep_focus)
	case c.group == .Merge: open_side_by_side(s, r, c)
	case: review_open(s, r, .Index if c.group == .Index else .Working_Tree, path = c.path, pinned = pinned, keep_focus = keep_focus)
	}
}

// The comparison of the whole file in the diff editor.
@(private)
open_side_by_side :: proc(s: ^Scm, r: ^Repository, c: Change) {
	path := repository_absolute(r, c.path)
	name, _ := split_path(c.path)
	before := repository_absolute(r, c.original) if c.original != "" else path
	original, modified: Maybe(base.Uri)
	label: string
	switch c.group {
	case .Index:
		original = git_uri(before, "HEAD")
		modified = git_uri(path, VERSION_INDEX)
		label = fmt.tprintf("%s (Index)", name)
	case .Merge:
		original = git_uri(path, VERSION_OURS)
		modified = git_uri(path, VERSION_THEIRS)
		label = fmt.tprintf("%s (Ours ↔ Theirs)", name)
	case .Working_Tree, .Untracked:
		original = git_uri(before, VERSION_INDEX)
		modified = git_uri(path, VERSION_INDEX) if c.kind == .Deleted else base.uri_file(path, context.temp_allocator)
		label = fmt.tprintf("%s (Working Tree)", name)
		if c.kind == .Deleted {
			original = git_uri(before, "HEAD")
			modified = git_uri(path, EMPTY_VERSION)
			label = fmt.tprintf("%s (Deleted)", name)
		}
	}
	p := wb.open_diff_editor(s.w, original, modified, label)
	base.promise_release(p)
}

// A version that no file has: shows as an empty document.
@(private)
EMPTY_VERSION :: "0000000000000000000000000000000000000000"

// ---------------------------------------------------------------------------------------------------------------------
// Menus

@(private = "file")
Row_Menu_Item :: enum int {
	Open_Changes,
	Side_By_Side,
	Open_File,
	Open_At_Head,
	Open_Merge,
	Take_Ours,
	Take_Theirs,
	Stage,
	Unstage,
	Discard,
	Stash,
	Ignore,
	Copy_Path,
	Copy_Relative,
	Reveal,
	File_History,
}

@(private = "file")
Row_Menu :: struct {
	s:       ^Scm,
	window:  int,
	repo:    ^Repository, // a reference
	path:    string, // of the file or folder
	changes: []Change,
	single:  bool,
	tree:    ^trees.File_Tree_View,
	token:   int,
}

@(private = "file")
on_context_menu :: proc(data: rawptr, item: trees.Context_Menu_Item, ctx: trees.Context_Menu_Open_Context) {
	v := cast(^Scm_View)data
	group, folder, change, ok := row_target(v, item.path)
	if !ok || v.repo == nil {
		trees.file_tree_view_close_context_menu(ctx.view, token = ctx.token)
		return
	}
	h := wb.sh_heap()
	m := wb.sh_new(Row_Menu)
	m.s, m.window, m.repo, m.tree, m.token = v.s, v.s.w.id, repository_retain(v.repo), ctx.view, ctx.token
	list := row_changes(v, item.path)
	m.changes = make([]Change, len(list), h)
	for c, i in list {
		m.changes[i] = c
		m.changes[i].path, m.changes[i].original = wb.sh_clone(c.path), wb.sh_clone(c.original)
	}
	m.single = change != nil && len(list) == 1
	m.path = wb.sh_clone(change.path if change != nil else folder)

	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	add :: proc(entries: ^[dynamic]Menu_Entry, label: string, id: Row_Menu_Item, disabled := false) {append(entries, Menu_Entry{label = label, id = int(id), disabled = disabled})}
	if m.single {
		deleted := change_is_deletion(change.kind)
		if group == .Merge && !deleted do add(&entries, "Resolve Conflicts", .Open_Merge)
		else do add(&entries, "Open Changes", .Open_Changes)
		add(&entries, "Open Changes Side by Side", .Side_By_Side, change.is_submodule || change.is_folder)
		add(&entries, "Open File", .Open_File, deleted)
		add(&entries, "Open File (HEAD)", .Open_At_Head, change.kind == .Untracked || change.kind == .Added)
		append(&entries, Menu_Entry{})
	}
	none := len(list) == 0
	switch group {
	case .Merge:
		one_sided := none
		for c in list do one_sided |= change_is_deletion(c.kind)
		add(&entries, "Accept Current Version...", .Take_Ours, one_sided)
		add(&entries, "Accept Incoming Version...", .Take_Theirs, one_sided)
		add(&entries, "Stage Changes", .Stage, none)
	case .Index: add(&entries, "Unstage Changes", .Unstage, none)
	case .Working_Tree, .Untracked:
		add(&entries, "Stage Changes", .Stage, none)
		add(&entries, "Discard Changes...", .Discard, none)
	}
	if group != .Merge do add(&entries, "Stash Changes...", .Stash, none)
	if group == .Working_Tree || group == .Untracked do add(&entries, "Add to .gitignore", .Ignore, none)
	if m.path != "" {
		append(&entries, Menu_Entry{})
		if m.single do add(&entries, "Open File History", .File_History, change.kind == .Untracked)
		add(&entries, "Copy Path", .Copy_Path)
		add(&entries, "Copy Relative Path", .Copy_Relative)
		add(&entries, platform.REVEAL_LABEL, .Reveal)
	}
	box := ctx.anchor_rect
	anchor := base.Anchor{x = f64(box.x), y = f64(box.y), width = f64(box.w), height = f64(box.h)}
	menu_show(v.s.w, anchor, entries[:], m, run_row_menu, proc(data: rawptr) {
		m := cast(^Row_Menu)data
		if w := wb.application_get_window(m.window); w != nil do if s := scm_of(w); s != nil && s.view != nil && s.view.tree != nil && s.view.tree.view == m.tree {
			trees.file_tree_view_close_context_menu(m.tree, false, m.token)
		}
		for c in m.changes {
			wb.sh_drop(c.path)
			wb.sh_drop(c.original)
		}
		delete(m.changes, wb.sh_heap())
		wb.sh_drop(m.path)
		repository_release(m.repo)
		free(m, wb.sh_heap())
	})
}

@(private = "file")
run_row_menu :: proc(data: rawptr, id: int) {
	m := cast(^Row_Menu)data
	if m.repo.scm == nil do return
	s, r := m.s, m.repo
	path := repository_absolute(r, m.path)
	switch Row_Menu_Item(id) {
	case .Open_Changes: open_change(s, r, m.changes[0], true)
	case .Side_By_Side: open_side_by_side(s, r, m.changes[0])
	case .Open_File: open_file(s.w, path)
	case .Open_At_Head:
		p := s.w.editors.open(s.w.editors.data, {resource = git_uri(path, "HEAD")}, .Active_Group)
		base.promise_release(p)
	case .Open_Merge: merge_open(s, r, m.path, true, false)
	case .Take_Ours, .Take_Theirs: take_side(s, r, change_paths(m.changes), Row_Menu_Item(id) == .Take_Ours)
	case .Stage: stage_changes(s, r, m.changes)
	case .Unstage: unstage_paths(s, r, change_paths(m.changes))
	case .Discard: discard_changes(s, r, m.changes)
	case .Stash: stash_push(s, r, .Untracked, change_paths(m.changes))
	case .Ignore:
		paths := make([dynamic]string, context.temp_allocator)
		if m.single || m.path == "" do for c in m.changes do append(&paths, c.path)
		else do append(&paths, strings.concatenate({m.path, "/"}, context.temp_allocator))
		ignore_paths(s, r, paths[:])
	case .Copy_Path: copy_text(s.w, path)
	case .Copy_Relative: copy_text(s.w, m.path)
	case .Reveal: wb.run_command_by_id(s.w, "revealFileInOS", path)
	case .File_History: file_history_show(s, path)
	}
}

@(private = "file")
show_repository_menu :: proc(v: ^Scm_View) {
	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	for r, i in v.s.repos {
		same_name := false
		for other in v.s.repos do if other != r && other.name == r.name do same_name = true
		append(&entries, Menu_Entry{label = fmt.tprintf("%s — %s", r.name, r.root) if same_name else r.name, id = i, checked = r == v.s.selected})
	}
	menu_show(v.s.w, v.repository_row, entries[:], v, proc(data: rawptr, id: int) {
		v := cast(^Scm_View)data
		if id < len(v.s.repos) do scm_select(v.s, v.s.repos[id])
	})
}

@(private = "file")
Commit_Item :: enum int {
	Commit,
	Commit_All,
	Commit_Staged,
	Amend,
	Commit_Push,
	Commit_Sync,
	Sign_Off,
	No_Verify,
	Empty,
	Abort,
	Skip,
}

@(private = "file")
show_commit_menu :: proc(v: ^Scm_View) {
	if v.repo == nil || v.repo.status == nil do return
	state := v.repo.status.state
	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	add :: proc(entries: ^[dynamic]Menu_Entry, label: string, id: Commit_Item, disabled := false) {append(entries, Menu_Entry{label = label, id = int(id), disabled = disabled})}
	add(&entries, "Commit", .Commit)
	add(&entries, "Commit All", .Commit_All)
	add(&entries, "Commit Staged", .Commit_Staged, v.counts[.Index] == 0)
	add(&entries, "Commit (Amend)", .Amend, v.repo.status.head.oid == "")
	add(&entries, "Commit (Signed Off)", .Sign_Off)
	if wb.sh_bool(v.s.w, "git.allowNoVerifyCommit") do add(&entries, "Commit (No Verify)", .No_Verify)
	add(&entries, "Commit Empty", .Empty)
	append(&entries, Menu_Entry{})
	no_remote := len(v.repo.status.remotes) == 0
	add(&entries, "Commit & Push", .Commit_Push, no_remote)
	add(&entries, "Commit & Sync", .Commit_Sync, no_remote)
	if state != .None {
		append(&entries, Menu_Entry{})
		add(&entries, fmt.tprintf("Abort the %s...", operation_words[state]), .Abort)
		if state != .Merge do add(&entries, "Skip This Commit...", .Skip)
	}
	menu_show(v.s.w, v.more_button.element, entries[:], v, proc(data: rawptr, id: int) {
		v := cast(^Scm_View)data
		s, r := v.s, v.repo
		if r == nil do return
		switch Commit_Item(id) {
		case .Commit: commit(s, r, {})
		case .Commit_All: commit(s, r, {all = true})
		case .Commit_Staged: commit(s, r, {staged_only = true})
		case .Amend: commit(s, r, {amend = true})
		case .Commit_Push: commit(s, r, {then = "push"})
		case .Commit_Sync: commit(s, r, {then = "sync"})
		case .Sign_Off: commit(s, r, {sign_off = true})
		case .No_Verify: commit(s, r, {no_verify = true})
		case .Empty: commit(s, r, {empty = true})
		case .Abort: operation_abort(s, r)
		case .Skip: operation_skip(s, r)
		}
	})
}

@(private = "file")
TREE_CSS :: `
[data-file-tree-search-container]:not([data-open='true']) {
	display: none;
}
[data-scm-group='group'] {
	font-weight: 600;
}
[data-scm-group='group'] > [data-item-section='decoration'] > span {
	padding: 2px 6px;
	border-radius: 11px;
	font-size: 11px;
	font-weight: normal;
	min-width: 18px;
	line-height: 14px;
	justify-content: center;
	box-sizing: border-box;
	background-color: var(--vscode-badge-background);
	color: var(--vscode-badge-foreground);
}
[data-scm-change='deleted'] [data-item-section='content'] {
	text-decoration: line-through;
	opacity: 0.8;
}
`
