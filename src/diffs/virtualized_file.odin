// Ported from pierre/packages/diffs/src/components/VirtualizedFile.ts (Apache-2.0)
// A File_View that renders only the lines near the viewport. A Virtualizer or a Code_View tells it when to render; it keeps
// the heights of its lines, estimated until they were measured.
package diffs

import "base:runtime"
import "core:math"
import "hc:base"
import "hc:dom"

// A measured position, kept every few thousand lines so that deep lookups do not start at the top of the file.
@(private = "file")
Checkpoint :: struct {
	line_index: int,
	top:        f64,
}

@(private = "file")
LAYOUT_CHECKPOINT_INTERVAL :: 5000

@(private)
Pending_File_Render :: struct {
	working_file: ^File_Contents, // the requested file, retained
	file:         ^File_Contents, // the one the renderer selected: highlighting can keep the old one. Retained.
}

Virtualized_File :: struct {
	using view:             File_View,
	host:                   Virtualizer_Host,
	metrics:                Virtual_File_Metrics,
	top:                    Maybe(f64), // in the scrolled content
	height:                 f64,
	// A row measured 0: the container is hidden or not in the document.
	unmeasured:             bool,
	heights:                map[int]f64, // line index -> measured height, only where it differs from the estimate
	checkpoints:            [dynamic]Checkpoint,
	file_annotation_height: f64,
	pending_render:         Maybe(Pending_File_Render), // which file the layout was calculated from
	is_visible:             bool,
	is_setup:               bool,
	layout_dirty:           bool,
	current_collapsed:      Maybe(bool),
}

// Destroy it with virtualized_file_destroy, before its host.
virtualized_file_create :: proc(doc: ^dom.Document, options: File_View_Options, host: Virtualizer_Host, metrics := DEFAULT_VIRTUAL_FILE_METRICS, pool: ^Worker_Pool_Manager = nil) -> ^Virtualized_File {
	assert((host.simple == nil) != (host.advanced == nil))
	v := new(Virtualized_File, runtime.heap_allocator())
	v.host = host
	v.metrics = metrics
	v.layout_dirty = true
	v.heights.allocator = runtime.heap_allocator()
	v.checkpoints.allocator = runtime.heap_allocator()
	file_view_init(&v.view, doc, options, pool)
	v.virtual = v
	return v
}

virtualized_file_destroy :: proc(v: ^Virtualized_File) {
	file_view_deinit(&v.view)
	set_pending(v, nil)
	delete(v.heights)
	delete(v.checkpoints)
	free(v, runtime.heap_allocator())
}

@(private = "file")
set_pending :: proc(v: ^Virtualized_File, next: Maybe(Pending_File_Render)) {
	old, ok := v.pending_render.?
	v.pending_render = next
	if !ok do return
	file_contents_release(old.working_file)
	file_contents_release(old.file)
}

// What search needs to know about cut lines: the length they are cut at and the lines that were expanded. Borrowed.
virtualized_file_get_line_cuts_for_search :: proc(v: ^Virtualized_File) -> Search_Line_Cuts {
	return {file_renderer_get_line_cut_length(v.renderer), line_cuts_expanded_lines(&v.renderer.line_cuts)}
}

virtualized_file_set_metrics :: proc(v: ^Virtualized_File, metrics: Virtual_File_Metrics, force := false) {
	if !force && v.metrics == metrics do return
	v.metrics = metrics
	reset_measurements(v)
	invalidate_layout(v)
}

// Keeps measured heights as estimates; rendering replaces them. True when the annotations are new.
@(private)
virtualized_file_sync_line_annotations :: proc(v: ^Virtualized_File, annotations: Maybe([]Line_Annotation)) -> bool {
	list, ok := annotations.?
	if !ok || !file_view_is_new_annotations(&v.view, list) do return false
	file_view_store_line_annotations(&v.view, list)
	v.managers_dirty = true
	return true
}

