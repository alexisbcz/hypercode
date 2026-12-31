// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/search/browser/replaceService.ts (MIT)
// Replaces matches in files, through the text files and the edit service of the window. Rules, in this order:
// - More than one match in more than one file, and everything that was not a single match or file, is asked for first.
// - A file must be in a folder of the workspace, by its name and behind all links. Else it is left alone, without a question.
// - Every file is opened as a document. Read-only files, files with invalid bytes and files in a conflict are left alone.
// - The document is searched again. Only matches with the same place and the same text as in the results are replaced, and the edit
//   names the version of the text that was searched, so that the edit service refuses it if somebody types meanwhile.
// - All files are one step of undo. Files that had no unsaved changes are saved, with the checks that every save has; the others stay
//   unsaved.
package wb_search

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private = "file")
Skip :: enum u8 {
	No,
	Outside, // of the workspace
	Read_Only,
	Unreadable, // not text, too large, gone, or it can not be saved without loss
	Changed, // no match is where it was
}

@(private = "file")
Wanted :: struct {
	range: ec.Range,
	hash:  u64,
}

@(private = "file")
Replace_Edit :: struct {
	range: ec.Range,
	text:  string16, // owned by the arena
}

@(private = "file")
Replace_File :: struct {
	op:        ^Replace_Operation,
	file_id:   int,
	uri:       base.Uri,
	path:      string,
	wanted:    []Wanted, // in the order of the text
	skip:      Skip,
	reference: ^base.Promise(^ec.Resolved_Text_Editor_Model), // keeps the document open
	document:  ^wb.Text_File, // retained
	was_dirty: bool,
	version:   int,
	text:      string, // of the document, heap
	edits:     [dynamic]Replace_Edit,
	next:      int, // of `wanted`, while it is searched
}

Replace_Summary :: struct {
	replaced:    int, // matches
	files:       int, // that were changed
	skipped:     int, // matches that were left alone
	not_saved:   int, // files that could not be saved
	kept_dirty:  int, // files that had unsaved changes before, and still have
	was_refused: bool, // the user said no, or the edit failed as a whole
}

// Lives in the arena, except for what its fields say.
@(private = "file")
Replace_Operation :: struct {
	window:      int,
	results:     ^Search_Results, // retained
	pattern:     ^Compiled_Pattern, // retained
	replacement: ^Replacement, // owned
	files:       []Replace_File,
	roots:       []string,
	pending:     int, // documents that are opened or saved
	next:        int, // to be opened
	edit:        ^base.Promise(eb.Bulk_Edit_Result),
	summary:     Replace_Summary,
	data:        rawptr,
	done:        proc(data: rawptr, results: ^Search_Results, summary: Replace_Summary),
	arena:       runtime.Arena,
}

@(private = "file")
OPEN_AT_ONCE :: 16

