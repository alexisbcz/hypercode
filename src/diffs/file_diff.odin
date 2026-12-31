// Ported from pierre/packages/diffs/src/components/FileDiff.ts (Apache-2.0)
// Shows the diff of one file, split or unified, with highlighting, annotations, selection, expandable context and a header, in
// a container with its own shadow root.
//
// The host creates a File_Diff_View, calls file_diff_view_render with a diff (or an old and a new file) and a parent, and
// calls it again when something changed. Editing is not part of it: `on_open_in_editor` asks the host to show a line in the
// real editor, and staging or accepting changes goes through annotations, the header slots, the gutter utility and the
// selection callbacks (see diff_changed_lines_in_range and diff_accept_reject_hunk).
package diffs

import "base:runtime"
import "core:log"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"

@(private = "file")
SEPARATOR_LOADING_DELAY_MS :: 200
@(private = "file")
SEPARATOR_ERROR_DURATION_MS :: 2000
@(private = "file")
PRIME_TIMEOUT_MS :: 300

// Every callback gets `data` (of Interaction_Options). Elements a callback returns belong to the component, which destroys
// them when they are no longer shown, unless the host retained them. Strings must stay valid until other options are set.
File_Diff_View_Options :: struct {
	using diff:                    Base_Diff_Options,
	using interaction:             Interaction_Options,
	render_header_prefix:          proc(data: rawptr, diff: ^File_Diff_Metadata) -> ^dom.Node,
	render_header_filename_suffix: proc(data: rawptr, diff: ^File_Diff_Metadata) -> ^dom.Node,
	render_header_metadata:        proc(data: rawptr, diff: ^File_Diff_Metadata) -> ^dom.Node,
	render_custom_header:          proc(data: rawptr, diff: ^File_Diff_Metadata) -> ^dom.Node, // replaces the whole header
	render_annotation:             proc(data: rawptr, annotation: Diff_Line_Annotation, diff: ^File_Diff_Metadata) -> ^dom.Element,
	render_gutter_utility:         proc(data: rawptr) -> ^dom.Element, // file_diff_view_get_hovered_line tells the line
	render_hunk_separator:         proc(data: rawptr, view: ^File_Diff_View, hunk: Hunk_Data) -> ^dom.Element, // for hunk_separators = .Custom
	on_post_render:                Post_Render_Proc,
	on_open_in_editor:             proc(data: rawptr, target: Editor_Target),
}

// A diff and the annotations that go with it.
@(private)
Diff_Render_Data :: struct {
	diff:        ^File_Diff_Metadata, // retained
	annotations: []Diff_Line_Annotation, // owned
}

@(private = "file")
Separator_State :: enum u8 {
	Waiting,
	Loading,
	Error,
}

// What the separator the user clicked shows while the files load.
@(private = "file")
Separator_Feedback :: struct {
	hunk_index: int,
	side:       Selection_Side,
	status:     ^dom.Element, // retained; announces the state to screen readers
	state:      Separator_State,
	timer:      base.Timer,
}

@(private)
Diff_Load_State :: struct {
	diff:      ^File_Diff_Metadata, // retained
	request:   ^Load_Request, // nil when the files are not loading
	separator: Maybe(Separator_Feedback),
}

// One call of the loader. It lives until the loader answered and everything started for it has ended.
@(private)
Load_Request :: struct {
	view:         ^File_Diff_View, // nil once the view no longer wants the files
	diff:         ^File_Diff_Metadata, // the partial diff, retained
	next_diff:    ^File_Diff_Metadata, // the loaded copy for a Code_View, retained
	files:        File_Diff_Loaded_Files, // retained
	err:          string, // owned
	timer:        base.Timer,
	priming:      bool, // the pool still highlights the loaded diff
	continued:    bool,
}

@(private = "file")
Separator_Element :: struct {
	element: ^dom.Element,
	data:    Hunk_Data,
}

File_Diff_View :: struct {
	using shell:           Component_Shell,
	options:               File_Diff_View_Options, // read-only, see file_diff_view_set_options
	virtual:               ^Virtualized_File_Diff, // the component this is part of, or nil
	unresolved:            ^Unresolved_File, // the component this is part of, or nil
	renderer:              ^Diff_Hunks_Renderer,
	file_diff:             ^File_Diff_Metadata, // the latest input, retained
	deletion_file:         ^File_Contents, // the pair file_diff was made from, retained; nil when it was given as a diff
	addition_file:         ^File_Contents,
	rendered:              Maybe(Diff_Render_Data), // on screen; absent until a diff is rendered
	// The next diff and its annotations, kept together until that diff renders: highlighting can keep the previous one shown.
	pending:               Maybe(Diff_Render_Data),
	force_render_override: bool,
	render_range:          Maybe(Render_Range),
	load_state:            ^Diff_Load_State,
	separator_elements:    [dynamic]Separator_Element,
	enabled:               bool,
}

File_Diff_View_Render_Props :: struct {
	file_diff:         ^File_Diff_Metadata, // nil: `files`, or the current diff. The component keeps its own reference.
	files:             Maybe(Diff_File_Input), // parsed when they changed
	container:         ^dom.Element, // nil: the current one, or a new one
	container_wrapper: ^dom.Element, // the container is appended to it
	line_annotations:  Maybe([]Diff_Line_Annotation), // nil: unchanged. Copied.
	render_range:      Maybe(Render_Range),
	force_render:      bool,
	prevent_emit:      bool,
	keep_files:        bool, // file_diff belongs to the stored pair of files
	defer_managers:    bool, // the caller calls file_diff_view_flush_managers
}

// Destroy it with file_diff_view_destroy. `pool` may be nil: highlighting then runs on the main thread.
file_diff_view_create :: proc(doc: ^dom.Document, options: File_Diff_View_Options, pool: ^Worker_Pool_Manager = nil) -> ^File_Diff_View {
	v := new(File_Diff_View, runtime.heap_allocator())
	v.renderer = diff_hunks_renderer_create(file_diff_view_renderer_options(options), v, file_diff_view_handle_highlight, pool)
	file_diff_view_init(v, doc, options)
	return v
}

