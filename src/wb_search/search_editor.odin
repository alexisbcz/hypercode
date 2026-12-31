// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/searchEditor/browser/{searchEditorInput,searchEditor}.ts
// (MIT)
// Results as a document. The input has the query, the text and the running search; the pane shows one input with the boxes above it.
// An input either belongs to a ".code-search" file or to nothing until it is saved. The file on disk changes only when saving, through
// the text file of the workbench.
package wb_search

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

SEARCH_EDITOR_INPUT :: "workbench.editorinputs.searchEditorInput"
SEARCH_EDITOR_PANE :: "workbench.editor.searchEditor"
SEARCH_EDITOR_EXTENSION :: ".code-search"
@(private = "file")
SCHEME :: "search-editor"
@(private = "file")
MAX_KEPT_TEXT :: 64 * 1024 // more is searched again in the next session

@(private)
Search_Editor :: struct {
	using input:   wb.Editor_Input, // first
	w:             ^wb.Workbench, // nil after the window has gone
	uri:           base.Uri, // owned
	file:          ^wb.Text_File, // a reference; nil until saved
	on_file:       base.Disposable, // its text
	model:         ^ec.Text_Model, // owned, the results without the header; nil until loaded
	on_model:      base.Disposable,
	on_dispose:    base.Disposable, // of the model
	state:         Widget_State, // the strings are owned
	name:          string, // owned: the query of the results
	is_dirty_now:  bool, // only with a file
	file_changed:  bool, // elsewhere, while there are changes here
	is_applying:   bool, // our own change of a text
	is_saving_now: bool,
	needs_search:  bool, // when it shows
	run:           ^Search_Run,
	found:         [dynamic]^File_Matches,
	error:         string, // owned
	error_is_about_paths: bool,
	marks:         []string, // decorations of the matches in order, owned
	first_marks:   []string, // the ones where matches begin; owned, the strings belong to `marks`
	path_marks:    []string, // owned
	pane:          ^Search_Editor_Pane, // that shows it, or nil
}

@(private)
Search_Editor_Pane :: struct {
	using pane: wb.Editor_Pane, // first
	w:          ^wb.Workbench,
	keys:       ^platform.Context_Key_Service, // owned
	widget:     ^Search_Widget,
	message:    ^dom.Element,
	host:       ^dom.Element,
	editor:     ^eb.Code_Editor,
	shown:      ^Search_Editor, // a reference
	width, height: f64,
	store:      base.Disposable_Store,
}

@(private = "file")
match_decoration, path_decoration: ^ec.Model_Decoration_Options

// The input -----------------------------------------------------------------------------------------------------------

