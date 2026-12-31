// Written for Hypercode; behaviour follows vscode/extensions/git/src/commands.ts and the merge-conflict extension of vscode (MIT)
// Resolves the conflicts of a file in place: every conflict shows both sides with buttons to accept one or both. The choices are edits
// of the document, so they can be undone and are saved like all others. Completing the merge saves and stages the file.
package wb_scm

import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:diffs"
import "hc:dom"
import ec "hc:editor_common"
import "hc:patches"
import "hc:platform"
import wb "hc:workbench"

@(private)
MERGE_INPUT_ID :: "workbench.editors.gitMerge"

@(private)
Merge_Input :: struct {
	using input: wb.Editor_Input, // first
	repo:        ^Repository, // a reference
	path:        string, // owned, relative
	uri:         base.Uri, // owned
	file:        ^wb.Text_File, // a reference
	dirty:       base.Disposable,
}

@(private = "file")
input_procs := wb.Editor_Input_Procs {
	get_name = proc(input: ^wb.Editor_Input, allocator := context.allocator) -> string {
		name, _ := split_path((cast(^Merge_Input)input).path)
		return fmt.aprintf("%s (Merge)", name, allocator = allocator)
	},
	get_description = proc(input: ^wb.Editor_Input, _: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {
		_, folder := split_path((cast(^Merge_Input)input).path)
		return strings.clone(folder, allocator)
	},
	get_title = proc(input: ^wb.Editor_Input, _: wb.Editor_Title_Verbosity, allocator := context.allocator) -> string {
		i := cast(^Merge_Input)input
		return strings.clone(repository_absolute(i.repo, i.path), allocator)
	},
	get_icon = proc(_: ^wb.Editor_Input) -> base.Theme_Icon {return {id = "git-merge"}},
	is_dirty = proc(input: ^wb.Editor_Input) -> bool {return (cast(^Merge_Input)input).file.dirty},
	is_saving = proc(input: ^wb.Editor_Input) -> bool {return (cast(^Merge_Input)input).file.save != nil},
	save = proc(input: ^wb.Editor_Input, options: wb.Editor_Save_Options) -> ^base.Promise(^wb.Editor_Input) {
		Save :: struct {
			input:   ^wb.Editor_Input,
			promise: ^base.Promise(^wb.Editor_Input),
		}
		a := wb.sh_new(Save)
		a.input, a.promise = wb.editor_input_retain(input), base.promise_create(^wb.Editor_Input)
		result := base.promise_retain(a.promise)
		saved := wb.text_file_save((cast(^Merge_Input)input).file, options)
		_ = wb.sh_then(saved, a, proc(data: rawptr, ok: bool, err: base.Error) {
			saving := cast(^Save)data
			base.promise_resolve(saving.promise, saving.input if ok && err == nil else nil)
		}, proc(data: rawptr) {
			saving := cast(^Save)data
			base.promise_release(saving.promise)
			wb.editor_input_release(saving.input)
			free(saving, wb.sh_heap())
		})
		base.promise_release(saved)
		return result
	},
	revert = proc(input: ^wb.Editor_Input, options: wb.Editor_Revert_Options) -> ^base.Promise(struct{}) {
		done := base.promise_create(struct{})
		result := base.promise_retain(done)
		reverted := wb.text_file_revert((cast(^Merge_Input)input).file, options)
		_ = wb.sh_then(reverted, done, proc(data: rawptr, _: bool, err: base.Error) {
			promise := cast(^base.Promise(struct{}))data
			if err != nil do base.promise_reject(promise, err)
			else do base.promise_resolve(promise, struct{}{})
		}, proc(data: rawptr) {base.promise_release(cast(^base.Promise(struct{}))data)})
		base.promise_release(reverted)
		return result
	},
	destroy = proc(input: ^wb.Editor_Input) {
		i := cast(^Merge_Input)input
		base.dispose(&i.dirty)
		wb.text_file_release(i.file)
		base.uri_destroy(i.uri, wb.sh_heap())
		wb.sh_drop(i.path)
		repository_release(i.repo)
		free(i, wb.sh_heap())
	},
}

// `path` is relative to the repository.
merge_open :: proc(s: ^Scm, r: ^Repository, path: string, pinned := true, keep_focus := false) {
	i := wb.sh_new(Merge_Input)
	wb.editor_input_init(i, MERGE_INPUT_ID, &input_procs, {.Requires_Trust})
	i.repo, i.path = repository_retain(r), wb.sh_clone(path)
	i.uri = base.uri_file(repository_absolute(r, path), wb.sh_heap())
	i.resource, i.preferred_resource = i.uri, i.uri
	files := wb.editors_of(s.w).files
	i.file = wb.text_file_acquire(files, i.uri)
	i.dirty = base.subscribe(&files.on_did_change_dirty, i, proc(data: rawptr, f: ^wb.Text_File) {
		input := cast(^Merge_Input)data
		if f == input.file do base.fire(&input.on_did_change_dirty, struct{}{})
	})
	defer wb.editor_input_release(i)
	p := s.w.editors.open_input(s.w.editors.data, i, {pinned = pinned, preserve_focus = keep_focus}, .Active_Group)
	base.promise_release(p)
}

// Puts one side of a conflict in place of the whole file.
@(private)
take_side :: proc(s: ^Scm, r: ^Repository, paths: []string, ours: bool) {
	Take :: struct {
		paths: []string,
		ours:  bool,
	}
	f := action_create(s, r, "Resolving Conflicts", proc(f: ^Flow) {
		a := cast(^Take)f.data
		side := "current" if a.ours else "incoming"
		message := fmt.tprintf("Are you sure you want to use the %s version of \"%s\"?", side, base.posix_basename(a.paths[0])) if len(a.paths) == 1 else fmt.tprintf("Are you sure you want to use the %s version of %d files?", side, len(a.paths))
		detail := fmt.tprintf("The other side, and what was already resolved by hand, will be lost in:\n%s", name_list(a.paths))
		if !flow_confirm(f, message, detail, "&&Use This Version") || !flow_hold(f, .Write) do return
		if !flow_check(f, flow_git(f, {paths = a.paths}, "checkout", "--ours" if a.ours else "--theirs"), "The version was not taken") do return
		flow_check(f, flow_git(f, {paths = a.paths}, "add"), "The files were not staged")
	})
	if f == nil do return
	a := flow_args(f, Take)
	a.paths, a.ours = flow_texts(f, paths), ours
	flow_start(f)
}

// Changes a document with as few edits as possible, as one step of undo.
@(private)
replace_model_text :: proc(model: ^ec.Text_Model, text: string16) {
	old := ec.text_model_get_value(model, .LF, allocator = context.temp_allocator)
	edits, err := patches.minimal_text_edits(old, text, allocator = context.temp_allocator)
	if err != nil {
		edits = make([]patches.Text_Edit, 1, context.temp_allocator)
		edits[0] = {0, len(old), text}
	}
	if len(edits) == 0 do return
	units := transmute([]u16)old
	operations := make([]ec.Identified_Single_Edit_Operation, len(edits), context.temp_allocator)
	at, line, start := 0, 1, 0
	place :: proc(units: []u16, at, line, start: ^int, offset: int) -> (int, int) {
		for at^ < offset {
			if units[at^] == '\n' do line^, start^ = line^ + 1, at^ + 1
			at^ += 1
		}
		return line^, offset - start^ + 1
	}
	for e, i in edits {
		operations[i].range.start_line_number, operations[i].range.start_column = place(units, &at, &line, &start, e.offset)
		operations[i].range.end_line_number, operations[i].range.end_column = place(units, &at, &line, &start, e.offset + e.length)
		operations[i].text = e.text
	}
	ec.text_model_push_stack_element(model)
	delete(ec.text_model_push_edit_operations(model, nil, operations, {}))
	ec.text_model_push_stack_element(model)
}

// ---------------------------------------------------------------------------------------------------------------------
// The pane

@(private = "file")
Merge_Pane :: struct {
	using pane: wb.Editor_Pane, // first
	w:          ^wb.Workbench,
	toolbar:    ^dom.Element,
	summary:    ^dom.Element,
	notice:     ^dom.Element,
	scroller:   ^dom.Element,
	view:       ^diffs.Unresolved_File, // nil without conflicts
	pool:       ^diffs.Worker_Pool_Manager,
	i:          ^Merge_Input, // a reference
	left:       int, // conflicts
	current:    int, // the last one that was scrolled to
	is_editing: bool, // our own edit
	is_batch:   bool,
	content:    base.Disposable, // listener of the text
	timer:      base.Timer,
	store:      base.Disposable_Store,
}

@(private = "file")
pane_procs := wb.Editor_Pane_Procs {
	set_input = set_input,
	clear_input = proc(pane: ^wb.Editor_Pane) {clear_input(cast(^Merge_Pane)pane)},
	layout = proc(pane: ^wb.Editor_Pane, width, height: f64) {
		dom.style_set_px(pane.element, .Width, width)
		dom.style_set_px(pane.element, .Height, height)
	},
	focus = proc(pane: ^wb.Editor_Pane) {dom.focus((cast(^Merge_Pane)pane).scroller, true)},
	destroy = proc(pane: ^wb.Editor_Pane) {
		p := cast(^Merge_Pane)pane
		clear_input(p)
		base.store_destroy(&p.store)
		wb.diff_pool_release()
		pane_done(p)
		wb.sh_free_later(p)
	},
}

@(private)
merge_pane_create :: proc(_: rawptr, w: ^wb.Workbench) -> ^wb.Editor_Pane {
	p := wb.sh_new(Merge_Pane)
	p.w, p.procs = w, &pane_procs
	p.minimum_width, p.minimum_height = 220, 70
	p.store.items.allocator = wb.sh_heap()
	p.pool = wb.diff_pool_retain()
	p.element = wb.sh_element(w.doc, "scm-review scm-merge")
	p.toolbar = wb.sh_append(p.element, "scm-review-toolbar")
	p.summary = wb.sh_append(p.toolbar, "scm-review-summary", "span")
	p.notice = wb.sh_append(p.element, "scm-review-notice")
	p.scroller = wb.sh_append(p.element, "scm-review-files")
	dom.set_attribute(p.scroller, "tabindex", "0")
	wb.sh_listen(&p.store, p.element, .Focusin, p, proc(data: rawptr, _: ^dom.Event) {base.fire(&(cast(^Merge_Pane)data).on_did_focus, struct{}{})})
	wb.sh_listen(&p.store, p.toolbar, .Click, p, on_click)
	wb.sh_listen(&p.store, p.toolbar, .Key_Down, p, proc(data: rawptr, e: ^dom.Event) {
		if e.key == "Enter" || e.key == " " do on_click(data, e)
	})
	wb.sh_listen(&p.store, p.scroller, .Key_Down, p, proc(data: rawptr, e: ^dom.Event) {
		p := cast(^Merge_Pane)data
		if p.i == nil || p.i.file.model == nil || !(e.meta_key || e.ctrl_key) || e.key != "z" && e.key != "Z" do return
		dom.prevent_default(e)
		dom.stop_propagation(e)
		base.promise_release(ec.text_model_redo(p.i.file.model) if e.shift_key else ec.text_model_undo(p.i.file.model))
	})
	base.store_add(&p.store, base.subscribe(&w.services.theme.on_did_color_theme_change, p, proc(data: rawptr, _: ^platform.Color_Theme) {rebuild_soon(cast(^Merge_Pane)data)}))
	return p
}

@(private = "file")
drop_view :: proc(p: ^Merge_Pane) {
	if p.view == nil do return
	diffs.unresolved_file_destroy(p.view)
	p.view = nil
	dom.clear_children(p.scroller)
}

@(private = "file")
clear_input :: proc(p: ^Merge_Pane) {
	wb.sh_clear_timer(&p.timer)
	base.dispose(&p.content)
	drop_view(p)
	if p.i != nil do wb.editor_input_release(p.i)
	p.i = nil
	p.left, p.current = 0, 0
}

@(private = "file")
set_input :: proc(pane: ^wb.Editor_Pane, input: ^wb.Editor_Input, _: ^platform.Text_Editor_Options, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
	Open :: struct {
		pane:    ^Merge_Pane, // valid while the token is not cancelled
		input:   ^wb.Editor_Input,
		token:   base.Cancellation_Token,
		promise: ^base.Promise(struct{}),
	}
	a := wb.sh_new(Open)
	a.pane, a.input, a.promise = cast(^Merge_Pane)pane, wb.editor_input_retain(input), base.promise_create(struct{})
	if token != nil do a.token = base.cancellation_token_retain(token)
	result := base.promise_retain(a.promise)
	resolved := wb.text_file_resolve((cast(^Merge_Input)input).file)
	_ = wb.sh_then(resolved, a, proc(data: rawptr, _: ^wb.Text_File, err: base.Error) {
		opening := cast(^Open)data
		if opening.token != nil && base.cancellation_token_is_cancellation_requested(opening.token) {
			base.promise_reject(opening.promise, base.cancellation_error())
			return
		}
		p := opening.pane
		clear_input(p)
		p.i = cast(^Merge_Input)wb.editor_input_retain(opening.input)
		if err != nil || p.i.file.model == nil {
			show_toolbar(p, false)
			dom.set_text_utf8(p.notice, "This file cannot be shown as text. Use one of the two versions, or resolve the conflict with another program and stage the file.")
			wb.sh_show(p.notice, true)
		} else {
			p.content = base.subscribe(&p.i.file.model.on_did_change_content, p, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
				changed := cast(^Merge_Pane)data
				if !changed.is_editing do rebuild_soon(changed)
			})
			rebuild(p)
		}
		base.promise_resolve(opening.promise, struct{}{})
	}, proc(data: rawptr) {
		opening := cast(^Open)data
		base.promise_release(opening.promise)
		wb.editor_input_release(opening.input)
		if opening.token != nil do base.cancellation_token_release(opening.token)
		free(opening, wb.sh_heap())
	})
	base.promise_release(resolved)
	return result
}

