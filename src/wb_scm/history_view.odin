// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/scm/browser/scmHistoryViewPane.ts and
// vscode/extensions/git/src/timelineProvider.ts (MIT)
// The view "Graph" with the commits of the branches, and the view "File History" with those of the active file. Both read commits page
// by page, and only while they are visible.
package wb_scm

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:dom"
import "hc:platform"
import pui "hc:platform_ui"
import "hc:trees"
import wb "hc:workbench"

@(private = "file")
MORE :: "~more" // the row that loads the next page

// A list of commits.
@(private)
Commit_List :: struct {
	s:            ^Scm,
	view:         ^wb.View,
	repo:         ^Repository, // a reference
	path:         string, // owned, relative; "" = everything
	with_graph:   bool,
	all_branches: bool,
	root:         ^dom.Element, // retained
	tree:         ^trees.File_Tree,
	arena:        runtime.Arena, // of the rows
	rows:         [dynamic]Commit_Row,
	by_oid:       map[string]int, // borrows from the rows
	heads:        Graph_Heads,
	signature:    string, // owned; what the branches pointed to
	has_more:     bool,
	load:         ^Flow,
	load_again:   bool,
	visible:      bool,
	stale:        bool,
	has_progress: bool,
	sorter:       trees.Rank_Sorter,
	registration: base.Disposable,
	on_did_focus: base.Emitter(struct{}),
	store:        base.Disposable_Store,
}

History_View :: struct {
	using list: Commit_List,
}

File_History_View :: struct {
	using list: Commit_List,
	pinned:     string, // owned; absolute path of the file that the user asked for, "" = the active one
}

// ---------------------------------------------------------------------------------------------------------------------
// The list

@(private = "file")
list_init :: proc(l: ^Commit_List, s: ^Scm, view: ^wb.View, with_graph: bool) {
	h := wb.sh_heap()
	l.s, l.view, l.with_graph, l.stale = s, view, with_graph, true
	l.arena.backing_allocator = h
	l.rows.allocator, l.by_oid.allocator, l.store.items.allocator = h, h, h
	l.root = wb.sh_element(s.w.doc, "scm-history")
	dom.append_child(view.body, l.root)
	l.sorter = {l, proc(data: rawptr, path: string) -> int {return (cast(^Commit_List)data).by_oid[path] or_else max(int)}}
	tree, err := trees.file_tree_create({
		model = {flatten_empty_directories = false, sort = trees.rank_sort_comparator(&l.sorter)},
		render = {
			aria_label = "Source Control History",
			item_height = 22,
			rows = {data = l, label = row_label, tooltip = row_tooltip, icon = row_icon, actions = row_actions, on_action = on_row_action, create = row_create, update = row_update, destroy = row_destroy, on_activate = on_row_activate},
		},
		composition = {context_menu = {data = l, on_open = on_context_menu}},
		unsafe_css = ROW_CSS,
	}, h)
	if err != nil {
		base.on_unexpected_error(err)
		return
	}
	l.tree = tree
	host := trees.file_tree_render(tree, l.root)
	dom.style_set(host, .Height, "100%")
	dom.style_set(host, .Width, "100%")
	wb.sh_listen(&l.store, l.root, .Focusin, l, proc(data: rawptr, _: ^dom.Event) {base.fire(&(cast(^Commit_List)data).on_did_focus, struct{}{})})
	if lists := platform.services_get(s.w.services, pui.List_Service); lists != nil {
		l.registration = pui.list_service_register(lists, {data = l, element = l.root, on_did_focus = &l.on_did_focus})
	}
	base.store_add(&l.store, base.subscribe(&s.w.services.theme.on_did_color_theme_change, l, proc(data: rawptr, _: ^platform.Color_Theme) {
		l := cast(^Commit_List)data
		if l.tree != nil do trees.file_tree_refresh_rows(l.tree)
	}))
}

