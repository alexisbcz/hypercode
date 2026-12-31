// Ported from pierre/packages/diffs/src/renderers/DiffHunksRenderer.ts (Apache-2.0)
// Turns a diff into rows for a window: keeps the highlight result, the expanded regions, the annotations and the cut lines,
// and runs the layout. Main thread only.
//
// With a worker pool a diff shows plain text first and highlighted text once the job is done; `on_render_update` then asks
// for another render. Without one, highlighting happens inside the render. Edit sessions are not ported.
package diffs

import "base:runtime"

Diff_Hunks_Renderer_Options :: struct {
	using diff:         Base_Diff_Options,
	header_render_mode: File_Header_Render_Mode,
}

// Asks the owner for another render.
Render_Update :: struct {
	data: rawptr,
	call: proc(data: rawptr),
}

// Everything is borrowed and valid until the renderer renders again, is recycled or destroyed.
Hunks_Render_Result :: struct {
	file_diff:        ^File_Diff_Metadata, // can be the previous diff while the new one is highlighted
	columns:          Layout_Columns,
	all_rows_changed: bool, // every line is new, so writing the columns whole beats patching rows one by one
	hunk_data:        []Hunk_Data,
	pre:              Pre_Properties_Config,
	header:           Maybe(File_Header),
	total_lines:      int,
	theme_styles:     string, // for wrap_theme_css
	base_theme_type:  Maybe(Base_Theme_Type),
	row_count:        int,
	buffer_before:    f64,
	buffer_after:     f64,
}

// What a collapsed file or diff shows: its header and the theme's styles.
Collapsed_Render_Result :: struct {
	header:          Maybe(File_Header),
	theme_styles:    string,
	base_theme_type: Maybe(Base_Theme_Type),
}

// The styles of the last theme that had loaded, shown while another one loads.
@(private)
Shown_Theme :: struct {
	styles:    string,
	base_type: Maybe(Base_Theme_Type),
}

Diff_Hunks_Renderer :: struct {
	options:              Diff_Hunks_Renderer_Options, // strings are borrowed; see diff_hunks_renderer_set_options
	line_cuts:            Line_Cuts,
	annotation_slot_name: Diff_Annotation_Slot_Name, // the owner may set it; the default is get_line_annotation_name
	on_render_update:     Render_Update,
	pool:                 ^Worker_Pool_Manager, // may be nil
	host:                 Diff_Layout_Host, // additions of Unresolved_File_Hunks_Renderer
	// This is the start of an Unresolved_File_Hunks_Renderer: always unified, without word diffs, with conflict rows. The
	// procedures of this file do the right thing for both kinds.
	unresolved:           bool,

	// The latest diff the owner asked for. `shown` may keep an older, highlighted one until this one is highlighted.
	diff:                 ^File_Diff_Metadata, // retained
	shown:                struct {
		diff:        ^File_Diff_Metadata, // retained; nil: nothing was rendered yet
		hunks:       rawptr, // hydration replaces the hunks of a diff
		highlighted: bool,
		result:      ^Highlight_Result, // retained; nil: plain text
	},
	// A finished background result waits here for the next render, so that the DOM and the layout change together.
	pending:              struct {
		diff:   ^File_Diff_Metadata, // retained
		result: ^Highlight_Result, // retained
	},
	theme:                Maybe(Shown_Theme),

	expanded_hunks:       Expanded_Hunks_Map,
	annotation_list:      []Diff_Line_Annotation, // owned
	annotations:          [Selection_Side]Annotation_Line_Map, // point into the list

	model:                Diff_Model,
	layout:               Diff_Layout,
	rendered:             [2]u64, // model and highlight result of the last layout
}

// The caller owns it. `on_render_update(data)` asks for another render. The diffs it is given must be managed (storage.odin).
diff_hunks_renderer_create :: proc(
	options := Diff_Hunks_Renderer_Options{},
	data: rawptr = nil,
	on_render_update: proc(data: rawptr) = nil,
	pool: ^Worker_Pool_Manager = nil,
) -> ^Diff_Hunks_Renderer {
	r := new(Diff_Hunks_Renderer, runtime.heap_allocator())
	diff_hunks_renderer_init(r, options, data, on_render_update, pool)
	return r
}

// `r` must not move afterwards.
@(private)
diff_hunks_renderer_init :: proc(
	r: ^Diff_Hunks_Renderer,
	options: Diff_Hunks_Renderer_Options,
	data: rawptr,
	on_render_update: proc(data: rawptr),
	pool: ^Worker_Pool_Manager,
) {
	r.options = options
	r.on_render_update = {data, on_render_update}
	r.pool = pool
	r.expanded_hunks.allocator = runtime.heap_allocator()
	diff_layout_init(&r.layout, &r.line_cuts)
}