@(private = "file")
input_procs := wb.Editor_Input_Procs {
	get_name = proc(input: ^wb.Editor_Input, allocator := context.allocator) -> string {
		s := cast(^Search_Editor)input
		if s.file != nil do return strings.clone(strings.trim_suffix(base.resources_basename(s.uri), SEARCH_EDITOR_EXTENSION), allocator)
		if s.name == "" do return strings.clone("Search", allocator)
		line := s.name
		if at := strings.index_byte(line, '\n'); at >= 0 do line = line[:at]
		return fmt.aprintf("Search: %s", shortened_name(line), allocator = allocator)
	},
	get_description = proc(input: ^wb.Editor_Input, verbosity: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {
		s := cast(^Search_Editor)input
		if s.file == nil do return strings.clone("", allocator)
		return platform.label_service_get_uri_label(s.w.services.labels, base.resources_dirname(s.uri, context.temp_allocator), {relative = verbosity != .Long}, allocator)
	},
	get_title = proc(input: ^wb.Editor_Input, verbosity: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {
		s := cast(^Search_Editor)input
		if s.file == nil || verbosity == .Short do return input.get_name(input, allocator)
		return platform.label_service_get_uri_label(s.w.services.labels, s.uri, {relative = verbosity == .Medium}, allocator)
	},
	get_icon = proc(input: ^wb.Editor_Input) -> base.Theme_Icon {return base.CODICON_SEARCH},
	is_dirty = proc(input: ^wb.Editor_Input) -> bool {return (cast(^Search_Editor)input).is_dirty_now},
	is_saving = proc(input: ^wb.Editor_Input) -> bool {return (cast(^Search_Editor)input).is_saving_now},
	save = proc(input: ^wb.Editor_Input, options: wb.Editor_Save_Options) -> ^base.Promise(^wb.Editor_Input) {
		s := cast(^Search_Editor)input
		return save_to(s, s.uri, true) if s.file != nil else ask_and_save(s)
	},
	save_as = proc(input: ^wb.Editor_Input, options: wb.Editor_Save_Options) -> ^base.Promise(^wb.Editor_Input) {
		return ask_and_save(cast(^Search_Editor)input)
	},
	revert = proc(input: ^wb.Editor_Input, options: wb.Editor_Revert_Options) -> ^base.Promise(struct{}) {
		s := cast(^Search_Editor)input
		if s.file != nil && s.file.model != nil {
			if !options.soft do take_file_text(s)
			set_dirty(s, false)
		}
		return base.promise_resolved(struct{}{})
	},
	destroy = proc(input: ^wb.Editor_Input) {
		s := cast(^Search_Editor)input
		if s.w != nil do if f := feature_of(s.w); f != nil {
			if f.last_editor == s do f.last_editor = nil
			for other, i in f.editors do if other == s {
				unordered_remove(&f.editors, i)
				break
			}
		}
		search_editor_detach(s)
		free_state(&s.state)
		delete(s.name, heap())
		delete(s.error, heap())
		base.uri_destroy(s.uri, heap())
		free(s, heap())
	},
}

// Gives back what belongs to the window.
@(private)
search_editor_detach :: proc(s: ^Search_Editor) {
	if s.w == nil do return
	stop_search(s)
	base.dispose(&s.on_file)
	forget_marks(s)
	base.dispose(&s.on_model)
	base.dispose(&s.on_dispose)
	if s.model != nil do ec.text_model_destroy(s.model)
	s.model = nil
	if s.file != nil do wb.text_file_release(s.file)
	s.file = nil
	s.w = nil
}

@(private = "file")
shortened_name :: proc(s: string) -> string {
	count := 0
	for _, i in s {
		count += 1
		if count > 40 do return strings.concatenate({s[:i], "…"}, context.temp_allocator)
	}
	return s
}

@(private = "file")
free_state :: proc(s: ^Widget_State) {
	for text in ([?]string{s.query, s.replace, s.include, s.exclude}) do delete(text, heap())
	s^ = {}
}

@(private = "file")
set_state :: proc(s: ^Search_Editor, state: Widget_State) {
	old := s.state
	s.state = state
	for text in ([?]^string{&s.state.query, &s.state.replace, &s.state.include, &s.state.exclude}) do text^ = strings.clone(text^, heap())
	free_state(&old)
}

@(private)
search_editor_of :: proc(input: ^wb.Editor_Input) -> ^Search_Editor {
	return cast(^Search_Editor)input if input != nil && input.type_id == SEARCH_EDITOR_INPUT else nil
}

// The search editor that is in front, or nil.
@(private)
active_search_editor :: proc(w: ^wb.Workbench) -> ^Search_Editor {
	return search_editor_of(w.editors.active_input(w.editors.data))
}

// `resource`: of a file, or of an editor of the last session. The reference goes to the caller.
@(private = "file")
input_create :: proc(w: ^wb.Workbench, resource: Maybe(base.Uri) = nil) -> ^Search_Editor {
	s := new(Search_Editor, heap())
	s.w = w
	s.found.allocator = heap()
	uri, given := resource.?
	if !given {
		open := w.editors.all_inputs(w.editors.data, context.temp_allocator)
		next: for n := 1;; n += 1 {
			uri = {scheme = SCHEME, path = fmt.tprintf("/Search-%d", n)}
			for other in open do if u, ok := other.resource.?; ok && u.scheme == SCHEME && u.path == uri.path do continue next
			if ec.model_service_get_model(w.editor_services.models, uri) == nil do break
		}
	}
	s.uri = base.uri_clone(uri, heap())
	capabilities := wb.Editor_Input_Capabilities{.Singleton}
	if s.uri.scheme == SCHEME do capabilities += {.Untitled}
	wb.editor_input_init(s, SEARCH_EDITOR_INPUT, &input_procs, capabilities)
	s.resource = s.uri
	if s.uri.scheme != SCHEME do s.file = wb.text_file_acquire(wb.editors_of(w).files, s.uri)
	if f := feature_of(w); f != nil do append(&f.editors, s)
	return s
}

@(private = "file")
make_model :: proc(s: ^Search_Editor, text: string) {
	if s.model != nil {
		set_text(s, text)
		return
	}
	// The model of the file has the uri of the file
	uri := s.uri
	if uri.scheme != SCHEME do uri = {scheme = SCHEME, path = uri.path, query = "file"}
	models := s.w.editor_services.models
	if ec.model_service_get_model(models, uri) != nil do uri.query = fmt.tprintf("%s-%p", uri.query, s)
	s.model = ec.model_service_create_model(models, base.string_to_utf16(text, context.temp_allocator), nil, uri)
	s.on_model = base.subscribe(&s.model.on_did_change_content, s, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		s := cast(^Search_Editor)data
		if !s.is_applying do set_dirty(s, true)
	})
	s.on_dispose = base.subscribe(&s.model.on_will_dispose, s, proc(data: rawptr, _: struct{}) {(cast(^Search_Editor)data).model = nil})
}

@(private = "file")
set_text :: proc(s: ^Search_Editor, text: string) {
	s.is_applying = true
	defer s.is_applying = false
	ec.model_service_update_model(s.w.editor_services.models, s.model, base.string_to_utf16(text, context.temp_allocator))
}

@(private = "file")
set_dirty :: proc(s: ^Search_Editor, dirty: bool) {
	is_dirty := dirty && s.file != nil
	if !is_dirty do s.file_changed = false
	if s.is_dirty_now == is_dirty do return
	s.is_dirty_now = is_dirty
	base.fire(&s.on_did_change_dirty, struct{}{})
}

@(private = "file")
set_name :: proc(s: ^Search_Editor, name: string) {
	if s.name == name do return
	wb.sh_assign(&s.name, name)
	base.fire(&s.on_did_change_label, struct{}{})
}

// What the file says.
@(private = "file")
take_file_text :: proc(s: ^Search_Editor) {
	text := base.utf16_to_string(ec.text_model_get_value(s.file.model, .LF, false, context.temp_allocator), context.temp_allocator)
	state, body := document_parse(text)
	stop_search(s)
	set_state(s, state)
	forget_marks(s)
	make_model(s, body)
	set_name(s, state.query)
	mark_again(s)
	if s.pane != nil do pane_show_state(s.pane)
}

@(private = "file")
watch_file :: proc(s: ^Search_Editor) {
	if s.on_file.dispose != nil || s.file.model == nil do return
	s.on_file = base.subscribe(&s.file.model.on_did_change_content, s, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
		s := cast(^Search_Editor)data
		if s.is_applying || s.is_saving_now do return
		if s.is_dirty_now {
			s.file_changed = true
			return
		}
		take_file_text(s)
	})
}

@(private = "file")
whole_text :: proc(s: ^Search_Editor) -> string {
	body := base.utf16_to_string(ec.text_model_get_value(s.model, .LF, false, context.temp_allocator), context.temp_allocator) if s.model != nil else ""
	return strings.concatenate({document_header(s.state), body}, context.temp_allocator)
}

// Saving --------------------------------------------------------------------------------------------------------------

@(private = "file")
Save :: struct {
	editor:  ^Search_Editor, // a reference
	file:    ^wb.Text_File, // a reference, or nil
	text:    string, // owned
	uri:     base.Uri, // owned
	result:  ^wb.Editor_Input, // a reference for the promise, or nil
	version: int, // of the text of the editor
	promise: ^base.Promise(^wb.Editor_Input),
	refs:    int,
}

@(private = "file")
is_window_gone :: proc(s: ^Search_Editor) -> bool {return s.w == nil || s.w.closing}

@(private = "file")
save_create :: proc(s: ^Search_Editor) -> ^Save {
	op := new(Save, heap())
	op.editor = cast(^Search_Editor)wb.editor_input_retain(s)
	op.promise = base.promise_create(^wb.Editor_Input, proc(i: ^wb.Editor_Input) {wb.editor_input_release(i)})
	op.refs = 1
	return op
}