@(private = "file")
list_destroy :: proc(l: ^Commit_List) {
	stop_loading(l)
	base.dispose(&l.registration)
	base.store_destroy(&l.store)
	if l.tree != nil do trees.file_tree_destroy(l.tree)
	l.tree = nil
	base.emitter_destroy(&l.on_did_focus)
	delete(l.rows)
	delete(l.by_oid)
	runtime.arena_destroy(&l.arena)
	wb.sh_drop(l.signature)
	wb.sh_drop(l.path)
	repository_release(l.repo)
	wb.sh_release(cast(^^dom.Node)&l.root)
}

@(private = "file")
stop_loading :: proc(l: ^Commit_List) {
	if l.load != nil {
		(cast(^Load)l.load.data).list = nil
		flow_cancel(l.load)
		l.load = nil
	}
	l.load_again = false
	if l.has_progress do wb.view_progress_end(l.view)
	l.has_progress = false
}

// Shows the commits of something else.
@(private = "file")
list_show :: proc(l: ^Commit_List, r: ^Repository, path: string) {
	if r == l.repo && path == l.path do return
	stop_loading(l)
	repository_release(l.repo)
	l.repo = repository_retain(r) if r != nil else nil
	wb.sh_assign(&l.path, path)
	wb.sh_assign(&l.signature, "")
	clear_rows(l)
	fill(l)
	list_refresh(l)
}

@(private = "file")
clear_rows :: proc(l: ^Commit_List) {
	clear(&l.rows)
	clear(&l.by_oid)
	runtime.arena_free_all(&l.arena)
	l.heads = {}
	l.has_more = false
}

@(private = "file")
Load :: struct {
	list:               ^Commit_List, // main thread; nil when nobody waits any more
	path:               string,
	branch, upstream:   string,
	signature:          string, // the old one, "" = read in any case
	all_branches:       bool,
	with_graph:         bool,
	skip, count:        int,
	found:              []Commit_Row,
	new_signature:      string,
	has_more, is_same:  bool,
	failure:            string,
}

// Reads from the start when something has changed.
@(private = "file")
list_refresh :: proc(l: ^Commit_List, force := false) {
	if force do wb.sh_assign(&l.signature, "")
	if !l.visible {
		l.stale = true
		return
	}
	l.stale = false
	page := clamp(int(wb.sh_number(l.s.w, "scm.graph.pageSize", 50)), 1, 1000)
	read(l, 0, max(page, min(len(l.rows), 2000)))
}

@(private = "file")
read :: proc(l: ^Commit_List, skip, wanted: int) {
	r := l.repo
	if r == nil || r.scm == nil || r.status == nil do return
	if l.load != nil {
		l.load_again = true
		return
	}
	f := flow_create(l.s, r, read_run, read_done)
	f.is_quiet = true
	a := flow_args(f, Load)
	a.list, a.path, a.skip, a.count = l, flow_text(f, l.path), skip, wanted
	a.all_branches, a.with_graph = l.all_branches, l.with_graph
	if skip == 0 do a.signature = flow_text(f, l.signature)
	head := r.status.head
	if head.name != "" do a.branch = fmt.aprintf("refs/heads/%s", head.name, allocator = f.allocator)
	if head.upstream != "" do a.upstream = fmt.aprintf("refs/remotes/%s", head.upstream, allocator = f.allocator)
	l.load = f
	if !l.has_progress {
		l.has_progress = true
		wb.view_progress_begin(l.view)
	}
	flow_start(f)
}

