// Ported from pierre/packages/diffs/src/components/VirtualizedFileDiff.ts (Apache-2.0)
// A File_Diff_View that renders only the rows near the viewport. A Virtualizer or a Code_View tells it when to render; it
// estimates the height of the whole diff and corrects the estimate with the rows it measured.
package diffs

import "base:runtime"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"
import "hc:dom"

// A known position, kept every few thousand rows so that deep lookups do not start at the first hunk.
@(private = "file")
Checkpoint :: struct {
	rendered_line_index: int, // counts the rows that show
	line_index:          int, // counts collapsed lines too
	top:                 f64,
}

@(private = "file")
LAYOUT_CHECKPOINT_INTERVAL :: 3000

@(private = "file")
Pending_Diff_Render :: struct {
	working_diff: ^File_Diff_Metadata, // the requested diff, retained
	diff:         ^File_Diff_Metadata, // the one the renderer selected: highlighting can keep the old one. Retained.
}

// Loaded files that wait for the next layout of the Code_View.
@(private = "file")
Pending_Loaded_Diff :: struct {
	expected_diff: ^File_Diff_Metadata, // retained, as are the others
	next_diff:     ^File_Diff_Metadata,
	files:         File_Diff_Loaded_Files,
}

@(private = "file")
Estimated_Heights :: struct {
	split, unified: f64,
}

Virtualized_File_Diff :: struct {
	using view:                 File_Diff_View,
	host:                       Virtualizer_Host,
	metrics:                    Virtual_File_Metrics,
	top:                        Maybe(f64), // in the scrolled content
	height:                     f64,
	// A row measured 0: the container is hidden or not in the document.
	unmeasured:                 bool,
	height_deltas:              map[int]f64, // line index of the diff style -> measured minus estimated height, unless 0
	measured_height_delta:      f64, // the sum of height_deltas, and the file annotation row
	estimated_heights:          Maybe(Estimated_Heights), // of the whole diff; absent when the inputs of the estimate changed
	checkpoints:                [dynamic]Checkpoint,
	total_lines:                int, // rows of the current style and expansion state, 0 until counted
	file_annotation_height:     f64,
	is_visible:                 bool,
	is_setup:                   bool,
	layout_dirty:               bool,
	current_collapsed:          Maybe(bool),
	pending_hydrated_diff:      Maybe(Pending_Loaded_Diff),
	// A Code_View applies expansions at its next layout. Until then this is the state as it will be.
	pending_expanded_hunks:     Expanded_Hunks_Map,
	has_pending_expanded_hunks: bool,
	pending_render:             Maybe(Pending_Diff_Render), // which diff the layout was calculated from
}

// Destroy it with virtualized_file_diff_destroy, before its host.
virtualized_file_diff_create :: proc(
	doc: ^dom.Document,
	options: File_Diff_View_Options,
	host: Virtualizer_Host,
	metrics := DEFAULT_VIRTUAL_FILE_METRICS,
	pool: ^Worker_Pool_Manager = nil,
) -> ^Virtualized_File_Diff {
	assert((host.simple == nil) != (host.advanced == nil))
	heap := runtime.heap_allocator()
	v := new(Virtualized_File_Diff, heap)
	v.host = host
	v.metrics = metrics
	v.layout_dirty = true
	v.height_deltas.allocator = heap
	v.checkpoints.allocator = heap
	v.pending_expanded_hunks.allocator = heap
	v.renderer = diff_hunks_renderer_create(file_diff_view_renderer_options(options), &v.view, file_diff_view_handle_highlight, pool)
	file_diff_view_init(&v.view, doc, options)
	v.virtual = v
	return v
}

virtualized_file_diff_destroy :: proc(v: ^Virtualized_File_Diff) {
	file_diff_view_deinit(&v.view)
	diff_hunks_renderer_destroy(v.renderer)
	set_pending(v, nil)
	set_pending_hydrated(v, nil)
	delete(v.height_deltas)
	delete(v.checkpoints)
	delete(v.pending_expanded_hunks)
	free(v, runtime.heap_allocator())
}

@(private = "file")
set_pending :: proc(v: ^Virtualized_File_Diff, next: Maybe(Pending_Diff_Render)) {
	old, ok := v.pending_render.?
	v.pending_render = next
	if !ok do return
	file_diff_release(old.working_diff)
	file_diff_release(old.diff)
}

@(private = "file")
set_pending_hydrated :: proc(v: ^Virtualized_File_Diff, next: Maybe(Pending_Loaded_Diff)) {
	old, ok := v.pending_hydrated_diff.?
	v.pending_hydrated_diff = next
	if !ok do return
	file_diff_release(old.expected_diff)
	file_diff_release(old.next_diff)
	file_contents_release(old.files.old_file)
	file_contents_release(old.files.new_file)
}

// What search needs to know about cut lines: the length they are cut at and the lines that were expanded. Borrowed.
virtualized_file_diff_get_line_cuts_for_search :: proc(v: ^Virtualized_File_Diff) -> Search_Line_Cuts {
	return {diff_hunks_renderer_get_line_cut_length(v.renderer), line_cuts_expanded_lines(&v.renderer.line_cuts)}
}

virtualized_file_diff_set_metrics :: proc(v: ^Virtualized_File_Diff, metrics: Virtual_File_Metrics, force := false) {
	if !force && v.metrics == metrics do return
	v.metrics = metrics
	reset_measurements(v)
	invalidate_layout(v, include_estimated_heights = true)
}

// Keeps measured heights as estimates; rendering replaces them. True when the annotations are new.
@(private)
virtualized_file_diff_sync_line_annotations :: proc(v: ^Virtualized_File_Diff, annotations: Maybe([]Diff_Line_Annotation)) -> bool {
	list, ok := annotations.?
	if !ok || !file_diff_view_is_new_annotations(&v.view, list) do return false
	file_diff_view_store_line_annotations(&v.view, list)
	v.managers_dirty = true
	return true
}

