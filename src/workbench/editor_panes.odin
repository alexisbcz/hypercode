// The widgets that show inputs: a code editor for text, the diff view of package `diffs`, and a viewer for images.
// Behaviour follows vscode/src/vs/workbench/{browser/parts/editor/textEditor.ts,contrib/files/browser/editors/textFileEditor.ts,
// browser/parts/editor/textDiffEditor.ts} and extensions/media-preview (MIT).
package workbench

import "base:runtime"
import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:strings"
import "hc:base"
import "hc:base_ui"
import "hc:diffs"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"

TEXT_PANE :: "workbench.editors.files.textFileEditor"
DIFF_PANE :: "workbench.editors.textDiffEditor"
IMAGE_PANE :: "workbench.editors.imagePreview"

@(private)
register_builtin_panes :: proc() {
	register_editor_pane({id = TEXT_PANE, name = "Text File Editor", input_types = {TEXT_FILE_INPUT}, create = text_pane_create})
	register_editor_pane({id = DIFF_PANE, name = "Text Diff Editor", input_types = {DIFF_INPUT}, create = diff_pane_create})
	register_editor_pane({id = IMAGE_PANE, name = "Image Preview", input_types = {IMAGE_INPUT}, create = image_pane_create})
}

// Frees what every pane has; the implementer has freed the rest.
@(private = "file")
pane_deinit :: proc(p: ^Editor_Pane) {
	base.emitter_destroy(&p.on_did_change_selection)
	base.emitter_destroy(&p.on_did_change_control)
	base.emitter_destroy(&p.on_did_focus)
	sh_release(&p.element)
}

// ---------------------------------------------------------------------------------------------------------------------
// Text

Text_Pane :: struct {
	using pane: Editor_Pane, // first
	w:          ^Workbench,
	editor:     ^eb.Code_Editor,
	input:      ^Editor_Input, // a reference
	message:    base.Markdown_String, // why it is read-only
	store:      base.Disposable_Store,
}

@(private = "file")
text_pane_procs := Editor_Pane_Procs {
	set_input = text_pane_set_input,
	set_options = proc(pane: ^Editor_Pane, options: ^platform.Text_Editor_Options) {
		if options != nil do reveal_selection((cast(^Text_Pane)pane).editor, options)
	},
	clear_input = proc(pane: ^Editor_Pane) {
		p := cast(^Text_Pane)pane
		eb.code_editor_set_model(p.editor, nil)
		editor_input_release(p.input)
		p.input = nil
	},
	layout = proc(pane: ^Editor_Pane, width, height: f64) {
		eb.code_editor_layout((cast(^Text_Pane)pane).editor, ec.Dimension{width, height})
	},
	focus = proc(pane: ^Editor_Pane) {eb.code_editor_focus((cast(^Text_Pane)pane).editor)},
	has_focus = proc(pane: ^Editor_Pane) -> bool {return eb.code_editor_has_widget_focus((cast(^Text_Pane)pane).editor)},
	set_visible = proc(pane: ^Editor_Pane, visible: bool) {
		p := cast(^Text_Pane)pane
		if visible do eb.code_editor_on_visible(p.editor)
		else do eb.code_editor_on_hide(p.editor)
	},
	get_code_editor = proc(pane: ^Editor_Pane) -> ^eb.Code_Editor {return (cast(^Text_Pane)pane).editor},
	get_view_state = proc(pane: ^Editor_Pane) -> base.Js_Value {
		state, ok := eb.code_editor_save_view_state((cast(^Text_Pane)pane).editor, context.temp_allocator).?
		return view_state_to_js(&state, sh_heap()) if ok else nil
	},
	restore_view_state = proc(pane: ^Editor_Pane, state: base.Js_Value) {
		if s, ok := view_state_from_js(state); ok do eb.code_editor_restore_view_state((cast(^Text_Pane)pane).editor, &s)
	},
	get_selection = proc(pane: ^Editor_Pane) -> Maybe(platform.Text_Editor_Selection) {
		s, ok := eb.code_editor_get_selection((cast(^Text_Pane)pane).editor).?
		if !ok do return nil
		return platform.Text_Editor_Selection{s.start_line_number, s.start_column, s.end_line_number, s.end_column}
	},
	destroy = proc(pane: ^Editor_Pane) {
		p := cast(^Text_Pane)pane
		base.store_destroy(&p.store)
		eb.code_editor_destroy(p.editor)
		editor_input_release(p.input)
		sh_drop(p.message.value)
		pane_deinit(p)
		free(p, sh_heap())
	},
}

