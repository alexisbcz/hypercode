// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/scm and vscode/extensions/git/src/{commands,staging}.ts (MIT)
// The review editor: the changes of the working tree, of the index, of a commit or of a stash, one file below the other or only one
// file. Files, hunks and selected lines have buttons that stage, unstage and discard them.
package wb_scm

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:diffs"
import "hc:dom"
import "hc:platform"
import wb "hc:workbench"

@(private)
REVIEW_INPUT_ID :: "workbench.editors.gitReview"
@(private = "file")
MAX_UNTRACKED :: 300 // files whose contents show at once
@(private = "file")
MAX_REVIEW_BYTES :: 64 * 1024 * 1024
@(private = "file")
MAX_UNTRACKED_BYTES :: 4 * 1024 * 1024
@(private = "file")
LARGE_FILE_LINES :: 2000 // starts collapsed between other files

Review_Kind :: enum u8 {
	Working_Tree, // the index -> the disk
	Index, // HEAD -> the index
	Commit, // its first parent -> the commit
	Stash,
	Range, // `base` -> `oid`
}

@(private)
Review_Input :: struct {
	using input: wb.Editor_Input, // first
	repo:        ^Repository, // a reference
	kind:        Review_Kind,
	oid, base:   string, // owned
	title:       string, // owned
	path:        string, // owned; "" = all files
}

@(private = "file")
input_procs := wb.Editor_Input_Procs {
	get_name = proc(input: ^wb.Editor_Input, allocator := context.allocator) -> string {return strings.clone((cast(^Review_Input)input).title, allocator)},
	get_description = proc(input: ^wb.Editor_Input, _: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Review_Input)input
		_, folder := split_path(i.path)
		return strings.clone(folder if folder != "" else i.repo.name, allocator)
	},
	get_title = proc(input: ^wb.Editor_Input, _: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Review_Input)input
		return fmt.aprintf("%s • %s", i.title, i.path if i.path != "" else i.repo.root, allocator = allocator)
	},
	get_icon = proc(input: ^wb.Editor_Input) -> base.Theme_Icon {
		i := cast(^Review_Input)input
		if i.kind == .Commit do return {id = "git-commit"}
		return {id = "diff-multiple" if i.path == "" else "diff"}
	},
	matches = proc(input, other: ^wb.Editor_Input) -> bool {
		if input.type_id != other.type_id do return false
		a, b := cast(^Review_Input)input, cast(^Review_Input)other
		return a.repo == b.repo && a.kind == b.kind && a.oid == b.oid && a.base == b.base && a.path == b.path
	},
	destroy = proc(input: ^wb.Editor_Input) {
		i := cast(^Review_Input)input
		repository_release(i.repo)
		wb.sh_drop(i.oid)
		wb.sh_drop(i.base)
		wb.sh_drop(i.title)
		wb.sh_drop(i.path)
		free(i, wb.sh_heap())
	},
}

// `path` is relative to the repository; "" shows all files. `title` "" makes one.
review_open :: proc(s: ^Scm, r: ^Repository, kind: Review_Kind, oid := "", title := "", path := "", base_oid := "", pinned := true, keep_focus := false) {
	i := wb.sh_new(Review_Input)
	wb.editor_input_init(i, REVIEW_INPUT_ID, &input_procs, {.Readonly, .Requires_Trust})
	i.repo, i.kind = repository_retain(r), kind
	i.oid, i.base, i.path = wb.sh_clone(oid), wb.sh_clone(base_oid), wb.sh_clone(path)
	name := title
	file, _ := split_path(path)
	if name == "" do switch kind {
	case .Working_Tree: name = fmt.tprintf("%s (Working Tree)", file) if path != "" else "Working Tree Changes"
	case .Index: name = fmt.tprintf("%s (Index)", file) if path != "" else "Staged Changes"
	case .Commit: name = fmt.tprintf("%s (%s)", file, oid[:min(len(oid), 7)]) if path != "" else oid[:min(len(oid), 7)]
	case .Stash: name = "Stash"
	case .Range: name = fmt.tprintf("%s ↔ %s", base_oid[:min(len(base_oid), 7)], oid[:min(len(oid), 7)])
	}
	i.title = wb.sh_clone(name)
	defer wb.editor_input_release(i)
	p := s.w.editors.open_input(s.w.editors.data, i, {pinned = pinned, preserve_focus = keep_focus}, .Active_Group)
	base.promise_release(p)
}

// ---------------------------------------------------------------------------------------------------------------------
// Reading

@(private = "file")
Review_Entry :: struct {
	using entry:          Diff_Entry,
	id:                   string,
	is_untracked:         bool,
	is_cut:               bool, // too large, or no text
	diff:                 ^diffs.File_Diff_Metadata, // a reference; nil without lines
	file:                 ^diffs.File_Contents, // in its place: only a header
	additions, deletions: int,
	collapsed:            bool,
	version:              int,
}

// What was read. Everything but the diffs belongs to the arena.
@(private = "file")
Review_Data :: struct {
	arena:     runtime.Arena,
	entries:   []Review_Entry,
	commit:    Maybe(Commit),
	hidden:    int, // untracked files that were left out
	failure:   string,
}

@(private = "file")
review_data_destroy :: proc(d: ^Review_Data) {
	if d == nil do return
	for e in d.entries {
		diffs.file_diff_release(e.diff)
		diffs.file_contents_release(e.file)
	}
	runtime.arena_destroy(&d.arena)
	free(d, wb.sh_heap())
}