@(private = "file")
save_release :: proc(data: rawptr) {
	op := cast(^Save)data
	op.refs -= 1
	if op.refs > 0 do return
	op.editor.is_saving_now = false
	base.promise_resolve(op.promise, op.result)
	base.promise_release(op.promise)
	if op.file != nil do wb.text_file_release(op.file)
	wb.editor_input_release(op.editor)
	base.uri_destroy(op.uri, heap())
	delete(op.text, heap())
	free(op, heap())
}

@(private = "file")
ask_and_save :: proc(s: ^Search_Editor) -> ^base.Promise(^wb.Editor_Input) {
	t := context.temp_allocator
	op := save_create(s)
	result := base.promise_retain(op.promise)
	folder := base.uri_file(os.get_env("HOME", t), t)
	if len(s.w.workspace.folders) > 0 do folder = s.w.workspace.folders[0].uri
	name := strings.builder_make(t)
	for r in shortened_name(s.name if s.name != "" else "Search") {
		switch r {
		case '/', '\\', ':', '*', '?', '"', '<', '>', '|', 0 ..< 32: strings.write_byte(&name, '-')
		case: strings.write_rune(&name, r)
		}
	}
	strings.write_string(&name, SEARCH_EDITOR_EXTENSION)
	start := s.uri if s.file != nil else base.resources_join_path(folder, strings.trim_left(strings.to_string(name), "."), allocator = t)
	dialogs := s.w.services.file_dialog
	picked := dialogs.pick_file_to_save(dialogs.data, start, nil)
	defer base.promise_release(picked)
	_ = wb.sh_then(picked, op, proc(data: rawptr, target: Maybe(base.Uri), err: base.Error) {
		op := cast(^Save)data
		uri, ok := target.?
		if err != nil || !ok || is_window_gone(op.editor) do return
		saved := save_to(op.editor, uri, false)
		defer base.promise_release(saved)
		op.refs += 1
		_ = wb.sh_then(saved, op, proc(data: rawptr, shown: ^wb.Editor_Input, _: base.Error) {
			if shown != nil do (cast(^Save)data).result = wb.editor_input_retain(shown)
		}, save_release)
	}, save_release)
	return result
}

// `ask`: whether newer changes of the file need a question.
@(private = "file")
save_to :: proc(s: ^Search_Editor, target: base.Uri, ask: bool) -> ^base.Promise(^wb.Editor_Input) {
	if s.model == nil || s.is_saving_now {
		// Nothing was loaded, so nothing has changed; or the other save goes on
		shown := wb.editor_input_retain(s) if s.model == nil else nil
		return base.promise_resolved(shown, proc(i: ^wb.Editor_Input) {wb.editor_input_release(i)})
	}
	op := save_create(s)
	result := base.promise_retain(op.promise)
	op.uri = base.uri_clone(target, heap())
	if ask && s.file_changed {
		dialog := s.w.services.dialog
		asked := dialog.confirm(dialog.data, {
			base_options = {type = .Warning, message = fmt.tprintf("'%s' has changed since the search editor was opened. Do you want to overwrite it?", base.resources_basename(target))},
			primary_button = "&&Overwrite",
		})
		defer base.promise_release(asked)
		_ = wb.sh_then(asked, op, proc(data: rawptr, answer: platform.Confirmation_Result, err: base.Error) {
			op := cast(^Save)data
			if err != nil || !answer.confirmed || op.editor.model == nil || is_window_gone(op.editor) do return
			op.refs += 1
			write(op)
		}, save_release)
		return result
	}
	write(op)
	return result
}

// Uses up a reference.
@(private = "file")
write :: proc(op: ^Save) {
	s := op.editor
	s.is_saving_now = true
	op.text = strings.clone(whole_text(s), heap())
	op.version = ec.text_model_get_alternative_version_id(s.model)
	files := wb.editors_of(s.w).files
	is_new := s.file == nil || !base.resources_is_equal(op.uri, s.uri)
	exists := op.uri.scheme == "file" && os.exists(base.uri_fs_path(op.uri, context.temp_allocator))
	// A new file is written by an untitled document, so that a failure leaves nothing behind
	op.file = wb.text_file_acquire(files, op.uri) if !is_new || exists else wb.text_file_create_untitled(files, op.text)
	resolved := wb.text_file_resolve(op.file)
	defer base.promise_release(resolved)
	_ = wb.sh_then(resolved, op, proc(data: rawptr, f: ^wb.Text_File, err: base.Error) {
		op := cast(^Save)data
		s := op.editor
		if is_window_gone(s) do return
		if err != nil || f == nil || f.model == nil {
			wb.sh_report(s.w, base.error_format(.Error, "Failed to save '%s': %s", base.resources_basename(op.uri), base.get_error_message(err) if err != nil else "it cannot be opened as text", allocator = context.temp_allocator))
			return
		}
		op.refs += 1
		if f.kind == .Untitled {
			saved := wb.text_file_save_as(f, op.uri)
			defer base.promise_release(saved)
			_ = wb.sh_then(saved, op, proc(data: rawptr, place: Maybe(base.Uri), _: base.Error) {
				op := cast(^Save)data
				if op.file.dirty do wb.text_file_soft_revert(op.file) // the text is still in the editor
				if place != nil do saved_as(op)
			}, save_release)
			return
		}
		ec.model_service_update_model(s.w.editor_services.models, f.model, base.string_to_utf16(op.text, context.temp_allocator))
		saved := wb.text_file_save(f, {force = true, skip_participants = true})
		defer base.promise_release(saved)
		_ = wb.sh_then(saved, op, proc(data: rawptr, ok: bool, _: base.Error) {
			op := cast(^Save)data
			if !ok do return
			if op.editor.file != op.file {
				saved_as(op)
				return
			}
			if op.editor.model != nil && ec.text_model_get_alternative_version_id(op.editor.model) == op.version do set_dirty(op.editor, false)
			op.result = wb.editor_input_retain(op.editor)
		}, save_release)
	}, save_release)
}

// The editor of the new file takes the place of the old one.
@(private = "file")
saved_as :: proc(op: ^Save) {
	s := op.editor
	if is_window_gone(s) do return
	set_dirty(s, false)
	op.result = input_create(s.w, op.uri)
}