@(private = "file")
text_pane_create :: proc(_: rawptr, w: ^Workbench) -> ^Editor_Pane {
	p := sh_new(Text_Pane)
	p.w, p.procs = w, &text_pane_procs
	p.minimum_width, p.minimum_height = 0, 70
	p.element = sh_element(w.doc, "text-editor-container")
	p.store.items.allocator = sh_heap()
	options := eb.Editor_Construction_Options{options = text_options(p)}
	p.editor = eb.code_editor_create(w.services, p.element, &options, {context_keys = editors_of(w).creating_keys})
	base.store_add(&p.store, base.subscribe(eb.code_editor_on_did_focus_editor_widget(p.editor), p, proc(data: rawptr, _: struct{}) {
		base.fire(&(cast(^Text_Pane)data).on_did_focus, struct{}{})
	}))
	base.store_add(&p.store, base.subscribe(eb.code_editor_on_did_blur_editor_widget(p.editor), p, proc(data: rawptr, _: struct{}) {
		if f := text_file_of_input((cast(^Text_Pane)data).input); f != nil do text_file_on_editor_blur(f)
	}))
	base.store_add(&p.store, base.subscribe(&p.editor.on_did_change_cursor_position, p, proc(data: rawptr, e: ec.Cursor_Position_Changed_Event) {
		p := cast(^Text_Pane)data
		if e.reason != .Content_Flush do base.fire(&p.on_did_change_selection, struct{}{})
	}))
	base.store_add(&p.store, base.subscribe(&p.editor.on_did_attempt_read_only_edit, p, proc(data: rawptr, _: struct{}) {
		p := cast(^Text_Pane)data
		if f := text_file_of_input(p.input); f != nil && f.has_invalid_bytes && !f.allow_invalid do text_file_allow_editing(f)
	}))
	base.store_add(&p.store, base.subscribe(&p.editor.on_did_change_model_language, p, proc(data: rawptr, _: ec.Model_Language_Changed_Event) {
		update_text_options(cast(^Text_Pane)data)
	}))
	base.store_add(&p.store, base.subscribe(&w.services.configuration.on_did_change_configuration, p, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if sh_affects(e, "editor") do update_text_options(cast(^Text_Pane)data)
	}))
	base.store_add(&p.store, base.subscribe(&editors_of(w).files.on_did_change_state, p, proc(data: rawptr, f: ^Text_File) {
		p := cast(^Text_Pane)data
		if text_file_of_input(p.input) == f do update_text_options(p)
	}))
	return p
}

// The settings below "editor" for the document and its language, and what the document itself decides. Borrowed until the next call.
@(private = "file")
text_options :: proc(p: ^Text_Pane) -> (options: ec.Editor_Options) {
	f := text_file_of_input(p.input)
	overrides: platform.Configuration_Overrides
	if f != nil do overrides = text_file_overrides(f)
	if object, ok := platform.configuration_service_get_value(p.w.services.configuration, "editor", overrides).(^base.Js_Object); ok {
		options = ec.editor_options_from_object(object)
	}
	readonly := f != nil && text_file_is_readonly(f)
	options.values[.Read_Only] = readonly
	sh_assign(&p.message.value, text_file_readonly_reason(f) if f != nil else "")
	if readonly do options.read_only_message = &p.message
	if p.input != nil do options.values[.Aria_Label] = p.input.get_name(p.input, context.temp_allocator)
	return
}

@(private = "file")
update_text_options :: proc(p: ^Text_Pane) {
	options := text_options(p)
	eb.code_editor_update_options(p.editor, &options)
}

@(private = "file")
Pending_Input :: struct {
	pane:        ^Editor_Pane, // only valid while the token is not cancelled
	input:       ^Editor_Input, // a reference
	token:       base.Cancellation_Token,
	promise:     ^base.Promise(struct{}),
	has_options: bool,
	options:     platform.Text_Editor_Options, // only the selection
}

@(private = "file")
pending_create :: proc(pane: ^Editor_Pane, input: ^Editor_Input, options: ^platform.Text_Editor_Options, token: base.Cancellation_Token) -> ^Pending_Input {
	s := sh_new(Pending_Input)
	s^ = {pane = pane, input = editor_input_retain(input), promise = base.promise_create(struct{})}
	if token != nil do s.token = base.cancellation_token_retain(token)
	if options != nil {
		s.has_options = true
		s.options = {selection = options.selection, selection_reveal_type = options.selection_reveal_type}
	}
	return s
}

@(private = "file")
pending_cancelled :: proc(s: ^Pending_Input) -> bool {
	return s.token != nil && base.cancellation_token_is_cancellation_requested(s.token)
}

@(private = "file")
pending_end :: proc(s: ^Pending_Input, err: base.Error = nil) {
	if err != nil do base.promise_reject(s.promise, err)
	else do base.promise_resolve(s.promise, struct{}{})
	base.promise_release(s.promise)
	if s.token != nil do base.cancellation_token_release(s.token)
	editor_input_release(s.input)
	free(s, sh_heap())
}

