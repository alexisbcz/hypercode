// Ported from pierre/packages/diffs/src/renderers/FileRenderer.ts (Apache-2.0)
// Turns a file into rows for a window. The one-sided twin of Diff_Hunks_Renderer. Main thread only. Edit sessions are not
// ported.
package diffs

import "base:runtime"

File_Renderer_Options :: struct {
	using code:         Base_Code_Options,
	header_render_mode: File_Header_Render_Mode,
}

// Everything is borrowed and valid until the renderer renders again, is recycled or destroyed.
File_Render_Result :: struct {
	file:             ^File_Contents, // can be the previous file while the new one is highlighted
	column:           []Row_Spec,
	all_rows_changed: bool,
	pre:              Pre_Properties_Config,
	header:           Maybe(File_Header),
	total_lines:      int,
	theme_styles:     string, // for wrap_theme_css
	base_theme_type:  Maybe(Base_Theme_Type),
	row_count:        int,
	buffer_before:    f64,
	buffer_after:     f64,
}

File_Renderer :: struct {
	options:              File_Renderer_Options, // strings are borrowed; see file_renderer_set_options
	line_cuts:            Line_Cuts,
	annotation_slot_name: File_Annotation_Slot_Name, // the owner may set it; the default is get_line_annotation_name
	on_render_update:     Render_Update,
	pool:                 ^Worker_Pool_Manager, // may be nil

	file:                 ^File_Contents, // retained; the latest file the owner asked for
	shown:                struct {
		file:        ^File_Contents, // retained; nil: nothing was rendered yet
		highlighted: bool,
		result:      ^Highlight_Result, // retained; nil: plain text
	},
	pending:              struct {
		file:   ^File_Contents, // retained
		result: ^Highlight_Result, // retained
	},
	theme:                Maybe(Shown_Theme),

	annotation_list:      []Line_Annotation, // owned
	annotations:          File_Annotation_Line_Map, // point into the list

	model:                File_Model,
	layout:               File_Layout,
	rendered:             [2]u64, // model and highlight result of the last layout
}

// The caller owns it. `on_render_update(data)` asks for another render. The files it is given must be managed (storage.odin).
file_renderer_create :: proc(
	options := File_Renderer_Options{},
	data: rawptr = nil,
	on_render_update: proc(data: rawptr) = nil,
	pool: ^Worker_Pool_Manager = nil,
) -> ^File_Renderer {
	r := new(File_Renderer, runtime.heap_allocator())
	r.options = options
	r.on_render_update = {data, on_render_update}
	r.pool = pool
	file_layout_init(&r.layout, &r.line_cuts)
	return r
}

file_renderer_destroy :: proc(r: ^File_Renderer) {
	if r == nil do return
	file_renderer_recycle(r)
	line_cuts_destroy(&r.line_cuts)
	file_layout_destroy(&r.layout)
	free(r, runtime.heap_allocator())
}

// cleanUp: back to the state after creation, without a pool and callback.
file_renderer_clean_up :: proc(r: ^File_Renderer) {
	file_renderer_recycle(r)
	line_cuts_clear(&r.line_cuts)
	r.pool = nil
	r.on_render_update = {}
}

// Forgets the file. Expanded lines stay for when it comes back.
file_renderer_recycle :: proc(r: ^File_Renderer) {
	set_file(&r.file, nil)
	file_renderer_clear_render_cache(r)
	delete_annotations(r)
	if r.pool != nil do worker_pool_manager_clean_up_tasks(r.pool, r)
}

// Forgets what is shown, so the next render starts over.
file_renderer_clear_render_cache :: proc(r: ^File_Renderer) {
	cancel_theme_wait(r)
	set_file(&r.shown.file, nil)
	set_result(&r.shown.result, nil)
	r.shown.highlighted = false
	drop_pending(r)
	file_model_destroy(&r.model)
	r.rendered = {}
}

@(private = "file")
set_file :: proc(slot: ^^File_Contents, file: ^File_Contents) {
	file_contents_retain(file)
	file_contents_release(slot^)
	slot^ = file
}

@(private = "file")
drop_pending :: proc(r: ^File_Renderer) {
	set_file(&r.pending.file, nil)
	set_result(&r.pending.result, nil)
}

