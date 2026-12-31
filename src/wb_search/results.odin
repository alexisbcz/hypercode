// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/search/browser/searchTreeModel (MIT)
// The files and matches of a search, as long as they are shown. Matches follow the edits in open editors and changes on disk.
// Main thread only.
package wb_search

import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

Result_File :: struct {
	results:       ^Search_Results,
	id:            int, // never used again
	uri:           base.Uri, // owned
	data:          ^File_Matches, // owned
	dismissed:     []bool, // of each match, owned
	live:          int, // matches that are not dismissed
	// While the document is open:
	document:      ^wb.Text_File, // borrowed
	on_content:    base.Disposable,
	decorations:   []string, // of each match, "" for a dismissed one; owned
	rescan_timer:  base.Timer,
	is_scanning:   bool,
	is_stale:      bool, // changed again while it was scanned
	is_locked:     int, // a replacement is under way
}

Search_Results :: struct {
	w:           ^wb.Workbench,
	pattern:     ^Compiled_Pattern, // nil without a search
	files:       [dynamic]^Result_File,
	by_path:     map[string]^Result_File, // keys belong to the files
	by_id:       map[int]^Result_File,
	match_count: int,
	highlight:   bool, // shows the matches in editors
	data:        rawptr,
	on_change:   proc(data: rawptr), // files or matches came or went
	next_id:     int,
	refs:        int, // jobs, and the owner
	is_closed:   bool,
	store:       base.Disposable_Store,
}

@(private = "file")
match_options, hidden_options: ^ec.Model_Decoration_Options

@(private)
results_create :: proc(w: ^wb.Workbench, data: rawptr, on_change: proc(data: rawptr)) -> ^Search_Results {
	h := heap()
	if match_options == nil {
		ruler := new_clone(ec.Model_Decoration_Overview_Ruler_Options{color = platform.theme_color_from_id(platform.OVERVIEW_RULER_FIND_MATCH_FOREGROUND), position = .Center}, h)
		minimap := new_clone(ec.Model_Decoration_Minimap_Options{color = platform.theme_color_from_id(platform.MINIMAP_FIND_MATCH), position = .Inline}, h)
		match_options = ec.model_decoration_options_register({
			description = "search-find-match", stickiness = .Never_Grows_When_Typing_At_Edges,
			class_name = "findMatch", inline_class_name = "findMatchInline", overview_ruler = ruler, minimap = minimap,
		})
		hidden_options = ec.model_decoration_options_register({description = "search-match-position", stickiness = .Never_Grows_When_Typing_At_Edges})
	}
	r := new(Search_Results, h)
	r.w, r.data, r.on_change, r.refs = w, data, on_change, 1
	r.files.allocator, r.by_path.allocator, r.by_id.allocator, r.store.items.allocator = h, h, h, h
	files := wb.editors_of(w).files
	base.store_add(&r.store, base.subscribe(&files.on_did_resolve, r, proc(data: rawptr, f: ^wb.Text_File) {
		r := cast(^Search_Results)data
		if file := results_find(r, f.resource); file != nil && f.model != nil do bind(file, f)
	}))
	base.store_add(&r.store, base.subscribe(&files.on_will_destroy, r, proc(data: rawptr, f: ^wb.Text_File) {
		r := cast(^Search_Results)data
		file := results_find(r, f.resource)
		if file == nil || file.document != f do return
		was_dirty := f.dirty
		unbind(file)
		if f.kind == .Untitled do results_remove_file(r, file)
		else if was_dirty do schedule_rescan(file) // the edits are lost
	}))
	base.store_add(&r.store, base.subscribe(&w.services.files.on_did_files_change, r, proc(data: rawptr, e: ^platform.File_Changes_Event) {
		r := cast(^Search_Results)data
		#reverse for file in r.files {
			if file.document != nil || file.uri.scheme != "file" do continue
			if platform.file_changes_event_contains(e, file.uri, {.Deleted}) && !platform.file_changes_event_contains(e, file.uri, {.Added, .Updated}) do results_remove_file(r, file)
			else if platform.file_changes_event_contains(e, file.uri, {.Added, .Updated}) do schedule_rescan(file)
		}
	}))
	return r
}

@(private)
results_destroy :: proc(r: ^Search_Results) {
	if r == nil do return
	r.is_closed = true
	r.on_change = nil
	results_clear(r)
	base.store_destroy(&r.store)
	results_release(r)
}

@(private)
results_release :: proc(r: ^Search_Results) {
	r.refs -= 1
	if r.refs > 0 do return
	delete(r.files)
	delete(r.by_path)
	delete(r.by_id)
	free(r, heap())
}

@(private = "file")
changed :: proc(r: ^Search_Results) {
	if r.on_change != nil do r.on_change(r.data)
}