// Every line is one line height tall, so positions can be multiplied instead of walked.
@(private = "file")
has_uniform_line_heights :: proc(v: ^Virtualized_File) -> bool {
	if v.options.overflow != .Scroll || len(v.heights) != 0 do return false
	for a in layout_annotations(v) do if a.line_number > FILE_ANNOTATION_LINE_NUMBER do return false
	return true
}

// Measured if it was, else the default: twice the line height when a metadata row hangs under the line.
virtualized_file_get_line_height :: proc(v: ^Virtualized_File, line_index: int, has_metadata_line := false) -> f64 {
	return v.heights[line_index] or_else v.metrics.line_height * (has_metadata_line ? 2 : 1)
}

@(private)
virtualized_file_set_options :: proc(v: ^Virtualized_File, options: File_View_Options) {
	assert(v.host.simple != nil, "Virtualized_File: change the options of the Code_View instead")
	previous := v.options
	layout_changed :=
		previous.overflow != options.overflow ||
		previous.collapsed != options.collapsed ||
		previous.disable_line_numbers != options.disable_line_numbers ||
		previous.disable_file_header != options.disable_file_header ||
		previous.unsafe_css != options.unsafe_css
	changed := previous != options
	file_view_store_options(&v.view, options)
	if layout_changed {
		reset_measurements(v)
		invalidate_layout(v, true)
	}
	if changed {
		v.force_render_override = true
		virtualizer_instance_changed(v.host.simple, v, layout_changed)
	}
}

@(private = "file")
reset_measurements :: proc(v: ^Virtualized_File) {
	v.file_annotation_height = 0
	clear(&v.heights)
}

// Positions are computed again from the measurements kept.
@(private = "file")
invalidate_layout :: proc(v: ^Virtualized_File, force_simple_recompute := false) {
	v.layout_dirty = true
	clear(&v.checkpoints)
	v.render_range = nil
	// A Code_View computes all its items together.
	if force_simple_recompute && v.host.simple != nil do compute_approximate_size(v, layout_file(v))
}

// The content column of the single code element.
@(private = "file")
content_column :: proc(v: ^Virtualized_File) -> ^dom.Element {return v.reconcilers[.Unified].content}

// The difference between a measured row and the standard height. Tiny differences do not count.
@(private)
row_height_delta :: proc(measured, standard: f64) -> f64 {
	delta := measured - standard
	return abs(delta) < 1.0 / 32 ? 0 : delta
}

// Measures the rendered lines and updates the cached heights. Runs after a render. True when a height changed.
@(private)
virtualized_file_reconcile_heights :: proc(v: ^Virtualized_File) -> (changed: bool) {
	v.unmeasured = false
	if v.container == nil || layout_file(v) == nil {
		changed = v.height != 0
		v.height = 0
		return
	}
	virtualized_file_sync_virtualized_top(v)
	// After the last annotation is removed, rendered rows are measured until their cached heights are corrected.
	measure_all := v.options.overflow != .Scroll || len(file_view_rendered_annotations(&v.view)) > 0
	if v.placeholder != nil || !measure_all && len(v.heights) == 0 && v.file_annotation_height == 0 do return
	content := content_column(v)
	if content == nil do return

	line_height := v.metrics.line_height
	for line := dom.first_element(content); line != nil; line = dom.next_element(line) {
		line_index := int_attribute(line, "data-line-index")
		if line_index < 0 do continue
		cached, is_cached := v.heights[line_index]
		if !measure_all && !is_cached do continue
		measured := layout_height(line)
		if measured == 0 {
			v.unmeasured = true
			break
		}
		// Annotations and the no-newline row increase the height of the line they hang under.
		has_metadata := false
		if next := dom.next_element(line); next != nil {
			has_metadata = dom.has_attribute(next, "data-no-newline")
			if has_metadata || dom.has_attribute(next, "data-line-annotation") do measured += layout_height(next)
		}
		standard := line_height * (has_metadata ? 2 : 1)
		if row_height_delta(measured, standard) == 0 do measured = standard
		if measured == (is_cached ? cached : standard) do continue
		changed = true
		if measured == standard do delete_key(&v.heights, line_index)
		else do v.heights[line_index] = measured
	}

	if range, ok := v.render_range.?; ok && !v.unmeasured && should_render_file_annotations(range) {
		if height := measure_file_annotation_height(content); height != v.file_annotation_height {
			v.file_annotation_height = height
			changed = true
		}
	}
	if changed do compute_approximate_size(v, layout_file(v), true)
	return
}

