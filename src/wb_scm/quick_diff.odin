// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/scm/browser/{quickDiffModel,quickDiffDecorator}.ts and
// vscode/extensions/git/src/staging.ts (MIT)
// Bars in the margin of an editor, and marks in its overview ruler and minimap, for the lines that differ from the index. The
// comparison runs on the thread pool. A click on a bar opens the change in place, see quick_diff_peek.odin.
package wb_scm

import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:patches"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
MAX_LINES :: 200_000

// A block of lines that differs. Numbers start at 1; a side without lines names the line before the block.
@(private)
Quick_Change :: struct {
	old_start, old_count: int,
	new_start, new_count: int,
}

// What one editor shows.
@(private)
Quick_Diff :: struct {
	s:            ^Scm,
	editor:       ^eb.Code_Editor,
	repo:         ^Repository, // a reference; nil when the document is not in one
	path:         string, // owned, relative
	uri_path:     string, // owned, absolute
	original:     []u16, // owned; the text in the index, with '\n' at the end of lines
	has_original: bool,
	changes:      []Quick_Change, // owned
	version:      int, // of the text that `changes` belong to
	decorations:  eb.Editor_Decorations_Collection,
	load:         ^Flow,
	load_again:   bool,
	job:          ^Quick_Job, // the newest one
	timer:        base.Timer,
	peek:         ^Quick_Peek, // while it is open
	down_line:    int, // where the button went down on a bar
	has_changes:  platform.Context_Key,
	store:        base.Disposable_Store,
}

@(private = "file")
Quick_Job :: struct {
	owner:             ^Quick_Diff, // nil when a newer job took over
	old, new:          []u16,
	ignore_whitespace: bool,
	changes:           []Quick_Change,
	version:           int,
}

@(private = "file")
Bar_Kind :: enum u8 {
	Added,
	Modified,
	Deleted,
	Deleted_Above, // before the first line
}

@(private = "file")
bars: [Bar_Kind]^ec.Model_Decoration_Options
@(private = "file")
bars_look: string

@(private)
quick_diff_start :: proc(s: ^Scm) {
	services := s.w.editor_services.code_editors
	for e in services.code_editors do watch_editor(s, e)
	base.store_add(&s.store, base.subscribe(&services.on_code_editor_add, s, proc(data: rawptr, e: ^eb.Code_Editor) {watch_editor(cast(^Scm)data, e)}))
	base.store_add(&s.store, base.subscribe(&services.on_code_editor_remove, s, proc(data: rawptr, e: ^eb.Code_Editor) {
		s := cast(^Scm)data
		for q, i in s.quick_diffs do if q.editor == e {
			unordered_remove(&s.quick_diffs, i)
			quick_diff_destroy(q)
			return
		}
	}))
	base.store_add(&s.store, base.subscribe(&s.on_did_change, s, proc(data: rawptr, r: ^Repository) {
		for q in (cast(^Scm)data).quick_diffs do if q.repo == r do load(q)
	}))
	base.store_add(&s.store, base.subscribe(&s.on_did_change_state, s, proc(data: rawptr, _: struct{}) {
		for q in (cast(^Scm)data).quick_diffs do reset(q)
	}))
	base.store_add(&s.store, base.subscribe(&s.w.services.configuration.on_did_change_configuration, s, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if !wb.sh_affects(e, "scm.diffDecorations", "scm.diffDecorationsIgnoreTrimWhitespace", "git.decorations.enabled") do return
		for q in (cast(^Scm)data).quick_diffs do compare(q)
	}))
}

@(private)
quick_diff_stop :: proc(s: ^Scm) {
	for q in s.quick_diffs do quick_diff_destroy(q)
	delete(s.quick_diffs)
	s.quick_diffs = {}
}

@(private)
quick_diff_of :: proc(s: ^Scm, editor: ^eb.Code_Editor) -> ^Quick_Diff {
	for q in s.quick_diffs do if q.editor == editor do return q
	return nil
}