@(private = "file")
Load :: struct {
	pane:            ^Review_Pane, // main thread; nil when nobody waits any more
	kind:            Review_Kind,
	oid, base, path: string,
	untracked:       []string,
	data:            ^Review_Data,
}

@(private = "file")
DIFF_OPTIONS := []string{"--patch-with-raw", "-z", "--no-abbrev", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", "-M"}

@(private = "file")
load_run :: proc(f: ^Flow) {
	a := cast(^Load)f.data
	d := wb.sh_new(Review_Data)
	d.arena.backing_allocator = wb.sh_heap()
	allocator := runtime.arena_allocator(&d.arena)
	a.data = d
	entries := make([dynamic]Review_Entry, allocator)

	read :: proc(f: ^Flow, a: ^Load, entries: ^[dynamic]Review_Entry, arguments: ..string) -> bool {
		d := a.data
		allocator := entries.allocator
		all := make([dynamic]string)
		append(&all, "-c", "core.quotePath=false", "-c", "diff.noprefix=false", "-c", "diff.mnemonicPrefix=false", "-c", "diff.relative=false")
		append(&all, arguments[0])
		append(&all, ..DIFF_OPTIONS)
		append(&all, ..arguments[1:])
		options := Git_Options{lane = .Read, max_output = MAX_REVIEW_BYTES}
		if a.path != "" {
			options.paths = make([]string, 1)
			options.paths[0] = a.path
		}
		r := flow_git(f, options, ..all[:])
		if !r.ok {
			d.failure = "The changes are too large to show." if r.failure == .Too_Much_Output else strings.clone(git_failure_message(r, "Git could not compare the files."), allocator)
			return false
		}
		output := slice.clone(r.stdout, allocator)
		for e in parse_raw_diff(output, allocator) {
			if e.kind == .Both_Modified do continue // conflicts have an editor of their own
			append(entries, Review_Entry{entry = e})
		}
		return true
	}
	short_commit :: proc(f: ^Flow, oid: string) -> (Commit, bool) {
		r := flow_git(f, {lane = .Read}, "log", "-1", "-z", "--decorate=full", LOG_FORMAT, oid, "--")
		list := parse_log(string(r.stdout), f.allocator) if r.ok else nil
		if len(list) == 0 do return {}, false
		return list[0], true
	}

	switch a.kind {
	case .Working_Tree:
		if !read(f, a, &entries, "diff") do return
		for path, i in a.untracked {
			if flow_is_cancelled(f) do return
			if i >= MAX_UNTRACKED {
				d.hidden = len(a.untracked) - i
				break
			}
			append(&entries, untracked_entry(f, path, allocator))
		}
	case .Index:
		if !read(f, a, &entries, "diff", "--cached") do return
	case .Range:
		if !read(f, a, &entries, "diff-tree", "-r", a.base, a.oid) do return
	case .Commit, .Stash:
		c, ok := short_commit(f, a.oid)
		if !ok {
			d.failure = "The commit was not found."
			return
		}
		if len(c.parents) > 0 {
			if !read(f, a, &entries, "diff-tree", "-r", c.parents[0], c.oid) do return
		} else if !read(f, a, &entries, "diff-tree", "-r", "--root", "--no-commit-id", c.oid) do return
		// The third parent of a stash has the untracked files
		if a.kind == .Stash && len(c.parents) > 2 && !read(f, a, &entries, "diff-tree", "-r", "--root", "--no-commit-id", c.parents[2]) do return
		copied := c
		copied.oid, copied.author, copied.mail, copied.subject, copied.body, copied.refs = strings.clone(c.oid, allocator), strings.clone(c.author, allocator), strings.clone(c.mail, allocator), strings.clone(c.subject, allocator), strings.clone(c.body, allocator), strings.clone(c.refs, allocator)
		copied.parents = make([]string, len(c.parents), allocator)
		for parent, i in c.parents do copied.parents[i] = strings.clone(parent, allocator)
		d.commit = copied
	}

	slice.stable_sort_by(entries[:], proc(a, b: Review_Entry) -> bool {return a.path < b.path})
	for &e in entries {
		if flow_is_cancelled(f) do break
		e.id = e.path
		if !e.is_binary && !e.is_cut && len(e.patch) > 0 {
			text := decode_bytes(e.patch, f.allocator)
			key := fmt.tprintf("scm:%s:%s:%s:%x", e.path, e.old_oid, e.new_oid, hash.fnv64a(e.patch))
			e.diff, _ = diffs.process_file(text, {is_git_diff = true, cache_key = key})
		}
		if e.diff == nil {
			e.file = diffs.file_contents_create(e.path, "", lang = "text")
			continue
		}
		for hunk in e.diff.hunks {
			e.additions += hunk.addition_lines
			e.deletions += hunk.deletion_lines
		}
		e.collapsed = len(entries) > 1 && e.additions + e.deletions > LARGE_FILE_LINES
	}
	d.entries = entries[:]
}

// Git does not compare a file that it does not know with nothing, so the patch is written here.
@(private = "file")
untracked_entry :: proc(f: ^Flow, path: string, allocator: runtime.Allocator) -> (e: Review_Entry) {
	ZERO :: EMPTY_VERSION
	e.kind, e.path, e.is_untracked = .Untracked, strings.clone(path, allocator), true
	e.old_mode, e.new_mode, e.old_oid, e.new_oid = "000000", "100644", ZERO, ZERO
	full := strings.concatenate({f.root, "/", path}, f.allocator)
	info, err := os.lstat(full, f.allocator)
	if err != nil {
		e.is_cut = true
		return
	}
	bytes: []u8
	#partial switch info.type {
	case .Regular:
		if info.size > MAX_UNTRACKED_BYTES {
			e.is_cut = true
			return
		}
		read_err: os.Error
		bytes, read_err = os.read_entire_file(full, f.allocator)
		if read_err != nil {
			e.is_cut = true
			return
		}
		if .Execute_User in info.mode do e.new_mode = "100755"
	case .Symlink:
		target, link_err := os.read_link(full, f.allocator)
		if link_err != nil {
			e.is_cut = true
			return
		}
		bytes, e.new_mode = transmute([]u8)target, "120000"
	case:
		e.is_cut = true
		return
	}
	if bytes_are_binary(bytes) {
		e.is_binary = true
		return
	}
	b := strings.builder_make(allocator)
	old_name, new_name := patch_name("a/", path), patch_name("b/", path)
	fmt.sbprintf(&b, "diff --git %s %s\nnew file mode %s\n", old_name, new_name, e.new_mode)
	if len(bytes) > 0 {
		lines := 0
		for c in bytes do if c == '\n' do lines += 1
		ends := bytes[len(bytes) - 1] == '\n'
		if !ends do lines += 1
		tab := "\t" if new_name[0] != '"' && strings.contains_rune(new_name, ' ') else ""
		fmt.sbprintf(&b, "--- /dev/null\n+++ %s%s\n@@ -0,0 +1,%d @@\n", new_name, tab, lines)
		rest := string(bytes)
		for len(rest) > 0 {
			end := strings.index_byte(rest, '\n')
			line := rest if end < 0 else rest[:end + 1]
			rest = rest[len(line):]
			strings.write_byte(&b, '+')
			strings.write_string(&b, line)
		}
		if !ends do strings.write_string(&b, "\n\\ No newline at end of file\n")
	}
	e.patch = b.buf[:]
	return
}