@(private)
measure_file_annotation_height :: proc(content: ^dom.Element) -> (height: f64) {
	for child := dom.first_element(content); child != nil; child = dom.next_element(child) {
		if key, ok := dom.get_attribute(child, "data-line-annotation"); ok && key == FILE_ANNOTATION_DOM_KEY do height = max(height, layout_height(child))
	}
	return
}

@(private)
virtualized_file_on_render :: proc(v: ^Virtualized_File, dirty: bool) -> bool {
	if v.container == nil || v.file == nil do return false
	if dirty do virtualized_file_sync_virtualized_top(v)
	return file_view_render(&v.view, {file = v.file})
}

// A Code_View positions every item before it touches the DOM. Returns the item's height.
@(private)
virtualized_file_update_code_view_layout :: proc(v: ^Virtualized_File, file: ^File_Contents, top: f64, reset: Maybe(Pending_Code_View_Layout_Reset), annotations: Maybe([]Line_Annotation)) -> f64 {
	target_changed := file_view_update_input_file(&v.view, file, annotations)
	pending := update_pending_render(v, annotations)
	r, has_reset := reset.?
	reset_cache := has_reset && r.reset_file_layout_cache || pending.layout_file_changed
	if metrics, ok := r.metrics.?; has_reset && ok {
		v.metrics = metrics
		reset_cache = true
	}
	if v.current_collapsed != v.options.collapsed {
		v.current_collapsed = v.options.collapsed
		reset_cache = true
	}
	if reset_cache {
		reset_measurements(v)
		invalidate_layout(v)
	}
	if target_changed do v.layout_dirty = true
	if target_changed || pending.rendered_file_changed || pending.annotations_changed do v.force_render_override = true
	v.top = top
	compute_approximate_size(v, pending.file)
	return v.height
}

// Every geometry read of a frame uses the file that was selected for its render.
@(private = "file")
layout_file :: proc(v: ^Virtualized_File) -> ^File_Contents {
	if pending, ok := v.pending_render.?; ok do return pending.file
	return file_view_get_rendered_file(&v.view)
}

@(private = "file")
layout_annotations :: proc(v: ^Virtualized_File) -> []Line_Annotation {
	if pending, ok := v.pending_render.?; ok do return file_view_annotations_for(&v.view, pending.file)
	return file_view_rendered_annotations(&v.view)
}

// Where a line is, relative to the top of the component.
virtualized_file_get_line_position :: proc(v: ^Virtualized_File, line_number: int) -> (top, height: f64, ok: bool) {
	file := layout_file(v)
	if file == nil || line_number < 1 do return
	header := v.options.disable_file_header
	if v.options.collapsed do return get_virtual_file_header_height(v.metrics, header), 0, true
	top = get_virtual_file_header_region(v.metrics, header)
	last := file_renderer_get_line_count(v.renderer, file) - 1
	if last < 0 do return top, 0, true

	line_index := clamp(line_number - 1, 0, last)
	top += v.file_annotation_height
	if has_uniform_line_heights(v) do return top + f64(line_index) * v.metrics.line_height, v.metrics.line_height, true

	start := 0
	if at := checkpoint_before_line(v, line_index); at >= 0 do start, top = v.checkpoints[at].line_index, v.checkpoints[at].top
	for i in start ..< line_index do top += virtualized_file_get_line_height(v, i)
	return top, virtualized_file_get_line_height(v, line_index), true
}

@(private = "file")
Line_Scroll :: struct {
	view:        ^Virtualized_File,
	line_number: int,
}