@(private = "file")
set_file_annotation_height :: proc(v: ^Virtualized_File_Diff, height: f64) -> bool {
	if height == v.file_annotation_height do return false
	v.measured_height_delta += height - v.file_annotation_height
	v.file_annotation_height = height
	return true
}

@(private = "file")
has_file_annotations :: proc(v: ^Virtualized_File_Diff, diff: ^File_Diff_Metadata) -> bool {
	for a in layout_annotations(v) {
		if a.line_number != FILE_ANNOTATION_LINE_NUMBER do continue
		// New and deleted files show only one side.
		#partial switch diff.type {
		case .New: if a.side == .Additions do return true
		case .Deleted: if a.side == .Deletions do return true
		case: return true
		}
	}
	return false
}

@(private = "file")
estimated_line_height :: proc(v: ^Virtualized_File_Diff, has_metadata_line: bool) -> f64 {
	return v.metrics.line_height * (has_metadata_line ? 2 : 1)
}

// The estimate plus what measuring added to it.
@(private = "file")
get_line_height :: proc(v: ^Virtualized_File_Diff, row_index: int, has_metadata_line: bool) -> f64 {
	return estimated_line_height(v, has_metadata_line) + v.height_deltas[row_index]
}

@(private = "file")
has_no_newline_marker :: proc(rows: ^Diff_Row_Cursor) -> bool {
	return rows.has_addition && diff_row_cursor_addition_no_eof_cr(rows) || rows.has_deletion && diff_row_cursor_deletion_no_eof_cr(rows)
}

@(private)
virtualized_file_diff_set_options :: proc(v: ^Virtualized_File_Diff, options: File_Diff_View_Options) {
	assert(v.host.simple != nil, "Virtualized_File_Diff: change the options of the Code_View instead")
	previous := v.options
	threshold := collapsed_context_threshold(&v.view)
	changed := previous != options
	file_diff_view_store_options(&v.view, options)
	estimate_changed :=
		previous.disable_file_header != options.disable_file_header ||
		previous.hunk_separators != options.hunk_separators ||
		(previous.load_diff_files.call != nil) != (options.load_diff_files.call != nil) ||
		previous.expand_unchanged != options.expand_unchanged ||
		threshold != collapsed_context_threshold(&v.view)
	layout_changed :=
		estimate_changed ||
		previous.diff_style != options.diff_style ||
		previous.overflow != options.overflow ||
		previous.collapsed != options.collapsed ||
		previous.disable_line_numbers != options.disable_line_numbers ||
		previous.diff_indicators != options.diff_indicators ||
		previous.unsafe_css != options.unsafe_css
	if layout_changed {
		reset_measurements(v)
		invalidate_layout(v, estimate_changed)
		compute_approximate_size(v, layout_diff(v))
	}
	if changed {
		v.force_render_override = true
		virtualizer_instance_changed(v.host.simple, v, layout_changed)
	}
}

@(private = "file")
reset_measurements :: proc(v: ^Virtualized_File_Diff) {
	v.file_annotation_height = 0
	clear(&v.height_deltas)
	v.measured_height_delta = 0
}

// Positions, row counts and, when asked, the estimated heights are computed again from the measurements kept.
@(private = "file")
invalidate_layout :: proc(v: ^Virtualized_File_Diff, include_estimated_heights := false) {
	v.layout_dirty = true
	clear(&v.checkpoints)
	v.total_lines = 0
	if include_estimated_heights do v.estimated_heights = nil
	v.render_range = nil
}

// data-line-index is "unified,split".
@(private = "file")
parse_line_index :: proc(value: string, split: bool) -> int {
	comma := strings.index_byte(value, ',')
	if comma < 0 do return -1
	return strconv.parse_int(split ? value[comma + 1:] : value[:comma], 10) or_else -1
}

// Measures the rendered rows and updates the cached heights. Runs after a render. True when a height changed.
@(private)
virtualized_file_diff_reconcile_heights :: proc(v: ^Virtualized_File_Diff) -> (changed: bool) {
	v.unmeasured = false
	// A placeholder may have a prepared layout before any content has rendered.
	diff := v.placeholder != nil ? layout_diff(v) : file_diff_view_get_rendered_diff(&v.view)
	if v.container == nil || diff == nil {
		changed = v.height != 0
		v.height = 0
		return
	}
	virtualized_file_diff_sync_virtualized_top(v)
	// After the last annotation is removed, rendered rows are measured until their cached heights are corrected.
	measure_all := v.options.overflow != .Scroll || len(file_diff_view_rendered_annotations(&v.view)) > 0
	if v.placeholder != nil || !measure_all && len(v.height_deltas) == 0 && v.file_annotation_height == 0 do return

	split := v.options.diff_style == .Split
	groups := [2]^dom.Element{v.reconcilers[.Unified].content, nil}
	if split do groups = {v.reconcilers[.Additions].content, v.reconcilers[.Deletions].content}

	// In split view a pair of rows shares one grid track. The additions column owns the annotations under it, so it is
	// measured first and the deletions column only for tracks without an addition.
	measured_tracks := make(map[int]struct {}, context.temp_allocator)
	measure: for content, column in groups {
		if content == nil do continue
		for line := dom.first_element(content); line != nil; line = dom.next_element(line) {
			attribute := dom.get_attribute(line, "data-line-index") or_continue
			line_index := parse_line_index(attribute, split)
			if line_index < 0 do continue
			if split {
				if column == 1 {if line_index in measured_tracks do continue} else do measured_tracks[line_index] = {}
			}
			previous_delta := v.height_deltas[line_index]
			// Without annotations or wrapping only rows measured before can have changed.
			if !measure_all && previous_delta == 0 do continue
			measured := layout_height(line)
			if measured == 0 {
				v.unmeasured = true
				break measure
			}
			// Annotations and the no-newline row increase the height of the line they hang under.
			has_metadata := false
			if next := dom.next_element(line); next != nil {
				has_metadata = dom.has_attribute(next, "data-no-newline")
				if has_metadata || dom.has_attribute(next, "data-line-annotation") do measured += layout_height(next)
			}
			delta := row_height_delta(measured, estimated_line_height(v, has_metadata))
			if delta == previous_delta do continue
			changed = true
			v.measured_height_delta += delta - previous_delta
			if delta == 0 do delete_key(&v.height_deltas, line_index)
			else do v.height_deltas[line_index] = delta
		}
	}

	if range, ok := v.render_range.?; ok && !v.unmeasured && should_render_file_annotations(range) {
		height := 0.0
		for content in groups do if content != nil do height = max(height, measure_file_annotation_height(content))
		if set_file_annotation_height(v, height) do changed = true
	}
	if changed do compute_approximate_size(v, layout_diff(v), true)
	return
}