// A name in a patch, in quotes like in C when it needs them.
@(private = "file")
patch_name :: proc(prefix, path: string) -> string {
	plain := true
	for i in 0 ..< len(path) do if path[i] < 0x20 || path[i] == '"' || path[i] == '\\' || path[i] == 0x7F do plain = false
	if plain do return strings.concatenate({prefix, path}, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "\"%s", prefix)
	for i in 0 ..< len(path) {
		c := path[i]
		switch {
		case c == '"' || c == '\\':
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, c)
		case c < 0x20 || c == 0x7F: fmt.sbprintf(&b, "\\%03o", c)
		case: strings.write_byte(&b, c)
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------------------------------------------
// The pane

@(private)
Review_Pane :: struct {
	using pane:    wb.Editor_Pane, // first
	w:             ^wb.Workbench,
	toolbar:       ^dom.Element,
	summary:       ^dom.Element,
	message:       ^dom.Element, // of the commit
	notice:        ^dom.Element,
	scroller:      ^dom.Element,
	view:          ^diffs.Code_View,
	i:             ^Review_Input, // a reference
	content:       ^Review_Data,
	load:          ^Flow, // the newest one
	shown:         ^base.Promise(struct{}), // settles with the first result
	versions:      int,
	has_selection: bool,
	visible:       bool,
	stale:         bool,
	store:         base.Disposable_Store,
	changes:       base.Disposable,
}

@(private = "file")
pane_procs := wb.Editor_Pane_Procs {
	set_input = proc(pane: ^wb.Editor_Pane, input: ^wb.Editor_Input, _: ^platform.Text_Editor_Options, _: base.Cancellation_Token) -> ^base.Promise(struct{}) {
		p := cast(^Review_Pane)pane
		clear_input(p)
		p.i = cast(^Review_Input)wb.editor_input_retain(input)
		p.shown = base.promise_create(struct{})
		result := base.promise_retain(p.shown)
		if s := p.i.repo.scm; s != nil do p.changes = base.subscribe(&s.on_did_change, p, proc(data: rawptr, r: ^Repository) {
			p := cast(^Review_Pane)data
			if p.i == nil || r != p.i.repo || p.i.kind != .Working_Tree && p.i.kind != .Index do return
			if p.visible do review_reload(p)
			else do p.stale = true
		})
		dom.set_text_utf8(p.notice, "Reading the changes...")
		wb.sh_show(p.notice, true)
		review_reload(p)
		return result
	},
	clear_input = proc(pane: ^wb.Editor_Pane) {clear_input(cast(^Review_Pane)pane)},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		p := cast(^Review_Pane)pane
		dom.style_set_px(p.element, .Width, width)
		dom.style_set_px(p.element, .Height, height)
		narrow := width < wb.sh_number(p.w, "diffEditor.renderSideBySideInlineBreakpoint", 900)
		if narrow != dom.has_class(p.element, "narrow") {
			dom.toggle_class(p.element, "narrow", narrow)
			diffs.code_view_set_options(p.view, view_options(p))
		}
	},
	focus = proc(pane: ^wb.Editor_Pane) {dom.focus((cast(^Review_Pane)pane).scroller, true)},
	set_visible = proc(pane: ^wb.Editor_Pane, visible: bool) {
		p := cast(^Review_Pane)pane
		p.visible = visible
		if visible && p.stale && p.i != nil do review_reload(p)
	},
	get_view_state = proc(pane: ^wb.Editor_Pane) -> base.Js_Value {
		o := base.js_object_create(wb.sh_heap())
		base.js_object_set(o, "scrollTop", diffs.code_view_get_scroll_top((cast(^Review_Pane)pane).view))
		return o
	},
	restore_view_state = proc(pane: ^wb.Editor_Pane, state: base.Js_Value) {
		if o, ok := state.(^base.Js_Object); ok do diffs.code_view_scroll_to((cast(^Review_Pane)pane).view, diffs.Code_View_Position_Scroll_Target{position = wb.sh_json_number(o, "scrollTop")})
	},
	destroy = proc(pane: ^wb.Editor_Pane) {
		p := cast(^Review_Pane)pane
		clear_input(p)
		base.store_destroy(&p.store)
		diffs.code_view_destroy(p.view)
		wb.diff_pool_release()
		pane_done(p)
		free(p, wb.sh_heap())
	},
}

// The emitters and the element of a pane.
@(private)
pane_done :: proc(p: ^wb.Editor_Pane) {
	base.emitter_destroy(&p.on_did_change_selection)
	base.emitter_destroy(&p.on_did_change_control)
	base.emitter_destroy(&p.on_did_focus)
	wb.sh_release(cast(^^dom.Node)&p.element)
}

@(private)
review_pane_create :: proc(_: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
	p := wb.sh_new(Review_Pane)
	p.w, p.procs, p.visible = w, &pane_procs, true
	p.minimum_width, p.minimum_height = 220, 70
	p.store.items.allocator = wb.sh_heap()
	p.element = wb.sh_element(w.doc, "scm-review")
	p.toolbar = wb.sh_append(p.element, "scm-review-toolbar")
	p.summary = wb.sh_append(p.toolbar, "scm-review-summary", "span")
	p.message = wb.sh_append(p.element, "scm-review-message")
	p.notice = wb.sh_append(p.element, "scm-review-notice")
	p.scroller = wb.sh_append(p.element, "scm-review-files")
	dom.set_attribute(p.scroller, "tabindex", "0")
	wb.sh_show(p.message, false)
	p.view = diffs.code_view_create(w.doc, view_options(p), wb.diff_pool_retain())
	diffs.code_view_setup(p.view, p.scroller)
	wb.sh_listen(&p.store, p.element, .Focusin, p, proc(data: rawptr, _: ^dom.Event) {base.fire(&(cast(^Review_Pane)data).on_did_focus, struct{}{})})
	wb.sh_listen(&p.store, p.element, .Click, p, on_click)
	wb.sh_listen(&p.store, p.element, .Key_Down, p, proc(data: rawptr, e: ^dom.Event) {
		if e.key == "Enter" || e.key == " " do on_click(data, e)
	})
	base.store_add(&p.store, base.subscribe(&w.services.configuration.on_did_change_configuration, p, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		p := cast(^Review_Pane)data
		if wb.sh_affects(e, "diffEditor", "editor.wordWrap") do diffs.code_view_set_options(p.view, view_options(p))
	}))
	base.store_add(&p.store, base.subscribe(&w.services.theme.on_did_color_theme_change, p, proc(data: rawptr, _: ^platform.Color_Theme) {
		p := cast(^Review_Pane)data
		diffs.code_view_set_options(p.view, view_options(p))
	}))
	return p
}