// Matches in the document ---------------------------------------------------------------------------------------------

@(private = "file")
forget_marks :: proc(s: ^Search_Editor) {
	if s.model != nil {
		if len(s.marks) > 0 do ec.text_model_delta_decorations(s.model, s.marks, nil, allocator = context.temp_allocator)
		if len(s.path_marks) > 0 do ec.text_model_delta_decorations(s.model, s.path_marks, nil, allocator = context.temp_allocator)
	}
	free_marks(&s.marks)
	free_marks(&s.path_marks)
	delete(s.first_marks, heap())
	s.first_marks = nil
}

@(private = "file")
free_marks :: proc(marks: ^[]string) {
	for id in marks^ do delete(id, heap())
	delete(marks^, heap())
	marks^ = nil
}

@(private = "file")
decorate :: proc(model: ^ec.Text_Model, ranges: []ec.Range, options: ^ec.Model_Decoration_Options) -> []string {
	if len(ranges) == 0 do return nil
	list := make([]ec.Model_Delta_Decoration, len(ranges), context.temp_allocator)
	for r, i in ranges do list[i] = {r, options}
	ids := ec.text_model_delta_decorations(model, nil, list, allocator = context.temp_allocator)
	out := make([]string, len(ids), heap())
	for id, i in ids do out[i] = strings.clone(id, heap())
	return out
}

@(private = "file")
set_marks :: proc(s: ^Search_Editor, matches: []Document_Match) {
	if match_decoration == nil {
		h := heap()
		ruler := new_clone(ec.Model_Decoration_Overview_Ruler_Options{color = platform.theme_color_from_id(platform.OVERVIEW_RULER_FIND_MATCH_FOREGROUND), position = .Center}, h)
		match_decoration = ec.model_decoration_options_register({description = "search-editor-find-match", stickiness = .Never_Grows_When_Typing_At_Edges, class_name = "searchEditorFindMatch", overview_ruler = ruler})
		path_decoration = ec.model_decoration_options_register({description = "search-editor-path", stickiness = .Never_Grows_When_Typing_At_Edges, inline_class_name = "searchEditorPath"})
	}
	forget_marks(s)
	ranges := make([]ec.Range, len(matches), context.temp_allocator)
	for m, i in matches do ranges[i] = m.range
	s.marks = decorate(s.model, ranges, match_decoration)
	firsts := make([dynamic]string, heap())
	for m, i in matches do if !m.is_rest && i < len(s.marks) do append(&firsts, s.marks[i])
	shrink(&firsts)
	s.first_marks = firsts[:]
	paths := make([dynamic]ec.Range, context.temp_allocator)
	for line in 1 ..= ec.text_model_get_line_count(s.model) {
		content := ec.text_model_get_line_content(s.model, line)
		if units := base.text_units(content); len(units) > 1 && units[0] != ' ' && units[len(units) - 1] == ':' do append(&paths, ec.Range{line, 1, line, len(units) + 1})
	}
	s.path_marks = decorate(s.model, paths[:], path_decoration)
}

@(private = "file")
Mark_Job :: struct {
	pattern:  ^Compiled_Pattern, // retained
	text:     string, // the lines of matches, owned
	lines:    []int, // where they are in the document; owned
	prefixes: []int,
	cancel:   bool,
}

// For a text that did not come from a search: looks for the matches in its lines.
@(private = "file")
mark_again :: proc(s: ^Search_Editor) {
	set_marks(s, nil)
	if s.state.query == "" do return
	pattern, error := pattern_compile({text = s.state.query, is_regex = s.state.is_regex, match_case = s.state.match_case, whole_word = s.state.whole_word})
	if error != "" do return
	h := heap()
	text := strings.builder_make(h)
	lines, prefixes := make([dynamic]int, h), make([dynamic]int, h)
	for number in 1 ..= ec.text_model_get_line_count(s.model) {
		line := base.utf16_to_string(ec.text_model_get_line_content(s.model, number), context.temp_allocator)
		_, prefix, ok := parse_result_line(line)
		if !ok || !strings.has_prefix(strings.trim_left(strings.trim_left(line, " "), "0123456789"), ":") do continue
		append(&lines, number)
		append(&prefixes, prefix)
		strings.write_string(&text, line[prefix:])
		strings.write_byte(&text, '\n')
	}
	job := new(Mark_Job, h)
	job.pattern, job.text, job.lines, job.prefixes = pattern, strings.to_string(text), lines[:], prefixes[:]
	found := base.promise_from_job(job, proc(data: rawptr, _: ^base.Job) -> ([]Document_Match, base.Error) {
		job := cast(^Mark_Job)data
		Collect :: struct {
			job: ^Mark_Job,
			out: [dynamic]Document_Match,
		}
		c := Collect{job, make([dynamic]Document_Match, heap())}
		scanner: Scanner
		scanner_init(&scanner, job.pattern, nil)
		defer scanner_destroy(&scanner)
		scan_text(&scanner, transmute([]u8)job.text, {context_lines = -1, data = &c, on_match = proc(data: rawptr, m: Found_Match) {
			c := cast(^Collect)data
			at := m.range.start_line_number - 1
			if m.range.end_line_number != m.range.start_line_number || at >= len(c.job.lines) || len(c.out) >= DEFAULT_MAX_RESULTS do return
			line, prefix := c.job.lines[at], c.job.prefixes[at]
			append(&c.out, Document_Match{{line, prefix + m.range.start_column, line, prefix + m.range.end_column}, false})
		}})
		shrink(&c.out)
		return c.out[:], nil
	}, proc(data: rawptr) {
		job := cast(^Mark_Job)data
		pattern_release(job.pattern)
		delete(job.text, heap())
		delete(job.lines, heap())
		delete(job.prefixes, heap())
		free(job, heap())
	}, nil, proc(matches: []Document_Match) {delete(matches, heap())})
	defer base.promise_release(found)
	Marking :: struct {
		editor:  ^Search_Editor, // a reference
		version: int,
	}
	m := new_clone(Marking{cast(^Search_Editor)wb.editor_input_retain(s), ec.text_model_get_version_id(s.model)}, h)
	_ = wb.sh_then(found, m, proc(data: rawptr, matches: []Document_Match, err: base.Error) {
		m := cast(^Marking)data
		if err == nil && m.editor.model != nil && ec.text_model_get_version_id(m.editor.model) == m.version do set_marks(m.editor, matches)
	}, proc(data: rawptr) {
		m := cast(^Marking)data
		wb.editor_input_release(m.editor)
		free(m, heap())
	})
}