@(private)
virtualized_file_diff_on_render :: proc(v: ^Virtualized_File_Diff, dirty: bool) -> bool {
	if v.container == nil do return false
	if dirty do virtualized_file_diff_sync_virtualized_top(v)
	return virtualized_file_diff_render(v, {})
}

// Object.assign: `diff` gets the lines and hunks of `source` and stays the same object.
@(private = "file")
assign_diff :: proc(diff, source: ^File_Diff_Metadata) {
	if diff == source do return
	refs, previous := diff.refs, diff.storage
	diff^ = source^
	diff.refs = refs
	storage_retain(diff.storage)
	storage_release(previous)
}

// A Code_View positions every item before it touches the DOM. Returns the item's height.
@(private)
virtualized_file_diff_update_code_view_layout :: proc(
	v: ^Virtualized_File_Diff,
	diff: ^File_Diff_Metadata,
	top: f64,
	reset: Maybe(Pending_Code_View_Layout_Reset),
	annotations: Maybe([]Diff_Line_Annotation),
) -> f64 {
	drop_measurements, reset_estimates := false, false
	if hydrated, ok := v.pending_hydrated_diff.?; ok {
		if are_diff_targets_equal(hydrated.expected_diff, diff) {
			// The host may pass a new object for the same diff, so the lines go into the one it passed.
			assign_diff(diff, hydrated.next_diff)
			file_diff_view_set_hydrated_state(&v.view, hydrated.files)
			v.force_render_override = true
			drop_measurements, reset_estimates = true, true
		}
		set_pending_hydrated(v, nil)
	}
	if v.has_pending_expanded_hunks {
		diff_hunks_renderer_set_expanded_hunks_map(v.renderer, &v.pending_expanded_hunks)
		virtualized_file_diff_clear_pending_expansions(v)
		v.force_render_override = true
		reset_estimates = true
	}

	diff_changed := file_diff_view_update_input_diff(&v.view, diff, annotations)
	pending := update_pending_render(v, v.file_diff, annotations)
	if diff_changed || pending.rendered_diff_changed || pending.annotations_changed do v.force_render_override = true

	r, has_reset := reset.?
	if has_reset && r.reset_diff_layout_cache || pending.layout_diff_changed do drop_measurements = true
	if pending.layout_diff_changed || has_reset && r.reset_diff_layout_cache && r.includes_estimated_diff_heights do reset_estimates = true
	if metrics, ok := r.metrics.?; has_reset && ok {
		v.metrics = metrics
		drop_measurements, reset_estimates = true, true
	}
	if v.current_collapsed != v.options.collapsed {
		v.current_collapsed = v.options.collapsed
		drop_measurements = true
	}
	if drop_measurements do reset_measurements(v)
	if drop_measurements || reset_estimates do invalidate_layout(v, reset_estimates)

	v.top = top
	compute_approximate_size(v, pending.diff)
	return v.height
}

// Every geometry read of a frame uses the diff that was selected for its render.
@(private = "file")
layout_diff :: proc(v: ^Virtualized_File_Diff) -> ^File_Diff_Metadata {
	if pending, ok := v.pending_render.?; ok do return pending.diff
	return file_diff_view_get_rendered_diff(&v.view)
}

@(private = "file")
layout_annotations :: proc(v: ^Virtualized_File_Diff) -> []Diff_Line_Annotation {
	if pending, ok := v.pending_render.?; ok do return file_diff_view_annotations_for(&v.view, pending.diff)
	return file_diff_view_rendered_annotations(&v.view)
}

@(private = "file")
rows_from :: proc(v: ^Virtualized_File_Diff, diff: ^File_Diff_Metadata, starting_line: int, include_pending := false) -> Diff_Row_Cursor {
	return diff_row_cursor_create(
		{
			diff = diff,
			diff_style = v.options.diff_style == .Split ? .Split : .Unified,
			starting_line = starting_line,
			expanded_hunks = file_diff_view_expanded_hunks(&v.view, include_pending),
			collapsed_context_threshold = collapsed_context_threshold(&v.view),
		},
	)
}

@(private = "file")
row_line_index :: proc(v: ^Virtualized_File_Diff, rows: ^Diff_Row_Cursor) -> int {
	return v.options.diff_style == .Split ? diff_row_cursor_split_line_index(rows) : diff_row_cursor_unified_line_index(rows)
}

@(private = "file")
leading_separator :: proc(v: ^Virtualized_File_Diff, rows: ^Diff_Row_Cursor) -> (layout: Hunk_Separator_Layout, ok: bool) {
	specs: string16
	if rows.hunk != nil do specs = rows.hunk.hunk_specs
	return get_leading_hunk_separator_layout(v.options.hunk_separators, v.metrics, rows.hunk_index, specs)
}