@(private = "file")
clear_input :: proc(p: ^Review_Pane) {
	if p.load != nil {
		(cast(^Load)p.load.data).pane = nil
		flow_cancel(p.load)
		p.load = nil
	}
	if p.shown != nil {
		shown := p.shown
		p.shown = nil
		base.promise_reject(shown, base.cancellation_error())
		base.promise_release(shown)
	}
	base.dispose(&p.changes)
	diffs.code_view_clear_selected_lines(p.view)
	diffs.code_view_set_items(p.view, nil)
	review_data_destroy(p.content)
	p.content = nil
	p.has_selection, p.stale = false, false
	if p.i != nil do wb.editor_input_release(p.i)
	p.i = nil
}

@(private = "file")
review_reload :: proc(p: ^Review_Pane) {
	p.stale = false
	if p.load != nil {
		(cast(^Load)p.load.data).pane = nil
		flow_cancel(p.load)
		p.load = nil
	}
	i := p.i
	s := i.repo.scm
	if s == nil {
		show_failure(p, "The repository was closed.")
		settle(p)
		return
	}
	f := flow_create(s, i.repo, load_run, proc(f: ^Flow) {
		a := cast(^Load)f.data
		p := a.pane
		if p == nil {
			review_data_destroy(a.data)
			return
		}
		p.load = nil
		show(p, a.data)
		settle(p)
	})
	f.is_quiet = true
	a := flow_args(f, Load)
	a.pane, a.kind = p, i.kind
	a.oid, a.base, a.path = flow_text(f, i.oid), flow_text(f, i.base), flow_text(f, i.path)
	if i.kind == .Working_Tree && i.repo.status != nil {
		list := make([dynamic]string, f.allocator)
		for c in i.repo.status.changes[.Untracked] do if !c.is_folder && (i.path == "" || c.path == i.path) do append(&list, flow_text(f, c.path))
		a.untracked = list[:]
	}
	p.load = f
	flow_start(f)
}

