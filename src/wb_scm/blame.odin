// Written for Hypercode; behaviour follows vscode/extensions/git/src/blame.ts (MIT)
// Who changed a line last: in the status bar, behind the line of the cursor, or behind every block of the file. Git is only asked for
// the active editor, and only when one of these is on.
package wb_scm

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
MAX_LINES :: 50_000

Blame_Annotations :: struct {
	s:           ^Scm,
	editor:      ^eb.Code_Editor, // the active one, while it is watched
	model:       ^ec.Text_Model, // only to compare
	repo:        ^Repository, // a reference
	path:        string, // owned, relative
	arena:       runtime.Arena, // of the two lists
	commits:     []Blame_Commit,
	ranges:      []Blame_Range, // sorted by line
	is_known:    bool, // the lists belong to the text
	whole_file:  bool, // annotations for all lines of the editor
	load:        ^Flow,
	timer:       base.Timer,
	item:        ^wb.Status_Bar_Item,
	decorations: eb.Editor_Decorations_Collection,
	listeners:   [3]base.Disposable, // of the editor
	store:       base.Disposable_Store,
}

@(private = "file")
Load :: struct {
	blame:         ^Blame_Annotations, // main thread; nil when nobody waits any more
	path:          string,
	text:          []u8, // of the document when it is not saved; nil = as on the disk
	ignore_spaces: bool,
	output:        string,
	ok:            bool,
}

@(private)
blame_start :: proc(s: ^Scm) {
	b := &s.blame
	b.s = s
	b.arena.backing_allocator = wb.sh_heap()
	b.store.items.allocator = wb.sh_heap()
	base.store_add(&b.store, base.subscribe(&s.w.editors.on_did_active_editor_change, b, proc(data: rawptr, _: struct{}) {follow(cast(^Blame_Annotations)data)}))
	base.store_add(&b.store, base.subscribe(&s.on_did_change_state, b, proc(data: rawptr, _: struct{}) {
		b := cast(^Blame_Annotations)data
		detach(b)
		follow(b)
	}))
	base.store_add(&b.store, base.subscribe(&s.on_did_change, b, proc(data: rawptr, r: ^Repository) {
		b := cast(^Blame_Annotations)data
		if r == b.repo do read_soon(b, 500)
	}))
	base.store_add(&b.store, base.subscribe(&s.w.services.configuration.on_did_change_configuration, b, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		b := cast(^Blame_Annotations)data
		if !wb.sh_affects(e, "git.blame") do return
		detach(b)
		follow(b)
	}))
	base.store_add(&b.store, base.subscribe(&s.w.editor_services.code_editors.on_code_editor_remove, b, proc(data: rawptr, e: ^eb.Code_Editor) {
		b := cast(^Blame_Annotations)data
		if b.editor == e do detach(b)
	}))
	follow(b)
}

@(private)
blame_stop :: proc(s: ^Scm) {
	b := &s.blame
	base.store_destroy(&b.store)
	detach(b)
	if b.item != nil do wb.status_bar_remove_entry(b.item)
	b.item = nil
	runtime.arena_destroy(&b.arena)
}

@(private)
blame_toggle_file :: proc(s: ^Scm) {
	b := &s.blame
	b.whole_file = !b.whole_file
	if b.whole_file do follow(b)
	else if !is_wanted(b) do detach(b)
	show(b)
}

@(private = "file")
is_wanted :: proc(b: ^Blame_Annotations) -> bool {
	return b.whole_file || wb.sh_bool(b.s.w, "git.blame.statusBarItem.enabled", true) || wb.sh_bool(b.s.w, "git.blame.editorDecoration.enabled")
}

@(private = "file")
stop_reading :: proc(b: ^Blame_Annotations) {
	base.clear_timeout(b.timer)
	b.timer = 0
	if b.load != nil {
		(cast(^Load)b.load.data).blame = nil
		flow_cancel(b.load)
		b.load = nil
	}
}

@(private = "file")
detach :: proc(b: ^Blame_Annotations) {
	stop_reading(b)
	for &l in b.listeners do base.dispose(&l)
	if b.editor != nil {
		eb.editor_decorations_collection_clear(&b.decorations)
		eb.code_editor_decorations_collection_destroy(&b.decorations)
		b.decorations = {}
	}
	b.editor, b.model, b.is_known = nil, nil, false
	b.commits, b.ranges = nil, nil
	runtime.arena_free_all(&b.arena)
	repository_release(b.repo)
	b.repo = nil
	wb.sh_assign(&b.path, "")
	show_item(b, nil)
}