@(private = "file")
text_pane_set_input :: proc(pane: ^Editor_Pane, input: ^Editor_Input, options: ^platform.Text_Editor_Options, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
	s := pending_create(pane, input, options, token)
	result := base.promise_retain(s.promise)
	resolved := text_file_resolve((cast(^Text_File_Input)input).file)
	defer base.promise_release(resolved)
	_ = base.promise_then(resolved, s, proc(data: rawptr, f: ^Text_File, err: base.Error) {
		s := cast(^Pending_Input)data
		if pending_cancelled(s) {
			pending_end(s, base.cancellation_error())
			return
		}
		if err != nil || f.model == nil {
			pending_end(s, err if err != nil else base.cancellation_error())
			return
		}
		p := cast(^Text_Pane)s.pane
		old := p.input
		p.input = editor_input_retain(s.input)
		eb.code_editor_set_model(p.editor, f.model)
		update_text_options(p)
		editor_input_release(old)
		if s.has_options do reveal_selection(p.editor, &s.options)
		pending_end(s)
	}, proc(data: rawptr) {pending_end(cast(^Pending_Input)data, base.cancellation_error())})
	return result
}

@(private = "file")
reveal_selection :: proc(e: ^eb.Code_Editor, options: ^platform.Text_Editor_Options) {
	s, ok := options.selection.?
	model := eb.code_editor_get_model(e)
	if !ok || model == nil do return
	start := ec.text_model_validate_position(model, {max(1, s.start_line_number), max(1, s.start_column)})
	end := start
	if line, has_end := s.end_line_number.?; has_end do end = ec.text_model_validate_position(model, {line, s.end_column.? or_else 1})
	eb.code_editor_set_selection(e, ec.selection_create(start.line_number, start.column, end.line_number, end.column), options.selection_source if options.selection_source != "" else "code.navigation")
	range := ec.range_create(start.line_number, start.column, end.line_number, end.column)
	switch options.selection_reveal_type {
	case .Center: eb.code_editor_reveal_range_in_center(e, range, .Immediate)
	case .Center_If_Outside_Viewport: eb.code_editor_reveal_range_in_center_if_outside_viewport(e, range, .Immediate)
	case .Near_Top: eb.code_editor_reveal_range_near_top(e, range, .Immediate)
	case .Near_Top_If_Outside_Viewport: eb.code_editor_reveal_range_near_top_if_outside_viewport(e, range, .Immediate)
	}
}

// ---- view state as JSON, with upstream's names ----

@(private = "file")
position_to_js :: proc(p: ec.Position, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "lineNumber", f64(p.line_number))
	base.js_object_set(o, "column", f64(p.column))
	return o
}
@(private = "file")
position_from_js :: proc(v: base.Js_Value) -> ec.Position {
	o, ok := v.(^base.Js_Object)
	if !ok do return {1, 1}
	return {max(1, int(sh_json_number(o, "lineNumber", 1))), max(1, int(sh_json_number(o, "column", 1)))}
}

@(private = "file")
view_state_to_js :: proc(s: ^ec.Code_Editor_View_State, allocator: runtime.Allocator) -> base.Js_Value {
	o := base.js_object_create(allocator)
	cursors := base.js_array_create(allocator)
	for c in s.cursor_state[:min(len(s.cursor_state), 100)] {
		i := base.js_object_create(allocator)
		base.js_object_set(i, "inSelectionMode", c.in_selection_mode)
		base.js_object_set(i, "selectionStart", position_to_js(c.selection_start, allocator))
		base.js_object_set(i, "position", position_to_js(c.position, allocator))
		append(&cursors.items, i)
	}
	base.js_object_set(o, "cursorState", cursors)
	v := base.js_object_create(allocator)
	base.js_object_set(v, "scrollLeft", s.view_state.scroll_left)
	base.js_object_set(v, "firstPosition", position_to_js(s.view_state.first_position, allocator))
	base.js_object_set(v, "firstPositionDeltaTop", s.view_state.first_position_delta_top)
	base.js_object_set(o, "viewState", v)
	contributions := base.js_object_create(allocator)
	for c in s.contributions_state do base.js_object_set(contributions, c.id, base.js_value_clone(c.state, allocator))
	base.js_object_set(o, "contributionsState", contributions)
	return o
}

// In the temp allocator; contribution states are borrowed.
@(private = "file")
view_state_from_js :: proc(value: base.Js_Value) -> (s: ec.Code_Editor_View_State, ok: bool) {
	o := value.(^base.Js_Object) or_return
	list := base.js_object_get(o, "cursorState").(^base.Js_Array) or_return
	view := base.js_object_get(o, "viewState").(^base.Js_Object) or_return
	cursors := make([dynamic]ec.Cursor_State_View_State, context.temp_allocator)
	for item in list.items {
		i := item.(^base.Js_Object) or_continue
		append(&cursors, ec.Cursor_State_View_State{sh_json_bool(i, "inSelectionMode"), position_from_js(base.js_object_get(i, "selectionStart")), position_from_js(base.js_object_get(i, "position"))})
	}
	if len(cursors) == 0 do return
	s.cursor_state = cursors[:]
	s.view_state = {
		scroll_left              = sh_json_number(view, "scrollLeft"),
		first_position           = position_from_js(base.js_object_get(view, "firstPosition")),
		first_position_delta_top = sh_json_number(view, "firstPositionDeltaTop"),
	}
	if contributions, has := base.js_object_get(o, "contributionsState").(^base.Js_Object); has {
		states := make([dynamic]ec.Contribution_State, context.temp_allocator)
		cursor: base.Js_Map_Cursor
		for id, state in base.js_map_next(&contributions.props, &cursor) do append(&states, ec.Contribution_State{id, state})
		s.contributions_state = states[:]
	}
	return s, true
}