@(private = "file")
read_run :: proc(f: ^Flow) {
	a := cast(^Load)f.data
	head := f.head.oid
	if head == "" && !a.all_branches do return // no commits yet
	if a.skip == 0 {
		refs := flow_read(f, "for-each-ref", "--format=%(objectname) %(refname)", "refs/heads", "refs/remotes", "refs/tags")
		a.new_signature = fmt.aprintf("%s|%s|%v|%v|%x", head, a.upstream, a.all_branches, a.count, base.string_hash_utf8(refs, 0), allocator = f.allocator)
		if a.signature == a.new_signature {
			a.is_same = true
			return
		}
	}
	arguments := make([dynamic]string)
	append(&arguments, "log", "-z", "--no-color", "--no-show-signature", "--decorate=full", LOG_FORMAT, fmt.tprintf("--max-count=%d", a.count + 1), fmt.tprintf("--skip=%d", a.skip))
	options := Git_Options{lane = .Read, max_output = 64 * 1024 * 1024}
	if a.path != "" {
		append(&arguments, "--follow", "HEAD")
		options.paths = make([]string, 1)
		options.paths[0] = a.path
	} else {
		append(&arguments, "--topo-order")
		if a.all_branches do append(&arguments, "--branches", "--remotes", "--tags")
		if head != "" do append(&arguments, "HEAD")
		if !a.all_branches && a.upstream != "" && f.head.has_counts do append(&arguments, a.upstream)
		append(&arguments, "--")
	}
	r := flow_git(f, options, ..arguments[:])
	if !r.ok {
		a.failure = git_failure_message(r, "The commits could not be read")
		return
	}
	commits := parse_log(string(r.stdout), f.allocator)
	if len(commits) > a.count {
		commits = commits[:a.count]
		a.has_more = true
	}
	names: map[string]string
	if a.path != "" && len(commits) > 0 {
		// What the file was called at each commit
		names = make(map[string]string)
		r = flow_git(f, options, "log", "-z", "--no-color", "--no-show-signature", "--name-only", "--format=%x01%H", fmt.tprintf("--max-count=%d", a.count), fmt.tprintf("--skip=%d", a.skip), "--follow", "HEAD")
		rest := string(r.stdout)
		oid := ""
		for rest != "" {
			field, _ := next_field(&rest)
			field = strings.trim_left(field, "\n")
			if strings.has_prefix(field, "\x01") {
				end := strings.index_byte(field, '\n')
				oid = field[1:] if end < 0 else field[1:end]
				field = "" if end < 0 else strings.trim_left(field[end:], "\n")
			}
			if field != "" && oid != "" do names[oid] = field
		}
	}
	a.found = make([]Commit_Row, len(commits))
	for c, i in commits {
		a.found[i].commit = c
		a.found[i].path = names[c.oid] or_else a.path
	}
}

@(private = "file")
read_done :: proc(f: ^Flow) {
	a := cast(^Load)f.data
	l := a.list
	if l == nil do return
	l.load = nil
	if l.has_progress do wb.view_progress_end(l.view)
	l.has_progress = false
	again := l.load_again
	l.load_again = false
	if !a.is_same && !flow_is_cancelled(f) {
		if a.failure == "" {
			if a.skip == 0 {
				clear_rows(l)
				wb.sh_assign(&l.signature, a.new_signature)
			}
			if a.skip == len(l.rows) do add_rows(l, a, f.head.oid)
			l.has_more = a.has_more
		}
		wb.view_set_message(l.view, a.failure)
		fill(l)
	}
	if again do list_refresh(l)
}

@(private = "file")
add_rows :: proc(l: ^Commit_List, a: ^Load, head: string) {
	allocator := runtime.arena_allocator(&l.arena)
	first := len(l.rows)
	keep :: proc(s: ^string, allocator: runtime.Allocator) {s^ = strings.clone(s^, allocator)}
	for found in a.found {
		row := found
		for s in ([?]^string{&row.oid, &row.author, &row.mail, &row.refs, &row.subject, &row.body, &row.path}) do keep(s, allocator)
		row.parents = make([]string, len(found.parents), allocator)
		for parent, i in found.parents do row.parents[i] = strings.clone(parent, allocator)
		if row.oid in l.by_oid do continue
		l.by_oid[row.oid] = len(l.rows)
		append(&l.rows, row)
	}
	if first == 0 do l.heads = {head = strings.clone(head, allocator), branch = strings.clone(a.branch, allocator), upstream = strings.clone(a.upstream, allocator)}
	if l.with_graph && first < len(l.rows) do graph_layout(l.rows[first:], &l.rows[first - 1] if first > 0 else nil, &l.heads, allocator)
}