// Replaces the matches of the items. `done` runs unless the results are gone; also when the user says no.
@(private)
replace_items :: proc(r: ^Search_Results, items: []Tree_Item, replacement: ^Replacement, ask: bool, data: rawptr, done: proc(data: rawptr, results: ^Search_Results, summary: Replace_Summary)) {
	if r.pattern == nil || replacement == nil do return
	t := context.temp_allocator
	// The matches of each file
	chosen := make(map[int][]bool, t)
	order := make([dynamic]int, t)
	choose :: proc(chosen: ^map[int][]bool, order: ^[dynamic]int, f: ^Result_File, index: int) {
		if f.id not_in chosen {
			chosen[f.id] = make([]bool, len(f.dismissed), context.temp_allocator)
			append(order, f.id)
		}
		flags := chosen[f.id]
		if index >= 0 do flags[index] = !f.dismissed[index]
		else do for is_dismissed, i in f.dismissed do flags[i] = !is_dismissed
	}
	for item in items do switch item.kind {
	case .None:
	case .Match: choose(&chosen, &order, item.file, item.index)
	case .File: choose(&chosen, &order, item.file, -1)
	case .Folder: for id in item.folder.files do if f := results_find_id(r, id); f != nil do choose(&chosen, &order, f, -1)
	}

	op := new(Replace_Operation, heap())
	op.arena.backing_allocator = heap()
	a := runtime.arena_allocator(&op.arena)
	op.window, op.results, op.pattern, op.data, op.done = r.w.id, r, pattern_retain(r.pattern), data, done
	r.refs += 1
	op.replacement = replacement_create(replacement.text, r.pattern, replacement.preserve_case)
	op.files = make([]Replace_File, len(order), a)
	count := 0
	for id, i in order {
		f := results_find_id(r, id)
		out := &op.files[i]
		out^ = {op = op, file_id = id, uri = base.uri_clone(f.uri, a), path = strings.clone(f.data.path, a)}
		out.edits.allocator = a
		wanted := make([dynamic]Wanted, a)
		for is_chosen, k in chosen[id] do if is_chosen do append(&wanted, Wanted{result_match_range(f, k), f.data.matches[k].hash})
		out.wanted = wanted[:]
		count += len(wanted)
		f.is_locked += 1
		if f.uri.scheme == "file" {
			if platform.workspace_get_folder(r.w.workspace, f.uri) == nil do out.skip = .Outside
		} else if d := wb.text_files_get(wb.editors_of(r.w).files, f.uri); d == nil || d.kind != .Untitled do out.skip = .Unreadable
	}
	op.roots = make([]string, len(r.w.workspace.folders), a)
	for f, i in r.w.workspace.folders do op.roots[i] = base.uri_fs_path(f.uri, a)
	if count == 0 {
		op.summary.was_refused = true
		finish(op)
		return
	}
	if !ask && len(order) <= 1 {
		check_paths(op)
		return
	}
	occurrences := fmt.tprintf("%d occurrence%s", count, "" if count == 1 else "s")
	across := fmt.tprintf("%d file%s", len(order), "" if len(order) == 1 else "s")
	message := fmt.tprintf("Replace %s across %s with '%s'?", occurrences, across, shortened(op.replacement.text)) if op.replacement.text != "" else fmt.tprintf("Remove %s across %s?", occurrences, across)
	dialog := r.w.services.dialog
	if dialog == nil {
		op.summary.was_refused = true
		finish(op)
		return
	}
	asked := dialog.confirm(dialog.data, {
		base_options = {type = .Question, message = message, detail = "The files are saved, except those with other unsaved changes. The change can be undone in an editor of any of the files."},
		primary_button = "&&Replace",
	})
	defer base.promise_release(asked)
	Asked :: struct {
		op:       ^Replace_Operation,
		answered: bool,
	}
	_ = wb.sh_then(asked, new_clone(Asked{op, false}, heap()), proc(data: rawptr, answer: platform.Confirmation_Result, err: base.Error) {
		asked := cast(^Asked)data
		if err != nil || !answer.confirmed do return
		asked.answered = true
		check_paths(asked.op)
	}, proc(data: rawptr) {
		asked := cast(^Asked)data
		if !asked.answered {
			asked.op.summary.was_refused = true
			finish(asked.op)
		}
		free(asked, heap())
	})
}

@(private = "file")
shortened :: proc(text: string) -> string {
	line, _ := strings.replace_all(text, "\n", "⏎", context.temp_allocator)
	count := 0
	for _, i in line {
		if count == 80 do return strings.concatenate({line[:i], "…"}, context.temp_allocator)
		count += 1
	}
	return line
}

// Whether the window and the results still exist. Else the operation ends.
@(private = "file")
is_alive :: proc(op: ^Replace_Operation) -> bool {
	return !op.results.is_closed && wb.application_get_window(op.window) != nil
}

// Behind symbolic links the file must still be in the workspace.
@(private = "file")
check_paths :: proc(op: ^Replace_Operation) {
	if !is_alive(op) {
		finish(op)
		return
	}
	base.job_run(op, proc(data: rawptr, _: ^base.Job) {
		op := cast(^Replace_Operation)data
		roots := make([]string, len(op.roots), context.temp_allocator)
		for root, i in op.roots do roots[i] = real_path(root)
		for &f in op.files {
			if f.skip != .No || f.uri.scheme != "file" do continue
			path := real_path(f.path)
			f.skip = .Unreadable if path == "" else .Outside
			for root in roots do if path != "" && root != "" && is_below(path, root) do f.skip = .No
		}
	}, proc(data: rawptr, _: bool) {
		open_next(cast(^Replace_Operation)data)
	})
}