// ---------------------------------------------------------------------------------------------------------------------
// Differences

@(private = "file")
diff_pool: ^diffs.Worker_Pool_Manager
@(private = "file")
diff_pool_users: int

// One pool highlights for all diff views of the application. Give it back with diff_pool_release after the views.
diff_pool_retain :: proc() -> ^diffs.Worker_Pool_Manager {
	if diff_pool == nil {
		diff_pool = diffs.worker_pool_manager_create()
		diffs.worker_pool_manager_initialize(diff_pool)
	}
	diff_pool_users += 1
	return diff_pool
}

diff_pool_release :: proc() {
	diff_pool_users -= 1
	if diff_pool_users > 0 do return
	diffs.worker_pool_manager_destroy(diff_pool)
	diff_pool = nil
}

Diff_Pane :: struct {
	using pane:  Editor_Pane, // first
	w:           ^Workbench,
	content:     ^dom.Element, // inside of the scrolling element
	message:     ^dom.Element,
	virtualizer: ^diffs.Virtualizer,
	view:        ^diffs.Virtualized_File_Diff,
	diff:        ^diffs.File_Diff_Metadata, // on the screen
	input:       ^Editor_Input, // a reference
	models:      [2]base.Disposable, // listeners of the texts
	store:       base.Disposable_Store,
	timer:       base.Timer,
	job:         ^Diff_Job, // the newest one
	change:      int, // index of the hunk that the user jumped to; -1 = none
	expanded:    bool, // show unchanged lines
	on_shown:    ^Pending_Input,
	scroll:      f64, // to restore after the diff is computed
}

@(private = "file")
Diff_Job :: struct {
	pane:     ^Diff_Pane, // nil when a newer job took over
	old, new: ^diffs.File_Contents,
	options:  diffs.Parse_Diff_Options,
	diff:     ^diffs.File_Diff_Metadata,
	error:    string,
}

@(private = "file")
diff_pane_procs := Editor_Pane_Procs {
	set_input = diff_pane_set_input,
	set_options = proc(pane: ^Editor_Pane, options: ^platform.Text_Editor_Options) {
		p := cast(^Diff_Pane)pane
		if options != nil do diff_reveal(p, options^)
	},
	clear_input = proc(pane: ^Editor_Pane) {diff_clear(cast(^Diff_Pane)pane)},
	layout = proc(pane: ^Editor_Pane, width, height: f64) {
		p := cast(^Diff_Pane)pane
		dom.style_set_px(p.element, .Width, width)
		dom.style_set_px(p.element, .Height, height)
		// Too narrow for two columns
		narrow := width < sh_number(p.w, "diffEditor.renderSideBySideInlineBreakpoint", 900) && sh_bool(p.w, "diffEditor.useInlineViewWhenSpaceIsLimited", true)
		if narrow != dom.has_class(p.element, "narrow") {
			dom.toggle_class(p.element, "narrow", narrow)
			diff_update_options(p)
		}
	},
	focus = proc(pane: ^Editor_Pane) {dom.focus(pane.element, true)},
	get_view_state = proc(pane: ^Editor_Pane) -> base.Js_Value {
		p := cast(^Diff_Pane)pane
		o := base.js_object_create(sh_heap())
		base.js_object_set(o, "scrollTop", dom.scroll_top(p.element))
		return o
	},
	restore_view_state = proc(pane: ^Editor_Pane, state: base.Js_Value) {
		p := cast(^Diff_Pane)pane
		if o, ok := state.(^base.Js_Object); ok do diffs.virtualizer_scroll_to(p.virtualizer, sh_json_number(o, "scrollTop"))
	},
	destroy = proc(pane: ^Editor_Pane) {
		p := cast(^Diff_Pane)pane
		diff_clear(p)
		base.store_destroy(&p.store)
		diffs.virtualized_file_diff_destroy(p.view)
		diffs.virtualizer_destroy(p.virtualizer)
		diff_pool_release()
		pane_deinit(p)
		free(p, sh_heap())
	},
}