// Not while the view calls us.
@(private = "file")
rebuild_soon :: proc(p: ^Merge_Pane) {
	if p.i == nil || p.i.file.model == nil do return
	base.clear_timeout(p.timer)
	p.timer = base.set_timeout(150, p, proc(data: rawptr) {
		p := cast(^Merge_Pane)data
		p.timer = 0
		if p.i != nil && p.i.file.model != nil do rebuild(p)
	})
}

@(private = "file")
rebuild :: proc(p: ^Merge_Pane) {
	top := dom.scroll_top(p.scroller)
	drop_view(p)
	model := p.i.file.model
	text := ec.text_model_get_value(model, .LF, allocator = context.temp_allocator)
	name, _ := split_path(p.i.path)
	file := diffs.file_contents_create(name, text)
	defer diffs.file_contents_release(file)
	o: diffs.Unresolved_File_Options
	o.data = p
	o.disable_file_header = true
	o.overflow = .Wrap if wb.sh_string(p.w, "editor.wordWrap", "off") != "off" else .Scroll
	o.theme_type = .Light if !platform.is_dark(platform.theme_service_get_color_theme(p.w.services.theme).type) else .Dark
	o.on_merge_conflict_resolve = proc(data: rawptr, file: ^diffs.File_Contents, _: diffs.Merge_Conflict_Action_Payload) {
		pane := cast(^Merge_Pane)data
		if pane.is_batch || pane.i == nil do return
		accept(pane, file.contents)
	}
	p.view = diffs.unresolved_file_create(p.w.doc, o, p.pool)
	diffs.unresolved_file_render(p.view, {base = {container_wrapper = p.scroller}, file = file})
	count(p)
	if p.left == 0 do drop_view(p)
	else do dom.set_scroll_top(p.scroller, top)
	update(p)
}

