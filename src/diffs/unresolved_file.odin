// Ported from pierre/packages/diffs/src/components/UnresolvedFile.ts (Apache-2.0)
// Shows a file with git's conflict markers as a unified diff with buttons that resolve each conflict in place.
//
// There are two ways to use it:
// - Uncontrolled: pass a file once. The component resolves conflicts itself and reports the new file through
//   `on_merge_conflict_resolve`.
// - Controlled: with `on_merge_conflict_action` the component only reports the click. The host works out the next state, for
//   example with unresolved_file_resolve_conflict, and renders again with a diff, its actions and its marker rows.
package diffs

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"

Unresolved_File_Options :: struct {
	using view:                   File_Diff_View_Options, // always unified and without word diffs
	actions_type:                 Merge_Conflict_Actions_Type,
	// For actions_type = .Custom. nil shows nothing for this conflict. The component owns the element.
	render_merge_conflict_action: proc(data: rawptr, action: ^Merge_Conflict_Diff_Action, file: ^Unresolved_File) -> ^dom.Element,
	// Set at most one of these.
	on_merge_conflict_action:     proc(data: rawptr, payload: Merge_Conflict_Action_Payload, file: ^Unresolved_File),
	on_merge_conflict_resolve:    proc(data: rawptr, file: ^File_Contents, payload: Merge_Conflict_Action_Payload), // retain the file to keep it
	max_context_lines:            Maybe(int),
}

// A file with conflicts and what was parsed from it. The text of actions and marker rows belongs to the diff.
Merge_Conflict_State :: struct {
	file:        ^File_Contents, // retained, may be nil
	diff:        ^File_Diff_Metadata, // retained
	actions:     []Maybe(Merge_Conflict_Diff_Action), // owned; resolved conflicts are nil, so indexes stay
	marker_rows: []Merge_Conflict_Marker_Row, // owned
}

@(private = "file")
Action_Element :: struct {
	index:   int,
	name:    string, // slot name, owned
	element: ^dom.Element,
	action:  Merge_Conflict_Diff_Action, // its marker lines are not read
}

Unresolved_File :: struct {
	using diff_view:   File_Diff_View,
	conflict_options:  Unresolved_File_Options, // read-only, see unresolved_file_set_options
	computed:          Merge_Conflict_State, // the latest state
	computed_version:  int,
	displayed:         Merge_Conflict_State, // belongs to the diff on screen, which highlighting can keep behind
	displayed_version: int,
	action_elements:   [dynamic]Action_Element,
}

Unresolved_File_Render_Props :: struct {
	using base:  File_Diff_View_Render_Props, // `files` is not used; `file_diff` only when controlled
	file:        ^File_Contents, // the component keeps its own reference
	// Controlled: go with file_diff. Copied.
	actions:     []Maybe(Merge_Conflict_Diff_Action),
	marker_rows: []Merge_Conflict_Marker_Row,
}

merge_conflict_state_destroy :: proc(state: ^Merge_Conflict_State) {
	heap := runtime.heap_allocator()
	file_contents_release(state.file)
	file_diff_release(state.diff)
	delete(state.actions, heap)
	delete(state.marker_rows, heap)
	state^ = {}
}

@(private = "file")
make_state :: proc(file: ^File_Contents, diff: ^File_Diff_Metadata, actions: []Maybe(Merge_Conflict_Diff_Action), marker_rows: []Merge_Conflict_Marker_Row) -> Merge_Conflict_State {
	heap := runtime.heap_allocator()
	return {file_contents_retain(file), file_diff_retain(diff), slice.clone(actions, heap), slice.clone(marker_rows, heap)}
}

// Takes over `state`.
@(private = "file")
set_computed :: proc(u: ^Unresolved_File, state: Merge_Conflict_State) {
	old := u.computed
	u.computed = state
	u.computed_version += 1
	merge_conflict_state_destroy(&old)
}

// Destroy it with unresolved_file_destroy. `pool` may be nil: highlighting then runs on the main thread.
unresolved_file_create :: proc(doc: ^dom.Document, options: Unresolved_File_Options, pool: ^Worker_Pool_Manager = nil) -> ^Unresolved_File {
	u := new(Unresolved_File, runtime.heap_allocator())
	u.unresolved = u
	u.action_elements.allocator = runtime.heap_allocator()
	view := accept_options(u, options)
	u.renderer = &unresolved_file_hunks_renderer_create(file_diff_view_renderer_options(view), &u.diff_view, file_diff_view_handle_highlight, pool, options.actions_type).renderer
	file_diff_view_init(&u.diff_view, doc, view)
	return u
}