diff_hunks_renderer_destroy :: proc(r: ^Diff_Hunks_Renderer) {
	if r == nil do return
	if r.unresolved {
		unresolved_file_hunks_renderer_destroy((^Unresolved_File_Hunks_Renderer)(r))
		return
	}
	diff_hunks_renderer_deinit(r)
	free(r, runtime.heap_allocator())
}

@(private)
diff_hunks_renderer_deinit :: proc(r: ^Diff_Hunks_Renderer) {
	diff_hunks_renderer_recycle(r)
	line_cuts_destroy(&r.line_cuts)
	delete(r.expanded_hunks)
	diff_layout_destroy(&r.layout)
}

// cleanUp: back to the state after creation, without a pool and callback.
diff_hunks_renderer_clean_up :: proc(r: ^Diff_Hunks_Renderer) {
	diff_hunks_renderer_recycle(r)
	line_cuts_clear(&r.line_cuts)
	clear(&r.expanded_hunks)
	r.pool = nil
	r.on_render_update = {}
}

// Forgets the diff. Expanded regions and lines stay for when it comes back.
diff_hunks_renderer_recycle :: proc(r: ^Diff_Hunks_Renderer) {
	set_diff(&r.diff, nil)
	diff_hunks_renderer_clear_render_cache(r)
	delete_annotations(r)
	if r.pool != nil do worker_pool_manager_clean_up_tasks(r.pool, r)
}

// Forgets what is shown, so the next render starts over.
diff_hunks_renderer_clear_render_cache :: proc(r: ^Diff_Hunks_Renderer) {
	cancel_theme_wait(r)
	set_diff(&r.shown.diff, nil)
	set_result(&r.shown.result, nil)
	r.shown.highlighted = false
	drop_pending(r)
	diff_model_destroy(&r.model)
	r.rendered = {}
}

@(private = "file")
set_diff :: proc(slot: ^^File_Diff_Metadata, diff: ^File_Diff_Metadata) {
	file_diff_retain(diff)
	file_diff_release(slot^)
	slot^ = diff
}

@(private)
set_result :: proc(slot: ^^Highlight_Result, result: ^Highlight_Result) {
	highlight_result_retain(result)
	highlight_result_release(slot^)
	slot^ = result
}

@(private = "file")
drop_pending :: proc(r: ^Diff_Hunks_Renderer) {
	set_diff(&r.pending.diff, nil)
	set_result(&r.pending.result, nil)
}