@(private = "file")
count :: proc(p: ^Merge_Pane) {
	p.left = 0
	if p.view != nil do for action in p.view.computed.actions do if action != nil do p.left += 1
}

// The text after a choice.
@(private = "file")
accept :: proc(p: ^Merge_Pane, text: string16) {
	p.is_editing = true
	replace_model_text(p.i.file.model, text)
	p.is_editing = false
	count(p)
	update(p)
}

@(private = "file")
update :: proc(p: ^Merge_Pane) {
	show_toolbar(p, true)
	dom.set_text_utf8(p.notice, "All conflicts are resolved. Complete the merge to save and stage the file.")
	wb.sh_show(p.notice, p.left == 0)
}

@(private = "file")
show_toolbar :: proc(p: ^Merge_Pane, is_text: bool) {
	for p.toolbar.last != p.summary do dom.remove(p.toolbar.last)
	button :: proc(p: ^Merge_Pane, action, icon, label: string, with_text := true) {
		b := wb.sh_append(p.toolbar, "scm-review-button with-text" if with_text else "scm-review-button", "span")
		dom.set_attribute(b, "role", "button")
		dom.set_attribute(b, "tabindex", "0")
		dom.set_attribute(b, "aria-label", label)
		dom.set_attribute(b, "title", label)
		dom.set_attribute(b, "data-scm-action", action)
		if icon != "" do wb.sh_icon(b, {id = icon})
		if with_text do dom.set_text_utf8(wb.sh_append(b, "scm-review-label", "span"), label)
	}
	if !is_text {
		dom.set_text_utf8(p.summary, "Conflict")
		button(p, "ours", "", "Use Current Version...")
		button(p, "theirs", "", "Use Incoming Version...")
		return
	}
	dom.set_text_utf8(p.summary, fmt.tprintf("%d conflict%s left", p.left, "" if p.left == 1 else "s"))
	if p.left > 0 {
		button(p, "previous", "arrow-up", "Previous Conflict", false)
		button(p, "next", "arrow-down", "Next Conflict", false)
		button(p, "all-current", "", "Accept All Current")
		button(p, "all-incoming", "", "Accept All Incoming")
		button(p, "all-both", "", "Accept All Both")
	}
	button(p, "text", "go-to-file", "Open in Text Editor", false)
	if p.left == 0 do button(p, "complete", "check", "Complete Merge")
}