@(private = "file")
settle :: proc(p: ^Review_Pane) {
	if p.shown == nil do return
	shown := p.shown
	p.shown = nil
	base.promise_resolve(shown, struct{}{})
	base.promise_release(shown)
}

@(private = "file")
show_failure :: proc(p: ^Review_Pane, text: string) {
	dom.set_text_utf8(p.notice, text)
	wb.sh_show(p.notice, text != "")
}

// Takes over the data.
@(private = "file")
show :: proc(p: ^Review_Pane, data: ^Review_Data) {
	if data == nil do return
	old := p.content
	if data.failure != "" && old != nil {
		show_failure(p, data.failure)
		review_data_destroy(data)
		return
	}
	// Files that did not change keep their diff, with the lines that were unfolded
	for &e in data.entries {
		p.versions += 1
		e.version = p.versions
		if old == nil do continue
		for &before in old.entries do if before.id == e.id {
			e.collapsed = before.collapsed
			if before.diff != nil && e.diff != nil && slice.equal(before.patch, e.patch) {
				before.diff, e.diff = e.diff, before.diff
				e.version = before.version
			}
			break
		}
	}
	p.content = data
	text := data.failure
	if text == "" && len(data.entries) == 0 {
		switch p.i.kind {
		case .Working_Tree: text = "There are no changes in the working tree."
		case .Index: text = "There are no staged changes."
		case .Commit, .Range: text = "There are no changed files."
		case .Stash: text = "The stash is empty."
		}
	} else if data.hidden > 0 do text = fmt.tprintf("%d more untracked files are not shown.", data.hidden)
	show_failure(p, text)
	show_commit(p)
	if p.has_selection {
		p.has_selection = false
		diffs.code_view_clear_selected_lines(p.view)
	}
	set_items(p)
	show_toolbar(p)
	review_data_destroy(old)
}

@(private = "file")
show_commit :: proc(p: ^Review_Pane) {
	dom.clear_children(p.message)
	c, ok := p.content.commit.?
	wb.sh_show(p.message, ok)
	if !ok do return
	dom.set_text_utf8(wb.sh_append(p.message, "scm-commit-subject"), c.subject)
	dom.set_text_utf8(wb.sh_append(p.message, "scm-commit-facts"), fmt.tprintf("%s <%s> • %s • %s", c.author, c.mail, relative_time(c.time), c.oid))
	if c.body != "" do dom.set_text_utf8(wb.sh_append(p.message, "scm-commit-body"), c.body)
}

@(private = "file")
item_of :: proc(p: ^Review_Pane, e: ^Review_Entry) -> diffs.Code_View_Item {
	item := diffs.Code_View_Item{id = e.id, version = e.version, collapsed = e.collapsed}
	if e.diff == nil {
		item.type, item.file = .File, e.file
		item.collapsed = true
		return item
	}
	item.type, item.file_diff = .Diff, e.diff
	if p.i.kind != .Working_Tree && p.i.kind != .Index do return item
	// The buttons stand below each hunk
	list := make([]diffs.Diff_Line_Annotation, len(e.diff.hunks), context.temp_allocator)
	for hunk, i in e.diff.hunks {
		list[i].metadata = rawptr(uintptr(i + 1))
		if hunk.addition_count > 0 do list[i].side, list[i].line_number = .Additions, hunk.addition_start + hunk.addition_count - 1
		else do list[i].side, list[i].line_number = .Deletions, hunk.deletion_start + hunk.deletion_count - 1
	}
	item.diff_annotations = list
	return item
}

@(private = "file")
set_items :: proc(p: ^Review_Pane) {
	items := make([]diffs.Code_View_Item, len(p.content.entries), context.temp_allocator)
	for &e, i in p.content.entries do items[i] = item_of(p, &e)
	diffs.code_view_set_items(p.view, items)
}

@(private = "file")
entry_of :: proc(p: ^Review_Pane, id: string) -> ^Review_Entry {
	if p.content != nil do for &e in p.content.entries do if e.id == id do return &e
	return nil
}

@(private = "file")
add_button :: proc(parent: ^dom.Element, action, icon, label: string, id := "", hunk := -1, version := 0, with_text := false) {
	b := wb.sh_append(parent, "scm-review-button with-text" if with_text else "scm-review-button", "span")
	dom.set_attribute(b, "role", "button")
	dom.set_attribute(b, "tabindex", "0")
	dom.set_attribute(b, "aria-label", label)
	dom.set_attribute(b, "title", label)
	dom.set_attribute(b, "data-scm-action", action)
	if id != "" do dom.set_attribute(b, "data-scm-file", id)
	if hunk >= 0 do dom.set_attribute(b, "data-scm-hunk", fmt.tprint(hunk))
	dom.set_attribute(b, "data-scm-version", fmt.tprint(version))
	if icon != "" do wb.sh_icon(b, {id = icon})
	if with_text do dom.set_text_utf8(wb.sh_append(b, "scm-review-label", "span"), label)
}