// Scrolls until a line is in view and tells `done` how it ended.
virtualized_file_scroll_to_line :: proc(v: ^Virtualized_File, line_number: int, align: Scroll_Align, done := Scroll_Done{}) {
	if v.host.advanced != nil {
		code_view_scroll_to_instance_line(v.host.advanced, v, line_number, nil, align, done)
		return
	}
	request := new(Line_Scroll, runtime.heap_allocator())
	request^ = {v, line_number}
	virtualizer_scroll_span_into_view(v.host.simple, {data = request, align = align, done = done, resolve_span = proc(data: rawptr) -> (top, height: f64, ok: bool) {
			r := (^Line_Scroll)(data)
			line_top, line_height := virtualized_file_get_line_position(r.view, r.line_number) or_return
			if r.view.container == nil do return
			virtualized_file_sync_virtualized_top(r.view)
			return (r.view.top.? or_else 0) + line_top, line_height, true
		}, free_data = proc(data: rawptr) {free(data, runtime.heap_allocator())}})
}

// Drops the host's pending scroll request. With `only`, only while that request is still pending.
virtualized_file_cancel_scroll :: proc(v: ^Virtualized_File, only: Maybe(Scroll_Done) = nil) {
	if v.host.simple != nil do virtualizer_cancel_scroll(v.host.simple, only)
	else do code_view_cancel_scroll(v.host.advanced, only)
}

// The part of the component that shows rows, relative to its top.
@(private)
virtualized_file_get_rendered_bounds :: proc(v: ^Virtualized_File) -> (top, bottom: f64, ok: bool) {
	range := v.render_range.? or_return
	if !v.enabled || range.total_lines <= 0 do return
	top = get_virtual_file_header_region(v.metrics, v.options.disable_file_header) + (range.starting_line == 0 ? v.file_annotation_height : range.buffer_before)
	bottom = v.height - get_virtual_file_padding_bottom(v.metrics) - range.buffer_after
	return top, bottom, true
}

// The first rendered line at or below a position, to keep in place while other items change.
@(private)
virtualized_file_get_numeric_scroll_anchor :: proc(v: ^Virtualized_File, local_viewport_top: f64) -> (anchor: Numeric_Scroll_Line_Anchor, ok: bool) {
	file := layout_file(v)
	range := v.render_range.? or_return
	if file == nil || v.options.collapsed || range.total_lines <= 0 do return
	last := file_renderer_get_line_count(v.renderer, file) - 1
	if last < 0 do return
	header_region := get_virtual_file_header_region(v.metrics, v.options.disable_file_header)
	first_rendered := min(range.starting_line, last)
	last_rendered := min(first_rendered + range.total_lines - 1, last)
	if last_rendered < first_rendered do return
	top := header_region + (first_rendered == 0 ? v.file_annotation_height : range.buffer_before)

	if has_uniform_line_heights(v) {
		line_height := v.metrics.line_height
		line_index := first_rendered + max(int(math.ceil((local_viewport_top - top) / line_height)), 0)
		if line_index > last_rendered do return
		return {line_number = line_index + 1, top = header_region + v.file_annotation_height + f64(line_index) * line_height}, true
	}
	for line_index in first_rendered ..= last_rendered {
		if top >= local_viewport_top do return {line_number = line_index + 1, top = top}, true
		top += virtualized_file_get_line_height(v, line_index)
	}
	return
}

// Where the rendered part of the item sits. Items flow without buffers in the sticky container of a Code_View, so an item of
// which only the header renders reports where its header sits in that flow: at its bottom when its content is above the
// window, so that the next item connects, else at its top.
@(private)
virtualized_file_get_advanced_sticky_specs :: proc(v: ^Virtualized_File, window: Maybe(Virtual_Window_Specs) = nil) -> (specs: Sticky_Specs, ok: bool) {
	file := layout_file(v)
	top := v.top.? or_return
	if file == nil do return
	if v.options.collapsed do return {top, v.height}, true
	range: Render_Range
	w, has_window := window.?
	if has_window do range = compute_render_range_from_window(v, file, top, w)
	else do range = v.render_range.? or_return
	header_only_offset := 0.0
	if range.total_lines == 0 {
		active := has_window ? w : host_get_window_specs(v.host)
		if top < active.top do header_only_offset = range.buffer_after
	}
	return {top + range.buffer_before + header_only_offset, v.height - (range.buffer_before + range.buffer_after)}, true
}