@(private = "file")
on_click :: proc(data: rawptr, e: ^dom.Event) {
	p := cast(^Merge_Pane)data
	if e.target == nil || p.i == nil do return
	b := dom.closest(e.target, "[data-scm-action]")
	if b == nil do return
	dom.prevent_default(e)
	r := p.i.repo
	switch action := dom.get_attribute(b, "data-scm-action"); action {
	case "previous": reveal(p, -1)
	case "next": reveal(p, 1)
	case "all-current": accept_all(p, .Current)
	case "all-incoming": accept_all(p, .Incoming)
	case "all-both": accept_all(p, .Both)
	case "text": open_file(p.w, p.i.file.path, {pinned = true})
	case "complete": complete(p)
	case "ours", "theirs": if r.scm != nil do take_side(r.scm, r, {p.i.path}, action == "ours")
	}
}

@(private = "file")
accept_all :: proc(p: ^Merge_Pane, resolution: diffs.Merge_Conflict_Resolution) {
	if p.view == nil do return
	p.is_batch = true
	for i in 0 ..< len(p.view.computed.actions) do if p.view.computed.actions[i] != nil do diffs.unresolved_file_resolve_and_render(p.view, i, resolution)
	p.is_batch = false
	if p.view.computed.file != nil do accept(p, p.view.computed.file.contents)
}