@(private = "file")
fill :: proc(l: ^Commit_List) {
	if l.tree == nil do return
	paths := make([dynamic]string, context.temp_allocator)
	for row in l.rows do append(&paths, row.oid)
	if l.has_more do append(&paths, MORE)
	if err := trees.file_tree_controller_reset_paths(l.tree.controller, {paths = paths[:]}); err != nil do base.on_unexpected_error(err)
	trees.file_tree_refresh_rows(l.tree)
	wb.view_set_empty(l.view, len(l.rows) == 0 && l.load == nil)
}

@(private = "file")
load_more :: proc(l: ^Commit_List) {
	if l.load != nil || !l.has_more do return
	read(l, len(l.rows), clamp(int(wb.sh_number(l.s.w, "scm.graph.pageSize", 50)), 1, 1000))
}

@(private = "file")
row_of :: proc(data: rawptr, path: string) -> (l: ^Commit_List, row: ^Commit_Row) {
	l = cast(^Commit_List)data
	if i, ok := l.by_oid[path]; ok do row = &l.rows[i]
	return
}

@(private = "file")
row_label :: proc(data: rawptr, row: ^trees.Visible_Row) -> (string, bool) {
	_, c := row_of(data, row.path)
	return c.subject if c != nil else "Load More...", true
}

@(private = "file")
full_time :: proc(seconds: int) -> string {
	t := time.unix(i64(seconds), 0)
	y, month, d := time.date(t)
	hour, minute, _ := time.clock_from_time(t)
	return fmt.tprintf("%04d-%02d-%02d %02d:%02d UTC", y, int(month), d, hour, minute)
}

@(private = "file")
row_tooltip :: proc(data: rawptr, row: ^trees.Visible_Row) -> string {
	_, c := row_of(data, row.path)
	if c == nil do return "Load older commits"
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%s, %s (%s)\n\n%s", c.author, relative_time(c.time), full_time(c.time), c.subject)
	if c.body != "" do fmt.sbprintf(&b, "\n\n%s", first_lines(c.body, 20))
	fmt.sbprintf(&b, "\n\n%s", c.oid)
	return strings.to_string(b)
}

@(private = "file")
row_icon :: proc(data: rawptr, row: ^trees.Visible_Row) -> (trees.Remapped_Icon, bool) {return {}, true}

@(private = "file")
row_actions :: proc(data: rawptr, row: ^trees.Visible_Row) -> []trees.Row_Action {
	_, c := row_of(data, row.path)
	if c == nil do return nil
	out := make([]trees.Row_Action, 1, context.temp_allocator)
	out[0] = {id = "open", label = "Open Changes", icon = {codicon = "diff-multiple"}}
	return out
}

@(private = "file")
on_row_action :: proc(data: rawptr, row: ^trees.Visible_Row, _: string, _: ^dom.Element) {
	l, c := row_of(data, row.path)
	if c != nil do open_commit(l, c, true)
}

@(private = "file")
open_commit :: proc(l: ^Commit_List, c: ^Commit_Row, pinned: bool, keep_focus := false) {
	if l.repo == nil || l.repo.scm == nil do return
	title := fmt.tprintf("%s: %s", c.oid[:min(7, len(c.oid))], c.subject)
	if c.path != "" {
		name, _ := split_path(c.path)
		title = fmt.tprintf("%s (%s)", name, c.oid[:min(7, len(c.oid))])
	}
	review_open(l.s, l.repo, .Commit, c.oid, title, c.path, pinned = pinned, keep_focus = keep_focus)
}