@(private = "file")
watch_editor :: proc(s: ^Scm, editor: ^eb.Code_Editor) {
	if quick_diff_of(s, editor) != nil do return
	q := wb.sh_new(Quick_Diff)
	q.s, q.editor = s, editor
	q.decorations.editor = editor
	q.store.items.allocator = wb.sh_heap()
	q.has_changes = platform.context_key_service_create_key(editor.context_key_service, "quickDiffDecorationCount", f64(0))
	append(&s.quick_diffs, q)
	base.store_add(&q.store, base.subscribe(&editor.on_did_change_model, q, proc(data: rawptr, _: ec.Model_Changed_Event) {reset(cast(^Quick_Diff)data)}))
	base.store_add(&q.store, base.subscribe(&editor.on_did_change_model_content, q, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		q := cast(^Quick_Diff)data
		if !q.has_original do return
		base.clear_timeout(q.timer)
		q.timer = base.set_timeout(200, q, proc(data: rawptr) {
			q := cast(^Quick_Diff)data
			q.timer = 0
			compare(q)
		})
	}))
	base.store_add(&q.store, base.subscribe(&editor.on_mouse_down, q, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		q := cast(^Quick_Diff)data
		q.down_line = 0
		if e.event.left_button do q.down_line = bar_line(q, e)
	}))
	base.store_add(&q.store, base.subscribe(&editor.on_mouse_up, q, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		q := cast(^Quick_Diff)data
		line := q.down_line
		q.down_line = 0
		if line == 0 || bar_line(q, e) != line do return
		index := change_at(q, line)
		if index < 0 do return
		if q.peek != nil && q.peek.index == index do quick_peek_close(q)
		else do quick_peek_show(q, index)
	}))
	reset(q)
}

@(private = "file")
quick_diff_destroy :: proc(q: ^Quick_Diff) {
	quick_peek_close(q)
	base.store_destroy(&q.store)
	forget(q)
	eb.code_editor_decorations_collection_destroy(&q.decorations)
	wb.sh_free_later(q)
}

// The line of a bar under the pointer, or 0.
@(private = "file")
bar_line :: proc(q: ^Quick_Diff, e: eb.Editor_Mouse_Event) -> int {
	if e.target.type != .Gutter_Line_Decorations || e.target.element == nil do return 0
	if !strings.contains(base_class(e), "scm-bar") do return 0
	p, ok := e.target.position.?
	return p.line_number if ok else 0
}

// The change whose bar is on a line, or -1.
@(private)
change_at :: proc(q: ^Quick_Diff, line: int) -> int {
	for c, i in q.changes {
		if c.new_count == 0 {
			if line == max(c.new_start, 1) do return i
		} else if line >= c.new_start && line < c.new_start + c.new_count do return i
	}
	return -1
}

@(private = "file")
stop :: proc(q: ^Quick_Diff) {
	base.clear_timeout(q.timer)
	q.timer = 0
	if q.load != nil {
		(cast(^Load)q.load.data).owner = nil
		flow_cancel(q.load)
		q.load = nil
	}
	q.load_again = false
	if q.job != nil do q.job.owner = nil
	q.job = nil
}

@(private = "file")
forget :: proc(q: ^Quick_Diff) {
	stop(q)
	h := wb.sh_heap()
	delete(q.original, h)
	delete(q.changes, h)
	q.original, q.changes, q.has_original = nil, nil, false
	wb.sh_drop(q.path)
	wb.sh_drop(q.uri_path)
	q.path, q.uri_path = "", ""
	repository_release(q.repo)
	q.repo = nil
}

// Another document or other repositories.
@(private = "file")
reset :: proc(q: ^Quick_Diff) {
	model := eb.code_editor_get_model(q.editor)
	path := ""
	repo: ^Repository
	if model != nil && model.uri.scheme == "file" && q.s.state == .Ready {
		path = base.uri_fs_path(model.uri, context.temp_allocator)
		repo = scm_repository_of_path(q.s, path)
	}
	if repo == q.repo && path == q.uri_path && repo != nil do return
	quick_peek_close(q)
	forget(q)
	eb.editor_decorations_collection_clear(&q.decorations)
	platform.context_key_set(q.has_changes, f64(0))
	if repo == nil do return
	relative, ok := repository_relative(repo, path)
	if !ok || relative == "" do return
	q.repo = repository_retain(repo)
	q.path, q.uri_path = wb.sh_clone(relative), wb.sh_clone(path)
	load(q)
}

@(private = "file")
Load :: struct {
	owner:  ^Quick_Diff, // main thread; nil when nobody waits any more
	path:   string,
	text:   []u16, // from the heap
	exists: bool,
}