// Where a line is, relative to the top of the component. A line in collapsed context has the position of its separator.
virtualized_file_diff_get_line_position :: proc(v: ^Virtualized_File_Diff, line_number: int, side := Selection_Side.Additions) -> (top, height: f64, ok: bool) {
	diff := layout_diff(v)
	if diff == nil || line_number < 1 do return
	indexes := get_line_index_for_diff(diff, line_number, side) or_return
	target := v.options.diff_style == .Split ? indexes.split : indexes.unified
	header := v.options.disable_file_header
	if v.options.collapsed do return get_virtual_file_header_height(v.metrics, header), 0, true

	approximate_layout_checkpoints(v, diff)
	start := 0
	top = get_virtual_file_header_region(v.metrics, header) + v.file_annotation_height
	if at := checkpoint_before_line_index(v, target); at >= 0 do start, top = v.checkpoints[at].rendered_line_index, v.checkpoints[at].top

	rows := rows_from(v, diff, start, true)
	for diff_row_cursor_next(&rows) {
		line_index := row_line_index(v, &rows)
		if before := diff_row_cursor_collapsed_before(&rows); before > 0 {
			if separator, shown := leading_separator(v, &rows); shown {
				top += separator.gap_before
				if target >= line_index - before && target < line_index do return top, separator.height, true
				top += separator.height + separator.gap_after
			}
		}
		line_height := get_line_height(v, line_index, has_no_newline_marker(&rows))
		if line_index == target do return top, line_height, true
		top += line_height
		if after := diff_row_cursor_collapsed_after(&rows); after > 0 {
			if separator, shown := get_trailing_hunk_separator_layout(v.options.hunk_separators, v.metrics); shown {
				if target > line_index && target <= line_index + after do return top + separator.gap_before, separator.height, true
				top += separator.total_height
			}
		}
	}
	return 0, 0, false
}

@(private = "file")
Line_Scroll :: struct {
	view:        ^Virtualized_File_Diff,
	line_number: int,
	side:        Selection_Side,
}

@(private = "file")
cancel_host_scroll :: proc(v: ^Virtualized_File_Diff, only: Maybe(Scroll_Done) = nil) {
	if v.host.simple != nil do virtualizer_cancel_scroll(v.host.simple, only)
	else do code_view_cancel_scroll(v.host.advanced, only)
}

// Scrolls until a line is in view and tells `done` how it ended. A line in collapsed context has no row, so the request is
// cancelled; reveal the line first.
virtualized_file_diff_scroll_to_line :: proc(v: ^Virtualized_File_Diff, line_number: int, align: Scroll_Align, done := Scroll_Done{}, side := Selection_Side.Additions) {
	if file_diff_view_is_line_in_collapsed_context(&v.view, line_number, side) {
		// Still the newest request, so it replaces any scroll under way.
		cancel_host_scroll(v)
		if done.call != nil do done.call(done.data, .Cancelled)
		return
	}
	if v.host.advanced != nil {
		code_view_scroll_to_instance_line(v.host.advanced, v, line_number, side, align, done)
		return
	}
	request := new(Line_Scroll, runtime.heap_allocator())
	request^ = {v, line_number, side}
	virtualizer_scroll_span_into_view(v.host.simple, {data = request, align = align, done = done, resolve_span = proc(data: rawptr) -> (top, height: f64, ok: bool) {
			r := (^Line_Scroll)(data)
			line_top, line_height := virtualized_file_diff_get_line_position(r.view, r.line_number, r.side) or_return
			if r.view.container == nil do return
			virtualized_file_diff_sync_virtualized_top(r.view)
			return (r.view.top.? or_else 0) + line_top, line_height, true
		}, free_data = proc(data: rawptr) {free(data, runtime.heap_allocator())}})
}

// Drops the host's pending scroll request. With `only`, only while that request is still pending.
virtualized_file_diff_cancel_scroll :: proc(v: ^Virtualized_File_Diff, only: Maybe(Scroll_Done) = nil) {cancel_host_scroll(v, only)}

// The part of the component that shows rows, relative to its top.
@(private)
virtualized_file_diff_get_rendered_bounds :: proc(v: ^Virtualized_File_Diff) -> (top, bottom: f64, ok: bool) {
	range := v.render_range.? or_return
	if !v.enabled || range.total_lines <= 0 do return
	diff := layout_diff(v)
	padding := diff != nil && len(diff.hunks) == 0 ? 0 : get_virtual_file_padding_bottom(v.metrics)
	top = get_virtual_file_header_region(v.metrics, v.options.disable_file_header) + (range.starting_line == 0 ? v.file_annotation_height : range.buffer_before)
	return top, v.height - padding - range.buffer_after, true
}

// The first line at or below a position, to keep in place while other items change.
@(private)
virtualized_file_diff_get_numeric_scroll_anchor :: proc(v: ^Virtualized_File_Diff, local_viewport_top: f64) -> (anchor: Numeric_Scroll_Line_Anchor, ok: bool) {
	diff := layout_diff(v)
	if diff == nil || v.options.collapsed do return
	approximate_layout_checkpoints(v, diff)
	start, top := 0, get_virtual_file_header_region(v.metrics, v.options.disable_file_header) + v.file_annotation_height
	if at := checkpoint_before_top(v, local_viewport_top); at >= 0 do start, top = v.checkpoints[at].rendered_line_index, v.checkpoints[at].top
	rows := rows_from(v, diff, start)
	for diff_row_cursor_next(&rows) {
		if diff_row_cursor_collapsed_before(&rows) > 0 {
			separator, _ := leading_separator(v, &rows)
			top += separator.total_height
		}
		if top >= local_viewport_top {
			if rows.has_deletion do return {line_number = diff_row_cursor_deletion_line_number(&rows), side = .Deletions, top = top}, true
			return {line_number = diff_row_cursor_addition_line_number(&rows), side = .Additions, top = top}, true
		}
		top += get_line_height(v, row_line_index(v, &rows), has_no_newline_marker(&rows))
		if diff_row_cursor_collapsed_after(&rows) > 0 {
			separator, _ := get_trailing_hunk_separator_layout(v.options.hunk_separators, v.metrics)
			top += separator.total_height
		}
	}
	return
}