@(private = "file")
on_row_activate :: proc(data: rawptr, row: ^trees.Visible_Row, e: trees.Activation_Event) {
	l, c := row_of(data, row.path)
	if c == nil do load_more(l)
	else do open_commit(l, c, e.kind == .Double_Click || e.kind == .Middle_Click, e.kind == .Click)
}

// ---------------------------------------------------------------------------------------------------------------------
// A row

@(private = "file")
Row_State :: struct {
	list:                 ^Commit_List,
	oid:                  string, // owned; the row could have gone when it is painted
	graph:                ^dom.Element,
	names, subject, note: ^dom.Element,
}

@(private = "file")
row_create :: proc(data: rawptr, content: ^dom.Element) -> rawptr {
	r := wb.sh_new(Row_State)
	r.list = cast(^Commit_List)data
	add :: proc(parent: ^dom.Element, class: string) -> ^dom.Element {
		el := dom.append_child(parent, dom.create_element(parent.doc, "span"))
		dom.set_class_name(el, class)
		return el
	}
	r.graph = dom.append_child(content, dom.create_element(content.doc, "canvas"))
	dom.set_class_name(r.graph, "graph")
	dom.set_attribute(r.graph, "aria-hidden", "true")
	dom.canvas_set_painter(r.graph, r, proc(data: rawptr, c: ^dom.Canvas_Context) {
		r := cast(^Row_State)data
		if i, ok := r.list.by_oid[r.oid]; ok do graph_paint(&r.list.rows[i], platform.theme_service_get_color_theme(r.list.s.w.services.theme), "sideBar.background", c)
	})
	r.subject, r.names, r.note = add(content, "subject"), add(content, "names"), add(content, "note")
	return r
}

@(private = "file")
row_destroy :: proc(_: rawptr, state: rawptr) {
	wb.sh_drop((cast(^Row_State)state).oid)
	free(state, wb.sh_heap())
}

@(private = "file")
row_update :: proc(data: rawptr, state: rawptr, _: ^dom.Element, row: ^trees.Visible_Row) -> bool {
	l, c := row_of(data, row.path)
	if c == nil do return false
	r := cast(^Row_State)state
	wb.sh_assign(&r.oid, c.oid)
	wb.sh_show(r.graph, l.with_graph)
	if l.with_graph {
		dom.style_set_px(r.graph, .Width, graph_width(c))
		dom.canvas_commit(r.graph)
	}
	dom.set_text_utf8(r.subject, c.subject)
	dom.toggle_class(r.subject, "head", c.is_head)
	dom.clear_children(r.names)
	if l.with_graph do for name in split_names(c.refs) {
		el := dom.append_child(r.names, dom.create_element(r.names.doc, "span"))
		short := name
		class := "name"
		switch {
		case strings.has_prefix(name, "refs/heads/"): short, class = name[len("refs/heads/"):], "name branch" if name == l.heads.branch else "name"
		case strings.has_prefix(name, "refs/remotes/"): short, class = name[len("refs/remotes/"):], "name remote" if name == l.heads.upstream else "name"
		case strings.has_prefix(name, "refs/tags/"): short, class = name[len("refs/tags/"):], "name tag"
		case strings.has_prefix(name, "refs/"): short = name[len("refs/"):]
		}
		dom.set_class_name(el, class)
		dom.set_text_utf8(el, short)
	}
	dom.set_text_utf8(r.note, fmt.tprintf("%s, %s", c.author, relative_time(c.time)))
	return true
}