unresolved_file_destroy :: proc(u: ^Unresolved_File) {
	file_diff_view_deinit(&u.diff_view)
	diff_hunks_renderer_destroy(u.renderer)
	delete(u.action_elements)
	free(u, runtime.heap_allocator())
}

@(private = "file")
accept_options :: proc(u: ^Unresolved_File, options: Unresolved_File_Options) -> File_Diff_View_Options {
	assert(
		options.on_merge_conflict_action == nil || options.on_merge_conflict_resolve == nil,
		"Unresolved_File: on_merge_conflict_action and on_merge_conflict_resolve are mutually exclusive",
	)
	u.conflict_options = options
	u.conflict_options.diff_style = .Unified
	return u.conflict_options.view
}

unresolved_file_set_options :: proc(u: ^Unresolved_File, options: Unresolved_File_Options) {
	file_diff_view_store_options(&u.diff_view, accept_options(u, options))
	(^Unresolved_File_Hunks_Renderer)(u.renderer).actions_type = options.actions_type
}

// ---------------------------------------------------------------------------------------------------------------------
// State

// Brings `computed` up to date with the input. False when there is nothing to show.
@(private = "file")
compute_state :: proc(u: ^Unresolved_File, props: Unresolved_File_Render_Props) -> bool {
	c := &u.computed
	controlled := u.conflict_options.on_merge_conflict_action != nil
	if props.file_diff != nil {
		assert(controlled, "Unresolved_File: a diff is only usable in controlled mode, set on_merge_conflict_action")
		same := c.diff == props.file_diff && slice.equal(c.actions, props.actions) && slice.equal(c.marker_rows, props.marker_rows)
		if !same || props.file != nil && props.file != c.file {
			set_computed(u, make_state(props.file != nil ? props.file : c.file, props.file_diff, props.actions, props.marker_rows))
		}
		return true
	}
	// A file is parsed once. After that the resolved state is the source of truth.
	assert(
		props.file == nil || c.file == nil || c.diff == nil || are_files_equal(props.file, c.file),
		"Unresolved_File: the file can only initialize the state once; clean up first, or pass a diff, actions and marker rows",
	)
	if c.diff != nil do return true
	file := props.file != nil ? props.file : c.file
	if file == nil do return false
	heap := runtime.heap_allocator()
	parsed, err := parse_merge_conflict_diff_from_file(file, u.conflict_options.max_context_lines.? or_else DEFAULT_MERGE_CONFLICT_CONTEXT_LINES, heap)
	if err != "" {
		log.errorf("Unresolved_File: %s", err)
		return false
	}
	set_computed(u, make_state(file, parsed.file_diff, parsed.actions, parsed.marker_rows))
	parse_merge_conflict_result_destroy(parsed, heap)
	return true
}

// Uses the actions and rows of the diff being rendered. While its replacement is highlighted those are the previous ones.
@(private)
unresolved_file_prepare_render_data :: proc(u: ^Unresolved_File, diff: ^File_Diff_Metadata) {
	state := are_diff_targets_equal(diff, u.computed.diff) ? &u.computed : &u.displayed
	actions := u.conflict_options.actions_type == .None ? nil : state.actions
	unresolved_file_hunks_renderer_set_conflict_state((^Unresolved_File_Hunks_Renderer)(u.renderer), actions, state.marker_rows, diff)
}

// `diff` is on screen now.
@(private)
unresolved_file_adopt_render_data :: proc(u: ^Unresolved_File, diff: ^File_Diff_Metadata) {
	c := &u.computed
	if u.displayed_version == u.computed_version || !are_diff_targets_equal(diff, c.diff) do return
	merge_conflict_state_destroy(&u.displayed)
	u.displayed = make_state(c.file, c.diff, c.actions, c.marker_rows)
	u.displayed_version = u.computed_version
}

@(private)
unresolved_file_before_clean_up :: proc(u: ^Unresolved_File) {
	shell_emit_post_render(&u.shell, u.options.data, u.options.on_post_render, true)
	clear_action_elements(u)
	set_computed(u, {})
	merge_conflict_state_destroy(&u.displayed)
}