// Forgets everything. `pattern`: of the next search, or nil.
@(private)
results_clear :: proc(r: ^Search_Results, pattern: ^Compiled_Pattern = nil) {
	for file in r.files do file_free(file)
	clear(&r.files)
	clear(&r.by_path)
	clear(&r.by_id)
	r.match_count = 0
	old := r.pattern
	r.pattern = pattern_retain(pattern) if pattern != nil else nil
	pattern_release(old)
	changed(r)
}

@(private = "file")
file_free :: proc(f: ^Result_File) {
	unbind(f)
	base.clear_timeout(f.rescan_timer)
	base.uri_destroy(f.uri, heap())
	file_matches_destroy(f.data)
	delete(f.dismissed, heap())
	free(f, heap())
}

// The paths of untitled documents are URIs.
@(private)
result_uri :: proc(path: string, allocator := context.temp_allocator) -> base.Uri {
	if strings.has_prefix(path, "/") do return base.uri_file(path, allocator)
	return base.uri_parse(path, allocator = allocator)
}

@(private)
results_find :: proc(r: ^Search_Results, uri: base.Uri) -> ^Result_File {
	path := base.uri_fs_path(uri, context.temp_allocator) if uri.scheme == "file" else base.uri_to_string(uri, allocator = context.temp_allocator)
	if f, ok := r.by_path[path]; ok do return f
	return nil
}

@(private)
results_find_id :: proc(r: ^Search_Results, id: int) -> ^Result_File {
	return r.by_id[id]
}

// Takes over the files.
@(private)
results_add :: proc(r: ^Search_Results, files: []^File_Matches) {
	for data in files {
		if len(data.matches) == 0 || data.path in r.by_path {
			file_matches_destroy(data)
			continue
		}
		r.next_id += 1
		f := new(Result_File, heap())
		f.results, f.id, f.data = r, r.next_id, data
		f.uri = result_uri(data.path, heap())
		f.dismissed = make([]bool, len(data.matches), heap())
		f.live = len(data.matches)
		r.match_count += f.live
		append(&r.files, f)
		r.by_path[data.path] = f
		r.by_id[f.id] = f
		if d := wb.text_files_get(wb.editors_of(r.w).files, f.uri); d != nil && d.model != nil {
			bind(f, d)
			// It may have been edited since the search began
			schedule_rescan(f)
		}
	}
	changed(r)
}

@(private)
results_remove_file :: proc(r: ^Search_Results, f: ^Result_File) {
	for other, i in r.files do if other == f {
		ordered_remove(&r.files, i)
		break
	}
	delete_key(&r.by_path, f.data.path)
	delete_key(&r.by_id, f.id)
	r.match_count -= f.live
	file_free(f)
	changed(r)
}

@(private)
results_dismiss :: proc(r: ^Search_Results, f: ^Result_File, index: int) {
	if index < 0 || index >= len(f.dismissed) || f.dismissed[index] do return
	f.dismissed[index] = true
	f.live -= 1
	r.match_count -= 1
	if f.live == 0 {
		results_remove_file(r, f)
		return
	}
	decorate(f)
	changed(r)
}

@(private)
results_set_highlight :: proc(r: ^Search_Results, highlight: bool) {
	if r.highlight == highlight do return
	r.highlight = highlight
	for f in r.files do if f.document != nil do decorate(f)
}

// Where the match is now.
@(private)
result_match_range :: proc(f: ^Result_File, index: int) -> ec.Range {
	if f.document != nil && f.document.model != nil && index < len(f.decorations) && f.decorations[index] != "" {
		if range, ok := ec.text_model_get_decoration_range(f.document.model, f.decorations[index]); ok do return range
	}
	return f.data.matches[index].range
}

// Open documents ------------------------------------------------------------------------------------------------------

@(private = "file")
bind :: proc(f: ^Result_File, d: ^wb.Text_File) {
	if f.document == d && f.on_content.dispose != nil do return
	unbind(f)
	f.document = d
	f.on_content = base.subscribe(&d.model.on_did_change_content, f, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		schedule_rescan(cast(^Result_File)data)
	})
	decorate(f)
}

@(private = "file")
unbind :: proc(f: ^Result_File) {
	if f.document == nil do return
	base.dispose(&f.on_content)
	if f.document.model != nil && !f.document.model.is_disposed do remove_decorations(f)
	delete(f.decorations, heap())
	f.decorations = nil
	f.document = nil
}

@(private = "file")
present_ids :: proc(f: ^Result_File) -> []string {
	ids := make([dynamic]string, 0, len(f.decorations), context.temp_allocator)
	for id in f.decorations do if id != "" do append(&ids, id)
	return ids[:]
}

@(private = "file")
remove_decorations :: proc(f: ^Result_File) {
	ec.text_model_delta_decorations(f.document.model, present_ids(f), nil, 0, context.temp_allocator)
}