@(private)
virtualized_file_clean_up :: proc(v: ^Virtualized_File, recycle: bool) {
	recompute := recycle && v.host.advanced != nil && v.container != nil && !are_file_targets_equal(file_view_get_rendered_file(&v.view), v.file)
	if v.container != nil && v.host.simple != nil do virtualizer_disconnect(v.host.simple, v.container)
	if !recycle {
		reset_measurements(v)
		invalidate_layout(v)
	}
	set_pending(v, nil)
	v.is_setup = false
	file_view_clean_up_base(&v.view, recycle)
	if recompute do code_view_instance_changed(v.host.advanced, v, true)
}

// The height of the component from the cached line heights, estimates for the lines that were not measured.
@(private = "file")
compute_approximate_size :: proc(v: ^Virtualized_File, file: ^File_Contents, force := false) {
	if !force && !v.layout_dirty do return
	v.layout_dirty = false
	v.height = 0
	clear(&v.checkpoints)
	if file == nil do return
	header := v.options.disable_file_header
	if v.options.collapsed {
		v.height = get_virtual_file_header_height(v.metrics, header)
		return
	}
	line_count := file_renderer_get_line_count(v.renderer, file)
	v.height = get_virtual_file_header_region(v.metrics, header) + v.file_annotation_height
	if has_uniform_line_heights(v) {
		v.height += f64(line_count) * v.metrics.line_height
	} else {
		for i in 0 ..< line_count {
			if i % LAYOUT_CHECKPOINT_INTERVAL == 0 do append(&v.checkpoints, Checkpoint{i, v.height})
			v.height += virtualized_file_get_line_height(v, i)
		}
	}
	if line_count > 0 do v.height += get_virtual_file_padding_bottom(v.metrics)
}

@(private)
virtualized_file_set_visibility :: proc(v: ^Virtualized_File, visible: bool) {
	if v.host.advanced != nil || v.container == nil do return
	v.render_range = nil
	if visible && !v.is_visible {
		virtualized_file_sync_virtualized_top(v)
		v.is_visible = true
	} else if !visible && v.is_visible {
		v.is_visible = false
		virtualized_file_rerender(v)
	}
}

@(private)
virtualized_file_rerender :: proc(v: ^Virtualized_File) {
	if !v.enabled || v.file == nil do return
	next := file_view_get_file_for_next_render(&v.view, v.file)
	// A finished highlight can change which file the next render shows. A Code_View finds out in its layout pass.
	if v.host.simple != nil do set_pending(v, nil)
	v.force_render_override = true
	host_instance_changed(v.host, v, !are_file_targets_equal(file_view_get_rendered_file(&v.view), next))
}

@(private)
virtualized_file_render :: proc(v: ^Virtualized_File, props: File_View_Render_Props) -> bool {
	file_changed := file_view_update_input_file(&v.view, props.file, props.line_annotations)
	update: Pending_Update
	if pending, ok := v.pending_render.?; ok && pending.working_file == v.file {
		update = {file = pending.file, annotations_changed = virtualized_file_sync_line_annotations(v, props.line_annotations)}
	} else {
		update = update_pending_render(v, props.line_annotations)
	}
	force_override, was_setup := v.force_render_override, v.is_setup
	v.force_render_override = false
	if update.layout_file_changed {
		reset_measurements(v)
		invalidate_layout(v)
	}
	shell_set_container(&v.shell, props.container, props.container_wrapper, v.options.unsafe_css, v.options.data, v.options.on_post_render)

	if !v.is_setup {
		compute_approximate_size(v, update.file)
		if v.top == nil do virtualized_file_sync_virtualized_top(v)
		if v.host.advanced != nil {
			v.is_visible = true
		} else {
			virtualizer_connect(v.host.simple, v.container, v)
			v.is_visible = virtualizer_is_instance_visible(v.host.simple, v.top.? or_else 0, v.height)
		}
		v.is_setup = true
	} else {
		if v.top == nil do virtualized_file_sync_virtualized_top(v)
		if v.layout_dirty && v.host.simple != nil {
			virtualizer_mark_dom_dirty(v.host.simple)
			compute_approximate_size(v, update.file)
		}
	}

	// A hidden component that receives a changed file still renders, so that the change is noticed.
	if !v.is_visible && v.host.simple != nil && (!file_changed || !was_setup) do return file_view_render_placeholder(&v.view, v.height)

	next := props
	next.container, next.container_wrapper = nil, nil
	next.render_range = compute_render_range_from_window(v, update.file, v.top.? or_else 0, host_get_window_specs(v.host))
	next.force_render = force_override || props.force_render || update.annotations_changed || update.rendered_file_changed || file_changed
	return file_view_render_base(&v.view, next)
}