@(private = "file")
open_next :: proc(op: ^Replace_Operation) {
	if !is_alive(op) {
		if op.pending == 0 do finish(op)
		return
	}
	w := op.results.w
	service := wb.workspace_edit_service_of(w)
	op.pending += 1 // this procedure: a document may be there at once
	for op.next < len(op.files) && op.pending <= OPEN_AT_ONCE {
		f := &op.files[op.next]
		op.next += 1
		if f.skip != .No do continue
		op.pending += 1
		f.reference = service.documents.open(service.documents.data, f.uri)
		_ = wb.sh_then(f.reference, f, proc(data: rawptr, value: ^ec.Resolved_Text_Editor_Model, err: base.Error) {
			f := cast(^Replace_File)data
			f.skip = .Unreadable
			if err != nil || value == nil || value.text_editor_model == nil || !is_alive(f.op) do return
			d := wb.text_files_get(wb.editors_of(f.op.results.w).files, f.uri)
			if d == nil || d.model != value.text_editor_model do return
			if value.readonly || wb.text_file_is_readonly(d) {
				f.skip = .Read_Only
				return
			}
			if d.kind != .Untitled && (d.has_invalid_bytes && !d.allow_invalid || d.in_conflict || d.orphaned) do return
			f.skip = .No
			f.document = wb.text_file_retain(d)
			f.was_dirty = d.dirty
		}, proc(data: rawptr) {
			op := (cast(^Replace_File)data).op
			op.pending -= 1
			open_next(op)
		})
	}
	op.pending -= 1
	if op.pending == 0 && op.next >= len(op.files) do verify(op)
}

// Looks for the matches in the text as it is now.
@(private = "file")
verify :: proc(op: ^Replace_Operation) {
	if !is_alive(op) {
		finish(op)
		return
	}
	for &f in op.files do if f.document != nil {
		f.version = ec.text_model_get_version_id(f.document.model)
		f.text = base.utf16_to_string(ec.text_model_get_value(f.document.model, .LF, false, context.temp_allocator), heap())
	}
	base.job_run(op, proc(data: rawptr, _: ^base.Job) {
		op := cast(^Replace_Operation)data
		scanner: Scanner
		scanner_init(&scanner, op.pattern, nil)
		defer scanner_destroy(&scanner)
		for &f in op.files do if f.document != nil {
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			slice.sort_by(f.wanted, proc(a, b: Wanted) -> bool {
				if a.range.start_line_number != b.range.start_line_number do return a.range.start_line_number < b.range.start_line_number
				return a.range.start_column < b.range.start_column
			})
			scan_text(&scanner, transmute([]u8)f.text, {context_lines = -1, data = &f, on_match = verify_match})
			delete(f.text, heap())
			f.text = ""
		}
	}, proc(data: rawptr, _: bool) {
		apply(cast(^Replace_Operation)data)
	})
}

@(private = "file")
verify_match :: proc(data: rawptr, m: Found_Match) {
	f := cast(^Replace_File)data
	for f.next < len(f.wanted) {
		w := f.wanted[f.next]
		a, b := w.range, m.range
		if a.start_line_number > b.start_line_number || a.start_line_number == b.start_line_number && a.start_column > b.start_column do return
		f.next += 1
		if a == b {
			if w.hash == m.hash do append(&f.edits, Replace_Edit{m.range, replacement_build(f.op.replacement, m.matches, f.edits.allocator)})
			return
		}
	}
}