@(private = "file")
show_toolbar :: proc(p: ^Review_Pane) {
	for p.toolbar.last != p.summary do dom.remove(p.toolbar.last)
	additions, deletions := 0, 0
	for e in p.content.entries do additions, deletions = additions + e.additions, deletions + e.deletions
	n := len(p.content.entries)
	dom.set_text_utf8(p.summary, fmt.tprintf("%d file%s changed, +%d −%d", n, "" if n == 1 else "s", additions, deletions))
	if p.has_selection do switch p.i.kind {
	case .Working_Tree:
		add_button(p.toolbar, "stage-lines", "add", "Stage Selected Lines", with_text = true)
		add_button(p.toolbar, "discard-lines", "discard", "Discard Selected Lines...", with_text = true)
	case .Index: add_button(p.toolbar, "unstage-lines", "remove", "Unstage Selected Lines", with_text = true)
	case .Commit, .Stash, .Range:
	}
	if n > 0 {
		#partial switch p.i.kind {
		case .Working_Tree:
			add_button(p.toolbar, "discard-all", "discard", "Discard All Changes..." if n > 1 else "Discard Changes...")
			add_button(p.toolbar, "stage-all", "add", "Stage All Changes" if n > 1 else "Stage Changes")
		case .Index: add_button(p.toolbar, "unstage-all", "remove", "Unstage All Changes" if n > 1 else "Unstage Changes")
		}
		if p.i.kind == .Commit do add_button(p.toolbar, "copy-hash", "copy", "Copy Commit Hash")
	}
	if n > 1 {
		add_button(p.toolbar, "collapse-all", "collapse-all", "Collapse All Files")
		add_button(p.toolbar, "expand-all", "expand-all", "Expand All Files")
	}
	add_button(p.toolbar, "refresh", "refresh", "Refresh")
}

@(private = "file")
view_options :: proc(p: ^Review_Pane) -> (o: diffs.Code_View_Options) {
	w := p.w
	o.data = p
	narrow := dom.has_class(p.element, "narrow")
	o.diff_style = .Split if wb.sh_bool(w, "diffEditor.renderSideBySide", true) && !narrow else .Unified
	wrap := wb.sh_string(w, "diffEditor.wordWrap", "inherit")
	if wrap == "inherit" do wrap = wb.sh_string(w, "editor.wordWrap", "off")
	o.overflow = .Wrap if wrap != "off" else .Scroll
	o.theme_type = .Light if !platform.is_dark(platform.theme_service_get_color_theme(w.services.theme).type) else .Dark
	o.expansion_line_count = int(wb.sh_number(w, "diffEditor.hideUnchangedRegions.revealLineCount", 20))
	o.enable_line_selection = true
	o.sticky_headers = true
	o.load_diff_files = {data = p, call = load_files}
	o.on_selected_lines_change = proc(data: rawptr, selection: Maybe(diffs.Code_View_Line_Selection)) {
		p := cast(^Review_Pane)data
		if (selection != nil) == p.has_selection || p.content == nil || p.i == nil do return
		p.has_selection = selection != nil
		show_toolbar(p)
	}
	o.on_item_collapsed_change = proc(data: rawptr, item, next_item: diffs.Code_View_Item) {
		p := cast(^Review_Pane)data
		if e := entry_of(p, item.id); e != nil {
			e.collapsed = next_item.collapsed
			if v, ok := next_item.version.?; ok {
				e.version = v
				p.versions = max(p.versions, v)
			}
		}
	}
	o.on_open_in_editor = proc(data: rawptr, target: diffs.Editor_Target, item: ^diffs.Code_View_Context_Item) {
		p := cast(^Review_Pane)data
		if p.i != nil do open_file(p.w, repository_absolute(p.i.repo, item.item.id), {pinned = true, selection = platform.Text_Editor_Selection{start_line_number = target.line_number, start_column = 1}})
	}
	o.render_header_prefix = proc(data: rawptr, _: diffs.Code_View_Subject, item: ^diffs.Code_View_Context_Item) -> ^dom.Node {
		p := cast(^Review_Pane)data
		e := entry_of(p, item.item.id)
		if e == nil || e.diff == nil do return nil
		box := dom.create_element(p.w.doc, "span")
		add_button(box, "toggle", "chevron-right" if e.collapsed else "chevron-down", "Expand File" if e.collapsed else "Collapse File", e.id)
		return box
	}
	o.render_header_metadata = proc(data: rawptr, _: diffs.Code_View_Subject, item: ^diffs.Code_View_Context_Item) -> ^dom.Node {
		p := cast(^Review_Pane)data
		e := entry_of(p, item.item.id)
		if e == nil || p.i == nil do return nil
		box := dom.create_element(p.w.doc, "span")
		dom.set_class_name(box, "scm-review-header")
		facts := ""
		switch {
		case e.is_binary: facts = "Binary"
		case e.is_cut: facts = "Not shown"
		case e.is_untracked: facts = "Untracked"
		case e.old_mode != e.new_mode && e.old_mode != "000000" && e.new_mode != "000000": facts = fmt.tprintf("%s → %s", e.old_mode, e.new_mode)
		}
		if facts != "" do dom.set_text_utf8(wb.sh_append(box, "scm-review-facts", "span"), facts)
		if !change_is_deletion(e.kind) do add_button(box, "open", "go-to-file", "Open File", e.id)
		#partial switch p.i.kind {
		case .Working_Tree:
			add_button(box, "discard", "discard", "Discard Changes...", e.id)
			add_button(box, "stage", "add", "Stage Changes", e.id)
		case .Index: add_button(box, "unstage", "remove", "Unstage Changes", e.id)
		case .Commit, .Range: add_button(box, "side-by-side", "diff", "Open Changes in the Diff Editor", e.id)
		}
		return box
	}
	o.render_annotation = proc(data: rawptr, annotation: diffs.Diff_Line_Annotation, _: diffs.Code_View_Subject, item: ^diffs.Code_View_Context_Item) -> ^dom.Element {
		p := cast(^Review_Pane)data
		box := dom.create_element(p.w.doc, "div")
		dom.set_class_name(box, "scm-review-hunk")
		hunk := int(uintptr(annotation.metadata)) - 1
		version := item.item.version.? or_else 0
		if p.i != nil do #partial switch p.i.kind {
		case .Working_Tree:
			add_button(box, "stage-hunk", "add", "Stage Hunk", item.item.id, hunk, version, true)
			add_button(box, "discard-hunk", "discard", "Discard Hunk...", item.item.id, hunk, version, true)
		case .Index: add_button(box, "unstage-hunk", "remove", "Unstage Hunk", item.item.id, hunk, version, true)
		}
		return box
	}
	return
}