@(private = "file")
diff_pane_create :: proc(_: rawptr, w: ^Workbench) -> ^Editor_Pane {
	p := sh_new(Diff_Pane)
	p.w, p.procs, p.change = w, &diff_pane_procs, -1
	p.minimum_height = 70
	p.element = sh_element(w.doc, "text-diff-editor")
	dom.set_attribute(p.element, "tabindex", "0")
	dom.set_attribute(p.element, "role", "document")
	p.message = sh_append(p.element, "text-diff-editor-message")
	sh_show(p.message, false)
	p.content = sh_append(p.element, "text-diff-editor-content")
	p.store.items.allocator = sh_heap()
	p.virtualizer = diffs.virtualizer_create()
	diffs.virtualizer_setup(p.virtualizer, p.element, p.content)
	p.view = diffs.virtualized_file_diff_create(w.doc, diff_options(p), {simple = p.virtualizer}, pool = diff_pool_retain())
	sh_listen(&p.store, p.element, .Focusin, p, proc(data: rawptr, _: ^dom.Event) {base.fire(&(cast(^Diff_Pane)data).on_did_focus, struct{}{})})
	base.store_add(&p.store, base.subscribe(&w.services.configuration.on_did_change_configuration, p, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		p := cast(^Diff_Pane)data
		if !sh_affects(e, "diffEditor", "editor.wordWrap") do return
		diff_update_options(p)
		if sh_affects(e, "diffEditor.ignoreTrimWhitespace") do diff_compute(p)
	}))
	base.store_add(&p.store, base.subscribe(&w.services.theme.on_did_color_theme_change, p, proc(data: rawptr, _: ^platform.Color_Theme) {
		diff_update_options(cast(^Diff_Pane)data)
	}))
	return p
}

@(private = "file")
diff_options :: proc(p: ^Diff_Pane) -> (o: diffs.File_Diff_View_Options) {
	w := p.w
	o.disable_file_header = true
	o.data = p
	o.on_open_in_editor = proc(data: rawptr, target: diffs.Editor_Target) {
		p := cast(^Diff_Pane)data
		i := cast(^Diff_Input)p.input
		if i == nil || i.modified == nil do return
		base.promise_release(p.w.editors.open(p.w.editors.data, {
			resource = i.modified.resource, options = {selection = platform.Text_Editor_Selection{start_line_number = target.line_number, start_column = 1}, pinned = true},
		}, .Active_Group))
	}
	side_by_side := sh_bool(w, "diffEditor.renderSideBySide", true) && !dom.has_class(p.element, "narrow")
	o.diff_style = .Split if side_by_side else .Unified
	wrap := sh_string(w, "diffEditor.wordWrap", "inherit")
	if wrap == "inherit" do wrap = sh_string(w, "editor.wordWrap", "off")
	o.overflow = .Wrap if wrap != "off" else .Scroll
	o.expand_unchanged = p.expanded || !sh_bool(w, "diffEditor.hideUnchangedRegions.enabled", true)
	o.expansion_line_count = int(sh_number(w, "diffEditor.hideUnchangedRegions.revealLineCount", 20))
	o.theme_type = .Light if !platform.is_dark(platform.theme_service_get_color_theme(w.services.theme).type) else .Dark
	o.enable_line_selection = true
	return
}

@(private = "file")
diff_update_options :: proc(p: ^Diff_Pane) {
	if p.view == nil do return
	diffs.file_diff_view_set_options(p.view, diff_options(p))
	if p.diff != nil do diffs.file_diff_view_render(p.view, {file_diff = p.diff, container_wrapper = p.content, force_render = true})
}

@(private = "file")
diff_clear :: proc(p: ^Diff_Pane) {
	base.clear_timeout(p.timer)
	p.timer = 0
	if p.job != nil do p.job.pane = nil
	p.job = nil
	if p.on_shown != nil {
		s := p.on_shown
		p.on_shown = nil
		pending_end(s, base.cancellation_error())
	}
	for &m in p.models do base.dispose(&m)
	diffs.file_diff_view_clean_up(p.view)
	p.view.enabled = true // the pane shows other files with the same view
	diffs.file_diff_release(p.diff)
	p.diff = nil
	editor_input_release(p.input)
	p.input = nil
	p.change = -1
}

@(private = "file")
diff_pane_set_input :: proc(pane: ^Editor_Pane, input: ^Editor_Input, options: ^platform.Text_Editor_Options, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
	Sides :: struct {
		pending: ^Pending_Input,
		count:   int,
		error:   base.Error, // owned
	}
	s := pending_create(pane, input, options, token)
	result := base.promise_retain(s.promise)
	sides := sh_new(Sides)
	sides.pending, sides.count = s, 1
	resolved :: proc(data: rawptr, _: ^Text_File, err: base.Error) {
		sides := cast(^Sides)data
		if err != nil && sides.error == nil do sides.error = base.error_clone(err, sh_heap())
		sides.count -= 1
		if sides.count > 0 do return
		s, failed := sides.pending, sides.error
		free(sides, sh_heap())
		defer base.error_destroy(failed)
		if pending_cancelled(s) {
			pending_end(s, base.cancellation_error())
			return
		}
		if failed != nil {
			pending_end(s, failed)
			return
		}
		p := cast(^Diff_Pane)s.pane
		diff_clear(p)
		p.input = editor_input_retain(s.input)
		i := cast(^Diff_Input)p.input
		for f, k in ([2]^Text_File{i.original, i.modified}) do if f != nil && f.model != nil {
			p.models[k] = base.subscribe(&f.model.on_did_change_content, p, proc(data: rawptr, _: ec.Model_Content_Changed_Event) {
				p := cast(^Diff_Pane)data
				base.clear_timeout(p.timer)
				p.timer = base.set_timeout(300, p, proc(data: rawptr) {
					p := cast(^Diff_Pane)data
					p.timer = 0
					diff_compute(p)
				})
			})
		}
		p.on_shown = s
		diff_compute(p)
	}
	i := cast(^Diff_Input)input
	for f in ([2]^Text_File{i.original, i.modified}) do if f != nil {
		sides.count += 1
		promise := text_file_resolve(f)
		_ = base.promise_then(promise, sides, resolved, proc(data: rawptr) {resolved(data, nil, base.cancellation_error())})
		base.promise_release(promise)
	}
	resolved(sides, nil, nil)
	return result
}