// The caller has set `renderer`.
@(private)
file_diff_view_init :: proc(v: ^File_Diff_View, doc: ^dom.Document, options: File_Diff_View_Options) {
	shell_init(&v.shell, doc, .Diff, v, handle_open_line)
	v.separator_elements.allocator = runtime.heap_allocator()
	v.options = options
	v.enabled = true
	file_diff_view_sync_interaction_options(v)
}

file_diff_view_destroy :: proc(v: ^File_Diff_View) {
	file_diff_view_deinit(v)
	diff_hunks_renderer_destroy(v.renderer)
	free(v, runtime.heap_allocator())
}

// Leaves the renderer to the caller.
@(private)
file_diff_view_deinit :: proc(v: ^File_Diff_View) {
	file_diff_view_clean_up(v)
	drop_load_state(v)
	delete(v.separator_elements)
	shell_destroy(&v.shell)
}

@(private)
file_diff_view_renderer_options :: proc(options: File_Diff_View_Options) -> Diff_Hunks_Renderer_Options {
	return {diff = options.diff, header_render_mode = options.render_custom_header != nil ? .Custom : .Default}
}

@(private)
file_diff_view_handle_highlight :: proc(data: rawptr) {file_diff_view_rerender((^File_Diff_View)(data))}

// ---------------------------------------------------------------------------------------------------------------------
// Lines

@(private = "file")
handle_open_line :: proc(owner: rawptr, line_number: int, side: Selection_Side) {
	v := (^File_Diff_View)(owner)
	diff := file_diff_view_get_rendered_diff(v)
	if v.options.on_open_in_editor == nil || diff == nil do return
	line, _ := get_new_file_line(diff, line_number, side)
	v.options.on_open_in_editor(v.options.data, {diff.name, line})
}

// The line of the new file to go to for a line of the diff: the line itself for unchanged text, the first line a change
// added for a deleted one, or the line after a deletion that added nothing. ok = false when the diff does not have the line;
// the number is then a guess.
get_new_file_line :: proc(diff: ^File_Diff_Metadata, line_number: int, side: Selection_Side) -> (line: int, ok: bool) {
	if side == .Additions do return line_number, true
	offset := 0 // new number - old number of the unchanged lines before the hunk
	for hunk in diff.hunks {
		deletion, addition := hunk.deletion_start, hunk.addition_start
		if line_number < deletion do return max(line_number + offset, 1), !diff.is_partial
		for content in hunk.hunk_content {
			if content.type == .Context {
				if line_number < deletion + content.lines do return addition + line_number - deletion, true
				deletion += content.lines
				addition += content.lines
			} else {
				if line_number < deletion + content.deletions do return max(addition, 1), true
				deletion += content.deletions
				addition += content.additions
			}
		}
		offset = addition - deletion
	}
	return max(line_number + offset, 1), !diff.is_partial
}

// The changed lines a selection covers, for staging or reverting them: old-file and new-file numbers in order. The slices are
// allocated with `allocator`.
diff_changed_lines_in_range :: proc(diff: ^File_Diff_Metadata, range: Selected_Line_Range, allocator := context.allocator) -> (deletions, additions: []int) {
	removed, added := make([dynamic]int, allocator), make([dynamic]int, allocator)
	side := range.side.? or_else .Additions
	first, first_ok := get_line_index_for_diff(diff, range.start, side)
	last, last_ok := get_line_index_for_diff(diff, range.end, range.end_side.? or_else side)
	if first_ok && last_ok {
		// The unified order runs through the deletions of a change before its additions, as the selection does on screen.
		low, high := min(first.unified, last.unified), max(first.unified, last.unified)
		for hunk in diff.hunks {
			unified, deletion, addition := hunk.unified_line_start, hunk.deletion_start, hunk.addition_start
			for content in hunk.hunk_content {
				if content.type == .Context {
					unified += content.lines
					deletion += content.lines
					addition += content.lines
					continue
				}
				for i in 0 ..< content.deletions do if at := unified + i; at >= low && at <= high do append(&removed, deletion + i)
				for i in 0 ..< content.additions do if at := unified + content.deletions + i; at >= low && at <= high do append(&added, addition + i)
				unified += content.deletions + content.additions
				deletion += content.deletions
				addition += content.additions
			}
		}
	}
	return removed[:], added[:]
}

// Where a line sits in the diff on screen.
file_diff_view_get_line_index :: proc(v: ^File_Diff_View, line_number: int, side := Selection_Side.Additions) -> (index: Line_Index, ok: bool) {
	diff := file_diff_view_get_rendered_diff(v)
	if diff == nil do return
	return get_line_index_for_diff(diff, line_number, side)
}

// Whether a line is hidden in collapsed unchanged context, so that it has no row.
file_diff_view_is_line_in_collapsed_context :: proc(v: ^File_Diff_View, line_number: int, side := Selection_Side.Additions) -> bool {
	diff := displayed_or_input_diff(v)
	if diff == nil do return false
	return is_diff_line_in_collapsed_context(diff, line_number, side, file_diff_view_expanded_hunks(v, true), collapsed_context_threshold(v))
}

@(private = "file")
displayed_or_input_diff :: proc(v: ^File_Diff_View) -> ^File_Diff_Metadata {
	diff := file_diff_view_get_rendered_diff(v)
	return diff != nil ? diff : v.file_diff
}

@(private)
collapsed_context_threshold :: proc(v: ^File_Diff_View) -> int {
	return v.options.collapsed_context_threshold.? or_else DEFAULT_COLLAPSED_CONTEXT_THRESHOLD
}

// The expansion state. In a Code_View expansions wait for the next layout; `include_pending` counts them.
@(private)
file_diff_view_expanded_hunks :: proc(v: ^File_Diff_View, include_pending: bool) -> Expanded_Hunks {
	if v.options.expand_unchanged do return {all = true}
	if include_pending && v.virtual != nil && v.virtual.has_pending_expanded_hunks do return {regions = &v.virtual.pending_expanded_hunks}
	return {regions = diff_hunks_renderer_get_expanded_hunks_map(v.renderer)}
}