// Searching -----------------------------------------------------------------------------------------------------------

@(private = "file")
stop_search :: proc(s: ^Search_Editor) {
	run_cancel(s.run)
	s.run = nil
	for f in s.found do file_matches_destroy(f)
	delete(s.found)
	s.found = make([dynamic]^File_Matches, heap())
}

@(private = "file")
start_search :: proc(s: ^Search_Editor) {
	stop_search(s)
	s.needs_search = false
	wb.sh_assign(&s.error, "")
	defer if s.pane != nil do pane_update_message(s.pane)
	if s.model == nil do make_model(s, "")
	if s.state.query == "" {
		forget_marks(s)
		set_text(s, "")
		set_name(s, "")
		return
	}
	request := Search_Request {
		pattern = {text = s.state.query, is_regex = s.state.is_regex, match_case = s.state.match_case, whole_word = s.state.whole_word},
		include = s.state.include, exclude = s.state.exclude, ignore_exclude_settings = s.state.ignore_exclude_settings,
		only_open_editors = s.state.only_open_editors, context_lines = s.state.context_lines,
	}
	query, error := query_create(s.w, request)
	if error != "" {
		pattern, about_query := pattern_compile(request.pattern)
		pattern_release(pattern)
		s.error_is_about_paths = about_query == ""
		wb.sh_assign(&s.error, error)
		return
	}
	s.run = run_start(query, {s, proc(data: rawptr, files: []^File_Matches) {
		append(&(cast(^Search_Editor)data).found, ..files)
	}, on_done})
}

@(private = "file")
on_done :: proc(data: rawptr, outcome: Search_Outcome) {
	s := cast(^Search_Editor)data
	s.run = nil
	slice.sort_by(s.found[:], proc(a, b: ^File_Matches) -> bool {return compare_whole_paths(a.path, b.path) < 0})
	arena: runtime.Arena
	arena.backing_allocator = heap()
	defer runtime.arena_destroy(&arena)
	a := runtime.arena_allocator(&arena)
	files := make([dynamic]Document_File, a)
	for f in s.found do if len(f.matches) > 0 do append(&files, document_file_from_search(f, a))
	show_document(s, document_build(s.w, files[:], outcome, a))
	stop_search(s)
	if s.pane != nil do pane_update_message(s.pane)
}

// Folder by folder like the tree, the folders of a folder before its files.
@(private = "file")
compare_whole_paths :: proc(a, b: string) -> int {
	x, y := a, b
	for {
		i, j := strings.index_byte(x, '/'), strings.index_byte(y, '/')
		if (i < 0) != (j < 0) do return 1 if i < 0 else -1
		left, right := x if i < 0 else x[:i], y if j < 0 else y[:j]
		if left != right {
			if c := base.compare_file_names(left, right); c != 0 do return c
			return base.compare(left, right)
		}
		if i < 0 do return 0
		x, y = x[i + 1:], y[j + 1:]
	}
}

@(private = "file")
show_document :: proc(s: ^Search_Editor, document: Search_Document) {
	forget_marks(s)
	if s.model == nil do make_model(s, document.text)
	else do set_text(s, document.text)
	set_marks(s, document.matches)
	set_name(s, s.state.query)
	set_dirty(s, true)
	if s.pane != nil && !eb.code_editor_has_text_focus(s.pane.editor) {
		eb.code_editor_set_selection(s.pane.editor, ec.selection_create(1, 1, 1, 1))
	}
}

// The pane ------------------------------------------------------------------------------------------------------------

@(private = "file")
pane_procs := wb.Editor_Pane_Procs {
	set_input = pane_set_input,
	set_options = proc(pane: ^wb.Editor_Pane, options: ^platform.Text_Editor_Options) {
		if options != nil do select(cast(^Search_Editor_Pane)pane, options)
	},
	clear_input = proc(pane: ^wb.Editor_Pane) {pane_let_go(cast(^Search_Editor_Pane)pane)},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		p := cast(^Search_Editor_Pane)pane
		p.width, p.height = width, height
		pane_layout(p)
	},
	focus = proc(pane: ^wb.Editor_Pane) {
		p := cast(^Search_Editor_Pane)pane
		if p.shown != nil && p.shown.model != nil && ec.text_model_get_line_count(p.shown.model) > 1 do eb.code_editor_focus(p.editor)
		else do search_widget_focus(p.widget)
	},
	set_visible = proc(pane: ^wb.Editor_Pane, visible: bool) {
		p := cast(^Search_Editor_Pane)pane
		if visible do eb.code_editor_on_visible(p.editor)
		else do eb.code_editor_on_hide(p.editor)
	},
	get_code_editor = proc(pane: ^wb.Editor_Pane) -> ^eb.Code_Editor {return (cast(^Search_Editor_Pane)pane).editor},
	get_selection = proc(pane: ^wb.Editor_Pane) -> Maybe(platform.Text_Editor_Selection) {
		s, ok := eb.code_editor_get_selection((cast(^Search_Editor_Pane)pane).editor).?
		if !ok do return nil
		return platform.Text_Editor_Selection{s.start_line_number, s.start_column, s.end_line_number, s.end_column}
	},
	destroy = proc(pane: ^wb.Editor_Pane) {
		p := cast(^Search_Editor_Pane)pane
		pane_let_go(p)
		base.store_destroy(&p.store)
		search_widget_save_history(p.widget)
		search_widget_destroy(p.widget)
		eb.code_editor_destroy(p.editor)
		platform.context_key_service_destroy(p.keys)
		base.emitter_destroy(&p.on_did_change_selection)
		base.emitter_destroy(&p.on_did_change_control)
		base.emitter_destroy(&p.on_did_focus)
		wb.sh_release(&p.element)
		free(p, heap())
	},
}