// Where the rendered part of the item sits; see virtualized_file_get_advanced_sticky_specs.
@(private)
virtualized_file_diff_get_advanced_sticky_specs :: proc(v: ^Virtualized_File_Diff, window: Maybe(Virtual_Window_Specs) = nil) -> (specs: Sticky_Specs, ok: bool) {
	diff := layout_diff(v)
	top := v.top.? or_return
	if diff == nil do return
	if v.options.collapsed do return {top, v.height}, true
	range: Render_Range
	w, has_window := window.?
	if has_window do range = compute_render_range_from_window(v, diff, top, w)
	else do range = v.render_range.? or_return
	header_only_offset := 0.0
	if range.total_lines == 0 {
		active := has_window ? w : host_get_window_specs(v.host)
		if top < active.top do header_only_offset = range.buffer_after
	}
	return {top + range.buffer_before + header_only_offset, v.height - (range.buffer_before + range.buffer_after)}, true
}

@(private)
virtualized_file_diff_clean_up :: proc(v: ^Virtualized_File_Diff, recycle: bool) {
	recompute := recycle && v.host.advanced != nil && v.container != nil && !are_diff_targets_equal(file_diff_view_get_rendered_diff(&v.view), v.file_diff)
	if v.container != nil && v.host.simple != nil do virtualizer_disconnect(v.host.simple, v.container)
	if !recycle {
		reset_measurements(v)
		invalidate_layout(v, include_estimated_heights = true)
		virtualized_file_diff_clear_pending_expansions(v)
		set_pending_hydrated(v, nil)
	}
	set_pending(v, nil)
	v.is_setup = false
	file_diff_view_clean_up_base(&v.view, recycle)
	if recompute do code_view_instance_changed(v.host.advanced, v, true)
}

@(private)
virtualized_file_diff_expand_hunk :: proc(v: ^Virtualized_File_Diff, hunk_index: int, direction: Expansion_Directions, expansion_line_count: Maybe(int)) {
	if v.file_diff == nil do return
	file_diff_view_load_files_if_necessary(&v.view)
	if v.host.advanced != nil {
		if !v.has_pending_expanded_hunks {
			v.has_pending_expanded_hunks = true
			for index, region in diff_hunks_renderer_get_expanded_hunks_map(v.renderer) do v.pending_expanded_hunks[index] = region
		}
		count := expansion_line_count.? or_else (v.options.expansion_line_count.? or_else DEFAULT_EXPANSION_LINE_COUNT)
		v.pending_expanded_hunks[hunk_index] = grow_expanded_region(v.pending_expanded_hunks[hunk_index], direction, count)
	} else {
		diff_hunks_renderer_expand_hunk(v.renderer, hunk_index, direction, expansion_line_count)
		reset_measurements(v)
		invalidate_layout(v, include_estimated_heights = true)
		compute_approximate_size(v, layout_diff(v))
	}
	v.force_render_override = true
	host_instance_changed(v.host, v, true)
}

@(private)
virtualized_file_diff_clear_pending_expansions :: proc(v: ^Virtualized_File_Diff) {
	clear(&v.pending_expanded_hunks)
	v.has_pending_expanded_hunks = false
}

// The loaded files of a partial diff are ready. A Code_View takes `next_diff` in its next layout, so that it can anchor the
// scroll position first; otherwise `diff` was already completed in place.
@(private)
virtualized_file_diff_take_loaded :: proc(v: ^Virtualized_File_Diff, diff, next_diff: ^File_Diff_Metadata, files: File_Diff_Loaded_Files) {
	if v.host.advanced != nil {
		set_pending_hydrated(v, Pending_Loaded_Diff{file_diff_retain(diff), file_diff_retain(next_diff), {file_contents_retain(files.old_file), file_contents_retain(files.new_file)}})
	} else {
		reset_measurements(v)
		invalidate_layout(v, include_estimated_heights = true)
		compute_approximate_size(v, layout_diff(v))
	}
	v.force_render_override = true
	host_instance_changed(v.host, v, true)
}

// Whether the files of the current diff are loaded and wait for the next layout.
@(private)
virtualized_file_diff_has_pending_hydration :: proc(v: ^Virtualized_File_Diff) -> bool {
	pending := v.pending_hydrated_diff.? or_return
	if pending.expected_diff == v.file_diff do return true
	set_pending_hydrated(v, nil)
	return false
}

@(private)
virtualized_file_diff_set_visibility :: proc(v: ^Virtualized_File_Diff, visible: bool) {
	if v.host.advanced != nil || v.container == nil do return
	v.render_range = nil
	if visible && !v.is_visible {
		virtualized_file_diff_sync_virtualized_top(v)
		v.is_visible = true
	} else if !visible && v.is_visible {
		v.is_visible = false
		virtualized_file_diff_rerender(v)
	}
}

@(private)
virtualized_file_diff_rerender :: proc(v: ^Virtualized_File_Diff) {
	if !v.enabled || v.file_diff == nil do return
	next := file_diff_view_get_diff_for_next_render(&v.view, v.file_diff)
	// A finished highlight can change which diff the next render shows. A Code_View finds out in its layout pass.
	if v.host.simple != nil do set_pending(v, nil)
	v.force_render_override = true
	host_instance_changed(v.host, v, !are_diff_targets_equal(file_diff_view_get_rendered_diff(&v.view), next))
}

// The height of the component: the estimate for the whole diff plus what measuring added.
@(private = "file")
compute_approximate_size :: proc(v: ^Virtualized_File_Diff, diff: ^File_Diff_Metadata, force := false) {
	if !force && !v.layout_dirty do return
	v.height = 0
	clear(&v.checkpoints)
	v.total_lines = 0
	v.layout_dirty = false
	if diff == nil do return
	if v.options.collapsed {
		v.height = get_virtual_file_header_height(v.metrics, v.options.disable_file_header)
		return
	}
	estimated, ok := v.estimated_heights.?
	if !ok {
		estimated.split, estimated.unified = compute_estimated_diff_heights(
			{
				file_diff = diff,
				metrics = v.metrics,
				disable_file_header = v.options.disable_file_header,
				hunk_separators = v.options.hunk_separators,
				expand_unchanged = v.options.expand_unchanged,
				expanded_hunks = file_diff_view_expanded_hunks(&v.view, false),
				collapsed_context_threshold = collapsed_context_threshold(&v.view),
				can_hydrate_partial_diff = can_hydrate_collapsed_context(v, diff),
			},
		)
		v.estimated_heights = estimated
	}
	v.height = (v.options.diff_style == .Split ? estimated.split : estimated.unified) + v.measured_height_delta
}