@(private = "file")
show :: proc(r: ^Diff_Hunks_Renderer, diff: ^File_Diff_Metadata, result: ^Highlight_Result, highlighted: bool) {
	set_diff(&r.shown.diff, diff)
	set_result(&r.shown.result, result)
	r.shown.hunks = raw_data(diff.hunks)
	r.shown.highlighted = highlighted
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings

// The strings of `options` must stay valid until the next call.
diff_hunks_renderer_set_options :: proc(r: ^Diff_Hunks_Renderer, options: Diff_Hunks_Renderer_Options) {
	r.options = options
}

// The diff on screen, or the latest one when nothing was rendered. Borrowed.
diff_hunks_renderer_diff_cache :: proc(r: ^Diff_Hunks_Renderer) -> ^File_Diff_Metadata {
	return r.shown.diff if r.shown.diff != nil else r.diff
}

diff_hunks_renderer_expand_line :: proc(r: ^Diff_Hunks_Renderer, target: Line_Expansion) {
	line_cuts_expand(&r.line_cuts, target)
}

diff_hunks_renderer_expand_hunk :: proc(r: ^Diff_Hunks_Renderer, index: int, direction: Expansion_Directions, line_count: Maybe(int) = nil) {
	count := line_count.? or_else (r.options.expansion_line_count.? or_else DEFAULT_EXPANSION_LINE_COUNT)
	r.expanded_hunks[index] = grow_expanded_region(r.expanded_hunks[index], direction, count)
}

diff_hunks_renderer_get_expanded_hunk :: proc(r: ^Diff_Hunks_Renderer, hunk_index: int) -> Hunk_Expansion_Region {
	return r.expanded_hunks[hunk_index]
}

// Borrowed; valid as long as the renderer.
diff_hunks_renderer_get_expanded_hunks_map :: proc(r: ^Diff_Hunks_Renderer) -> ^Expanded_Hunks_Map {
	return &r.expanded_hunks
}

// Replaces the whole expansion state with a copy of `expanded_hunks`.
diff_hunks_renderer_set_expanded_hunks_map :: proc(r: ^Diff_Hunks_Renderer, expanded_hunks: ^Expanded_Hunks_Map) {
	copied := make(Expanded_Hunks_Map, runtime.heap_allocator())
	for index, region in expanded_hunks do copied[index] = region
	delete(r.expanded_hunks)
	r.expanded_hunks = copied
}

@(private = "file")
delete_annotations :: proc(r: ^Diff_Hunks_Renderer) {
	for &lines in r.annotations {
		for _, list in lines do delete(list)
		delete(lines)
		lines = {}
	}
	delete(r.annotation_list, runtime.heap_allocator())
	r.annotation_list = nil
}

// Copies the list.
diff_hunks_renderer_set_line_annotations :: proc(r: ^Diff_Hunks_Renderer, line_annotations: []Diff_Line_Annotation) {
	if are_diff_line_annotations_equal(line_annotations, r.annotation_list) do return
	heap := runtime.heap_allocator()
	copied := make([]Diff_Line_Annotation, len(line_annotations), heap)
	copy(copied, line_annotations)
	delete_annotations(r)
	r.annotation_list = copied
	for &annotation in copied {
		lines := &r.annotations[annotation.side]
		if lines.allocator.procedure == nil do lines.allocator = heap
		if annotation.line_number not_in lines do lines[annotation.line_number] = make([dynamic]^Diff_Line_Annotation, heap)
		append(&lines[annotation.line_number], &annotation)
	}
}

// The options that a pool decides for all its views.
@(private)
effective_render_options :: proc(pool: ^Worker_Pool_Manager, code: Base_Code_Options) -> Render_Options {
	if pool != nil do return worker_pool_manager_get_render_options(pool)
	return {
		theme                    = effective_theme(code.theme),
		tokenize_max_line_length = code.tokenize_max_line_length.? or_else DEFAULT_TOKENIZE_MAX_LINE_LENGTH,
		max_line_diff_length     = DEFAULT_MAX_LINE_DIFF_LENGTH,
	}
}

// The options that lines are highlighted and compared with, after the pool's.
diff_hunks_renderer_get_render_options :: proc(r: ^Diff_Hunks_Renderer) -> Render_Options {
	options := effective_render_options(r.pool, r.options.code)
	if r.pool == nil {
		options.line_diff_type = r.options.line_diff_type
		options.max_line_diff_length = r.options.max_line_diff_length.? or_else DEFAULT_MAX_LINE_DIFF_LENGTH
	}
	if r.unresolved do options.line_diff_type = .None
	return options
}

// The length lines are cut at; INFINITE_LINES when nothing is cut.
diff_hunks_renderer_get_line_cut_length :: proc(r: ^Diff_Hunks_Renderer) -> int {
	return line_cut_length(diff_hunks_renderer_get_render_options(r))
}

@(private)
line_cut_length :: proc(options: Render_Options) -> int {
	return options.tokenize_max_line_length if options.tokenize_max_line_length > 0 else INFINITE_LINES
}

// Finds the styles of a view's theme. While it loads, `owner` waits and the last theme's styles are used; ok = false when
// there is none.
@(private)
find_theme_styles :: proc(owner: rawptr, theme: Themes_Type, shown: ^Maybe(Shown_Theme), on_loaded: proc(owner: rawptr)) -> (found: Shown_Theme, ok: bool) {
	if styles, base_type, loaded := get_theme_styles(theme); loaded {
		cancel_theme_wait(owner)
		found = {styles, base_type}
		shown^ = found
		return found, true
	}
	wait_for_theme(owner, theme, on_loaded)
	return shown.?
}

// ---------------------------------------------------------------------------------------------------------------------
// Rendering

// The pool when it should highlight `diff`, else nil.
@(private = "file")
highlight_pool :: proc(r: ^Diff_Hunks_Renderer, diff: ^File_Diff_Metadata) -> ^Worker_Pool_Manager {
	if !worker_pool_manager_is_working(r.pool) do return nil
	characters := diff.deletion_character_count + diff.addition_character_count
	return nil if worker_pool_manager_should_highlight_on_main_thread(r.pool, characters) else r.pool
}

@(private = "file")
is_plain :: proc(r: ^Diff_Hunks_Renderer, diff: ^File_Diff_Metadata) -> bool {
	lines := max(len(diff.addition_lines), len(diff.deletion_lines))
	return lines == 0 || lines > (r.options.tokenize_max_length.? or_else DEFAULT_TOKENIZE_MAX_LENGTH) || is_diff_plain_text(diff)
}

// Whether `diff` is the one on screen, with the same lines.
@(private = "file")
is_shown :: proc(r: ^Diff_Hunks_Renderer, diff: ^File_Diff_Metadata) -> bool {
	if r.shown.diff == diff do return diff != nil && r.shown.hunks == raw_data(diff.hunks)
	return are_diff_targets_equal(r.shown.diff, diff)
}

// Finished work that can replace what is on screen. Borrowed.
@(private = "file")
ready_result :: proc(r: ^Diff_Hunks_Renderer, diff: ^File_Diff_Metadata) -> ^Highlight_Result {
	if r.pending.result != nil && are_diff_targets_equal(r.pending.diff, diff) && highlight_result_fits_diff(r.pending.result, diff) {
		return r.pending.result
	}
	if r.pool == nil || r.shown.highlighted && is_shown(r, diff) || is_plain(r, diff) do return nil
	return worker_pool_manager_get_diff_result(r.pool, diff)
}

// The diff that the next render can show, so that owners prepare state for the rows that will be on screen. Changes nothing.
// Borrowed.
diff_hunks_renderer_get_diff_for_next_render :: proc(r: ^Diff_Hunks_Renderer, diff: ^File_Diff_Metadata) -> ^File_Diff_Metadata {
	if ready_result(r, diff) != nil || r.shown.diff == nil do return diff
	if is_shown(r, diff) do return r.shown.diff
	// Only the pool leaves a highlighted diff on screen while the next one is prepared.
	return r.shown.diff if r.shown.highlighted && !is_plain(r, diff) && highlight_pool(r, diff) != nil else diff
}

@(private = "file")
theme_loaded :: proc(owner: rawptr) {
	r := (^Diff_Hunks_Renderer)(owner)
	if r.on_render_update.call != nil do r.on_render_update.call(r.on_render_update.data)
}

// Shows only the header: no rows are built and nothing is highlighted. ok = false until the theme has loaded; then
// on_render_update asks for another render.
diff_hunks_renderer_render_collapsed :: proc(r: ^Diff_Hunks_Renderer, diff: ^File_Diff_Metadata) -> (result: Collapsed_Render_Result, ok: bool) {
	set_diff(&r.diff, diff)
	// Another diff is only kept while it is on screen.
	if r.shown.diff != nil && !is_shown(r, diff) do diff_hunks_renderer_clear_render_cache(r)
	theme := find_theme_styles(r, diff_hunks_renderer_get_render_options(r).theme, &r.theme, theme_loaded) or_return
	result = {theme_styles = theme.styles, base_theme_type = theme.base_type}
	if !r.options.disable_file_header do result.header = create_file_header(diff, r.options.header_render_mode, r.options.sticky_header)
	return result, true
}

// Renders the window `range` of `diff`. ok = false while there is nothing to show yet, because the theme is loading; then
// on_render_update asks for another render.
diff_hunks_renderer_render_diff :: proc(
	r: ^Diff_Hunks_Renderer,
	diff: ^File_Diff_Metadata,
	range := DEFAULT_RENDER_RANGE,
) -> (
	result: Hunks_Render_Result,
	ok: bool,
) {
	set_diff(&r.diff, diff)
	if diff == nil {
		drop_pending(r)
		return
	}
	if r.unresolved do unresolved_file_hunks_renderer_sync((^Unresolved_File_Hunks_Renderer)(r), diff)
	options := diff_hunks_renderer_get_render_options(r)
	theme := find_theme_styles(r, options.theme, &r.theme, theme_loaded) or_return

	ready := highlight_result_retain(ready_result(r, diff))
	defer highlight_result_release(ready)
	drop_pending(r)
	// The missing lines of the shown diff were loaded: its old tokens belong to other lines.
	if r.shown.diff != nil && r.shown.hunks != raw_data(r.shown.diff.hunks) do show(r, r.shown.diff, nil, false)
	same := is_shown(r, diff)
	plain := is_plain(r, diff)
	if ready != nil {
		show(r, diff, ready, true)
	} else if plain {
		if !same || r.shown.highlighted do show(r, diff, nil, false)
	} else if pool := highlight_pool(r, diff); pool != nil {
		// A highlighted diff stays on screen until the new one is highlighted too.
		if !same && !r.shown.highlighted do show(r, diff, nil, false)
		if !same || !r.shown.highlighted {
			worker_pool_manager_highlight_diff(pool, {r, receive_highlight}, diff)
		}
	} else if !same || !r.shown.highlighted {
		names := diff_languages(diff)
		highlighted := highlight_diff(diff, {
			.Deletions = resolve_highlight_language(names[.Deletions]),
			.Additions = resolve_highlight_language(names[.Additions]),
		})
		show(r, diff, highlighted, true)
		if worker_pool_manager_is_working(r.pool) do worker_pool_manager_set_diff_result(r.pool, diff, highlighted)
		highlight_result_release(highlighted)
	}
	return layout_shown(r, range, options, theme), true
}

// Highlights `diff` ahead of showing it. True when the pool works on it: `done(data)` is then called once, later. False when
// there is nothing to wait for.
diff_hunks_renderer_prime_highlight_cache :: proc(
	r: ^Diff_Hunks_Renderer,
	diff: ^File_Diff_Metadata,
	data: rawptr = nil,
	done: proc(data: rawptr) = nil,
) -> bool {
	if is_plain(r, diff) || diff.cache_key == "" do return false
	pool := highlight_pool(r, diff)
	if pool == nil || worker_pool_manager_get_diff_result(pool, diff) != nil do return false
	worker_pool_manager_prime_diff_highlight_cache(pool, diff, {data, done})
	return true
}

// Called by the pool.
@(private = "file")
receive_highlight :: proc(data: rawptr, subject: rawptr, result: ^Highlight_Result) {
	r := (^Diff_Hunks_Renderer)(data)
	if r.diff == nil || !are_diff_targets_equal(r.diff, (^File_Diff_Metadata)(subject)) || !highlight_result_fits_diff(result, r.diff) do return
	if r.shown.diff == nil || r.shown.highlighted && is_shown(r, r.diff) do return
	set_diff(&r.pending.diff, r.diff)
	set_result(&r.pending.result, result)
	if r.on_render_update.call != nil do r.on_render_update.call(r.on_render_update.data)
}

@(private = "file")
layout_shown :: proc(r: ^Diff_Hunks_Renderer, range: Render_Range, options: Render_Options, theme: Shown_Theme) -> Hunks_Render_Result {
	diff := r.shown.diff
	o := &r.options
	diff_model_set(&r.model, diff)
	r.line_cuts.limit = line_cut_length(options)
	laid_out := diff_layout_run(&r.layout, {
		options = {
			diff_style = .Unified if r.unresolved else o.diff_style,
			expand_unchanged = o.expand_unchanged,
			expansion_line_count = o.expansion_line_count.? or_else DEFAULT_EXPANSION_LINE_COUNT,
			collapsed_context_threshold = o.collapsed_context_threshold.? or_else DEFAULT_COLLAPSED_CONTEXT_THRESHOLD,
			hunk_separators = o.hunk_separators,
			line_diff_type = options.line_diff_type,
			max_line_diff_length = options.max_line_diff_length,
			can_hydrate_context = diff.is_partial && o.load_diff_files.call != nil && (diff.type == .Change || diff.type == .Rename_Changed),
		},
		host = r.host,
		model = &r.model,
		highlight = r.shown.result,
		max_highlight_length = options.tokenize_max_line_length,
		range = range,
		expanded_hunks = &r.expanded_hunks,
		annotations = {.Deletions = &r.annotations[.Deletions], .Additions = &r.annotations[.Additions]},
		annotation_slot_name = r.annotation_slot_name,
	})
	rendered := [2]u64{r.model.id, r.shown.result.id if r.shown.result != nil else 0}
	result := Hunks_Render_Result {
		file_diff        = diff,
		columns          = laid_out.columns,
		all_rows_changed = rendered != r.rendered,
		hunk_data        = laid_out.hunk_data,
		pre              = {
			type                 = .Diff,
			diff_indicators      = o.diff_indicators,
			disable_background   = o.disable_background,
			disable_line_numbers = o.disable_line_numbers,
			overflow             = o.overflow,
			split                = laid_out.columns[.Deletions].shown && laid_out.columns[.Additions].shown,
			total_lines          = laid_out.total_lines,
			has_merge_conflict   = r.unresolved,
		},
		total_lines      = laid_out.total_lines,
		theme_styles     = theme.styles,
		base_theme_type  = theme.base_type,
		row_count        = laid_out.row_count,
		buffer_before    = range.buffer_before,
		buffer_after     = range.buffer_after,
	}
	r.rendered = rendered
	if !o.disable_file_header do result.header = create_file_header(diff, o.header_render_mode, o.sticky_header)
	return result
}