@(private = "file")
apply :: proc(op: ^Replace_Operation) {
	if !is_alive(op) {
		finish(op)
		return
	}
	w := op.results.w
	entries := make([dynamic]ec.Workspace_Edit_Entry, context.temp_allocator)
	for &f in op.files {
		if f.document == nil do continue
		if f.document.model == nil || ec.text_model_get_version_id(f.document.model) != f.version || len(f.edits) == 0 {
			f.skip = .Changed
			clear(&f.edits)
			continue
		}
		for e in f.edits do append(&entries, ec.Workspace_Text_Edit{resource = f.uri, text_edit = {range = e.range, text = e.text}, version_id = f.version})
	}
	service := platform.services_get(w.services, eb.Bulk_Edit_Service)
	if len(entries) == 0 || service == nil {
		finish(op)
		return
	}
	op.edit = service.apply(service.data, entries[:], {label = "Replace", quotable_label = "Replace", code = "undoredo.replaceInFiles"})
	_ = wb.sh_then(op.edit, op, proc(data: rawptr, result: eb.Bulk_Edit_Result, err: base.Error) {
		op := cast(^Replace_Operation)data
		op.summary.was_refused = true
		if err != nil || !result.is_applied {
			if err != nil && is_alive(op) do wb.sh_report(op.results.w, err)
			return
		}
		op.summary.was_refused = false
		for f in op.files do if len(f.edits) > 0 {
			op.summary.files += 1
			op.summary.replaced += len(f.edits)
		}
	}, proc(data: rawptr) {
		op := cast(^Replace_Operation)data
		if op.summary.was_refused do finish(op)
		else do save(op)
	})
}

@(private = "file")
save :: proc(op: ^Replace_Operation) {
	op.pending += 1
	for &f in op.files {
		if len(f.edits) == 0 || f.document == nil || f.document.detached do continue
		if f.was_dirty || f.document.kind == .Untitled {
			op.summary.kept_dirty += 1
			continue
		}
		op.pending += 1
		// Formatters must not touch files that nobody looks at
		saved := wb.text_file_save(f.document, {skip_participants = f.document.for_edit})
		defer base.promise_release(saved)
		_ = wb.sh_then(saved, &f, proc(data: rawptr, ok: bool, err: base.Error) {
			f := cast(^Replace_File)data
			if ok do f.version = 0 // see below
		}, proc(data: rawptr) {
			f := cast(^Replace_File)data
			if f.version != 0 do f.op.summary.not_saved += 1
			f.op.pending -= 1
			if f.op.pending == 0 do finish(f.op)
		})
	}
	op.pending -= 1
	if op.pending == 0 do finish(op)
}

@(private = "file")
finish :: proc(op: ^Replace_Operation) {
	r := op.results
	reasons: [Skip]int
	if !op.summary.was_refused do for f in op.files {
		op.summary.skipped += len(f.wanted) - len(f.edits)
		if f.skip != .No do reasons[f.skip] += 1
		else if len(f.edits) < len(f.wanted) do reasons[.Changed] += 1
	}
	for &f in op.files {
		if found := results_find_id(r, f.file_id); found != nil {
			found.is_locked -= 1
			if !op.summary.was_refused || found.is_stale do schedule_rescan(found, 0)
		}
		wb.text_file_release(f.document)
		if f.reference != nil do base.promise_release(f.reference)
		delete(f.text, heap())
	}
	if op.edit != nil do base.promise_release(op.edit)
	if is_alive(op) {
		if op.summary.skipped > 0 {
			TEXTS := [Skip]string {
				.No         = "",
				.Outside    = "outside of the workspace",
				.Read_Only  = "read-only",
				.Unreadable = "not possible to open or to save without loss",
				.Changed    = "changed since the search",
			}
			b := strings.builder_make(context.temp_allocator)
			for count, reason in reasons do if count > 0 {
				if strings.builder_len(b) > 0 do strings.write_string(&b, "; ")
				fmt.sbprintf(&b, "%d file%s %s", count, "" if count == 1 else "s", TEXTS[reason])
			}
			notifications := r.w.services.notification
			if notifications != nil do platform.notification_service_warn(notifications, fmt.tprintf("%d match%s not replaced: %s.", op.summary.skipped, " was" if op.summary.skipped == 1 else "es were", strings.to_string(b)))
		}
		if op.done != nil do op.done(op.data, r, op.summary)
	}
	pattern_release(op.pattern)
	replacement_destroy(op.replacement)
	arena := op.arena
	free(op, heap())
	runtime.arena_destroy(&arena)
	results_release(r)
}

// ---------------------------------------------------------------------------------------------------------------------
// The text of a file after the replacement, for the diff editor

@(private)
PREVIEW_SCHEME :: "search-replace"

@(private)
replace_preview_uri :: proc(file: ^Result_File) -> base.Uri {
	uri := file.uri
	uri.query = uri.scheme // untitled documents have no path of their own
	uri.scheme = PREVIEW_SCHEME
	return uri
}