@(private = "file")
can_hydrate_collapsed_context :: proc(v: ^Virtualized_File_Diff, diff: ^File_Diff_Metadata) -> bool {
	return diff.is_partial && v.options.load_diff_files.call != nil && (diff.type == .Change || diff.type == .Rename_Changed)
}

@(private)
virtualized_file_diff_render :: proc(v: ^Virtualized_File_Diff, props: File_Diff_View_Render_Props) -> bool {
	files_changed := file_diff_view_files_changed(&v.view, props.files)
	diff, owned := file_diff_view_resolve_diff(&v.view, props)
	defer if owned do file_diff_release(diff)
	force_override, was_setup := v.force_render_override, v.is_setup
	v.force_render_override = false
	target_changed := diff != nil && !are_diff_targets_equal(v.file_diff, diff)
	shell_set_container(&v.shell, props.container, props.container_wrapper, v.options.unsafe_css, v.options.data, v.options.on_post_render)
	if diff == nil do return false
	if target_changed do file_diff_view_update_input_diff(&v.view, diff, props.line_annotations)

	update: Pending_Update
	if pending, ok := v.pending_render.?; ok && pending.working_diff == diff {
		update = {diff = pending.diff, annotations_changed = virtualized_file_diff_sync_line_annotations(v, props.line_annotations)}
	} else {
		update = update_pending_render(v, diff, props.line_annotations)
	}
	if update.layout_diff_changed {
		reset_measurements(v)
		invalidate_layout(v, include_estimated_heights = true)
	}

	if !v.is_setup {
		compute_approximate_size(v, update.diff)
		if v.top == nil do virtualized_file_diff_sync_virtualized_top(v)
		if v.host.advanced != nil {
			v.is_visible = true
		} else {
			virtualizer_connect(v.host.simple, v.container, v)
			v.is_visible = virtualizer_is_instance_visible(v.host.simple, v.top.? or_else 0, v.height)
		}
		v.is_setup = true
	} else {
		if v.top == nil do virtualized_file_diff_sync_virtualized_top(v)
		if v.layout_dirty && v.host.simple != nil {
			virtualizer_mark_dom_dirty(v.host.simple)
			compute_approximate_size(v, update.diff)
		}
	}

	// A hidden component that receives changed data still renders, so that the change is noticed.
	if !v.is_visible && v.host.simple != nil && (!(target_changed || files_changed) || !was_setup) {
		if props.files != nil do file_diff_view_store_files(&v.view, props)
		return file_diff_view_render_placeholder(&v.view, v.height)
	}

	next := props
	next.container, next.container_wrapper = nil, nil
	next.file_diff = diff
	next.files = nil
	if props.files != nil do file_diff_view_store_files(&v.view, props)
	next.render_range = compute_render_range_from_window(v, update.diff, v.top.? or_else 0, host_get_window_specs(v.host))
	next.force_render = force_override || props.force_render || update.annotations_changed || update.rendered_diff_changed || target_changed
	// The base would take a diff without files for one that replaces the stored pair.
	next.keep_files = props.file_diff == nil
	return file_diff_view_render_base(&v.view, next)
}

@(private)
virtualized_file_diff_finalize_render :: proc(v: ^Virtualized_File_Diff) {
	set_pending(v, nil)
	// Renders can come from outside the virtualizer, which only measures those it started.
	if v.host.simple != nil do virtualizer_request_height_reconcile(v.host.simple, v)
}

@(private = "file")
Pending_Update :: struct {
	diff:                  ^File_Diff_Metadata, // borrowed from pending_render
	layout_diff_changed:   bool,
	rendered_diff_changed: bool,
	annotations_changed:   bool,
}

@(private = "file")
update_pending_render :: proc(v: ^Virtualized_File_Diff, diff: ^File_Diff_Metadata, annotations: Maybe([]Diff_Line_Annotation)) -> (update: Pending_Update) {
	next := file_diff_view_get_diff_for_next_render(&v.view, diff)
	update.diff = next
	update.layout_diff_changed = !are_diff_targets_equal(layout_diff(v), next)
	update.rendered_diff_changed = !are_diff_targets_equal(file_diff_view_get_rendered_diff(&v.view), next)
	set_pending(v, Pending_Diff_Render{file_diff_retain(diff), file_diff_retain(next)})
	update.annotations_changed = virtualized_file_diff_sync_line_annotations(v, annotations)
	return
}

// A Code_View owns the positions of its items; otherwise the position is measured.
@(private)
virtualized_file_diff_sync_virtualized_top :: proc(v: ^Virtualized_File_Diff) {
	if v.host.advanced != nil do v.top = code_view_get_local_top_for_instance(v.host.advanced, v)
	else do v.top = v.container != nil ? virtualizer_get_offset_in_scroll_container(v.host.simple, v.container) : 0
}

// ---------------------------------------------------------------------------------------------------------------------
// Checkpoints

// Sums of the height deltas in row order.
@(private = "file")
Delta_Prefix :: struct {
	line_indexes: []int,
	totals:       []f64, // one more than line_indexes, from 0
}

@(private = "file")
delta_prefix_create :: proc(deltas: map[int]f64, allocator: runtime.Allocator) -> Delta_Prefix {
	indexes := make([]int, len(deltas), allocator)
	n := 0
	for index in deltas {
		indexes[n] = index
		n += 1
	}
	slice.sort(indexes)
	totals := make([]f64, len(indexes) + 1, allocator)
	for index, i in indexes do totals[i + 1] = totals[i] + deltas[index]
	return {indexes, totals}
}

@(private = "file")
sum_deltas :: proc(p: Delta_Prefix, start, end: int) -> f64 {
	if start >= end || len(p.line_indexes) == 0 do return 0
	from, _ := slice.binary_search(p.line_indexes, start)
	to, _ := slice.binary_search(p.line_indexes, end)
	return p.totals[to] - p.totals[from]
}