// ---------------------------------------------------------------------------------------------------------------------
// Rendering

// False when nothing had to change or the diff waits for its highlight.
unresolved_file_render :: proc(u: ^Unresolved_File, props: Unresolved_File_Render_Props) -> bool {
	if !compute_state(u, props) do return false
	view_props := props.base
	view_props.file_diff = u.computed.diff
	view_props.files = nil
	view_props.prevent_emit = true
	if !file_diff_view_render_base(&u.diff_view, view_props) do return false
	render_action_elements(u)
	if !props.prevent_emit do shell_emit_post_render(&u.shell, u.options.data, u.options.on_post_render)
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// Resolving

// The state after resolving one conflict of the current state, without showing it. `diff` replaces the current diff when a
// controlled host is further ahead. The caller owns the result: merge_conflict_state_destroy. The file's text keeps the
// remaining conflict markers as they were.
unresolved_file_resolve_conflict :: proc(
	u: ^Unresolved_File,
	conflict_index: int,
	resolution: Merge_Conflict_Resolution,
	diff: ^File_Diff_Metadata = nil,
) -> (
	next: Merge_Conflict_State,
	ok: bool,
) {
	c := &u.computed
	source := diff != nil ? diff : c.diff
	resolved := find_action(c.actions, conflict_index) or_return
	if source == nil do return
	next_diff, err := resolve_conflict(source, resolved.data, resolution)
	if err != "" {
		log.errorf("Unresolved_File: %s", err)
		return
	}
	heap := runtime.heap_allocator()
	region := resolved.conflict
	line_delta := resolved_line_count(region, resolution) - (region.end_line_index - region.start_line_index + 1)
	actions := make([]Maybe(Merge_Conflict_Diff_Action), len(c.actions), heap)
	for item, index in c.actions {
		action, present := item.?
		if !present || index == conflict_index do continue
		// Hunk indexes stay as they are; only the lines of the file after the conflict move.
		if action.conflict.start_line_index > region.end_line_index do shift_region(&action.conflict, line_delta)
		actions[index] = action
	}
	next = {
		file        = rebuild_file(c.file, next_diff.name, region, conflict_index, resolution),
		diff        = next_diff,
		actions     = actions,
		marker_rows = build_merge_conflict_marker_rows(next_diff, actions, heap),
	}
	return next, true
}

@(private = "file")
find_action :: proc(actions: []Maybe(Merge_Conflict_Diff_Action), index: int) -> (action: ^Merge_Conflict_Diff_Action, ok: bool) {
	if index < 0 || index >= len(actions) do return
	action = (&actions[index].?) or_return
	assert(action.conflict_index == index, "Unresolved_File: conflict index and action do not match")
	return action, true
}

@(private = "file")
resolved_line_count :: proc(c: Merge_Conflict_Region, resolution: Merge_Conflict_Resolution) -> int {
	current := (c.base_marker_line_index.? or_else c.separator_line_index) - c.start_line_index - 1
	incoming := c.end_line_index - c.separator_line_index - 1
	switch resolution {
	case .Current: return current
	case .Incoming: return incoming
	case .Both: return current + incoming
	}
	return 0
}

@(private = "file")
shift_region :: proc(c: ^Merge_Conflict_Region, delta: int) {
	c.start_line_index += delta
	c.start_line_number += delta
	c.separator_line_index += delta
	c.separator_line_number += delta
	c.end_line_index += delta
	c.end_line_number += delta
	if index, ok := &c.base_marker_line_index.?; ok do index^ += delta
	if number, ok := &c.base_marker_line_number.?; ok do number^ += delta
}

@(private = "file")
rebuild_file :: proc(previous: ^File_Contents, name: string, c: Merge_Conflict_Region, conflict_index: int, resolution: Merge_Conflict_Resolution) -> ^File_Contents {
	if previous == nil do return file_contents_create(name, "")
	lines := split_file_contents(previous.contents, context.temp_allocator)
	text := make([dynamic]u16, 0, len(previous.contents), context.temp_allocator)
	add :: proc(text: ^[dynamic]u16, lines: []string16, from, to: int) {
		for line in lines[clamp(from, 0, len(lines)):clamp(max(from, to), 0, len(lines))] do append(text, ..base.text_units(line))
	}
	add(&text, lines, 0, c.start_line_index)
	if resolution != .Incoming do add(&text, lines, c.start_line_index + 1, c.base_marker_line_index.? or_else c.separator_line_index)
	if resolution != .Current do add(&text, lines, c.separator_line_index + 1, c.end_line_index)
	add(&text, lines, c.end_line_index + 1, len(lines))
	cache_key := ""
	if previous.cache_key != "" do cache_key = fmt.tprintf("%s:mc-%d-%s", previous.cache_key, conflict_index, merge_conflict_resolution_name(resolution))
	return file_contents_create(previous.name, string16(text[:]), cache_key = cache_key)
}

// Uncontrolled: resolves a conflict and shows the result, as a click on its button does.
unresolved_file_resolve_and_render :: proc(u: ^Unresolved_File, conflict_index: int, resolution: Merge_Conflict_Resolution) {
	action, found := find_action(u.computed.actions, conflict_index)
	if !found do return
	payload := Merge_Conflict_Action_Payload{resolution, action.conflict}
	next, ok := unresolved_file_resolve_conflict(u, conflict_index, resolution)
	if !ok do return
	set_computed(u, next)
	if file_diff_view_get_diff_for_next_render(&u.diff_view, next.diff) != next.diff {
		// The pool has to highlight it first. Starting that without rendering avoids moving the rows twice: the highlight
		// asks for the render.
		diff_hunks_renderer_render_diff(u.renderer, next.diff, u.render_range.? or_else DEFAULT_RENDER_RANGE)
	} else {
		unresolved_file_render(u, {base = {force_render = true}})
	}
	if u.conflict_options.on_merge_conflict_resolve != nil {
		file := file_contents_retain(next.file)
		u.conflict_options.on_merge_conflict_resolve(u.options.data, file, payload)
		file_contents_release(file)
	}
}

@(private)
unresolved_file_handle_action_click :: proc(component: rawptr, target: Merge_Conflict_Action_Target) {
	u := (^File_Diff_View)(component).unresolved
	on_action := u.conflict_options.on_merge_conflict_action
	// When controlled, the next diff may use an index for another conflict: clicks on the old diff do not count. Built-in
	// resolution keeps the indexes, so the remaining conflicts can be clicked while the highlight is pending.
	if on_action != nil && !are_diff_targets_equal(file_diff_view_get_rendered_diff(&u.diff_view), u.computed.diff) do return
	action, ok := find_action(u.displayed.actions, target.conflict_index)
	if !ok do return
	if on_action != nil do on_action(u.options.data, {target.resolution, action.conflict}, u)
	else do unresolved_file_resolve_and_render(u, target.conflict_index, target.resolution)
}

// ---------------------------------------------------------------------------------------------------------------------
// The host's action elements

@(private = "file")
drop_action_element :: proc(a: ^Action_Element) {
	dom.destroy(a.element)
	delete(a.name, runtime.heap_allocator())
}

@(private = "file")
clear_action_elements :: proc(u: ^Unresolved_File) {
	for &a in u.action_elements do drop_action_element(&a)
	clear(&u.action_elements)
}

@(private = "file")
render_action_elements :: proc(u: ^Unresolved_File) {
	diff := file_diff_view_get_rendered_diff(&u.diff_view)
	render := u.conflict_options.render_merge_conflict_action
	if u.container == nil || u.conflict_options.actions_type != .Custom || render == nil || len(u.displayed.actions) == 0 || diff == nil {
		clear_action_elements(u)
		return
	}
	next := make([dynamic]Action_Element, 0, len(u.displayed.actions), runtime.heap_allocator())
	outer: for &item, index in u.displayed.actions {
		action := (&item.?) or_continue
		assert(action.conflict_index == index, "Unresolved_File: conflict index and action do not match")
		anchor := get_merge_conflict_action_anchor(action, diff) or_continue
		name := get_merge_conflict_action_slot_name(anchor.hunk_index, anchor.line_index, index, context.temp_allocator)
		for old, i in u.action_elements {
			if old.index != index || old.name != name || !are_merge_conflict_actions_equal(old.action, action^) do continue
			append(&next, old)
			unordered_remove(&u.action_elements, i)
			continue outer
		}
		content := render(u.options.data, action, u)
		if content == nil do continue
		append(&next, Action_Element{index, strings.clone(name, runtime.heap_allocator()), shell_append_slotted(&u.shell, name, content), action^})
	}
	clear_action_elements(u)
	delete(u.action_elements)
	u.action_elements = next
}