@(private = "file")
load :: proc(q: ^Quick_Diff) {
	if q.repo == nil || q.repo.scm == nil do return
	if q.load != nil {
		q.load_again = true
		return
	}
	f := flow_create(q.s, q.repo, proc(f: ^Flow) {
		a := cast(^Load)f.data
		bytes, ok := flow_read_version(f, VERSION_INDEX, a.path)
		// Files that git keeps elsewhere have only a pointer in the index
		if !ok || bytes_are_binary(bytes) || strings.has_prefix(string(bytes), "version https://git-lfs") do return
		text := transmute([]u16)decode_bytes(bytes, f.allocator)
		out := make([dynamic]u16, 0, len(text), wb.sh_heap())
		for unit, i in text {
			if unit == '\r' {
				if i + 1 < len(text) && text[i + 1] == '\n' do continue
				append(&out, '\n')
			} else do append(&out, unit)
		}
		a.text, a.exists = out[:], true
	}, proc(f: ^Flow) {
		a := cast(^Load)f.data
		q := a.owner
		if q == nil {
			delete(a.text, wb.sh_heap())
			return
		}
		q.load = nil
		if a.exists != q.has_original || !slice.equal(a.text, q.original) {
			delete(q.original, wb.sh_heap())
			q.original, q.has_original = a.text, a.exists
			compare(q)
		} else do delete(a.text, wb.sh_heap())
		if q.load_again {
			q.load_again = false
			load(q)
		}
	})
	f.is_quiet = true
	a := flow_args(f, Load)
	a.owner, a.path = q, flow_text(f, q.path)
	q.load = f
	flow_start(f)
}

@(private = "file")
compare :: proc(q: ^Quick_Diff) {
	if q.job != nil do q.job.owner = nil
	q.job = nil
	model := eb.code_editor_get_model(q.editor)
	where_ := wb.sh_string(q.s.w, "scm.diffDecorations", "all")
	if model == nil || !q.has_original || where_ == "none" || ec.text_model_get_line_count(model) > MAX_LINES {
		delete(q.changes, wb.sh_heap())
		q.changes = nil
		show(q)
		return
	}
	j := wb.sh_new(Quick_Job)
	j.owner = q
	j.old = slice.clone(q.original, wb.sh_heap())
	j.new = transmute([]u16)ec.text_model_get_value(model, .LF, allocator = wb.sh_heap())
	j.version = ec.text_model_get_alternative_version_id(model)
	j.ignore_whitespace = wb.sh_string(q.s.w, "scm.diffDecorationsIgnoreTrimWhitespace", "false") == "true"
	q.job = j
	base.job_run(j, proc(data: rawptr, _: ^base.Job) {
		j := cast(^Quick_Job)data
		j.changes = compare_lines(string16(j.old), string16(j.new), j.ignore_whitespace)
	}, proc(data: rawptr, _: bool) {
		j := cast(^Quick_Job)data
		h := wb.sh_heap()
		delete(j.old, h)
		delete(j.new, h)
		if q := j.owner; q != nil {
			q.job = nil
			delete(q.changes, h)
			q.changes, q.version = j.changes, j.version
			show(q)
		} else do delete(j.changes, h)
		free(j, h)
	})
}

@(private = "file")
split_lines :: proc(text: string16) -> []string16 {
	units := transmute([]u16)text
	list := make([dynamic]string16, wb.sh_heap())
	start := 0
	for unit, i in units do if unit == '\n' {
		append(&list, string16(units[start:i]))
		start = i + 1
	}
	append(&list, string16(units[start:]))
	return list[:]
}