@(private = "file")
Checkpoint_Walk :: struct {
	v:                   ^Virtualized_File_Diff,
	deltas:              Delta_Prefix,
	top:                 f64,
	rendered_line_index: int,
}

// Adds a block of rows that follow each other. `metadata` are the offsets of rows with a no-newline marker under them.
@(private = "file")
process_rows :: proc(w: ^Checkpoint_Walk, row_count, start_line_index: int, before := 0.0, after := 0.0, metadata: []int = nil) {
	if row_count <= 0 do return
	line_height := w.v.metrics.line_height
	block_start := w.rendered_line_index
	next := (block_start + LAYOUT_CHECKPOINT_INTERVAL - 1) / LAYOUT_CHECKPOINT_INTERVAL * LAYOUT_CHECKPOINT_INTERVAL
	for ; next < block_start + row_count; next += LAYOUT_CHECKPOINT_INTERVAL {
		offset := next - block_start
		rows := offset
		for m in metadata do if m < offset do rows += 1
		top := w.top + (offset > 0 ? before : 0) + f64(rows) * line_height + sum_deltas(w.deltas, start_line_index, start_line_index + offset)
		append(&w.v.checkpoints, Checkpoint{next, start_line_index + offset, top})
	}
	w.top += before + f64(row_count + len(metadata)) * line_height + sum_deltas(w.deltas, start_line_index, start_line_index + row_count) + after
	w.rendered_line_index += row_count
}

// Offsets of the rows of a hunk that have a no-newline marker under them.
@(private = "file")
hunk_metadata_offsets :: proc(hunk: ^Hunk, split: bool, row_count: int, buffer: ^[2]int) -> []int {
	if row_count <= 0 || !hunk.no_eof_cr_additions && !hunk.no_eof_cr_deletions || len(hunk.hunk_content) == 0 do return nil
	last := hunk.hunk_content[len(hunk.hunk_content) - 1]
	buffer[0] = row_count - 1
	if last.type == .Context do return buffer[:1]
	if split do return buffer[:max(last.deletions, last.additions) > 0 ? 1 : 0]
	n := 0
	if last.deletions > 0 && hunk.no_eof_cr_deletions {
		buffer[0] = row_count - last.additions - 1
		n = 1
	}
	if last.additions > 0 && hunk.no_eof_cr_additions {
		buffer[n] = row_count - 1
		n += 1
	}
	return buffer[:n]
}

@(private = "file")
approximate_layout_checkpoints :: proc(v: ^Virtualized_File_Diff, diff: ^File_Diff_Metadata) {
	if !v.layout_dirty && len(v.checkpoints) > 0 || len(diff.hunks) == 0 || v.options.collapsed do return
	clear(&v.checkpoints)
	split := v.options.diff_style == .Split
	type := v.options.hunk_separators
	threshold := collapsed_context_threshold(&v.view)
	expanded := file_diff_view_expanded_hunks(&v.view, false)
	final := len(diff.hunks) - 1
	w := Checkpoint_Walk {
		v      = v,
		deltas = delta_prefix_create(v.height_deltas, context.temp_allocator),
		top    = get_virtual_file_header_region(v.metrics, v.options.disable_file_header) + v.file_annotation_height,
	}
	for &hunk, hunk_index in diff.hunks {
		line_start := split ? hunk.split_line_start : hunk.unified_line_start
		row_count := split ? hunk.split_line_count : hunk.unified_line_count
		leading := get_expanded_region(diff.is_partial, hunk.collapsed_before, expanded, hunk_index, threshold)
		leading_height := 0.0
		if leading.collapsed_lines > 0 {
			separator, _ := get_leading_hunk_separator_layout(type, v.metrics, hunk_index, hunk.hunk_specs)
			leading_height = separator.total_height
		}
		process_rows(&w, leading.from_start, line_start - leading.range_size)
		process_rows(&w, leading.from_end, line_start - leading.from_end, before = leading_height)
		if leading.from_end > 0 do leading_height = 0

		trailing: Expanded_Region_Result
		trailing_height := 0.0
		if hunk_index == final {
			trailing, _ = get_trailing_expanded_region(diff, hunk_index, expanded, threshold)
			if trailing.collapsed_lines > 0 || can_hydrate_collapsed_context(v, diff) {
				separator, _ := get_trailing_hunk_separator_layout(type, v.metrics)
				trailing_height = separator.total_height
			}
		}
		trailing_count := trailing.from_start + trailing.from_end
		buffer: [2]int
		process_rows(&w, row_count, line_start, leading_height, trailing_count == 0 ? trailing_height : 0, hunk_metadata_offsets(&hunk, split, row_count, &buffer))
		process_rows(&w, trailing_count, line_start + row_count, after = trailing_height)
	}
	v.total_lines = w.rendered_line_index
}

// Index of the last checkpoint at or before a line index, or -1.
@(private = "file")
checkpoint_before_line_index :: proc(v: ^Virtualized_File_Diff, line_index: int) -> int {
	if line_index <= 0 do return -1
	low, high, result := 0, len(v.checkpoints) - 1, -1
	for low <= high {
		mid := (low + high) / 2
		if v.checkpoints[mid].line_index <= line_index do low, result = mid + 1, mid
		else do high = mid - 1
	}
	return result
}

// Index of the last checkpoint at or above a position, or -1. With `hunk_line_count`, one that starts a chunk of rows.
@(private = "file")
checkpoint_before_top :: proc(v: ^Virtualized_File_Diff, top: f64, hunk_line_count := 1) -> int {
	low, high, result := 0, len(v.checkpoints) - 1, -1
	for low <= high {
		mid := (low + high) / 2
		if v.checkpoints[mid].top <= top do low, result = mid + 1, mid
		else do high = mid - 1
	}
	for result >= 0 && v.checkpoints[result].rendered_line_index % hunk_line_count != 0 do result -= 1
	return result
}