@(private)
virtualized_file_finalize_render :: proc(v: ^Virtualized_File) {
	set_pending(v, nil)
	// Renders can come from outside the virtualizer, which only measures those it started.
	if v.host.simple != nil do virtualizer_request_height_reconcile(v.host.simple, v)
}

@(private = "file")
Pending_Update :: struct {
	file:                  ^File_Contents, // borrowed from pending_render
	layout_file_changed:   bool,
	rendered_file_changed: bool,
	annotations_changed:   bool,
}

@(private = "file")
update_pending_render :: proc(v: ^Virtualized_File, annotations: Maybe([]Line_Annotation)) -> (update: Pending_Update) {
	next := file_view_get_file_for_next_render(&v.view, v.file)
	update.file = next
	update.layout_file_changed = !are_file_targets_equal(layout_file(v), next)
	update.rendered_file_changed = !are_file_targets_equal(file_view_get_rendered_file(&v.view), next)
	set_pending(v, Pending_File_Render{file_contents_retain(v.file), file_contents_retain(next)})
	update.annotations_changed = virtualized_file_sync_line_annotations(v, annotations)
	return
}

// A Code_View owns the positions of its items; otherwise the position is measured.
@(private)
virtualized_file_sync_virtualized_top :: proc(v: ^Virtualized_File) {
	if v.host.advanced != nil do v.top = code_view_get_local_top_for_instance(v.host.advanced, v)
	else do v.top = v.container != nil ? virtualizer_get_offset_in_scroll_container(v.host.simple, v.container) : 0
}

// Index of the last checkpoint at or before a line, or -1.
@(private = "file")
checkpoint_before_line :: proc(v: ^Virtualized_File, line_index: int) -> int {
	if line_index <= 0 do return -1
	low, high, result := 0, len(v.checkpoints) - 1, -1
	for low <= high {
		mid := (low + high) / 2
		if v.checkpoints[mid].line_index <= line_index do low, result = mid + 1, mid
		else do high = mid - 1
	}
	return result
}

// Index of the last checkpoint at or above a position that starts a chunk of lines, or -1.
@(private = "file")
checkpoint_before_top :: proc(v: ^Virtualized_File, top: f64, hunk_line_count: int) -> int {
	low, high, result := 0, len(v.checkpoints) - 1, -1
	for low <= high {
		mid := (low + high) / 2
		if v.checkpoints[mid].top <= top do low, result = mid + 1, mid
		else do high = mid - 1
	}
	for result >= 0 && v.checkpoints[result].line_index % hunk_line_count != 0 do result -= 1
	return result
}