@(private = "file")
ROW_CSS :: `
[data-file-tree-search-container]:not([data-open='true']) {
	display: none;
}
[data-item-custom] {
	white-space: pre;
}
.graph {
	display: block;
	flex: 0 0 auto;
	height: 22px;
}
.subject {
	flex: 0 1 auto;
	min-width: 40px;
	overflow: hidden;
	text-overflow: ellipsis;
	margin-left: 2px;
}
.subject.head {
	font-weight: 600;
}
.names {
	display: flex;
	flex: 0 10 auto;
	overflow: hidden;
	margin-left: 6px;
}
.name {
	flex: 0 0 auto;
	margin: 0 4px 0 0;
	padding: 0 6px;
	border-radius: 8px;
	font-size: 11px;
	line-height: 16px;
	background-color: var(--vscode-badge-background);
	color: var(--vscode-badge-foreground);
}
.name.branch {
	background-color: var(--vscode-scmGraph-historyItemRefColor);
	color: var(--vscode-scmGraph-historyItemHoverLabelForeground);
}
.name.remote {
	background-color: var(--vscode-scmGraph-historyItemRemoteRefColor);
	color: var(--vscode-scmGraph-historyItemHoverLabelForeground);
}
.note {
	flex: 0 100 auto;
	margin-left: 6px;
	overflow: hidden;
	text-overflow: ellipsis;
	font-size: 0.9em;
	opacity: 0.7;
}
`

// ---------------------------------------------------------------------------------------------------------------------
// The menu of a commit

@(private = "file")
Commit_Item :: enum int {
	Open,
	Open_File,
	Compare_File,
	Compare_Head,
	Checkout,
	Branch,
	Tag,
	Cherry_Pick,
	Revert,
	Reset_Soft,
	Reset_Mixed,
	Reset_Hard,
	Copy_Hash,
	Copy_Message,
}

@(private = "file")
Commit_Menu :: struct {
	s:         ^Scm,
	window:    int,
	repo:      ^Repository, // a reference
	oid, path: string, // owned
	message:   string, // owned
	is_file:   bool, // of the list "File History"
	tree:      ^trees.File_Tree_View,
	token:     int,
}

@(private = "file")
on_context_menu :: proc(data: rawptr, item: trees.Context_Menu_Item, ctx: trees.Context_Menu_Open_Context) {
	l, c := row_of(data, item.path)
	if c == nil || l.repo == nil || l.repo.status == nil {
		trees.file_tree_view_close_context_menu(ctx.view, token = ctx.token)
		return
	}
	m := wb.sh_new(Commit_Menu)
	m.s, m.window, m.repo, m.is_file, m.tree, m.token = l.s, l.s.w.id, repository_retain(l.repo), !l.with_graph, ctx.view, ctx.token
	m.oid, m.path = wb.sh_clone(c.oid), wb.sh_clone(c.path)
	m.message = strings.concatenate({c.subject, "\n\n" if c.body != "" else "", c.body}, wb.sh_heap())

	entries := make([dynamic]Menu_Entry, context.temp_allocator)
	add :: proc(entries: ^[dynamic]Menu_Entry, label: string, id: Commit_Item, disabled := false) {append(entries, Menu_Entry{label = label, id = int(id), disabled = disabled})}
	add(&entries, "Open Changes", .Open)
	if m.is_file {
		add(&entries, "Open File at This Commit", .Open_File)
		add(&entries, "Compare with Working File", .Compare_File)
	} else do add(&entries, "Compare with HEAD", .Compare_Head, c.is_head)
	busy := l.repo.status.state != .None
	append(&entries, Menu_Entry{})
	if !m.is_file {
		add(&entries, "Checkout (Detached)", .Checkout)
		add(&entries, "Create Branch...", .Branch)
		add(&entries, "Create Tag...", .Tag)
		append(&entries, Menu_Entry{})
		add(&entries, "Cherry Pick", .Cherry_Pick, busy || c.is_head)
		add(&entries, "Revert Commit", .Revert, busy)
		add(&entries, "Reset Branch to This Commit, Keep Changes Staged...", .Reset_Soft, c.is_head)
		add(&entries, "Reset Branch to This Commit, Keep Changes...", .Reset_Mixed, c.is_head)
		add(&entries, "Reset Branch to This Commit, Discard Changes...", .Reset_Hard)
		append(&entries, Menu_Entry{})
	}
	add(&entries, "Copy Commit Hash", .Copy_Hash)
	add(&entries, "Copy Commit Message", .Copy_Message)
	box := ctx.anchor_rect
	menu_show(l.s.w, base.Anchor{x = box.x, y = box.y, width = box.w, height = box.h}, entries[:], m, run_commit_menu, proc(data: rawptr) {
		m := cast(^Commit_Menu)data
		if w := wb.application_get_window(m.window); w != nil do if s := scm_of(w); s != nil {
			list: ^Commit_List
			if m.is_file && s.file_history != nil do list = &s.file_history.list
			if !m.is_file && s.history != nil do list = &s.history.list
			if list != nil && list.tree != nil && list.tree.view == m.tree do trees.file_tree_view_close_context_menu(m.tree, false, m.token)
		}
		wb.sh_drop(m.oid)
		wb.sh_drop(m.path)
		wb.sh_drop(m.message)
		repository_release(m.repo)
		free(m, wb.sh_heap())
	})
}