// Expands collapsed context so that a line gets a row: from the nearest edge of the gap, far enough to reach the line plus
// one normal expansion. False when the line needs no expansion or cannot be shown.
file_diff_view_reveal_line :: proc(v: ^File_Diff_View, line_number: int, side := Selection_Side.Additions) -> bool {
	diff := displayed_or_input_diff(v)
	if diff == nil || diff.is_partial || v.options.expand_unchanged do return false
	threshold := collapsed_context_threshold(v)
	step := v.options.expansion_line_count.? or_else DEFAULT_EXPANSION_LINE_COUNT
	expanded := file_diff_view_expanded_hunks(v, false)
	for &hunk, hunk_index in diff.hunks {
		start, end := get_hunk_line_range(&hunk, side)
		if line_number < start {
			region := get_expanded_region(diff.is_partial, hunk.collapsed_before, expanded, hunk_index, threshold)
			gap_start := start - region.range_size
			if region.render_all || line_number < gap_start + region.from_start || line_number >= start - region.from_end do return false
			from_start := line_number - (gap_start + region.from_start) + 1
			from_end := start - region.from_end - line_number
			if from_start <= from_end do file_diff_view_expand_hunk(v, hunk_index, .Up, from_start + step)
			else do file_diff_view_expand_hunk(v, hunk_index, .Down, from_end + step)
			return true
		}
		if line_number < end do return false
	}
	region, has_region := get_trailing_expanded_region(diff, len(diff.hunks) - 1, expanded, threshold)
	if !has_region || region.render_all do return false
	_, trailing_start := get_hunk_line_range(&diff.hunks[len(diff.hunks) - 1], side)
	if line_number < trailing_start + region.from_start || line_number >= trailing_start + region.range_size do return false
	file_diff_view_expand_hunk(v, len(diff.hunks), .Up, line_number - (trailing_start + region.from_start) + 1 + step)
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// Diffs and annotations

@(private = "file")
make_data :: proc(diff: ^File_Diff_Metadata, annotations: []Diff_Line_Annotation) -> Diff_Render_Data {
	return {file_diff_retain(diff), slice.clone(annotations, runtime.heap_allocator())}
}

@(private = "file")
set_data :: proc(slot: ^Maybe(Diff_Render_Data), next: Maybe(Diff_Render_Data)) {
	old, ok := slot.?
	slot^ = next
	if !ok do return
	file_diff_release(old.diff)
	delete(old.annotations, runtime.heap_allocator())
}

// The displayed diff, or nil. While a replacement is highlighted this is still the previous one.
file_diff_view_get_rendered_diff :: proc(v: ^File_Diff_View) -> ^File_Diff_Metadata {
	data, _ := v.rendered.?
	return data.diff
}

// The annotations of the displayed diff. Borrowed until the next render.
@(private)
file_diff_view_rendered_annotations :: proc(v: ^File_Diff_View) -> []Diff_Line_Annotation {
	data, _ := v.rendered.?
	return data.annotations
}

@(private)
file_diff_view_latest_annotations :: proc(v: ^File_Diff_View) -> []Diff_Line_Annotation {
	if data, ok := v.pending.?; ok do return data.annotations
	return file_diff_view_rendered_annotations(v)
}

// Pending annotations count only when their diff is the one that renders.
@(private)
file_diff_view_annotations_for :: proc(v: ^File_Diff_View, diff: ^File_Diff_Metadata) -> []Diff_Line_Annotation {
	if data, ok := v.pending.?; ok && are_diff_targets_equal(diff, data.diff) do return data.annotations
	return file_diff_view_rendered_annotations(v)
}

@(private)
file_diff_view_is_new_annotations :: proc(v: ^File_Diff_View, annotations: []Diff_Line_Annotation) -> bool {
	return !are_diff_line_annotations_equal(annotations, file_diff_view_latest_annotations(v))
}

@(private = "file")
set_file_diff :: proc(v: ^File_Diff_View, diff: ^File_Diff_Metadata) {
	// The feedback goes while the rows on screen still belong to the old input.
	if v.load_state != nil && v.load_state.diff != diff {
		clear_separator_feedback(v)
		drop_load_state(v)
	}
	file_diff_retain(diff)
	file_diff_release(v.file_diff)
	v.file_diff = diff
}

@(private = "file")
set_files :: proc(v: ^File_Diff_View, old_file, new_file: ^File_Contents) {
	file_contents_retain(old_file)
	file_contents_retain(new_file)
	file_contents_release(v.deletion_file)
	file_contents_release(v.addition_file)
	v.deletion_file, v.addition_file = old_file, new_file
}

// Stores a new input. False when it is the same diff.
@(private)
file_diff_view_update_input_diff :: proc(v: ^File_Diff_View, diff: ^File_Diff_Metadata, annotations: Maybe([]Diff_Line_Annotation)) -> bool {
	if are_diff_targets_equal(v.file_diff, diff) do return false
	line_cuts_clear(&v.renderer.line_cuts)
	next := make_data(diff, annotations.? or_else file_diff_view_latest_annotations(v))
	set_file_diff(v, diff)
	set_data(&v.pending, next)
	return true
}

// Copies the annotations; the next render shows them.
file_diff_view_set_line_annotations :: proc(v: ^File_Diff_View, annotations: []Diff_Line_Annotation) {
	if v.virtual != nil {
		if virtualized_file_diff_sync_line_annotations(v.virtual, annotations) do v.force_render_override = true
		return
	}
	file_diff_view_store_line_annotations(v, annotations)
}

@(private)
file_diff_view_store_line_annotations :: proc(v: ^File_Diff_View, annotations: []Diff_Line_Annotation) {
	if v.file_diff != nil do set_data(&v.pending, make_data(v.file_diff, annotations))
}

// Records the diff now on screen. Its pending annotations become the displayed ones; annotations of a diff that still waits
// for its highlight stay pending.
@(private = "file")
adopt_render_data :: proc(v: ^File_Diff_View, diff: ^File_Diff_Metadata) {
	pending, has_pending := v.pending.?
	if has_pending && are_diff_targets_equal(diff, pending.diff) {
		set_data(&v.rendered, make_data(diff, pending.annotations))
		set_data(&v.pending, nil)
	} else if file_diff_view_get_rendered_diff(v) != diff {
		set_data(&v.rendered, make_data(diff, file_diff_view_rendered_annotations(v)))
	}
	if v.unresolved != nil do unresolved_file_adopt_render_data(v.unresolved, diff)

	if v.load_state == nil || v.pre == nil do return
	feedback, has_feedback := &v.load_state.separator.?
	if !has_feedback do return
	if feedback.status.parent != v.pre.parent {
		dom.insert_after(v.pre, feedback.status)
		announce(feedback)
	}
	if feedback.state != .Waiting do sync_separator_feedback(v, feedback.hunk_index)
}

// The diff the next render shows: the renderer keeps the previous diff until the new one is highlighted. A collapsed diff has
// no rows on screen, so it changes at once.
@(private)
file_diff_view_get_diff_for_next_render :: proc(v: ^File_Diff_View, diff: ^File_Diff_Metadata) -> ^File_Diff_Metadata {
	return v.options.collapsed ? diff : diff_hunks_renderer_get_diff_for_next_render(v.renderer, diff)
}

// ---------------------------------------------------------------------------------------------------------------------
// Options and state

file_diff_view_set_options :: proc(v: ^File_Diff_View, options: File_Diff_View_Options) {
	if v.virtual != nil {
		virtualized_file_diff_set_options(v.virtual, options)
		return
	}
	file_diff_view_store_options(v, options)
}

@(private)
file_diff_view_store_options :: proc(v: ^File_Diff_View, options: File_Diff_View_Options) {
	v.options = options
	sync_render_options(v)
	v.managers_dirty = true
}

@(private = "file")
sync_render_options :: proc(v: ^File_Diff_View) {
	options := file_diff_view_renderer_options(v.options)
	if v.renderer.options.load_diff_files.call != nil && options.load_diff_files.call == nil && v.file_diff != nil && v.file_diff.is_partial {
		clear_hunk_expansions(v)
	}
	diff_hunks_renderer_set_options(v.renderer, options)
	file_diff_view_sync_interaction_options(v)
}

@(private)
file_diff_view_sync_interaction_options :: proc(v: ^File_Diff_View) {
	o := &v.options
	line_info := o.hunk_separators == .Line_Info || o.hunk_separators == .Line_Info_Basic
	if v.load_state != nil && (o.load_diff_files.call == nil || !line_info) do clear_separator_feedback(v)
	interaction_manager_set_options(
		&v.interaction_manager,
		{
			base = o.interaction,
			uses_custom_gutter_utility = o.render_gutter_utility != nil,
			component = v,
			on_line_expand = proc(component: rawptr, target: Line_Expansion_Target) {
				view := (^File_Diff_View)(component)
				diff_hunks_renderer_expand_line(view.renderer, {target.addition_line_number.? or_else 0, target.deletion_line_number.? or_else 0})
				file_diff_view_rerender(view)
			},
			on_hunk_expand = line_info || o.hunk_separators == .Custom ? handle_expand_hunk : nil,
			on_merge_conflict_action_click = v.unresolved != nil ? unresolved_file_handle_action_click : nil,
			get_line_index = proc(component: rawptr, line_number: int, side: Maybe(Selection_Side)) -> (Line_Index, bool) {
				return file_diff_view_get_line_index((^File_Diff_View)(component), line_number, side.? or_else .Additions)
			},
		},
	)
}

// Switches between light and dark without rendering the rows again.
file_diff_view_set_theme_type :: proc(v: ^File_Diff_View, theme_type: Theme_Types) {
	assert(v.virtual == nil || v.virtual.host.simple != nil, "change the options of the Code_View instead")
	if v.options.theme_type == theme_type do return
	v.options.theme_type = theme_type
	shell_apply_cached_theme(&v.shell, theme_type, v.options.theme)
}

// The theme of the pool changed. Views with a pool notice by themselves.
file_diff_view_on_theme_change :: proc(v: ^File_Diff_View) {
	file_diff_view_rerender(v)
}

// From the first container until clean up. A Code_View renders its items again itself.
@(private = "file")
subscribe_to_theme :: proc(v: ^File_Diff_View) {
	if v.renderer.pool == nil || v.virtual != nil && v.virtual.host.advanced != nil do return
	worker_pool_manager_subscribe_to_theme_changes(v.renderer.pool, {v, proc(data: rawptr) {file_diff_view_on_theme_change((^File_Diff_View)(data))}})
}

file_diff_view_get_hovered_line :: proc(v: ^File_Diff_View) -> (line: Hovered_Line_Result, ok: bool) {
	return interaction_manager_get_hovered_line(&v.interaction_manager)
}

file_diff_view_set_selected_lines :: proc(v: ^File_Diff_View, range: Maybe(Selected_Line_Range), options := Selection_Write_Options{}) {
	interaction_manager_set_selection(&v.interaction_manager, range, options)
}

// Marks the line the real editor is on. nil removes the mark.
file_diff_view_set_editor_active_line :: proc(v: ^File_Diff_View, line_number: Maybe(int), line_number_only := false, side := Selection_Side.Additions) {
	interaction_manager_set_editor_active_line(&v.interaction_manager, line_number, line_number_only, side)
}

file_diff_view_get_code_scroll_left :: proc(v: ^File_Diff_View) -> f64 {return code_columns_scroll_left(&v.code_columns)}
file_diff_view_set_code_scroll_left :: proc(v: ^File_Diff_View, position: f64) {code_columns_set_scroll_left(&v.code_columns, position)}

file_diff_view_flush_managers :: proc(v: ^File_Diff_View) {
	o := &v.options
	wrap := o.overflow == .Wrap
	annotations := len(file_diff_view_rendered_annotations(v)) > 0
	apply := o.hunk_separators == .Custom || !wrap && (annotations || v.unresolved != nil)
	shell_flush_managers(
		&v.shell,
		{overflow = o.overflow, split = o.diff_style == .Split, disable_annotations = wrap || !annotations, column_variables = apply ? .Apply : .Measure},
	)
}

// Highlights the diff ahead of showing it. Does nothing without a pool.
file_diff_view_prime_highlight_cache :: proc(v: ^File_Diff_View, diff: ^File_Diff_Metadata = nil) {
	target := diff != nil ? diff : v.file_diff
	if target != nil do diff_hunks_renderer_prime_highlight_cache(v.renderer, target)
}

// Takes the diff off the screen. With `recycle` the component keeps its input and highlight, and
// file_diff_view_virtualized_setup makes it usable again.
file_diff_view_clean_up :: proc(v: ^File_Diff_View, recycle := false) {
	if v.virtual != nil {
		virtualized_file_diff_clean_up(v.virtual, recycle)
		return
	}
	if v.unresolved != nil do unresolved_file_before_clean_up(v.unresolved)
	file_diff_view_clean_up_base(v, recycle)
}

@(private)
file_diff_view_clean_up_base :: proc(v: ^File_Diff_View, recycle: bool) {
	shell_emit_post_render(&v.shell, v.options.data, v.options.on_post_render, true)
	if v.renderer.pool != nil do worker_pool_manager_unsubscribe_to_theme_changes(v.renderer.pool, v)
	v.render_range = nil
	if !recycle {
		set_file_diff(v, nil)
	} else if v.load_state != nil {
		// Only messages written while offscreen need announcing on return.
		if feedback, ok := &v.load_state.separator.?; ok && feedback.status.parent != nil {
			dom.remove(feedback.status)
			dom.set_text_utf8(feedback.status, "")
		}
	}
	clear_separator_elements(v)
	shell_clean_up(&v.shell)
	if recycle {
		diff_hunks_renderer_recycle(v.renderer)
	} else {
		diff_hunks_renderer_clean_up(v.renderer)
		set_data(&v.rendered, nil)
		set_data(&v.pending, nil)
		set_files(v, nil, nil)
	}
	v.enabled = false
}

@(private)
file_diff_view_virtualized_setup :: proc(v: ^File_Diff_View) {v.enabled = true}

// ---------------------------------------------------------------------------------------------------------------------
// Expanding hunks

@(private = "file")
handle_expand_hunk :: proc(component: rawptr, hunk_index: int, direction: Expansion_Directions, expansion_line_count: Maybe(int), side: Selection_Side) {
	v := (^File_Diff_View)(component)
	// Hunk indexes belong to the displayed diff.
	if !are_diff_targets_equal(file_diff_view_get_rendered_diff(v), v.file_diff) do return
	if v.options.hunk_separators == .Custom {
		file_diff_view_expand_hunk(v, hunk_index, direction, expansion_line_count)
		return
	}
	if v.load_state != nil do if feedback, ok := v.load_state.separator.?; ok {
		if feedback.state != .Error do return
		clear_separator_feedback(v)
	}
	diff := v.file_diff
	file_diff_view_expand_hunk(v, hunk_index, direction, expansion_line_count)

	if v.load_state == nil || v.load_state.request == nil || v.load_state.diff != diff do return
	status := dom.create_element(v.doc, "span")
	dom.set_attribute(status, "role", "status")
	dom.set_attribute(status, "data-separator-status", "")
	if v.pre != nil do dom.insert_after(v.pre, status)
	v.load_state.separator = Separator_Feedback {
		hunk_index = hunk_index,
		side       = side,
		status     = dom.node_retain(status),
		timer      = base.set_timeout(SEPARATOR_LOADING_DELAY_MS, v, proc(data: rawptr) {
			view := (^File_Diff_View)(data)
			feedback := &view.load_state.separator.?
			feedback.timer = 0
			feedback.state = .Loading
			announce(feedback)
			sync_separator_feedback(view, feedback.hunk_index)
		}),
	}
}

// Shows more of a collapsed region; the index after the last hunk is the region at the end of the file. A partial diff loads
// its files first.
file_diff_view_expand_hunk :: proc(v: ^File_Diff_View, hunk_index: int, direction: Expansion_Directions, expansion_line_count: Maybe(int) = nil) {
	if v.virtual != nil {
		virtualized_file_diff_expand_hunk(v.virtual, hunk_index, direction, expansion_line_count)
		return
	}
	file_diff_view_load_files_if_necessary(v)
	diff_hunks_renderer_expand_hunk(v.renderer, hunk_index, direction, expansion_line_count)
	file_diff_view_rerender(v)
}

@(private = "file")
clear_hunk_expansions :: proc(v: ^File_Diff_View) {
	if v.virtual != nil do virtualized_file_diff_clear_pending_expansions(v.virtual)
	if len(diff_hunks_renderer_get_expanded_hunks_map(v.renderer)^) > 0 do diff_hunks_renderer_set_expanded_hunks_map(v.renderer, nil)
}

@(private = "file")
separator_message :: proc(state: Separator_State) -> string {
	return state == .Error ? MESSAGE_FAILED_TO_LOAD_UNCHANGED_LINES : MESSAGE_LOADING_UNCHANGED_LINES
}

@(private = "file")
announce :: proc(feedback: ^Separator_Feedback) {
	if feedback.state != .Waiting do dom.set_text_utf8(feedback.status, separator_message(feedback.state))
}

// Puts the state into the separator's row. A Code_View can remove the row and render it again.
@(private = "file")
sync_separator_feedback :: proc(v: ^File_Diff_View, hunk_index: int) {
	if v.pre == nil || file_diff_view_get_rendered_diff(v) != v.file_diff do return
	feedback: Maybe(Separator_Feedback)
	if v.load_state != nil do feedback = v.load_state.separator
	f, active := feedback.?
	clicked := v.reconcilers[.Unified].gutter
	if clicked == nil do clicked = v.reconcilers[active && f.side == .Additions ? .Additions : .Deletions].gutter
	index := int_text(hunk_index)
	for &r in v.reconcilers {
		if r.gutter == nil do continue
		for row := dom.first_element(r.gutter); row != nil; row = dom.next_element(row) {
			if value, _ := dom.get_attribute(row, "data-expand-index"); value != index do continue
			loading := active && f.state == .Loading && r.gutter == clicked
			failed := active && f.state == .Error
			dom.toggle_attribute(row, "data-separator-loading", loading)
			dom.toggle_attribute(row, "data-separator-error", failed)
			label := dom.query(row, "[data-unmodified-lines]")
			if label == nil do continue
			original, has_original := dom.get_attribute(label, "data-original-label")
			if loading || failed {
				if !has_original do dom.set_attribute(label, "data-original-label", base.utf16_to_string(dom.text_content(label, context.temp_allocator), context.temp_allocator))
				dom.set_text_utf8(label, separator_message(f.state))
			} else if has_original {
				dom.set_text_utf8(label, original)
				dom.remove_attribute(label, "data-original-label")
			}
		}
	}
}

@(private = "file")
clear_separator_feedback :: proc(v: ^File_Diff_View) {
	if v.load_state == nil do return
	feedback, ok := v.load_state.separator.?
	if !ok do return
	base.clear_timeout(feedback.timer)
	v.load_state.separator = nil
	if feedback.status.parent != nil do dom.remove(feedback.status)
	dom.node_release(feedback.status)
	if feedback.state != .Waiting do sync_separator_feedback(v, feedback.hunk_index)
	if v.load_state.request == nil do drop_load_state(v)
}

// ---------------------------------------------------------------------------------------------------------------------
// Loading the files of a partial diff

@(private)
can_hydrate_diff :: proc(diff: ^File_Diff_Metadata) -> bool {
	return diff.is_partial && (diff.type == .Change || diff.type == .Rename_Changed || diff.type == .Rename_Pure)
}

@(private)
file_diff_view_load_files_if_necessary :: proc(v: ^File_Diff_View) {
	if v.virtual != nil && virtualized_file_diff_has_pending_hydration(v.virtual) do return
	diff := v.file_diff
	loader := v.options.load_diff_files
	if diff == nil || !can_hydrate_diff(diff) || v.load_state != nil && v.load_state.request != nil do return
	if loader.call == nil {
		log.error("File_Diff_View: load_diff_files is required to load the files of a partial diff")
		return
	}
	heap := runtime.heap_allocator()
	if v.load_state == nil {
		v.load_state = new(Diff_Load_State, heap)
		v.load_state.diff = file_diff_retain(diff)
	}
	request := new(Load_Request, heap)
	request.view = v
	request.diff = file_diff_retain(diff)
	v.load_state.request = request
	loader.call(loader.data, diff, request, proc(done_data: rawptr, files: File_Diff_Loaded_Files, err: string) {
		r := (^Load_Request)(done_data)
		r.files = {file_contents_retain(files.old_file), file_contents_retain(files.new_file)}
		r.err = strings.clone(err, runtime.heap_allocator())
		// The loader may answer at once, inside the click that asked.
		base.queue_microtask(r, handle_files_loaded)
	})
}

@(private = "file")
handle_files_loaded :: proc(data: rawptr) {
	r := (^Load_Request)(data)
	v := r.view
	if v == nil {
		free_request(r)
		return
	}
	if r.err == "" && v.file_diff == r.diff && r.diff.is_partial {
		err := ""
		primed := r.diff
		// A Code_View has to anchor the scroll position first, so it gets a copy and takes it in its next layout.
		if v.virtual != nil && v.virtual.host.advanced != nil {
			r.next_diff, err = hydrate_partial_diff_clone(r.diff, r.files, v.options.parse_diff_options)
			primed = r.next_diff
		} else {
			err = hydrate_partial_diff(r.diff, r.files, v.options.parse_diff_options)
			if err == "" do file_diff_view_set_hydrated_state(v, r.files)
		}
		r.err = strings.clone(err, runtime.heap_allocator())
		if err == "" {
			// Waits a moment for the highlight, so that the lines do not appear plain first.
			r.priming = diff_hunks_renderer_prime_highlight_cache(v.renderer, primed, r, proc(prime_data: rawptr) {
				request := (^Load_Request)(prime_data)
				request.priming = false
				if request.continued do free_request(request)
				else do finish_request(request)
			})
			if r.priming {
				r.timer = base.set_timeout(PRIME_TIMEOUT_MS, r, proc(timer_data: rawptr) {
					request := (^Load_Request)(timer_data)
					request.timer = 0
					finish_request(request)
				})
				return
			}
		}
	}
	finish_request(r)
}

// Shows the loaded diff and lets go of the request.
@(private = "file")
finish_request :: proc(r: ^Load_Request) {
	v := r.view
	r.continued = true
	base.clear_timeout(r.timer)
	r.timer = 0
	failed := r.err != ""
	if failed do log.errorf("File_Diff_View: loading files failed: %s", r.err)
	if v != nil {
		current := !failed && v.file_diff == r.diff
		if current && v.virtual != nil do virtualized_file_diff_take_loaded(v.virtual, r.diff, r.next_diff, r.files)
		else if current && v.enabled do file_diff_view_rerender(v)
		if v.load_state != nil && v.load_state.request == r {
			v.load_state.request = nil
			finish_file_load(v, failed)
		}
	}
	r.view = nil
	if !r.priming do free_request(r)
}

@(private = "file")
free_request :: proc(r: ^Load_Request) {
	heap := runtime.heap_allocator()
	file_diff_release(r.diff)
	file_diff_release(r.next_diff)
	file_contents_release(r.files.old_file)
	file_contents_release(r.files.new_file)
	delete(r.err, heap)
	free(r, heap)
}

@(private = "file")
finish_file_load :: proc(v: ^File_Diff_View, failed: bool) {
	// A retry should show only the lines the new click asks for.
	if failed && v.file_diff != nil && v.file_diff.is_partial do clear_hunk_expansions(v)
	feedback, ok := &v.load_state.separator.?
	if !ok {
		drop_load_state(v)
	} else if !failed {
		clear_separator_feedback(v)
	} else if feedback.state != .Error {
		base.clear_timeout(feedback.timer)
		feedback.state = .Error
		announce(feedback)
		sync_separator_feedback(v, feedback.hunk_index)
		feedback.timer = base.set_timeout(SEPARATOR_ERROR_DURATION_MS, v, proc(data: rawptr) {
			view := (^File_Diff_View)(data)
			if s, shown := &view.load_state.separator.?; shown do s.timer = 0
			clear_separator_feedback(view)
		})
	}
}

// Forgets the load. A request under way finishes on its own and is dropped then.
@(private = "file")
drop_load_state :: proc(v: ^File_Diff_View) {
	state := v.load_state
	if state == nil do return
	v.load_state = nil
	if r := state.request; r != nil {
		r.view = nil
		base.clear_timeout(r.timer)
		if r.timer != 0 {
			// Only the highlight still holds it.
			r.timer = 0
			r.continued = true
		}
	}
	if feedback, ok := state.separator.?; ok {
		base.clear_timeout(feedback.timer)
		if feedback.status.parent != nil do dom.remove(feedback.status)
		dom.node_release(feedback.status)
	}
	file_diff_release(state.diff)
	free(state, runtime.heap_allocator())
}

@(private)
file_diff_view_set_hydrated_state :: proc(v: ^File_Diff_View, files: File_Diff_Loaded_Files) {
	set_files(v, files.old_file, files.new_file)
	diff_hunks_renderer_clear_render_cache(v.renderer)
}

// ---------------------------------------------------------------------------------------------------------------------
// Rendering

file_diff_view_rerender :: proc(v: ^File_Diff_View) {
	if v.virtual != nil {
		virtualized_file_diff_rerender(v.virtual)
		return
	}
	if !v.enabled || v.file_diff == nil do return
	props := File_Diff_View_Render_Props{force_render = true, render_range = v.render_range}
	if v.unresolved != nil do unresolved_file_render(v.unresolved, {base = props})
	else do file_diff_view_render_base(v, props)
}

// Brings the DOM in line with the diff, annotations and options. False when nothing had to change or the diff waits for its
// highlight.
file_diff_view_render :: proc(v: ^File_Diff_View, props: File_Diff_View_Render_Props) -> bool {
	assert(v.unresolved == nil, "use unresolved_file_render")
	if v.virtual != nil do return virtualized_file_diff_render(v.virtual, props)
	return file_diff_view_render_base(v, props)
}

// Whether `files` differ from the pair the current diff was made from.
@(private)
file_diff_view_files_changed :: proc(v: ^File_Diff_View, files: Maybe(Diff_File_Input)) -> bool {
	input := files.? or_return
	return !are_files_equal(input.old_file, v.deletion_file) || !are_files_equal(input.new_file, v.addition_file)
}

// The diff `props` asks for. `owned`: the caller has to release it.
@(private)
file_diff_view_resolve_diff :: proc(v: ^File_Diff_View, props: File_Diff_View_Render_Props) -> (diff: ^File_Diff_Metadata, owned: bool) {
	if props.file_diff != nil do return props.file_diff, false
	input, has_files := props.files.?
	if !has_files || v.file_diff != nil && !file_diff_view_files_changed(v, props.files) do return v.file_diff, false
	parsed, err := parse_diff_from_file(input.old_file, input.new_file, v.options.parse_diff_options)
	if err != "" do log.errorf("File_Diff_View: %s", err)
	return parsed, parsed != nil
}

@(private)
file_diff_view_store_files :: proc(v: ^File_Diff_View, props: File_Diff_View_Render_Props) {
	if input, ok := props.files.?; ok do set_files(v, input.old_file, input.new_file)
	else if props.file_diff != nil do set_files(v, nil, nil)
}

@(private)
file_diff_view_render_base :: proc(v: ^File_Diff_View, props: File_Diff_View_Render_Props) -> bool {
	assert(v.enabled, "File_Diff_View: render after clean up")
	force_render := v.force_render_override || props.force_render
	v.force_render_override = false
	s := &v.shell
	o := &v.options

	next_range := o.collapsed ? nil : props.render_range
	theme_changed := shell_has_theme_changed(s, o.theme)
	annotations, has_annotations := props.line_annotations.?
	annotations_changed := has_annotations && file_diff_view_is_new_annotations(v, annotations)
	diff, owned := file_diff_view_resolve_diff(v, props)
	defer if owned do file_diff_release(diff)
	if !o.collapsed && !force_render && next_range == v.render_range && !annotations_changed && !theme_changed && are_diff_targets_equal(diff, v.file_diff) {
		rendered := shell_apply_cached_theme(s, o.theme_type, o.theme)
		if rendered do finalize_render(v)
		return rendered
	}

	v.render_range = next_range
	if !props.keep_files do file_diff_view_store_files(v, props)
	if diff != nil do file_diff_view_update_input_diff(v, diff, props.line_annotations)
	if annotations_changed {
		file_diff_view_store_line_annotations(v, annotations)
		v.managers_dirty = true
	}
	if v.file_diff == nil do return false
	if o.expand_unchanged && o.load_diff_files.call != nil do file_diff_view_load_files_if_necessary(v)
	sync_render_options(v)

	next_diff := file_diff_view_get_diff_for_next_render(v, v.file_diff)
	diff_hunks_renderer_set_line_annotations(v.renderer, file_diff_view_annotations_for(v, next_diff))
	if v.unresolved != nil do unresolved_file_prepare_render_data(v.unresolved, next_diff)

	if o.disable_file_header do shell_remove_header(s)
	shell_set_container(s, props.container, props.container_wrapper, o.unsafe_css, o.data, o.on_post_render)
	subscribe_to_theme(v)
	ensure_shadow_root(v.container)
	shell_apply_cached_theme(s, o.theme_type, o.theme)

	if o.collapsed {
		shell_remove_rendered_code(s)
		shell_clear_auxiliary_nodes(s)
		clear_separator_elements(v)
		if result, ok := diff_hunks_renderer_render_collapsed(v.renderer, v.file_diff); ok {
			shell_apply_theme(s, result.theme_styles, o.theme_type, result.base_theme_type, o.theme)
			if header, shown := result.header.?; shown do apply_header(v, header, v.file_diff)
		}
		adopt_render_data(v, v.file_diff)
		shell_inject_unsafe_css(s, o.unsafe_css)
	} else {
		shell_get_or_create_pre(s)
		result, ok := diff_hunks_renderer_render_diff(v.renderer, v.file_diff, next_range.? or_else DEFAULT_RENDER_RANGE)
		if !ok do return false
		shell_apply_theme(s, result.theme_styles, o.theme_type, result.base_theme_type, o.theme)
		if header, shown := result.header.?; shown do apply_header(v, header, result.file_diff)
		columns := &result.columns
		if columns[.Unified].shown || columns[.Deletions].shown || columns[.Additions].shown {
			replace_code_columns(v, &result)
		} else {
			shell_remove_rendered_code(s)
		}
		render_separators(v, result.hunk_data)
		adopt_render_data(v, result.file_diff)
		shell_apply_buffers(s, next_range, o.disable_virtualization_buffers || v.virtual != nil && v.virtual.host.advanced != nil)
		shell_inject_unsafe_css(s, o.unsafe_css)
		render_annotations(v)
		shell_render_gutter_utility(s, o.data, o.render_gutter_utility)
		if !props.defer_managers do file_diff_view_flush_managers(v)
	}
	finalize_render(v)
	if !props.prevent_emit do shell_emit_post_render(s, o.data, o.on_post_render)
	return true
}

@(private = "file")
finalize_render :: proc(v: ^File_Diff_View) {
	if v.virtual != nil do virtualized_file_diff_finalize_render(v.virtual)
}

@(private = "file")
replace_code_columns :: proc(v: ^File_Diff_View, result: ^Hunks_Render_Result) {
	s := &v.shell
	o := &v.options
	columns := &result.columns
	container_size := o.hunk_separators == .Line_Info
	row_span: Maybe(int)
	if o.overflow == .Wrap do row_span = result.row_count
	shell_clean_up_error(s)
	shell_apply_pre_properties(
		s,
		{
			type = .Diff,
			diff_indicators = o.diff_indicators,
			disable_background = o.disable_background,
			disable_line_numbers = o.disable_line_numbers,
			overflow = o.overflow,
			split = o.diff_style == .Split && columns[.Additions].shown && columns[.Deletions].shown,
			total_lines = result.total_lines,
			has_merge_conflict = v.unresolved != nil,
		},
	)
	if !result.all_rows_changed do for role in Code_Column_Type do shell_remove_stale_rows(s, role, columns[role])

	order := [?]Code_Column_Type{.Unified, .Deletions, .Additions}
	shown := make([dynamic]^dom.Node, 0, 2, context.temp_allocator)
	for role in order do if !columns[role].shown do shell_drop_code(s, role)
	for role in order do if columns[role].shown {
		attribute := role == .Unified ? "data-unified" : role == .Deletions ? "data-deletions" : "data-additions"
		append(&shown, shell_get_or_create_code(s, role, attribute, row_span, container_size))
		shell_write_column(s, role, columns[role].specs, result.row_count, result.all_rows_changed)
	}
	mounted := int(v.pre.child_count) == len(shown)
	for code in shown do if code.parent != v.pre do mounted = false
	if !mounted {
		dom.replace_children(v.pre, ..shown[:])
		v.managers_dirty = true
	}
	v.last_row_count = result.row_count
}

@(private = "file")
apply_header :: proc(v: ^File_Diff_View, header: File_Header, diff: ^File_Diff_Metadata) {
	s := &v.shell
	o := &v.options
	shell_apply_header(s, header)
	custom := o.render_custom_header != nil
	call :: proc(o: ^File_Diff_View_Options, render: proc(data: rawptr, diff: ^File_Diff_Metadata) -> ^dom.Node, diff: ^File_Diff_Metadata) -> ^dom.Node {
		return render == nil ? nil : render(o.data, diff)
	}
	shell_set_header_slot(s, .Custom, call(o, o.render_custom_header, diff))
	shell_set_header_slot(s, .Prefix, custom ? nil : call(o, o.render_header_prefix, diff))
	shell_set_header_slot(s, .Filename_Suffix, custom ? nil : call(o, o.render_header_filename_suffix, diff))
	shell_set_header_slot(s, .Metadata, custom ? nil : call(o, o.render_header_metadata, diff))
}

@(private = "file")
render_annotations :: proc(v: ^File_Diff_View) {
	data, ok := v.rendered.?
	requests := make([dynamic]Annotation_Request, context.temp_allocator)
	if ok && v.options.render_annotation != nil do for a in data.annotations {
		append(&requests, Annotation_Request{get_line_annotation_name(a, context.temp_allocator), a})
	}
	shell_render_annotations(&v.shell, requests[:], data.diff, v, proc(owner: rawptr, a: Diff_Line_Annotation) -> ^dom.Element {
		view := (^File_Diff_View)(owner)
		return view.options.render_annotation(view.options.data, a, file_diff_view_get_rendered_diff(view))
	})
}

@(private = "file")
clear_separator_elements :: proc(v: ^File_Diff_View) {
	for item in v.separator_elements do dom.destroy(item.element)
	clear(&v.separator_elements)
}

// The host's separators, in the slots of the .Custom separator rows.
@(private = "file")
render_separators :: proc(v: ^File_Diff_View, hunks: []Hunk_Data) {
	render := v.options.render_hunk_separator
	if v.options.hunk_separators != .Custom || render == nil {
		clear_separator_elements(v)
		return
	}
	next := make([dynamic]Separator_Element, 0, len(hunks), runtime.heap_allocator())
	outer: for hunk in hunks {
		for old, i in v.separator_elements do if old.data == hunk {
			append(&next, old)
			unordered_remove(&v.separator_elements, i)
			continue outer
		}
		element := dom.create_element(v.doc, "div")
		dom.style_set(element, .Display, "contents")
		dom.set_attribute(element, "slot", get_hunk_separator_slot_name(hunk.type, hunk.hunk_index, context.temp_allocator))
		if child := render(v.options.data, v, hunk); child != nil do dom.append_child(element, child)
		dom.append_child(v.container, element)
		append(&next, Separator_Element{element, hunk})
	}
	clear_separator_elements(v)
	delete(v.separator_elements)
	v.separator_elements = next
}

// Shows an empty box of the given height, for a diff outside the window.
@(private)
file_diff_view_render_placeholder :: proc(v: ^File_Diff_View, height: f64) -> bool {
	clear_separator_elements(v)
	return shell_render_placeholder(&v.shell, height, v.options.data, v.options.on_post_render)
}