@(private = "file")
contents_of :: proc(f: ^Text_File) -> ^diffs.File_Contents {
	if f == nil || f.model == nil do return nil
	text := ec.text_model_get_value(f.model, .LF, allocator = context.temp_allocator)
	key := fmt.tprintf("%s:%d", f.key, ec.text_model_get_alternative_version_id(f.model))
	return diffs.file_contents_create(base.resources_basename(f.resource), text, cache_key = key)
}

@(private = "file")
diff_compute :: proc(p: ^Diff_Pane) {
	i := cast(^Diff_Input)p.input
	if i == nil do return
	if p.job != nil do p.job.pane = nil
	j := sh_new(Diff_Job)
	p.job = j
	j.pane, j.old, j.new = p, contents_of(i.original), contents_of(i.modified)
	j.options.ignore_whitespace = sh_bool(p.w, "diffEditor.ignoreTrimWhitespace", false)
	base.job_run(j, proc(data: rawptr, _: ^base.Job) {
		context.allocator = sh_heap()
		j := cast(^Diff_Job)data
		j.diff, j.error = diffs.parse_diff_from_file(j.old, j.new, j.options)
	}, proc(data: rawptr, _: bool) {
		j := cast(^Diff_Job)data
		p := j.pane
		diffs.file_contents_release(j.old)
		diffs.file_contents_release(j.new)
		if p == nil {
			diffs.file_diff_release(j.diff)
			free(j, sh_heap())
			return
		}
		p.job = nil
		diffs.file_diff_release(p.diff)
		p.diff = j.diff
		message := j.error
		free(j, sh_heap())
		if p.diff != nil && len(p.diff.hunks) == 0 && message == "" do message = "The files are identical."
		sh_show(p.message, message != "")
		dom.set_text_utf8(p.message, message)
		if p.diff != nil do diffs.file_diff_view_render(p.view, {file_diff = p.diff, container_wrapper = p.content})
		if s := p.on_shown; s != nil {
			p.on_shown = nil
			options, has := s.options, s.has_options && s.options.selection != nil
			pending_end(s)
			if has do diff_reveal(p, options)
			else if p.diff != nil && len(p.diff.hunks) > 0 && sh_bool(p.w, "diffEditor.scrollToFirstChange", true) do diff_go_to_change(p, 1)
		}
	})
}

@(private = "file")
diff_reveal :: proc(p: ^Diff_Pane, options: platform.Text_Editor_Options) {
	if s, ok := options.selection.?; ok && p.diff != nil do diffs.virtualized_file_diff_scroll_to_line(p.view, s.start_line_number, .Center)
}

// To the next (1) or previous (-1) block of changes, around the ends.
@(private)
diff_go_to_change :: proc(p: ^Diff_Pane, delta: int) {
	if p.diff == nil do return
	Change :: struct {
		line, count: int,
		side:        diffs.Selection_Side,
	}
	changes := make([dynamic]Change, context.temp_allocator)
	for hunk in p.diff.hunks {
		old, new_ := hunk.deletion_start, hunk.addition_start
		for content in hunk.hunk_content {
			if content.type == .Context {
				old += content.lines
				new_ += content.lines
				continue
			}
			if content.additions > 0 do append(&changes, Change{new_, content.additions, .Additions})
			else do append(&changes, Change{old, content.deletions, .Deletions})
			old += content.deletions
			new_ += content.additions
		}
	}
	if len(changes) == 0 do return
	p.change = 0 if p.change < 0 && delta > 0 else (max(p.change, 0) + delta + len(changes)) % len(changes)
	c := changes[p.change]
	diffs.virtualized_file_diff_scroll_to_line(p.view, c.line, .Center, side = c.side)
}

@(private)
diff_toggle_unchanged :: proc(p: ^Diff_Pane) {
	p.expanded = !p.expanded
	diff_update_options(p)
}

// ---------------------------------------------------------------------------------------------------------------------
// Images

@(private = "file")
IMAGE_LIMIT :: 8192 // pixels in one direction
@(private = "file")
IMAGE_MAX_BYTES :: 256 * 1024 * 1024
@(private = "file")
SVG_MAX_BYTES :: 2 * 1024 * 1024