@(private = "file")
reveal :: proc(p: ^Merge_Pane, delta: int) {
	if p.view == nil || p.left == 0 do return
	// The rows with the buttons, in order
	n := len(p.view.computed.actions)
	at := p.current
	for _ in 0 ..< n {
		at = (at + delta + n) %% n
		if p.view.computed.actions[at] != nil do break
	}
	p.current = at
	if p.view.container == nil do return
	root := dom.shadow_root(p.view.container)
	if root == nil do return
	if row := dom.query(root, fmt.tprintf("[data-merge-conflict-conflict-index='%d']", at)); row != nil do dom.scroll_into_view(row, .Center)
}

// Saves, and stages once that worked.
@(private = "file")
complete :: proc(p: ^Merge_Pane) {
	if p.left > 0 do return
	i := cast(^Merge_Input)wb.editor_input_retain(p.i)
	saved := wb.text_file_save(i.file)
	_ = wb.sh_then(saved, i, proc(data: rawptr, ok: bool, err: base.Error) {
		input := cast(^Merge_Input)data
		s := input.repo.scm
		if !ok || err != nil || s == nil do return
		stage_changes(s, input.repo, {{path = input.path, group = .Merge, kind = .Both_Modified}})
		base.promise_release(s.w.editors.close_input(s.w.editors.data, input))
	}, proc(data: rawptr) {wb.editor_input_release(cast(^wb.Editor_Input)data)})
	base.promise_release(saved)
}

// Takes a side for all conflicts of the pane in front, for the commands.
@(private)
merge_accept_all :: proc(s: ^Scm, resolution: diffs.Merge_Conflict_Resolution) -> bool {
	pane := s.w.editors.active_pane(s.w.editors.data)
	if pane == nil || pane.procs != &pane_procs do return false
	accept_all(cast(^Merge_Pane)pane, resolution)
	return true
}