// On any thread. The result is from the heap.
@(private = "file")
compare_lines :: proc(old_text, new_text: string16, ignore_whitespace: bool) -> []Quick_Change {
	h := wb.sh_heap()
	context.allocator = h
	old_lines, new_lines := split_lines(old_text), split_lines(new_text)
	defer delete(old_lines, h)
	defer delete(new_lines, h)
	known := make(map[string16]u32, h)
	defer delete(known)
	number :: proc(known: ^map[string16]u32, lines: []string16, ignore_whitespace: bool) -> []u32 {
		ids := make([]u32, len(lines), wb.sh_heap())
		for line, i in lines {
			units := transmute([]u16)line
			if ignore_whitespace {
				for len(units) > 0 && (units[0] == ' ' || units[0] == '\t') do units = units[1:]
				for len(units) > 0 && (units[len(units) - 1] == ' ' || units[len(units) - 1] == '\t') do units = units[:len(units) - 1]
			}
			key := string16(units)
			id, found := known[key]
			if !found {
				id = u32(len(known))
				known[key] = id
			}
			ids[i] = id
		}
		return ids
	}
	old_ids, new_ids := number(&known, old_lines, ignore_whitespace), number(&known, new_lines, ignore_whitespace)
	defer delete(old_ids, h)
	defer delete(new_ids, h)
	runs, err := patches.diff_ids(old_ids, new_ids, h)
	if err != nil do return nil
	defer delete(runs, h)
	list := make([dynamic]Quick_Change, h)
	is_open := false
	for run in runs {
		if !run.added && !run.removed {
			is_open = false
			continue
		}
		if !is_open do append(&list, Quick_Change{old_start = run.old_start, new_start = run.new_start})
		is_open = true
		c := &list[len(list) - 1]
		if run.removed do c.old_count += run.count
		else do c.new_count += run.count
	}
	// From an index to a number; without lines the index is the number of the line before
	for &c in list {
		if c.old_count > 0 do c.old_start += 1
		if c.new_count > 0 do c.new_start += 1
	}
	return list[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// The bars

@(private = "file")
make_bars :: proc(look: string) {
	if bars_look == look do return
	for &bar in bars {
		if bar != nil do ec.model_decoration_options_release(bar)
		bar = nil
	}
	bars_look = wb.sh_intern(look)
	CLASSES := [Bar_Kind]string{.Added = "scm-bar scm-bar-added", .Modified = "scm-bar scm-bar-modified", .Deleted = "scm-bar scm-bar-deleted", .Deleted_Above = "scm-bar scm-bar-deleted scm-bar-above"}
	RULER := [Bar_Kind]string{.Added = OVERVIEW_ADDED, .Modified = OVERVIEW_MODIFIED, .Deleted = OVERVIEW_DELETED, .Deleted_Above = OVERVIEW_DELETED}
	MINIMAP := [Bar_Kind]string{.Added = MINIMAP_ADDED, .Modified = MINIMAP_MODIFIED, .Deleted = MINIMAP_DELETED, .Deleted_Above = MINIMAP_DELETED}
	for kind in Bar_Kind {
		o := ec.Model_Decoration_Options{description = "scm-quick-diff", is_whole_line = true}
		if look == "all" || look == "gutter" {
			o.lines_decorations_class_name = CLASSES[kind]
			o.lines_decorations_tooltip = "Click to see the change"
		}
		ruler := ec.Model_Decoration_Overview_Ruler_Options{color = base.Theme_Color{id = RULER[kind]}, position = .Left}
		minimap := ec.Model_Decoration_Minimap_Options{color = base.Theme_Color{id = MINIMAP[kind]}, position = .Gutter}
		if look == "all" || look == "overview" do o.overview_ruler = &ruler
		if look == "all" || look == "minimap" do o.minimap = &minimap
		bars[kind] = ec.model_decoration_options_create_dynamic(o)
	}
}

@(private = "file")
show :: proc(q: ^Quick_Diff) {
	model := eb.code_editor_get_model(q.editor)
	if model == nil do return
	make_bars(wb.sh_string(q.s.w, "scm.diffDecorations", "all"))
	list := make([]ec.Model_Delta_Decoration, len(q.changes), context.temp_allocator)
	last := ec.text_model_get_line_count(model)
	for c, i in q.changes {
		kind: Bar_Kind = .Added if c.old_count == 0 else .Modified
		first, end := c.new_start, c.new_start + c.new_count - 1
		if c.new_count == 0 {
			kind = .Deleted if c.new_start > 0 else .Deleted_Above
			first, end = max(c.new_start, 1), max(c.new_start, 1)
		}
		list[i] = {{clamp(first, 1, last), 1, clamp(end, 1, last), 1}, bars[kind]}
	}
	eb.editor_decorations_collection_set(&q.decorations, list)
	platform.context_key_set(q.has_changes, f64(len(q.changes)))
	if q.peek != nil do quick_peek_update(q)
}

// To the next (1) or previous (-1) change from the cursor, around the ends. -1 = there is none.
@(private)
next_change :: proc(q: ^Quick_Diff, line, delta: int) -> int {
	n := len(q.changes)
	if n == 0 do return -1
	if delta > 0 {
		for c, i in q.changes do if max(c.new_start, 1) > line do return i
		return 0
	}
	#reverse for c, i in q.changes do if max(c.new_start, 1) + max(c.new_count - 1, 0) < line do return i
	return n - 1
}

// ---------------------------------------------------------------------------------------------------------------------
// Staging and reverting

// The lines of the text in the index, with their line breaks.
@(private)
original_lines :: proc(q: ^Quick_Diff, start, count: int) -> string16 {
	line, from, to := 1, 0, len(q.original)
	for unit, i in q.original do if unit == '\n' {
		line += 1
		if line == start do from = i + 1
		if line == start + count {
			to = i + 1
			break
		}
	}
	return string16(q.original[from:to])
}

@(private = "file")
is_saved :: proc(q: ^Quick_Diff) -> bool {
	file := wb.text_files_get(wb.editors_of(q.s.w).files, base.uri_file(q.uri_path, context.temp_allocator))
	if file == nil || !file.dirty do return true
	scm_notify(q.s, .Info, "Save the file first: git stages lines as they are on the disk.")
	return false
}

@(private)
Lines_Args :: struct {
	path:        string,
	ranges:      [][2]int, // first and last line in the file on the disk; {n + 1, n} = only what was deleted after line n
}

// Stages the changes that touch one of the ranges. Of new lines only those inside.
@(private)
quick_diff_stage :: proc(q: ^Quick_Diff, ranges: [][2]int) {
	if q.repo == nil || q.repo.scm == nil || !is_saved(q) do return
	f := action_create(q.s, q.repo, "Staging Changes", proc(f: ^Flow) {
		a := cast(^Lines_Args)f.data
		paths := make([]string, 1)
		paths[0] = a.path
		if !flow_hold(f, .Write) do return
		r := flow_git(f, {paths = paths}, "-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/", "-U3")
		if !flow_check(f, r, "The changes could not be read") do return
		wanted := lines_in_ranges(string(r.stdout), a.ranges)
		patch, ok := select_patch(r.stdout, {&wanted, proc(data: rawptr, hunk: int, is_addition: bool, line: int) -> bool {
			w := cast(^Wanted_Lines)data
			return line in (w.additions if is_addition else w.deletions)
		}}, false, f.allocator)
		if !ok {
			flow_notify(f, .Info, "There are no changes to stage in the selected lines.")
			return
		}
		flow_check(f, apply_patch(f, patch, true, false), "The changes could not be staged")
	})
	if f == nil do return
	a := flow_args(f, Lines_Args)
	a.path = flow_text(f, q.path)
	a.ranges = slice.clone(ranges, f.allocator)
	flow_start(f)
}

@(private = "file")
Wanted_Lines :: struct {
	deletions, additions: map[int]struct{},
}

// Goes through the blocks of changed lines of a patch.
@(private = "file")
lines_in_ranges :: proc(patch: string, ranges: [][2]int) -> (w: Wanted_Lines) {
	Block :: struct {
		old_start, old_end, new_start, new_end: int, // the ends are exclusive
	}
	finish :: proc(w: ^Wanted_Lines, b: ^Block, ranges: [][2]int) {
		if b.old_start == b.old_end && b.new_start == b.new_end do return
		touched := false
		for range in ranges {
			if b.new_start == b.new_end {
				if b.new_start - 1 >= range[0] - 1 && b.new_start - 1 <= range[1] do touched = true
				continue
			}
			for line in max(b.new_start, range[0]) ..< min(b.new_end, range[1] + 1) {
				w.additions[line] = {}
				touched = true
			}
		}
		if touched do for line in b.old_start ..< b.old_end do w.deletions[line] = {}
	}
	old_line, new_line := 0, 0
	block: Block
	in_hunk := false
	rest := patch
	for line in next_field(&rest, '\n') {
		if start, _, new_start, _, ok := parse_hunk_header(line); ok {
			finish(&w, &block, ranges)
			old_line, new_line = start, new_start
			block = {old_line, old_line, new_line, new_line}
			in_hunk = true
			continue
		}
		if !in_hunk do continue
		switch line[0] if len(line) > 0 else ' ' {
		case '-':
			old_line += 1
			block.old_end = old_line
		case '+':
			new_line += 1
			block.new_end = new_line
		case ' ':
			finish(&w, &block, ranges)
			old_line, new_line = old_line + 1, new_line + 1
			block = {old_line, old_line, new_line, new_line}
		}
	}
	finish(&w, &block, ranges)
	return
}

// Puts the lines of the index back into the document, as an edit that can be undone. Asks first.
@(private)
quick_diff_revert :: proc(q: ^Quick_Diff, indices: []int) {
	Revert :: struct {
		editor:  ^eb.Code_Editor,
		indices: []int,
		version: int,
		message: string,
		detail:  string,
		agreed:  bool,
	}
	if q.repo == nil || q.repo.scm == nil || len(indices) == 0 do return
	f := flow_create(q.s, q.repo, proc(f: ^Flow) {
		a := cast(^Revert)f.data
		a.agreed = flow_confirm(f, a.message, a.detail, "&&Revert Changes")
	}, proc(f: ^Flow) {
		a := cast(^Revert)f.data
		if !a.agreed || f.scm == nil do return
		if owner := quick_diff_of(f.scm, a.editor); owner != nil do revert_now(owner, a.indices, a.version)
	})
	a := flow_args(f, Revert)
	a.editor, a.indices, a.version = q.editor, slice.clone(indices, f.allocator), q.version
	added, removed := 0, 0
	for i in indices do added, removed = added + q.changes[i].new_count, removed + q.changes[i].old_count
	name, _ := split_path(q.path)
	a.message = fmt.aprintf("Are you sure you want to revert the selected changes in \"%s\"?", name, allocator = f.allocator)
	a.detail = fmt.aprintf("%d new or changed lines will be lost, and %d lines of the last staged version come back.", added, removed, allocator = f.allocator)
	flow_start(f)
}

@(private = "file")
revert_now :: proc(q: ^Quick_Diff, indices: []int, version: int) {
	model := eb.code_editor_get_model(q.editor)
	if model == nil do return
	if version != q.version || ec.text_model_get_alternative_version_id(model) != version {
		scm_notify(q.s, .Info, "The file has changed in the meantime. Please try again.")
		return
	}
	operations := make([]ec.Identified_Single_Edit_Operation, len(indices), context.temp_allocator)
	last := ec.text_model_get_line_count(model)
	for index, i in indices {
		c := q.changes[index]
		o := &operations[i]
		text := original_lines(q, c.old_start, c.old_count) if c.old_count > 0 else ""
		if c.new_count == 0 {
			if c.new_start < last {
				o.range = {c.new_start + 1, 1, c.new_start + 1, 1}
			} else {
				// Below the last line, which has no line break
				column := ec.text_model_get_line_max_column(model, last)
				o.range = {last, column, last, column}
				text = with_break_before(text)
			}
		} else if end := c.new_start + c.new_count - 1; end < last {
			o.range = {c.new_start, 1, end + 1, 1}
		} else if c.old_count == 0 && c.new_start > 1 {
			o.range = {c.new_start - 1, ec.text_model_get_line_max_column(model, c.new_start - 1), last, ec.text_model_get_line_max_column(model, last)}
		} else {
			o.range = {c.new_start, 1, last, ec.text_model_get_line_max_column(model, last)}
		}
		o.text = text
	}
	selections := eb.code_editor_get_selections(q.editor, context.temp_allocator)
	ec.text_model_push_stack_element(model)
	delete(ec.text_model_push_edit_operations(model, selections, operations, {}))
	ec.text_model_push_stack_element(model)
	quick_peek_close(q)
}

@(private = "file")
with_break_before :: proc(text: string16) -> string16 {
	units := transmute([]u16)text
	out := make([]u16, len(units) + 1, context.temp_allocator)
	out[0] = '\n'
	copy(out[1:], units)
	return string16(out)
}

// The lines of the selections as ranges, and the changes that they touch.
@(private)
quick_diff_selected :: proc(q: ^Quick_Diff) -> (ranges: [][2]int, indices: []int) {
	selections := eb.code_editor_get_selections(q.editor, context.temp_allocator)
	range_list := make([dynamic][2]int, context.temp_allocator)
	index_list := make([dynamic]int, context.temp_allocator)
	for selection in selections {
		first, last := selection.start_line_number, selection.end_line_number
		if last > first && selection.end_column == 1 do last -= 1
		append(&range_list, [2]int{first, last})
	}
	for c, i in q.changes do for range in range_list {
		a, b := c.new_start, c.new_start + c.new_count - 1
		if c.new_count == 0 do a, b = max(c.new_start, 1), max(c.new_start, 1)
		if a <= range[1] && b >= range[0] {
			append(&index_list, i)
			break
		}
	}
	return range_list[:], index_list[:]
}

@(private = "file")
base_class :: proc(e: eb.Editor_Mouse_Event) -> string {return dom_class(e.target.element)}