// The whole files, when the user unfolds lines around a hunk.
@(private = "file")
load_files :: proc(data: rawptr, file_diff: ^diffs.File_Diff_Metadata, done_data: rawptr, done: proc(done_data: rawptr, files: diffs.File_Diff_Loaded_Files, err: string)) {
	Files :: struct {
		entry:         Diff_Entry,
		old, new:      ^diffs.File_Contents,
		failure:       string,
		done_data:     rawptr,
		done:          proc(done_data: rawptr, files: diffs.File_Diff_Loaded_Files, err: string),
	}
	p := cast(^Review_Pane)data
	e: ^Review_Entry
	if p.content != nil do for &candidate in p.content.entries do if candidate.diff != nil && (candidate.diff == file_diff || candidate.diff.cache_key == file_diff.cache_key) do e = &candidate
	if e == nil || p.i.repo.scm == nil {
		done(done_data, {}, "The changes were read again.")
		return
	}
	f := flow_create(p.i.repo.scm, p.i.repo, proc(f: ^Flow) {
		a := cast(^Files)f.data
		read :: proc(f: ^Flow, oid, path: string) -> (file: ^diffs.File_Contents, ok: bool) {
			bytes: []u8
			if strings.trim_left(oid, "0") == "" {
				// On the disk
				err: os.Error
				bytes, err = os.read_entire_file(strings.concatenate({f.root, "/", path}), f.allocator)
				if err != nil do return nil, false
			} else {
				r := flow_git(f, {lane = .Read, max_output = MAX_FILE_BYTES}, "cat-file", "blob", oid)
				if !r.ok do return nil, false
				bytes = r.stdout
			}
			return diffs.file_contents_create(path, decode_bytes(bytes, f.allocator)), true
		}
		before := a.entry.original if a.entry.original != "" else a.entry.path
		ok := true
		same := a.entry.old_oid == a.entry.new_oid && a.entry.original != ""
		if !same do a.old, ok = read(f, a.entry.old_oid, before)
		if ok do a.new, ok = read(f, a.entry.new_oid, a.entry.path)
		if !ok do a.failure = "The file could not be read."
	}, proc(f: ^Flow) {
		a := cast(^Files)f.data
		a.done(a.done_data, {a.old, a.new}, a.failure)
		diffs.file_contents_release(a.old)
		diffs.file_contents_release(a.new)
	})
	f.is_quiet = true
	a := flow_args(f, Files)
	a.done_data, a.done = done_data, done
	a.entry.path, a.entry.original, a.entry.old_oid, a.entry.new_oid = flow_text(f, e.path), flow_text(f, e.original), flow_text(f, e.old_oid), flow_text(f, e.new_oid)
	flow_start(f)
}

// ---------------------------------------------------------------------------------------------------------------------
// Buttons

@(private = "file")
on_click :: proc(data: rawptr, e: ^dom.Event) {
	p := cast(^Review_Pane)data
	if e.target == nil do return
	b := dom.closest(e.target, "[data-scm-action]")
	if b == nil do return
	dom.prevent_default(e)
	dom.stop_propagation(e)
	action := strings.clone(dom.get_attribute(b, "data-scm-action"), context.temp_allocator)
	id := strings.clone(dom.get_attribute(b, "data-scm-file"), context.temp_allocator)
	hunk := -1
	if text, ok := dom.get_attribute(b, "data-scm-hunk"); ok do hunk = strconv.parse_int(text, 10) or_else -1
	version := strconv.parse_int(dom.get_attribute(b, "data-scm-version"), 10) or_else 0
	review_do(p, action, id, hunk, version)
}