// To the active editor.
@(private = "file")
follow :: proc(b: ^Blame_Annotations) {
	s := b.s
	editor := s.w.editors.active_code_editor(s.w.editors.data)
	model := eb.code_editor_get_model(editor) if editor != nil else nil
	if editor == b.editor && model == b.model && editor != nil do return
	detach(b)
	if model == nil || model.uri.scheme != "file" || s.state != .Ready || !is_wanted(b) do return
	path := base.uri_fs_path(model.uri, context.temp_allocator)
	r := scm_repository_of_path(s, path)
	if r == nil do return
	relative, ok := repository_relative(r, path)
	if !ok || relative == "" do return
	b.editor, b.model, b.repo = editor, model, repository_retain(r)
	wb.sh_assign(&b.path, relative)
	b.decorations.editor = editor
	b.listeners = {
		base.subscribe(&editor.on_did_change_model, b, proc(data: rawptr, _: ec.Model_Changed_Event) {
			b := cast(^Blame_Annotations)data
			detach(b)
			follow(b)
		}),
		base.subscribe(&editor.on_did_change_model_content, b, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
			b := cast(^Blame_Annotations)data
			b.is_known = false
			show(b)
			read_soon(b, 1000)
		}),
		base.subscribe(&editor.on_did_change_cursor_position, b, proc(data: rawptr, _: ec.Cursor_Position_Changed_Event) {
			b := cast(^Blame_Annotations)data
			if b.is_known do show(b)
		}),
	}
	read_soon(b, 100)
}

@(private = "file")
read_soon :: proc(b: ^Blame_Annotations, delay: f64) {
	if b.editor == nil do return
	base.clear_timeout(b.timer)
	b.timer = base.set_timeout(delay, b, proc(data: rawptr) {
		b := cast(^Blame_Annotations)data
		b.timer = 0
		read(b)
	})
}

@(private = "file")
read :: proc(b: ^Blame_Annotations) {
	stop_reading(b)
	model := eb.code_editor_get_model(b.editor)
	if model == nil || b.repo.scm == nil || ec.text_model_get_line_count(model) > MAX_LINES do return
	file := wb.text_files_get_by_model(wb.editors_of(b.s.w).files, model)
	is_dirty := file != nil && file.dirty
	if is_dirty && (file.encoding == .Utf16_Le || file.encoding == .Utf16_Be) do return
	f := flow_create(b.s, b.repo, proc(f: ^Flow) {
		a := cast(^Load)f.data
		if f.head.oid == "" do return
		arguments := make([dynamic]string)
		append(&arguments, "blame", "--porcelain", "--root")
		if a.ignore_spaces do append(&arguments, "-w")
		if a.text != nil do append(&arguments, "--contents", "-")
		paths := make([]string, 1)
		paths[0] = a.path
		r := flow_git(f, {lane = .Read, stdin = a.text, paths = paths, max_output = 64 * 1024 * 1024}, ..arguments[:])
		a.output, a.ok = string(r.stdout), r.ok
	}, proc(f: ^Flow) {
		a := cast(^Load)f.data
		b := a.blame
		if b == nil do return
		b.load = nil
		b.commits, b.ranges = nil, nil
		runtime.arena_free_all(&b.arena)
		b.is_known = a.ok
		if a.ok {
			allocator := runtime.arena_allocator(&b.arena)
			b.commits, b.ranges = parse_blame(strings.clone(a.output, allocator), allocator)
		}
		show(b)
	})
	f.is_quiet = true
	a := flow_args(f, Load)
	a.blame, a.path = b, flow_text(f, b.path)
	a.ignore_spaces = wb.sh_bool(b.s.w, "git.blame.ignoreWhitespace")
	if is_dirty {
		text := base.utf16_to_string(ec.text_model_get_value(model, allocator = context.temp_allocator), f.allocator)
		a.text = transmute([]u8)text
		if a.text == nil do a.text = make([]u8, 0, f.allocator)
	}
	b.load = f
	flow_start(f)
}

@(private = "file")
range_at :: proc(b: ^Blame_Annotations, line: int) -> ^Blame_Range {
	if !b.is_known do return nil
	low, high := 0, len(b.ranges)
	for low < high {
		middle := (low + high) / 2
		r := &b.ranges[middle]
		switch {
		case line < r.line: high = middle
		case line >= r.line + r.count: low = middle + 1
		case: return r
		}
	}
	return nil
}