@(private)
search_editor_pane_create :: proc(_: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
	h := heap()
	p := new(Search_Editor_Pane, h)
	p.w, p.procs = w, &pane_procs
	p.store.items.allocator = h
	p.minimum_height = 120
	p.element = wb.sh_element(w.doc, "search-editor")
	outer := wb.editors_of(w).creating_keys
	p.keys = platform.context_key_service_create_scoped(outer if outer != nil else w.services.context_keys, p.element)
	platform.context_key_set(platform.context_key_service_create_key(p.keys, "inSearchEditor", true), true)
	p.widget = search_widget_create(w, p.element, p.keys, {is_editor = true}, p)
	p.widget.on_search = proc(data: rawptr, typing: bool) {pane_search(cast(^Search_Editor_Pane)data)}
	p.widget.on_cancel = proc(data: rawptr) {
		p := cast(^Search_Editor_Pane)data
		if p.shown == nil || p.shown.run == nil do return
		stop_search(p.shown)
		pane_update_message(p)
	}
	p.widget.on_layout = proc(data: rawptr) {pane_layout(cast(^Search_Editor_Pane)data)}
	search_widget_load_history(p.widget)
	base.store_add(&p.store, base.subscribe(&w.services.storage.on_will_save_state, p, proc(data: rawptr, _: platform.Will_Save_State_Reason) {
		search_widget_save_history((cast(^Search_Editor_Pane)data).widget)
	}))
	p.message = wb.sh_append(p.element, "search-editor-message")
	dom.set_attribute(p.message, "role", "status")
	p.host = wb.sh_append(p.element, "search-results")

	options := eb.Editor_Construction_Options{options = editor_options(p)}
	p.editor = eb.code_editor_create(w.services, p.host, &options, {context_keys = p.keys})
	base.store_add(&p.store, base.subscribe(eb.code_editor_on_did_focus_editor_widget(p.editor), p, proc(data: rawptr, _: struct{}) {
		base.fire(&(cast(^Search_Editor_Pane)data).on_did_focus, struct{}{})
	}))
	wb.sh_listen(&p.store, p.widget.element, .Focusin, p, proc(data: rawptr, _: ^dom.Event) {base.fire(&(cast(^Search_Editor_Pane)data).on_did_focus, struct{}{})})
	base.store_add(&p.store, base.subscribe(&p.editor.on_did_change_cursor_position, p, proc(data: rawptr, e: ec.Cursor_Position_Changed_Event) {
		if e.reason != .Content_Flush do base.fire(&(cast(^Search_Editor_Pane)data).on_did_change_selection, struct{}{})
	}))
	base.store_add(&p.store, base.subscribe(&p.editor.on_mouse_up, p, proc(data: rawptr, e: eb.Editor_Mouse_Event) {
		p := cast(^Search_Editor_Pane)data
		position, ok := e.target.position.?
		if !ok || p.shown == nil do return
		if e.event.detail == 2 && e.target.type == .Content_Text {
			switch wb.sh_string(p.w, "search.searchEditor.doubleClickBehaviour", "goToLocation") {
			case "goToLocation": search_editor_go_to(p.shown, position, false)
			case "openLocationToSide": search_editor_go_to(p.shown, position, true)
			}
		} else if e.event.detail == 1 && e.event.meta_key && e.event.left_button {
			search_editor_go_to(p.shown, position, e.event.alt_key)
		}
	}))
	base.store_add(&p.store, base.subscribe(&w.services.configuration.on_did_change_configuration, p, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		p := cast(^Search_Editor_Pane)data
		if !wb.sh_affects(e, "editor") do return
		changed := editor_options(p)
		eb.code_editor_update_options(p.editor, &changed)
	}))
	return p
}

// Borrowed until the next call.
@(private = "file")
editor_options :: proc(p: ^Search_Editor_Pane) -> (options: ec.Editor_Options) {
	if object, ok := platform.configuration_service_get_value(p.w.services.configuration, "editor", {}).(^base.Js_Object); ok do options = ec.editor_options_from_object(object)
	options.values[.Line_Numbers] = "off"
	options.values[.Aria_Label] = "Search results"
	return
}

@(private = "file")
pane_layout :: proc(p: ^Search_Editor_Pane) {
	if p.width <= 0 || p.height <= 0 || p.editor == nil do return
	search_widget_layout(p.widget)
	above := dom.offset_height(p.widget.element) + dom.offset_height(p.message)
	eb.code_editor_layout(p.editor, ec.Dimension{p.width, max(0, p.height - above)})
}

@(private = "file")
pane_let_go :: proc(p: ^Search_Editor_Pane) {
	s := p.shown
	if s == nil do return
	p.shown = nil
	pane_keep_state(p, s)
	if s.pane == p do s.pane = nil
	eb.code_editor_set_model(p.editor, nil)
	wb.editor_input_release(s)
}

@(private = "file")
pane_keep_state :: proc(p: ^Search_Editor_Pane, s: ^Search_Editor) {
	set_state(s, search_widget_state(p.widget))
}

@(private = "file")
pane_show_state :: proc(p: ^Search_Editor_Pane) {
	search_widget_set_state(p.widget, p.shown.state)
	pane_update_message(p)
}

@(private = "file")
pane_update_message :: proc(p: ^Search_Editor_Pane) {
	s := p.shown
	if s == nil do return
	search_widget_set_error(p.widget, s.error, s.error_is_about_paths)
	text := "Searching..." if s.run != nil else ""
	dom.set_text_utf8(p.message, text)
	wb.sh_show(p.message, text != "")
	pane_layout(p)
}

@(private = "file")
pane_search :: proc(p: ^Search_Editor_Pane) {
	if p.shown == nil do return
	pane_keep_state(p, p.shown)
	start_search(p.shown)
}

@(private = "file")
Showing :: struct {
	pane:        ^Search_Editor_Pane, // valid while the token is not cancelled
	input:       ^Search_Editor, // a reference
	token:       base.Cancellation_Token,
	promise:     ^base.Promise(struct{}),
	has_options: bool,
	options:     platform.Text_Editor_Options, // only the selection
	is_done:     bool,
}