Image_Pane :: struct {
	using pane:    Editor_Pane, // first
	w:             ^Workbench,
	image:         ^dom.Element, // <canvas>, or <img> for SVG
	info:          ^dom.Element,
	input:         ^Editor_Input, // a reference
	job:           ^Image_Job,
	watch:         [2]base.Disposable,
	store:         base.Disposable_Store,
	width, height: f64, // of the pane
	natural:       [2]f64,
	bytes:         int,
	zoom:          f64, // 0 = fit
}

@(private = "file")
Image_Job :: struct {
	pane:    ^Image_Pane, // nil when nobody waits
	pending: ^Pending_Input,
	path:    string,
	svg:     bool,
	image:   Decoded_Image,
	source:  string, // data uri of an SVG
	bytes:   int,
	error:   Text_File_Error,
}

@(private = "file")
image_pane_procs := Editor_Pane_Procs {
	set_input = proc(pane: ^Editor_Pane, input: ^Editor_Input, options: ^platform.Text_Editor_Options, token: base.Cancellation_Token) -> ^base.Promise(struct{}) {
		p := cast(^Image_Pane)pane
		s := pending_create(pane, input, options, token)
		result := base.promise_retain(s.promise)
		image_clear(p)
		p.input = editor_input_retain(input)
		uri := (cast(^Image_Input)input).uri
		p.watch[0] = platform.file_service_watch(p.w.services.files, uri)
		p.watch[1] = base.subscribe(&p.w.services.files.on_did_files_change, p, proc(data: rawptr, e: ^platform.File_Changes_Event) {
			p := cast(^Image_Pane)data
			if platform.file_changes_event_contains(e, (cast(^Image_Input)p.input).uri) do image_load(p, nil)
		})
		image_load(p, s)
		return result
	},
	clear_input = proc(pane: ^Editor_Pane) {image_clear(cast(^Image_Pane)pane)},
	layout = proc(pane: ^Editor_Pane, width, height: f64) {
		p := cast(^Image_Pane)pane
		p.width, p.height = width, height
		dom.style_set_px(p.element, .Width, width)
		dom.style_set_px(p.element, .Height, height)
		image_place(p)
	},
	focus = proc(pane: ^Editor_Pane) {dom.focus(pane.element, true)},
	get_view_state = proc(pane: ^Editor_Pane) -> base.Js_Value {
		o := base.js_object_create(sh_heap())
		base.js_object_set(o, "zoom", (cast(^Image_Pane)pane).zoom)
		return o
	},
	restore_view_state = proc(pane: ^Editor_Pane, state: base.Js_Value) {
		p := cast(^Image_Pane)pane
		if o, ok := state.(^base.Js_Object); ok do p.zoom = clamp(sh_json_number(o, "zoom"), 0, 20)
		image_place(p)
	},
	destroy = proc(pane: ^Editor_Pane) {
		p := cast(^Image_Pane)pane
		image_clear(p)
		base.store_destroy(&p.store)
		pane_deinit(p)
		free(p, sh_heap())
	},
}

@(private = "file")
image_pane_create :: proc(_: rawptr, w: ^Workbench) -> ^Editor_Pane {
	p := sh_new(Image_Pane)
	p.w, p.procs = w, &image_pane_procs
	p.minimum_height = 70
	p.element = sh_element(w.doc, "image-preview")
	dom.set_attribute(p.element, "tabindex", "0")
	p.info = sh_append(p.element, "image-preview-info")
	p.store.items.allocator = sh_heap()
	sh_listen(&p.store, p.element, .Focusin, p, proc(data: rawptr, _: ^dom.Event) {base.fire(&(cast(^Image_Pane)data).on_did_focus, struct{}{})})
	sh_listen(&p.store, p.element, .Click, p, proc(data: rawptr, e: ^dom.Event) {
		p := cast(^Image_Pane)data
		if p.image != nil do image_zoom(p, 1 / 1.25 if e.alt_key else 1.25)
	})
	sh_listen(&p.store, p.element, .Dblclick, p, proc(data: rawptr, _: ^dom.Event) {
		p := cast(^Image_Pane)data
		p.zoom = 0
		image_place(p)
	})
	sh_listen(&p.store, p.element, .Wheel, p, proc(data: rawptr, e: ^dom.Event) {
		if !e.ctrl_key && !e.meta_key do return
		dom.prevent_default(e)
		image_zoom(cast(^Image_Pane)data, math.pow(2, -e.delta_y / 200))
	})
	sh_listen(&p.store, p.element, .Key_Down, p, proc(data: rawptr, e: ^dom.Event) {
		p := cast(^Image_Pane)data
		if e.meta_key || e.ctrl_key do return
		switch e.key {
		case "+", "=": image_zoom(p, 1.25)
		case "-": image_zoom(p, 1 / 1.25)
		case "0":
			p.zoom = 0
			image_place(p)
		case "1":
			p.zoom = 1
			image_place(p)
		case: return
		}
		dom.prevent_default(e)
	})
	return p
}