@(private = "file")
show :: proc(r: ^File_Renderer, file: ^File_Contents, result: ^Highlight_Result, highlighted: bool) {
	// The same file in another object keeps the object that is shown, so the model and the rows stay.
	if !is_shown(r, file) do set_file(&r.shown.file, file)
	set_result(&r.shown.result, result)
	r.shown.highlighted = highlighted
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings

// The strings of `options` must stay valid until the next call.
file_renderer_set_options :: proc(r: ^File_Renderer, options: File_Renderer_Options) {
	r.options = options
}

// The file on screen; nil before the first render. Borrowed.
file_renderer_file_cache :: proc(r: ^File_Renderer) -> ^File_Contents {
	return r.shown.file
}

file_renderer_expand_line :: proc(r: ^File_Renderer, target: Line_Expansion) {
	line_cuts_expand(&r.line_cuts, target)
}

@(private = "file")
delete_annotations :: proc(r: ^File_Renderer) {
	for _, list in r.annotations do delete(list)
	delete(r.annotations)
	r.annotations = {}
	delete(r.annotation_list, runtime.heap_allocator())
	r.annotation_list = nil
}

// Copies the list.
file_renderer_set_line_annotations :: proc(r: ^File_Renderer, line_annotations: []Line_Annotation) {
	if are_line_annotations_equal(line_annotations, r.annotation_list) do return
	heap := runtime.heap_allocator()
	copied := make([]Line_Annotation, len(line_annotations), heap)
	copy(copied, line_annotations)
	delete_annotations(r)
	r.annotation_list = copied
	r.annotations.allocator = heap
	for &annotation in copied {
		if annotation.line_number not_in r.annotations do r.annotations[annotation.line_number] = make([dynamic]^Line_Annotation, heap)
		append(&r.annotations[annotation.line_number], &annotation)
	}
}

// The options that lines are highlighted with, after the pool's.
file_renderer_get_render_options :: proc(r: ^File_Renderer) -> Render_Options {
	return effective_render_options(r.pool, r.options.code)
}

// The length lines are cut at; INFINITE_LINES when nothing is cut.
file_renderer_get_line_cut_length :: proc(r: ^File_Renderer) -> int {
	return line_cut_length(file_renderer_get_render_options(r))
}

// The number of lines the file renders, counting an empty last line. The model is kept for the render that follows.
file_renderer_get_line_count :: proc(r: ^File_Renderer, file: ^File_Contents) -> int {
	if r.model.file == file do return file_model_line_count(&r.model)
	if r.model.file == nil {
		file_model_set(&r.model, file)
		return file_model_line_count(&r.model)
	}
	return count_line_breaks(file.contents) + 1
}

// ---------------------------------------------------------------------------------------------------------------------
// Rendering

// The pool when it should highlight `file`, else nil.
@(private = "file")
highlight_pool :: proc(r: ^File_Renderer, file: ^File_Contents) -> ^Worker_Pool_Manager {
	if !worker_pool_manager_is_working(r.pool) do return nil
	return nil if worker_pool_manager_should_highlight_on_main_thread(r.pool, len(file.contents)) else r.pool
}

@(private = "file")
is_plain :: proc(r: ^File_Renderer, file: ^File_Contents) -> bool {
	if len(file.contents) == 0 || is_file_plain_text(file) do return true
	return file_renderer_get_line_count(r, file) > (r.options.tokenize_max_length.? or_else DEFAULT_TOKENIZE_MAX_LENGTH)
}

@(private = "file")
is_shown :: proc(r: ^File_Renderer, file: ^File_Contents) -> bool {
	return r.shown.file != nil && are_file_targets_equal(r.shown.file, file)
}

// Finished work that can replace what is on screen. Borrowed.
@(private = "file")
ready_result :: proc(r: ^File_Renderer, file: ^File_Contents) -> ^Highlight_Result {
	if r.pending.result != nil && are_file_targets_equal(r.pending.file, file) do return r.pending.result
	if r.pool == nil || r.shown.highlighted && is_shown(r, file) || is_plain(r, file) do return nil
	return worker_pool_manager_get_file_result(r.pool, file)
}

// The file that the next render can show, so that owners prepare state for the rows that will be on screen. Borrowed.
file_renderer_get_file_for_next_render :: proc(r: ^File_Renderer, file: ^File_Contents) -> ^File_Contents {
	if is_shown(r, file) do return r.shown.file
	if r.shown.file == nil || ready_result(r, file) != nil do return file
	return r.shown.file if r.shown.highlighted && !is_plain(r, file) && highlight_pool(r, file) != nil else file
}

@(private = "file")
theme_loaded :: proc(owner: rawptr) {
	r := (^File_Renderer)(owner)
	if r.on_render_update.call != nil do r.on_render_update.call(r.on_render_update.data)
}

// Shows only the header: no rows are built and nothing is highlighted. ok = false until the theme has loaded; then
// on_render_update asks for another render.
file_renderer_render_collapsed :: proc(r: ^File_Renderer, file: ^File_Contents) -> (result: Collapsed_Render_Result, ok: bool) {
	set_file(&r.file, file)
	// Another file is only kept while it is on screen.
	if r.shown.file != nil && !is_shown(r, file) do file_renderer_clear_render_cache(r)
	theme := find_theme_styles(r, file_renderer_get_render_options(r).theme, &r.theme, theme_loaded) or_return
	result = {theme_styles = theme.styles, base_theme_type = theme.base_type}
	if !r.options.disable_file_header do result.header = create_file_header(file, r.options.header_render_mode, r.options.sticky_header)
	return result, true
}

// Renders the window `range` of `file`. ok = false while there is nothing to show yet, because the theme is loading; then
// on_render_update asks for another render.
file_renderer_render_file :: proc(r: ^File_Renderer, file: ^File_Contents, range := DEFAULT_RENDER_RANGE) -> (result: File_Render_Result, ok: bool) {
	set_file(&r.file, file)
	if file == nil {
		drop_pending(r)
		return
	}
	options := file_renderer_get_render_options(r)
	theme := find_theme_styles(r, options.theme, &r.theme, theme_loaded) or_return

	ready := highlight_result_retain(ready_result(r, file))
	defer highlight_result_release(ready)
	drop_pending(r)
	same := is_shown(r, file)
	plain := is_plain(r, file)
	if ready != nil {
		show(r, file, ready, true)
	} else if plain {
		if !same || r.shown.highlighted do show(r, file, nil, false)
	} else if pool := highlight_pool(r, file); pool != nil {
		// A highlighted file stays on screen until the new one is highlighted too.
		if !same && !r.shown.highlighted do show(r, file, nil, false)
		if !same || !r.shown.highlighted {
			worker_pool_manager_highlight_file(pool, {r, receive_highlight}, file)
		}
	} else if !same || !r.shown.highlighted {
		highlighted := highlight_file(file.contents, resolve_highlight_language(file_language(file)))
		show(r, file, highlighted, true)
		if worker_pool_manager_is_working(r.pool) do worker_pool_manager_set_file_result(r.pool, file, highlighted)
		highlight_result_release(highlighted)
	}
	return layout_shown(r, range, options, theme), true
}

// Highlights `file` ahead of showing it. True when the pool works on it: `done(data)` is then called once, later. False when
// there is nothing to wait for.
file_renderer_prime_highlight_cache :: proc(r: ^File_Renderer, file: ^File_Contents, data: rawptr = nil, done: proc(data: rawptr) = nil) -> bool {
	if is_plain(r, file) || file.cache_key == "" do return false
	pool := highlight_pool(r, file)
	if pool == nil || worker_pool_manager_get_file_result(pool, file) != nil do return false
	worker_pool_manager_prime_file_highlight_cache(pool, file, {data, done})
	return true
}

// Called by the pool.
@(private = "file")
receive_highlight :: proc(data: rawptr, subject: rawptr, result: ^Highlight_Result) {
	r := (^File_Renderer)(data)
	if r.file == nil || !are_file_targets_equal(r.file, (^File_Contents)(subject)) do return
	if r.shown.file == nil || r.shown.highlighted && is_shown(r, r.file) do return
	set_file(&r.pending.file, r.file)
	set_result(&r.pending.result, result)
	if r.on_render_update.call != nil do r.on_render_update.call(r.on_render_update.data)
}

@(private = "file")
layout_shown :: proc(r: ^File_Renderer, range: Render_Range, options: Render_Options, theme: Shown_Theme) -> File_Render_Result {
	file := r.shown.file
	o := &r.options
	file_model_set(&r.model, file)
	r.line_cuts.limit = line_cut_length(options)
	laid_out := file_layout_run(&r.layout, {
		model = &r.model,
		highlight = r.shown.result,
		max_highlight_length = options.tokenize_max_line_length,
		range = range,
		annotations = &r.annotations,
		annotation_slot_name = r.annotation_slot_name,
	})
	rendered := [2]u64{r.model.id, r.shown.result.id if r.shown.result != nil else 0}
	result := File_Render_Result {
		file             = file,
		column           = laid_out.column,
		all_rows_changed = rendered != r.rendered,
		pre              = {
			type                 = .File,
			diff_indicators      = .None,
			disable_background   = true,
			disable_line_numbers = o.disable_line_numbers,
			overflow             = o.overflow,
			total_lines          = laid_out.total_lines,
		},
		total_lines      = laid_out.total_lines,
		theme_styles     = theme.styles,
		base_theme_type  = theme.base_type,
		row_count        = laid_out.row_count,
		buffer_before    = range.buffer_before,
		buffer_after     = range.buffer_after,
	}
	r.rendered = rendered
	if !o.disable_file_header do result.header = create_file_header(file, o.header_render_mode, o.sticky_header)
	return result
}