@(private = "file")
pane_set_input :: proc(pane: ^wb.Editor_Pane, input: ^wb.Editor_Input, options: ^platform.Text_Editor_Options, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
	p, s := cast(^Search_Editor_Pane)pane, cast(^Search_Editor)input
	if s.file == nil || s.model != nil {
		if s.model == nil do make_model(s, "")
		pane_attach(p, s)
		if options != nil do select(p, options)
		return base.promise_resolved(struct{}{})
	}
	c := new(Showing, heap())
	c^ = {pane = p, input = cast(^Search_Editor)wb.editor_input_retain(input), promise = base.promise_create(struct{})}
	if token != nil do c.token = base.cancellation_token_retain(token)
	if options != nil do c.has_options, c.options = true, {selection = options.selection, selection_reveal_type = options.selection_reveal_type}
	result := base.promise_retain(c.promise)
	resolved := wb.text_file_resolve(s.file)
	defer base.promise_release(resolved)
	_ = wb.sh_then(resolved, c, proc(data: rawptr, f: ^wb.Text_File, err: base.Error) {
		c := cast(^Showing)data
		if c.token != nil && base.cancellation_token_is_cancellation_requested(c.token) do return
		if err != nil || f.model == nil {
			if err != nil {
				c.is_done = true
				base.promise_reject(c.promise, err)
			}
			return
		}
		if c.input.model == nil do take_file_text(c.input)
		watch_file(c.input)
		pane_attach(c.pane, c.input)
		if c.has_options do select(c.pane, &c.options)
		c.is_done = true
		base.promise_resolve(c.promise, struct{}{})
	}, proc(data: rawptr) {
		c := cast(^Showing)data
		if !c.is_done do base.promise_reject(c.promise, base.cancellation_error())
		base.promise_release(c.promise)
		if c.token != nil do base.cancellation_token_release(c.token)
		wb.editor_input_release(c.input)
		free(c, heap())
	})
	return result
}

@(private = "file")
pane_attach :: proc(p: ^Search_Editor_Pane, s: ^Search_Editor) {
	if p.shown != s {
		pane_let_go(p)
		if s.pane != nil do pane_let_go(s.pane)
		p.shown = cast(^Search_Editor)wb.editor_input_retain(s)
		s.pane = p
		eb.code_editor_set_model(p.editor, s.model)
	}
	if f := feature_of(p.w); f != nil do f.last_editor = s
	pane_show_state(p)
	if s.needs_search do start_search(s)
}

@(private = "file")
select :: proc(p: ^Search_Editor_Pane, options: ^platform.Text_Editor_Options) {
	s, ok := options.selection.?
	model := eb.code_editor_get_model(p.editor)
	if !ok || model == nil do return
	start := ec.text_model_validate_position(model, {max(1, s.start_line_number), max(1, s.start_column)})
	end := ec.text_model_validate_position(model, {s.end_line_number.? or_else start.line_number, s.end_column.? or_else start.column})
	eb.code_editor_set_selection(p.editor, ec.selection_create(start.line_number, start.column, end.line_number, end.column))
	eb.code_editor_reveal_range_in_center_if_outside_viewport(p.editor, ec.range_create(start.line_number, start.column, end.line_number, end.column), .Immediate)
}

// For commands --------------------------------------------------------------------------------------------------------

@(private)
search_editor_open :: proc(w: ^wb.Workbench, state: Widget_State, search: bool, target: wb.Open_Editor_Target) {
	s := input_create(w)
	defer wb.editor_input_release(s)
	set_state(s, state)
	s.needs_search = search && state.query != ""
	open_input(s, target, !s.needs_search)
}

@(private = "file")
open_input :: proc(s: ^Search_Editor, target: wb.Open_Editor_Target, focus_query: bool) {
	Opening :: struct {
		editor: ^Search_Editor, // a reference
		query:  bool,
	}
	o := new_clone(Opening{cast(^Search_Editor)wb.editor_input_retain(s), focus_query}, heap())
	opened := s.w.editors.open_input(s.w.editors.data, s, {pinned = true}, target)
	defer base.promise_release(opened)
	_ = wb.sh_then(opened, o, proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		o := cast(^Opening)data
		if err == nil && o.query && o.editor.pane != nil do search_widget_focus(o.editor.pane.widget)
	}, proc(data: rawptr) {
		o := cast(^Opening)data
		wb.editor_input_release(o.editor)
		free(o, heap())
	})
}

// The results of the view as a document.
@(private)
search_editor_open_results :: proc(w: ^wb.Workbench, state: Widget_State, results: ^Search_Results, files: []^Result_File, outcome: Search_Outcome) {
	arena: runtime.Arena
	arena.backing_allocator = heap()
	defer runtime.arena_destroy(&arena)
	a := runtime.arena_allocator(&arena)
	list := make([]Document_File, len(files), a)
	for f, i in files do list[i] = document_file_from_results(f, a)
	s := input_create(w)
	defer wb.editor_input_release(s)
	set_state(s, state)
	show_document(s, document_build(w, list, outcome, a))
	open_input(s, .Active_Group, false)
}

@(private)
search_editor_run :: proc(s: ^Search_Editor) {
	if s.pane != nil {
		search_widget_remember(s.pane.widget)
		pane_search(s.pane)
	} else do start_search(s)
}

// Changes the boxes and searches.
@(private)
search_editor_set_state :: proc(s: ^Search_Editor, state: Widget_State, search: bool) {
	set_state(s, state)
	if s.pane != nil do search_widget_set_state(s.pane.widget, state)
	if search do start_search(s)
}

@(private)
search_editor_state :: proc(s: ^Search_Editor) -> Widget_State {
	return search_widget_state(s.pane.widget) if s.pane != nil else s.state
}

@(private)
search_editor_go_to :: proc(s: ^Search_Editor, position: ec.Position, to_side: bool) {
	if s.model == nil do return
	uri, target, ok := document_target(s.w, s.model, position)
	if !ok do return
	options := platform.Text_Editor_Options{selection_reveal_type = .Center_If_Outside_Viewport}
	if at, has := target.?; has do options.selection = platform.Text_Editor_Selection{start_line_number = at.line_number, start_column = at.column}
	opened := s.w.editors.open(s.w.editors.data, {resource = uri, options = options}, .Side_Group if to_side else .Active_Group)
	if opened == nil do return
	defer base.promise_release(opened)
	_ = wb.sh_then(opened, new_clone(s.w.id, heap()), proc(data: rawptr, _: ^wb.Editor_Pane, err: base.Error) {
		w := wb.application_get_window((cast(^int)data)^)
		if err != nil && w != nil && !base.is_cancellation_error(err) do wb.sh_report(w, err)
	}, proc(data: rawptr) {free(data, heap())})
}