@(private = "file")
image_clear :: proc(p: ^Image_Pane) {
	if p.job != nil do p.job.pane = nil
	p.job = nil
	for &d in p.watch do base.dispose(&d)
	if p.image != nil do dom.destroy(p.image)
	p.image = nil
	p.zoom, p.natural, p.bytes = 0, {}, 0
	dom.set_text(p.info, "")
	editor_input_release(p.input)
	p.input = nil
}

@(private = "file")
image_fit :: proc(p: ^Image_Pane) -> f64 {
	if p.natural.x <= 0 || p.natural.y <= 0 do return 1
	return min(1, (p.width - 40) / p.natural.x, (p.height - 60) / p.natural.y) if p.width > 80 && p.height > 80 else 1
}

@(private = "file")
image_zoom :: proc(p: ^Image_Pane, factor: f64) {
	current := p.zoom if p.zoom > 0 else image_fit(p)
	p.zoom = clamp(current * factor, 0.05, 20)
	image_place(p)
}

@(private = "file")
image_place :: proc(p: ^Image_Pane) {
	if p.image == nil do return
	zoom := p.zoom if p.zoom > 0 else image_fit(p)
	if p.natural.x > 0 {
		dom.style_set_px(p.image, .Width, max(1, p.natural.x * zoom))
		dom.style_set_px(p.image, .Height, max(1, p.natural.y * zoom))
	}
	dom.toggle_class(p.image, "pixelated", zoom >= 2)
	size := byte_size_text(p.bytes)
	if p.natural.x > 0 do dom.set_text_utf8(p.info, fmt.tprintf("%.0f \u00d7 %.0f \u00b7 %s \u00b7 %.0f%%", p.natural.x, p.natural.y, size, zoom * 100))
	else do dom.set_text_utf8(p.info, size)
}

@(private = "file")
byte_size_text :: proc(bytes: int) -> string {
	switch {
	case bytes < 1024: return fmt.tprintf("%dB", bytes)
	case bytes < 1024 * 1024: return fmt.tprintf("%.2fKB", f64(bytes) / 1024)
	}
	return fmt.tprintf("%.2fMB", f64(bytes) / (1024 * 1024))
}

@(private = "file")
image_load :: proc(p: ^Image_Pane, pending: ^Pending_Input) {
	if p.job != nil {
		if pending == nil && p.job.pending != nil do return // it is being read right now
		p.job.pane = nil
	}
	j := sh_new(Image_Job)
	p.job = j
	uri := (cast(^Image_Input)p.input).uri
	j.pane, j.pending, j.path = p, pending, base.uri_fs_path(uri, sh_heap())
	j.svg = strings.has_suffix(strings.to_lower(j.path, context.temp_allocator), ".svg")
	base.job_run(j, proc(data: rawptr, _: ^base.Job) {
		j := cast(^Image_Job)data
		if stamp, found := sys_stamp_at(j.path); found && stamp.size > (SVG_MAX_BYTES if j.svg else IMAGE_MAX_BYTES) {
			text_file_fail(&j.error, .Other, "The image is too large to be shown.")
			return
		}
		bytes, ok := sys_read_whole(j.path, &j.error)
		if !ok do return
		defer delete(bytes, sh_heap())
		j.bytes = len(bytes)
		if j.svg {
			encoded := base64.encode(bytes, allocator = context.temp_allocator)
			j.source = strings.concatenate({"data:image/svg+xml;base64,", encoded}, sh_heap())
			return
		}
		decoded: bool
		j.image, decoded = image_decode(bytes, IMAGE_LIMIT, sh_heap())
		if !decoded do text_file_fail(&j.error, .Other, "The image could not be loaded because it is damaged or its format is not supported.")
	}, proc(data: rawptr, _: bool) {
		j := cast(^Image_Job)data
		p := j.pane
		if p != nil {
			p.job = nil
			if j.error.kind == .None {
				first := p.image == nil
				if p.image != nil do dom.destroy(p.image)
				p.bytes = j.bytes
				if j.svg {
					p.image = dom.create_element(p.w.doc, "img")
					dom.set_attribute(p.image, "src", j.source)
					p.natural = {}
				} else {
					p.image = dom.create_element(p.w.doc, "canvas")
					dom.canvas_set_size(p.image, j.image.width, j.image.height)
					dom.canvas_put_image(p.image, j.image.pixels, j.image.width, j.image.height, 0, 0)
					p.natural = {j.image.natural_width, j.image.natural_height}
				}
				dom.add_class(p.image, "image-preview-picture")
				dom.insert_before(p.element, p.image, p.info)
				if first do p.zoom = 0
				image_place(p)
			}
		}
		if j.pending != nil {
			switch {
			case p == nil: pending_end(j.pending, base.cancellation_error())
			case j.error.kind != .None: pending_end(j.pending, base.error_create(j.error.message, code = fmt.tprint(j.error.kind)))
			case: pending_end(j.pending)
			}
		}
		delete(j.path, sh_heap())
		delete(j.source, sh_heap())
		delete(j.image.pixels, sh_heap())
		delete(j.error.message, sh_heap())
		free(j, sh_heap())
	})
}