@(private = "file")
Preview :: struct {
	path:        string, // read when there is no text
	text:        string,
	has_text:    bool,
	max_size:    i64,
	pattern:     ^Compiled_Pattern, // retained
	replacement: ^Replacement,
	dismissed:   []Wanted, // these stay
}

@(private)
replace_preview_text :: proc(r: ^Search_Results, replacement: ^Replacement, uri: base.Uri) -> ^base.Promise(string16) {
	h := heap()
	source := uri
	source.scheme, source.query = uri.query, ""
	if source.scheme == "" do source.scheme = "file"
	p := new(Preview, h)
	p.max_size = DEFAULT_MAX_FILE_SIZE * 1024 * 1024
	p.path = base.uri_fs_path(source, h) if source.scheme == "file" else strings.clone("", h)
	if d := wb.text_files_get(wb.editors_of(r.w).files, source); d != nil && d.model != nil {
		p.has_text = true
		p.text = base.utf16_to_string(ec.text_model_get_value(d.model, .LF, false, context.temp_allocator), h)
	}
	if file := results_find(r, source); file != nil && replacement != nil && r.pattern != nil {
		p.pattern = pattern_retain(r.pattern)
		p.replacement = replacement_create(replacement.text, r.pattern, replacement.preserve_case)
		list := make([dynamic]Wanted, h)
		for is_dismissed, i in file.dismissed do if is_dismissed do append(&list, Wanted{file.data.matches[i].range, file.data.matches[i].hash})
		p.dismissed = list[:]
	}
	return base.promise_from_job(p, preview_work, proc(data: rawptr) {
		p := cast(^Preview)data
		delete(p.path, heap())
		delete(p.text, heap())
		delete(p.dismissed, heap())
		pattern_release(p.pattern)
		replacement_destroy(p.replacement)
		free(p, heap())
	}, nil, proc(text: string16) {delete(base.text_units(text), heap())})
}

@(private = "file")
preview_work :: proc(data: rawptr, _: ^base.Job) -> (string16, base.Error) {
	p := cast(^Preview)data
	text := transmute([]u8)p.text
	bytes := make([dynamic]u8, heap())
	defer delete(bytes)
	Collect :: struct {
		preview: ^Preview,
		out:     [dynamic]u16,
		units:   []u16, // of the text
		at:      int, // in units: what is written
		line:    int, // of `scan`
		scan:    int, // start of that line
	}
	c := Collect{preview = p, line = 1}
	c.out.allocator = heap()
	scanner: Scanner
	if p.pattern != nil do scanner_init(&scanner, p.pattern, nil)
	else do scanner.clean.allocator = heap()
	defer if p.pattern != nil do scanner_destroy(&scanner)
	else do delete(scanner.clean)
	if !p.has_text {
		is_text := false
		if status, _ := read_file(p.path, &bytes, p.max_size); status == .Ok do text, is_text = decode_file(bytes[:])
		if !is_text do return "", base.error_create("The file cannot be read as text")
		text = scanner_normalize(&scanner, text)
	}
	c.units = base.text_units(base.string_to_utf16(string(text), context.temp_allocator))
	if p.pattern != nil do scan_text(&scanner, text, {context_lines = -1, data = &c, on_match = proc(data: rawptr, m: Found_Match) {
		c := cast(^Collect)data
		for d in c.preview.dismissed do if d.range == m.range && d.hash == m.hash do return
		offset :: proc(c: ^Collect, line, column: int) -> int {
			for c.line < line {
				for c.units[c.scan] != '\n' do c.scan += 1
				c.scan += 1
				c.line += 1
			}
			return c.scan + column - 1
		}
		start := offset(c, m.range.start_line_number, m.range.start_column)
		end := offset(c, m.range.end_line_number, m.range.end_column)
		append(&c.out, ..c.units[c.at:start])
		append(&c.out, ..base.text_units(replacement_build(c.preview.replacement, m.matches, context.temp_allocator)))
		c.at = end
	}})
	append(&c.out, ..c.units[c.at:])
	shrink(&c.out)
	return string16(c.out[:]), nil
}