// Keeps the ranges that the text model has moved.
@(private = "file")
decorate :: proc(f: ^Result_File, use_new_ranges := false) {
	if f.document == nil do return
	model := f.document.model
	new_decorations := make([dynamic]ec.Model_Delta_Decoration, 0, f.live, context.temp_allocator)
	options := match_options if f.results.highlight else hidden_options
	for m, i in f.data.matches {
		if f.dismissed[i] do continue
		append(&new_decorations, ec.Model_Delta_Decoration{m.range if use_new_ranges else result_match_range(f, i), options})
	}
	ids := ec.text_model_delta_decorations(model, present_ids(f), new_decorations[:], 0, context.temp_allocator)
	delete(f.decorations, heap())
	f.decorations = make([]string, len(f.data.matches), heap())
	next := 0
	for _, i in f.data.matches do if !f.dismissed[i] && next < len(ids) {
		f.decorations[i] = ids[next]
		next += 1
	}
}

// Searching one file again ---------------------------------------------------------------------------------------------

@(private = "file")
Rescan :: struct {
	results:  ^Search_Results, // retained
	file_id:  int,
	pattern:  ^Compiled_Pattern, // retained
	path:     string, // owned
	text:     string, // owned; the contents of the editor
	has_text: bool,
	max_size: i64,
	out:      ^File_Matches,
	is_gone:  bool, // no longer a text file that can be read
}

@(private)
schedule_rescan :: proc(f: ^Result_File, delay: f64 = 250) {
	base.clear_timeout(f.rescan_timer)
	f.rescan_timer = base.set_timeout(delay, f, proc(data: rawptr) {
		f := cast(^Result_File)data
		f.rescan_timer = 0
		rescan(f)
	})
}

@(private = "file")
rescan :: proc(f: ^Result_File) {
	if f.is_scanning || f.is_locked > 0 {
		f.is_stale = true
		return
	}
	r := f.results
	if r.pattern == nil do return
	h := heap()
	job := new(Rescan, h)
	job^ = {results = r, file_id = f.id, pattern = pattern_retain(r.pattern), path = strings.clone(f.data.path, h)}
	job.max_size = i64(clamp(wb.sh_number(r.w, "search.maxFileSize", DEFAULT_MAX_FILE_SIZE), 1, 1024) * 1024 * 1024)
	if f.document != nil {
		job.has_text = true
		job.text = base.utf16_to_string(ec.text_model_get_value(f.document.model, .LF, false, context.temp_allocator), h)
	}
	r.refs += 1
	f.is_scanning, f.is_stale = true, false
	base.job_run(job, proc(data: rawptr, _: ^base.Job) {
		job := cast(^Rescan)data
		scanner: Scanner
		scanner_init(&scanner, job.pattern, nil)
		defer scanner_destroy(&scanner)
		remaining := i64(DEFAULT_MAX_RESULTS)
		text := transmute([]u8)job.text
		bytes := make([dynamic]u8, heap())
		defer delete(bytes)
		modified: i64
		if !job.has_text {
			status: Read_Status
			is_text: bool
			status, modified = read_file(job.path, &bytes, job.max_size)
			if status == .Ok do text, is_text = decode_file(bytes[:])
			if !is_text {
				job.is_gone = true
				return
			}
			text = scanner_normalize(&scanner, text)
		}
		job.out = file_matches_create(job.path)
		job.out.modified = modified
		scan_text(&scanner, text, {context_lines = -1, remaining = &remaining}, job.out)
	}, rescan_done)
}

@(private = "file")
rescan_done :: proc(data: rawptr, _: bool) {
	job := cast(^Rescan)data
	r := job.results
	defer {
		pattern_release(job.pattern)
		file_matches_destroy(job.out)
		delete(job.path, heap())
		delete(job.text, heap())
		free(job, heap())
		results_release(r)
	}
	if r.is_closed || r.pattern != job.pattern do return
	f := results_find_id(r, job.file_id)
	if f == nil do return
	f.is_scanning = false
	if f.rescan_timer != 0 do return // edited meanwhile, it runs again
	if f.is_stale || f.is_locked > 0 || job.has_text != (f.document != nil) {
		schedule_rescan(f, 50)
		return
	}
	if job.is_gone || job.out == nil || len(job.out.matches) == 0 {
		results_remove_file(r, f)
		return
	}
	// What was dismissed stays so, if it is still recognized
	dismissed := make([]bool, len(job.out.matches), heap())
	live := len(dismissed)
	taken := make([]bool, len(dismissed), context.temp_allocator)
	for old, i in f.data.matches do if f.dismissed[i] {
		for m, k in job.out.matches do if !taken[k] && m.hash == old.hash && m.preview == old.preview && m.highlight == old.highlight {
			taken[k], dismissed[k] = true, true
			live -= 1
			break
		}
	}
	if live == 0 {
		delete(dismissed, heap())
		results_remove_file(r, f)
		return
	}
	delete_key(&r.by_path, f.data.path)
	old := f.data
	f.data, job.out = job.out, nil
	delete(f.dismissed, heap())
	f.dismissed = dismissed
	r.match_count += live - f.live
	f.live = live
	r.by_path[f.data.path] = f
	// The ids are those of the old matches; only the ones that exist are used
	decorate(f, true)
	file_matches_destroy(old)
	changed(r)
}