@(private = "file")
run_commit_menu :: proc(data: rawptr, id: int) {
	m := cast(^Commit_Menu)data
	r := m.repo
	if r.scm == nil do return
	s := m.s
	switch Commit_Item(id) {
	case .Open: review_open(s, r, .Commit, m.oid, path = m.path)
	case .Open_File: base.promise_release(s.w.editors.open(s.w.editors.data, {resource = git_uri(repository_absolute(r, m.path), m.oid), options = {pinned = true}}, .Active_Group))
	case .Compare_File:
		path := repository_absolute(r, m.path)
		current := s.file_history.path if s.file_history != nil && s.file_history.repo == r else m.path
		name, _ := split_path(m.path)
		base.promise_release(wb.open_diff_editor(s.w, git_uri(path, m.oid), base.uri_file(repository_absolute(r, current), context.temp_allocator), fmt.tprintf("%s (%s ↔ Working File)", name, m.oid[:min(7, len(m.oid))])))
	case .Compare_Head: if r.status != nil do review_open(s, r, .Range, r.status.head.oid, fmt.tprintf("%s ↔ HEAD", m.oid[:min(7, len(m.oid))]), base_oid = m.oid)
	case .Checkout: checkout_commit(s, r, m.oid)
	case .Branch: create_branch(s, r, m.oid)
	case .Tag: create_tag(s, r, m.oid)
	case .Cherry_Pick: join(s, r, .Cherry_Pick, m.oid)
	case .Revert: join(s, r, .Revert, m.oid)
	case .Reset_Soft: reset_to(s, r, m.oid, .Soft)
	case .Reset_Mixed: reset_to(s, r, m.oid, .Mixed)
	case .Reset_Hard: reset_to(s, r, m.oid, .Hard)
	case .Copy_Hash: copy_text(s.w, m.oid)
	case .Copy_Message: copy_text(s.w, m.message)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// The view "Graph"

@(private)
history_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	s := scm_of(w)
	v := wb.sh_new(History_View)
	s.history = v
	list_init(v, s, view, true)
	v.all_branches = platform.storage_service_get_boolean(w.services.storage, "scm.graph.all", .Workspace, false)
	base.store_add(&v.store, base.subscribe(&s.on_did_change_state, v, proc(data: rawptr, _: struct{}) {
		v := cast(^History_View)data
		list_show(v, v.s.selected, "")
	}))
	base.store_add(&v.store, base.subscribe(&s.on_did_change, v, proc(data: rawptr, r: ^Repository) {
		v := cast(^History_View)data
		if r == v.repo do list_refresh(v)
	}))
	list_show(v, s.selected, "")
	describe(v)
	return {data = v, layout = proc(_: rawptr, _, _: f64) {}, set_visible = proc(data: rawptr, visible: bool) {list_set_visible(cast(^History_View)data, visible)}, destroy = proc(data: rawptr) {
		v := cast(^History_View)data
		v.s.history = nil
		list_destroy(v)
		wb.sh_free_later(v)
	}}
}

@(private = "file")
list_set_visible :: proc(l: ^Commit_List, visible: bool) {
	l.visible = visible
	if visible && l.stale do list_refresh(l)
}

@(private = "file")
describe :: proc(v: ^History_View) {wb.view_set_description(v.view, "All Branches" if v.all_branches else "Current Branch")}

@(private)
history_set_all :: proc(s: ^Scm, all: bool) {
	platform.storage_service_store(s.w.services.storage, "scm.graph.all", all, .Workspace, .User)
	v := s.history
	if v == nil || v.all_branches == all do return
	v.all_branches = all
	describe(v)
	list_refresh(v, true)
}

@(private)
history_refresh :: proc(s: ^Scm) {
	if s.history != nil do list_refresh(s.history, true)
	if s.file_history != nil do list_refresh(s.file_history, true)
}

// ---------------------------------------------------------------------------------------------------------------------
// The view "File History"

@(private)
file_history_view_create :: proc(_: rawptr, w: ^wb.Workbench, view: ^wb.View) -> wb.View_Content {
	s := scm_of(w)
	v := wb.sh_new(File_History_View)
	s.file_history = v
	list_init(v, s, view, false)
	base.store_add(&v.store, base.subscribe(&s.on_did_change_state, v, proc(data: rawptr, _: struct{}) {follow(cast(^File_History_View)data)}))
	base.store_add(&v.store, base.subscribe(&s.on_did_change, v, proc(data: rawptr, r: ^Repository) {
		v := cast(^File_History_View)data
		if v.repo == nil do follow(v)
		else if r == v.repo do list_refresh(v)
	}))
	base.store_add(&v.store, base.subscribe(&w.editors.on_did_active_editor_change, v, proc(data: rawptr, _: struct{}) {
		v := cast(^File_History_View)data
		if v.pinned == "" do follow(v)
	}))
	return {data = v, layout = proc(_: rawptr, _, _: f64) {}, set_visible = proc(data: rawptr, visible: bool) {
		v := cast(^File_History_View)data
		v.visible = visible
		if !visible do return
		follow(v)
		if v.stale do list_refresh(v)
	}, destroy = proc(data: rawptr) {
		v := cast(^File_History_View)data
		v.s.file_history = nil
		list_destroy(v)
		wb.sh_drop(v.pinned)
		wb.sh_free_later(v)
	}}
}

// To the file that the user asked for, or the active one. While another kind of editor is active the last file stays.
@(private = "file")
follow :: proc(v: ^File_History_View) {
	if !v.visible do return
	path := v.pinned
	if path == "" do path = active_file(v.s.w)
	if path == "" {
		if v.repo != nil && v.repo.scm == nil do list_show(v, nil, "")
		wb.view_set_empty(v.view, len(v.rows) == 0)
		return
	}
	r := scm_repository_of_path(v.s, path)
	relative := ""
	if r != nil do relative, _ = repository_relative(r, path)
	if relative == "" do r = nil
	name, _ := split_path(relative)
	wb.view_set_description(v.view, name)
	list_show(v, r, relative)
}

// The path of the file in the active editor, or "".
@(private)
active_file :: proc(w: ^wb.Workbench) -> string {
	input := w.editors.active_input(w.editors.data)
	if input == nil do return ""
	uri, ok := input.resource.?
	if !ok do return ""
	switch uri.scheme {
	case "file": return base.uri_fs_path(uri, context.temp_allocator)
	case GIT_SCHEME: return base.uri_fs_path(base.Uri{scheme = "file", path = uri.path}, context.temp_allocator)
	}
	return ""
}

// Opens the view with the history of a file. "" follows the active editor again.
file_history_show :: proc(s: ^Scm, path: string) {
	copied := strings.clone(path, context.temp_allocator)
	wb.views_open_view(s.w, FILE_HISTORY_VIEW, true)
	v := s.file_history
	if v == nil do return
	wb.sh_assign(&v.pinned, copied)
	follow(v)
}