@(private = "file")
compute_render_range_from_window :: proc(v: ^Virtualized_File, file: ^File_Contents, file_top: f64, window: Virtual_Window_Specs) -> Render_Range {
	top, bottom := window.top, window.bottom
	hunk_line_count, line_height := v.metrics.hunk_line_count, v.metrics.line_height
	line_count := file_renderer_get_line_count(v.renderer, file)
	header_region := get_virtual_file_header_region(v.metrics, v.options.disable_file_header)
	padding_bottom := line_count > 0 ? get_virtual_file_padding_bottom(v.metrics) : 0
	annotation_height := v.file_annotation_height
	code_region_top := header_region + annotation_height
	code_rows_height := max(0, v.height - header_region - annotation_height - padding_bottom)
	annotation_top := file_top + header_region
	annotation_visible :=
		annotation_height > 0 && includes_file_annotations(layout_annotations(v)) && annotation_top < bottom && annotation_top + annotation_height > top
	nothing := Render_Range{buffer_after = v.height - header_region - padding_bottom}

	if file_top < top - v.height || file_top > bottom do return nothing
	if line_count <= hunk_line_count do return {total_lines = hunk_line_count}

	target_lines := math.ceil(max(bottom - top, 0) / line_height)
	total_hunks := int(math.ceil(target_lines / f64(hunk_line_count))) + 1
	total_lines := total_hunks * hunk_line_count
	if has_uniform_line_heights(v) {
		rows_top := file_top + code_region_top
		if !annotation_visible && !(rows_top < bottom && rows_top + code_rows_height > top) do return nothing
		center := (top + bottom) / 2
		center_in_hunks := annotation_visible && center < rows_top ? 0 : (center - rows_top) / (line_height * f64(hunk_line_count))
		// Only the start is rounded, so that the spare chunk covers both window edges.
		ideal_start := int(base.js_round(center_in_hunks - f64(total_hunks) / 2))
		hunks_in_file := (line_count + hunk_line_count - 1) / hunk_line_count
		starting_line := max(0, min(ideal_start, hunks_in_file)) * hunk_line_count
		clamped_total := ideal_start < 0 ? total_lines + ideal_start * hunk_line_count : total_lines
		rendered := min(clamped_total, line_count - starting_line)
		return {
			starting_line = starting_line,
			total_lines = clamped_total,
			buffer_before = starting_line == 0 ? 0 : annotation_height + f64(starting_line) * line_height,
			buffer_after = max(0, f64(line_count - starting_line - rendered) * line_height),
		}
	}

	// Lines differ in height. The scan starts before the viewport to collect the chunk offsets buffer_before needs.
	line_top, current_line := file_top + code_region_top, 0
	if at := checkpoint_before_top(v, max(0, top - file_top - f64(total_lines) * line_height * 2), hunk_line_count); at >= 0 {
		line_top, current_line = file_top + v.checkpoints[at].top, v.checkpoints[at].line_index
	}
	first_hunk := current_line / hunk_line_count
	hunk_offsets := make([dynamic]f64, context.temp_allocator) // from first_hunk on
	first_visible_hunk, overflow := -1, -1
	for ; current_line < line_count; current_line += 1 {
		at_boundary := current_line % hunk_line_count == 0
		if at_boundary {
			append(&hunk_offsets, line_top - (file_top + code_region_top))
			if overflow == 0 do break
			if overflow > 0 do overflow -= 1
		}
		height := virtualized_file_get_line_height(v, current_line)
		if first_visible_hunk < 0 && line_top > top - height && line_top < bottom do first_visible_hunk = current_line / hunk_line_count
		if overflow < 0 && line_top >= bottom && at_boundary do overflow = total_hunks
		line_top += height
	}
	if first_visible_hunk < 0 {
		if !annotation_visible do return nothing
		first_visible_hunk = 0
	}

	// A window's worth of rows at the base line height always reaches the bottom from the first visible chunk. Near the end of
	// the file the start moves back so the slice stays full.
	max_start := max(0, (line_count + hunk_line_count - 1) / hunk_line_count - total_hunks)
	start_hunk := min(first_visible_hunk, max_start)
	offset_of :: proc(offsets: []f64, index: int) -> (f64, bool) {
		if index < 0 || index >= len(offsets) do return 0, false
		return offsets[index], true
	}
	before, _ := offset_of(hunk_offsets[:], start_hunk - first_hunk)
	after := code_rows_height - (line_top - file_top - code_region_top)
	if offset, ok := offset_of(hunk_offsets[:], start_hunk + total_hunks - first_hunk); ok do after = code_rows_height - offset
	return {
		starting_line = start_hunk * hunk_line_count,
		total_lines = total_lines,
		buffer_before = start_hunk == 0 ? 0 : annotation_height + before,
		buffer_after = max(0, after),
	}
}