// Fills in a template such as "${subject}, ${authorName} (${authorDateAgo})".
@(private = "file")
describe :: proc(c: ^Blame_Commit, template: string) -> string {
	if c.is_uncommitted do return "Not Committed Yet"
	b := strings.builder_make(context.temp_allocator)
	rest := template
	for rest != "" {
		start := strings.index(rest, "${")
		if start < 0 do break
		length := strings.index_byte(rest[start:], '}')
		if length < 0 do break
		strings.write_string(&b, rest[:start])
		name := rest[start + 2:start + length]
		switch name {
		case "hash": strings.write_string(&b, c.oid)
		case "hashShort": strings.write_string(&b, c.oid[:min(7, len(c.oid))])
		case "subject":
			cut := truncate(c.subject, 50)
			strings.write_string(&b, cut)
			if len(cut) < len(c.subject) do strings.write_string(&b, "…")
		case "authorName": strings.write_string(&b, c.author)
		case "authorEmail": strings.write_string(&b, c.mail)
		case "authorDate":
			y, month, d := time.date(time.unix(i64(c.time), 0))
			fmt.sbprintf(&b, "%04d-%02d-%02d", y, int(month), d)
		case "authorDateAgo": strings.write_string(&b, relative_time(c.time))
		case: strings.write_string(&b, rest[start:start + length + 1])
		}
		rest = rest[start + length + 1:]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}

// At most `count` characters.
@(private = "file")
truncate :: proc(text: string, count: int) -> string {
	n := 0
	for _, i in text {
		if n == count do return text[:i]
		n += 1
	}
	return text
}

@(private = "file")
show :: proc(b: ^Blame_Annotations) {
	if b.editor == nil {
		show_item(b, nil)
		return
	}
	line := 0
	if p, ok := eb.code_editor_get_position(b.editor).?; ok do line = p.line_number
	current := range_at(b, line)
	show_item(b, &b.commits[current.commit] if current != nil && wb.sh_bool(b.s.w, "git.blame.statusBarItem.enabled", true) else nil)

	model := eb.code_editor_get_model(b.editor)
	list := make([dynamic]ec.Model_Delta_Decoration, context.temp_allocator)
	if model != nil && b.is_known {
		template := wb.sh_string(b.s.w, "git.blame.editorDecoration.template", "${subject}, ${authorName} (${authorDateAgo})")
		last := ec.text_model_get_line_count(model)
		add :: proc(list: ^[dynamic]ec.Model_Delta_Decoration, model: ^ec.Text_Model, line: int, text: string) {
			after := ec.Injected_Text_Options{content = base.string_to_utf16(one_line(text), context.temp_allocator), inline_class_name = "scm-blame-annotation", cursor_stops = .None}
			column := ec.text_model_get_line_max_column(model, line)
			append(list, ec.Model_Delta_Decoration{{line, column, line, column}, ec.model_decoration_options_create_dynamic({description = "scm-blame", show_if_collapsed = true, after = &after})})
		}
		if b.whole_file {
			for r in b.ranges do if r.line <= last do add(&list, model, r.line, describe(&b.commits[r.commit], template))
		} else if current != nil && line <= last && wb.sh_bool(b.s.w, "git.blame.editorDecoration.enabled") {
			add(&list, model, line, describe(&b.commits[current.commit], template))
		}
	}
	eb.editor_decorations_collection_set(&b.decorations, list[:])
	for d in list do ec.model_decoration_options_release(d.options)
}

@(private = "file")
one_line :: proc(text: string) -> string {
	flat, _ := strings.replace_all(text, "\n", " ", context.temp_allocator)
	return flat
}

@(private = "file")
show_item :: proc(b: ^Blame_Annotations, c: ^Blame_Commit) {
	if c == nil {
		if b.item != nil do wb.status_bar_remove_entry(b.item)
		b.item = nil
		return
	}
	entry := wb.Status_Bar_Entry{name = "Git Blame Information"}
	text := describe(c, wb.sh_string(b.s.w, "git.blame.statusBarItem.template", "${authorName} (${authorDateAgo})"))
	// A name must not become an icon
	plain, _ := strings.replace_all(text, "$(", "$ (", context.temp_allocator)
	entry.text = strings.concatenate({"$(git-commit) ", plain}, context.temp_allocator)
	if c.is_uncommitted {
		entry.tooltip = "This line was not committed yet"
	} else {
		entry.tooltip = fmt.tprintf("%s\n%s, %s\nClick to open the commit", c.subject, c.author, relative_time(c.time))
		entry.command = "git.blameStatusBarItem.viewCommit"
	}
	if b.item == nil do b.item = wb.status_bar_add_entry(b.s.w, entry, "status.scm.blame", .Right, 200)
	else do wb.status_bar_update_entry(b.item, entry)
}

// Opens the commit of the line with the cursor.
@(private)
blame_view_commit :: proc(s: ^Scm) {
	b := &s.blame
	if b.editor == nil || b.repo == nil || b.repo.scm == nil do return
	p, ok := eb.code_editor_get_position(b.editor).?
	if !ok do return
	r := range_at(b, p.line_number)
	if r == nil do return
	c := &b.commits[r.commit]
	if !c.is_uncommitted do review_open(s, b.repo, .Commit, c.oid, fmt.tprintf("%s: %s", c.oid[:min(7, len(c.oid))], c.subject))
}