@(private)
review_do :: proc(p: ^Review_Pane, action: string, id := "", hunk := -1, version := 0) {
	if p.i == nil || p.content == nil do return
	r := p.i.repo
	s := r.scm
	if s == nil do return
	entry := entry_of(p, id)
	change_of :: proc(p: ^Review_Pane, e: ^Review_Entry) -> Change {
		c := Change{path = e.path, original = e.original, kind = e.kind, group = .Index if p.i.kind == .Index else .Untracked if e.is_untracked else .Working_Tree}
		c.is_submodule = e.old_mode == "160000" || e.new_mode == "160000"
		return c
	}
	changes := make([dynamic]Change, context.temp_allocator)
	if entry != nil do append(&changes, change_of(p, entry))
	else do for &e in p.content.entries do append(&changes, change_of(p, &e))

	switch action {
	case "refresh": review_reload(p)
	case "copy-hash": copy_text(p.w, p.i.oid)
	case "collapse-all", "expand-all":
		for &e in p.content.entries {
			e.collapsed = action == "collapse-all"
			p.versions += 1
			e.version = p.versions
		}
		set_items(p)
	case "toggle":
		if entry == nil do return
		entry.collapsed = !entry.collapsed
		p.versions += 1
		entry.version = p.versions
		diffs.code_view_update_item(p.view, item_of(p, entry))
	case "open": if entry != nil do open_file(p.w, repository_absolute(r, entry.path), {pinned = true})
	case "side-by-side":
		if entry == nil do return
		base_oid := p.i.base
		if c, ok := p.content.commit.?; ok do base_oid = c.parents[0] if len(c.parents) > 0 else EMPTY_VERSION
		name, _ := split_path(entry.path)
		promise := wb.open_diff_editor(p.w, git_uri(repository_absolute(r, entry.original if entry.original != "" else entry.path), base_oid), git_uri(repository_absolute(r, entry.path), p.i.oid), fmt.tprintf("%s (%s)", name, p.i.oid[:min(len(p.i.oid), 7)]))
		base.promise_release(promise)
	case "stage", "stage-all": stage_changes(s, r, changes[:])
	case "unstage", "unstage-all": unstage_paths(s, r, change_paths(changes[:]))
	case "discard", "discard-all": discard_changes(s, r, changes[:])
	case "stage-hunk", "unstage-hunk", "discard-hunk":
		if entry == nil do return
		if version != entry.version {
			scm_notify(s, .Info, "The file has changed in the meantime. Please try again.")
			return
		}
		choice := hunk
		apply_choice(p, entry, strings.trim_suffix(action, "-hunk"), {&choice, proc(data: rawptr, hunk: int, _: bool, _: int) -> bool {return hunk == (cast(^int)data)^}}, "this hunk")
	case "stage-lines", "unstage-lines", "discard-lines":
		selection, ok := diffs.code_view_get_selected_lines(p.view).?
		if !ok do return
		e := entry_of(p, selection.id)
		if e == nil || e.diff == nil do return
		Lines :: struct {
			deletions, additions: []int,
		}
		lines: Lines
		lines.deletions, lines.additions = diffs.diff_changed_lines_in_range(e.diff, selection.range, context.temp_allocator)
		if len(lines.deletions) + len(lines.additions) == 0 {
			scm_notify(s, .Info, "The selected lines have no changes.")
			return
		}
		apply_choice(p, e, strings.trim_suffix(action, "-lines"), {&lines, proc(data: rawptr, _: int, is_addition: bool, line: int) -> bool {
			lines := cast(^Lines)data
			return slice.contains(lines.additions if is_addition else lines.deletions, line)
		}}, "the selected lines")
	}
}

@(private = "file")
apply_choice :: proc(p: ^Review_Pane, e: ^Review_Entry, action: string, choice: Line_Choice, what: string) {
	r := p.i.repo
	s := r.scm
	path := repository_absolute(r, e.path)
	is_discard := action == "discard"
	if is_discard {
		if f := wb.text_files_get(wb.editors_of(p.w).files, base.uri_file(path, context.temp_allocator)); f != nil && f.dirty {
			scm_notify(s, .Warning, fmt.tprintf("Save or revert \"%s\" first: it has changes that are not on the disk.", e.path))
			return
		}
	}
	count := 0
	Counted :: struct {
		choice: Line_Choice,
		count:  ^int,
	}
	counted := Counted{choice, &count}
	patch, ok := select_patch(e.patch, {&counted, proc(data: rawptr, hunk: int, is_addition: bool, line: int) -> bool {
		c := cast(^Counted)data
		if !c.choice.wanted(c.choice.data, hunk, is_addition, line) do return false
		c.count^ += 1
		return true
	}}, action != "stage", context.temp_allocator)
	if !ok {
		scm_notify(s, .Error, "These lines cannot be taken on their own, because the line break at the end of the file changes with them.")
		return
	}
	if is_discard && e.old_mode == "000000" && count >= e.additions {
		// Nothing would be left: then the file goes to the Trash
		c := Change{path = e.path, kind = e.kind, group = .Untracked if e.is_untracked else .Working_Tree}
		if !e.is_untracked do c.kind = .Intent_To_Add
		discard_changes(s, r, {c})
		return
	}
	switch action {
	case "stage": apply_part(s, r, "Staging Changes", {patch = patch, to_index = true, failure = "The changes could not be staged."})
	case "unstage": apply_part(s, r, "Unstaging Changes", {patch = patch, to_index = true, reverse = true, failure = "The changes could not be unstaged."})
	case "discard":
		apply_part(s, r, "Discarding Changes", {
			patch = patch, reverse = true,
			question = fmt.tprintf("Are you sure you want to discard %s in \"%s\"?", what, e.path),
			detail = fmt.tprintf("%d changed line%s will be lost. This cannot be undone.", count, "" if count == 1 else "s"),
			button = "&&Discard Changes",
			failure = "The changes could not be discarded.",
		})
	}
}

// The review in front, for the commands.
@(private)
review_active :: proc(s: ^Scm) -> ^Review_Pane {
	pane := s.w.editors.active_pane(s.w.editors.data)
	if pane == nil || pane.procs != &pane_procs do return nil
	return cast(^Review_Pane)pane
}