// ---------------------------------------------------------------------------------------------------------------------
// The window

// Rows that show, for clamping the range at the end.
@(private = "file")
layout_line_count :: proc(v: ^Virtualized_File_Diff, diff: ^File_Diff_Metadata) -> int {
	split := v.options.diff_style == .Split
	expanded := file_diff_view_expanded_hunks(&v.view, false)
	threshold := collapsed_context_threshold(&v.view)
	count := 0
	for hunk, hunk_index in diff.hunks {
		count += split ? hunk.split_line_count : hunk.unified_line_count
		if diff.is_partial do continue
		region := get_expanded_region(false, hunk.collapsed_before, expanded, hunk_index, threshold)
		count += region.render_all ? region.range_size : region.from_start + region.from_end
	}
	if !diff.is_partial && len(diff.hunks) > 0 {
		trailing, _ := get_trailing_expanded_region(diff, len(diff.hunks) - 1, expanded, threshold)
		count += trailing.from_start + trailing.from_end
	}
	return max(count, split ? diff.split_line_count : diff.unified_line_count, len(diff.addition_lines), len(diff.deletion_lines), v.total_lines)
}

@(private = "file")
compute_render_range_from_window :: proc(v: ^Virtualized_File_Diff, diff: ^File_Diff_Metadata, file_top: f64, window: Virtual_Window_Specs) -> Render_Range {
	top, bottom := window.top, window.bottom
	hunk_line_count, line_height := v.metrics.hunk_line_count, v.metrics.line_height
	split := v.options.diff_style == .Split
	header_region := get_virtual_file_header_region(v.metrics, v.options.disable_file_header)
	padding_bottom := len(diff.hunks) > 0 ? get_virtual_file_padding_bottom(v.metrics) : 0
	annotation_height := v.file_annotation_height
	code_region_top := header_region + annotation_height
	code_height := max(0, v.height - header_region - annotation_height - padding_bottom)
	annotation_top := file_top + header_region
	annotation_visible := annotation_height > 0 && has_file_annotations(v, diff) && annotation_top < bottom && annotation_top + annotation_height > top
	nothing := Render_Range{buffer_after = v.height - header_region - padding_bottom}

	if file_top < top - v.height || file_top > bottom do return nothing
	line_count := layout_line_count(v, diff)
	if line_count <= hunk_line_count || len(diff.hunks) == 0 do return {total_lines = hunk_line_count}
	approximate_layout_checkpoints(v, diff)
	line_count = max(line_count, v.total_lines)

	target_lines := math.ceil(max(bottom - top, 0) / line_height)
	total_hunks := int(math.ceil(target_lines / f64(hunk_line_count))) + 1
	total_lines := total_hunks * hunk_line_count

	// The scan starts before the viewport to collect the chunk offsets buffer_before needs.
	line_top, current_line := file_top + code_region_top, 0
	if at := checkpoint_before_top(v, max(0, top - file_top - f64(total_lines) * line_height * 2), hunk_line_count); at >= 0 {
		line_top, current_line = file_top + v.checkpoints[at].top, v.checkpoints[at].rendered_line_index
	}
	first_hunk := current_line / hunk_line_count
	hunk_offsets := make([dynamic]f64, context.temp_allocator) // from first_hunk on
	first_visible_hunk, overflow := -1, -1
	can_hydrate := can_hydrate_collapsed_context(v, diff)
	final_line := -1
	if can_hydrate {
		last := &diff.hunks[len(diff.hunks) - 1]
		final_line = (split ? last.split_line_start + last.split_line_count : last.unified_line_start + last.unified_line_count) - 1
	}

	rows := rows_from(v, diff, current_line)
	for diff_row_cursor_next(&rows) {
		line_index := row_line_index(v, &rows)
		gap := 0.0
		if diff_row_cursor_collapsed_before(&rows) > 0 {
			separator, _ := leading_separator(v, &rows)
			gap = separator.total_height
		}
		line_top += gap
		at_boundary := current_line % hunk_line_count == 0
		current_hunk := current_line / hunk_line_count
		if at_boundary {
			append(&hunk_offsets, line_top - (file_top + code_region_top + gap))
			if overflow == 0 do break
			if overflow > 0 do overflow -= 1
		}
		height := get_line_height(v, line_index, has_no_newline_marker(&rows))
		if first_visible_hunk < 0 && line_top > top - height && line_top < bottom do first_visible_hunk = current_hunk
		if overflow < 0 && line_top >= bottom && at_boundary do overflow = total_hunks
		current_line += 1
		line_top += height

		is_final := can_hydrate && rows.hunk_index == len(diff.hunks) - 1 && rows.hunk != nil && line_index == final_line
		if diff_row_cursor_collapsed_after(&rows) > 0 || is_final {
			if separator, shown := get_trailing_hunk_separator_layout(v.options.hunk_separators, v.metrics); shown {
				if first_visible_hunk < 0 && line_top < bottom && line_top + separator.total_height > top do first_visible_hunk = current_hunk
				line_top += separator.total_height
			}
		}
	}
	if first_visible_hunk < 0 {
		if !annotation_visible do return nothing
		first_visible_hunk = 0
	}

	// A window's worth of rows at the base line height always reaches the bottom from the first visible chunk. Near the end of
	// the diff the start moves back so the slice stays full.
	max_start := max(0, (line_count + hunk_line_count - 1) / hunk_line_count - total_hunks)
	start_hunk := min(first_visible_hunk, max_start)
	before, after := 0.0, code_height - (line_top - file_top - code_region_top)
	if at := start_hunk - first_hunk; at >= 0 && at < len(hunk_offsets) do before = hunk_offsets[at]
	if at := start_hunk + total_hunks - first_hunk; at >= 0 && at < len(hunk_offsets) do after = code_height - hunk_offsets[at]
	return {
		starting_line = start_hunk * hunk_line_count,
		total_lines = total_lines,
		buffer_before = start_hunk == 0 ? 0 : annotation_height + before,
		buffer_after = max(0, after),
	}
}