@(private)
search_editor_go_to_cursor :: proc(s: ^Search_Editor, to_side: bool) {
	if s.pane == nil do return
	if position, ok := eb.code_editor_get_position(s.pane.editor).?; ok do search_editor_go_to(s, position, to_side)
}

// Selects the match after or before the cursor.
@(private)
search_editor_step :: proc(s: ^Search_Editor, forward: bool) {
	if s.pane == nil || s.model == nil || len(s.first_marks) == 0 do return
	selection := eb.code_editor_get_selection(s.pane.editor).? or_else {}
	from := ec.range_get_start_position(selection.range)
	best, edge: Maybe(ec.Range)
	for id in s.first_marks {
		r, ok := ec.text_model_get_decoration_range(s.model, id)
		if !ok do continue
		at := ec.range_get_start_position(r)
		if forward {
			if edge == nil do edge = r
			if best == nil && ec.position_compare(at, from) > 0 do best = r
		} else {
			edge = r
			if ec.position_compare(at, from) < 0 do best = r
		}
	}
	r, ok := best.?
	if !ok do r, ok = edge.?
	if !ok do return
	eb.code_editor_set_selection(s.pane.editor, ec.selection_create(r.start_line_number, r.start_column, r.end_line_number, r.end_column))
	eb.code_editor_reveal_range_in_center_if_outside_viewport(s.pane.editor, r)
	eb.code_editor_focus(s.pane.editor)
}

@(private)
search_editor_select_all :: proc(s: ^Search_Editor) {
	if s.pane == nil || s.model == nil do return
	list := make([dynamic]ec.Selection, context.temp_allocator)
	for id in s.marks do if r, ok := ec.text_model_get_decoration_range(s.model, id); ok do append(&list, ec.selection_create(r.start_line_number, r.start_column, r.end_line_number, r.end_column))
	if len(list) == 0 do return
	eb.code_editor_set_selections(s.pane.editor, list[:])
	eb.code_editor_focus(s.pane.editor)
}

// Removes the file at the cursor with its results.
@(private)
search_editor_delete_file :: proc(s: ^Search_Editor) {
	if s.pane == nil || s.model == nil do return
	position, ok := eb.code_editor_get_position(s.pane.editor).?
	if !ok do return
	is_path :: proc(s: ^Search_Editor, line: int) -> bool {
		return is_path_line(base.utf16_to_string(ec.text_model_get_line_content(s.model, line), context.temp_allocator))
	}
	first := position.line_number
	for first >= 1 && !is_path(s, first) do first -= 1
	if first < 1 do return
	count := ec.text_model_get_line_count(s.model)
	last := first + 1
	for last <= count && !is_path(s, last) do last += 1
	range := ec.Range{first, 1, last, 1}
	if last > count do range = ec.text_model_validate_range(s.model, {first, 1, count, max(int) / 2})
	edits := [1]ec.Identified_Single_Edit_Operation{{operation = {range = range}}}
	eb.code_editor_push_undo_stop(s.pane.editor)
	eb.code_editor_execute_edits(s.pane.editor, "deleteFileResults", edits[:])
	eb.code_editor_push_undo_stop(s.pane.editor)
}

// Registration --------------------------------------------------------------------------------------------------------

@(private)
register_search_editor :: proc() {
	wb.register_editor_pane({id = SEARCH_EDITOR_PANE, name = "Search Editor", input_types = {SEARCH_EDITOR_INPUT}, create = search_editor_pane_create})
	wb.register_editor_opener({
		id = "searchEditor", label = "Search Editor", pattern = "*" + SEARCH_EDITOR_EXTENSION, priority = .Default,
		create_input = proc(_: rawptr, w: ^wb.Workbench, untyped: platform.Untyped_Editor_Input) -> ^wb.Editor_Input {
			resource, ok := untyped.resource.?
			if !ok || resource.scheme != "file" || !wb.text_files_can_open(wb.editors_of(w).files, resource) do return nil
			return input_create(w, resource)
		},
	})
	wb.register_editor_serializer({
		type_id = SEARCH_EDITOR_INPUT,
		serialize = proc(_: rawptr, w: ^wb.Workbench, input: ^wb.Editor_Input, allocator := context.allocator) -> (text: string, ok: bool) {
			s := cast(^Search_Editor)input
			o := base.js_object_create(context.temp_allocator)
			base.js_object_set(o, "resource", base.uri_to_string(s.uri, false, context.temp_allocator))
			if s.file == nil {
				state := search_editor_state(s)
				if state.query == "" && (s.model == nil || ec.text_model_get_line_count(s.model) <= 1) do return
				widget_state_to_js(o, state)
				if s.model != nil && ec.text_model_get_value_length(s.model) <= MAX_KEPT_TEXT {
					base.js_object_set(o, "text", base.utf16_to_string(ec.text_model_get_value(s.model, .LF, false, context.temp_allocator), context.temp_allocator))
				}
			}
			return base.js_value_stringify(o, false, allocator), true
		},
		deserialize = proc(_: rawptr, w: ^wb.Workbench, text: string) -> ^wb.Editor_Input {
			o, ok := base.json_parse(text, allocator = context.temp_allocator).(^base.Js_Object)
			if !ok || o == nil do return nil
			address := base.js_object_get(o, "resource").(string) or_else ""
			if address == "" do return nil
			uri := base.uri_parse(address, allocator = context.temp_allocator)
			if uri.scheme != SCHEME {
				return input_create(w, uri) if wb.text_files_can_open(wb.editors_of(w).files, uri) else nil
			}
			s := input_create(w, uri)
			set_state(s, widget_state_from_js(o, {}))
			set_name(s, s.state.query)
			// The model waits until the editor shows: another input may still have this uri
			if body, has := base.js_object_get(o, "text").(string); has {
				make_model(s, body)
				mark_again(s)
			} else do s.needs_search = s.state.query != ""
			return s
		},
	})
}
