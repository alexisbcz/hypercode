// Ported from pierre/packages/diffs/src/components/File.ts (Apache-2.0)
// Shows one file with highlighting, annotations, selection and a header, in a container with its own shadow root.
//
// The host creates a File_View, calls file_view_render with a file and a parent, and calls it again when something changed.
// Editing is not part of it: `on_open_in_editor` asks the host to show a line in the real editor.
package diffs

import "base:runtime"
import "core:slice"
import "hc:dom"

// Every callback gets `data` (of Interaction_Options). Elements a callback returns belong to the component, which destroys
// them when they are no longer shown, unless the host retained them. Strings must stay valid until other options are set.
File_View_Options :: struct {
	using code:                    Base_Code_Options,
	using interaction:             Interaction_Options,
	render_header_prefix:          proc(data: rawptr, file: ^File_Contents) -> ^dom.Node,
	render_header_filename_suffix: proc(data: rawptr, file: ^File_Contents) -> ^dom.Node,
	render_header_metadata:        proc(data: rawptr, file: ^File_Contents) -> ^dom.Node,
	render_custom_header:          proc(data: rawptr, file: ^File_Contents) -> ^dom.Node, // replaces the whole header
	render_annotation:             proc(data: rawptr, annotation: Line_Annotation, file: ^File_Contents) -> ^dom.Element,
	render_gutter_utility:         proc(data: rawptr) -> ^dom.Element, // file_view_get_hovered_line tells the line
	on_post_render:                Post_Render_Proc,
	on_open_in_editor:             proc(data: rawptr, target: Editor_Target),
}

// A file and the annotations that go with it.
@(private)
File_Render_Data :: struct {
	file:        ^File_Contents, // retained
	annotations: []Line_Annotation, // owned
}

File_View :: struct {
	using shell:           Component_Shell,
	options:               File_View_Options, // read-only, see file_view_set_options
	virtual:               ^Virtualized_File, // the component this is part of, or nil
	renderer:              ^File_Renderer,
	file:                  ^File_Contents, // the latest input, retained
	rendered:              Maybe(File_Render_Data), // on screen; absent until a file is rendered
	// The next file and its annotations, kept together until that file renders: highlighting can keep the previous one shown.
	pending:               Maybe(File_Render_Data),
	force_render_override: bool,
	render_range:          Maybe(Render_Range),
	enabled:               bool,
}

File_View_Render_Props :: struct {
	file:              ^File_Contents, // the component keeps its own reference
	container:         ^dom.Element, // nil: the current one, or a new one
	container_wrapper: ^dom.Element, // the container is appended to it
	line_annotations:  Maybe([]Line_Annotation), // nil: unchanged. Copied.
	render_range:      Maybe(Render_Range),
	force_render:      bool,
	prevent_emit:      bool,
	defer_managers:    bool, // the caller calls file_view_flush_managers
}

// Destroy it with file_view_destroy. `pool` may be nil: highlighting then runs on the main thread.
file_view_create :: proc(doc: ^dom.Document, options: File_View_Options, pool: ^Worker_Pool_Manager = nil) -> ^File_View {
	v := new(File_View, runtime.heap_allocator())
	file_view_init(v, doc, options, pool)
	return v
}

@(private)
file_view_init :: proc(v: ^File_View, doc: ^dom.Document, options: File_View_Options, pool: ^Worker_Pool_Manager) {
	shell_init(&v.shell, doc, .File, v, handle_open_line)
	v.options = options
	v.enabled = true
	v.renderer = file_renderer_create(renderer_options(v), v, handle_highlight_render, pool)
	sync_interaction_options(v)
}

file_view_destroy :: proc(v: ^File_View) {
	file_view_deinit(v)
	free(v, runtime.heap_allocator())
}

@(private)
file_view_deinit :: proc(v: ^File_View) {
	file_view_clean_up(v)
	file_renderer_destroy(v.renderer)
	shell_destroy(&v.shell)
}

@(private = "file")
renderer_options :: proc(v: ^File_View) -> File_Renderer_Options {
	return {code = v.options.code, header_render_mode = v.options.render_custom_header != nil ? .Custom : .Default}
}

@(private = "file")
handle_highlight_render :: proc(data: rawptr) {file_view_rerender((^File_View)(data))}

@(private = "file")
handle_open_line :: proc(owner: rawptr, line_number: int, side: Selection_Side) {
	v := (^File_View)(owner)
	file := file_view_get_rendered_file(v)
	if v.options.on_open_in_editor != nil && file != nil do v.options.on_open_in_editor(v.options.data, {file.name, line_number})
}

@(private = "file")
handle_expand_line :: proc(component: rawptr, target: Line_Expansion_Target) {
	v := (^File_View)(component)
	file_renderer_expand_line(v.renderer, {target.addition_line_number.? or_else 0, target.deletion_line_number.? or_else 0})
	file_view_rerender(v)
}

@(private = "file")
sync_interaction_options :: proc(v: ^File_View) {
	interaction_manager_set_options(
		&v.interaction_manager,
		{base = v.options.interaction, uses_custom_gutter_utility = v.options.render_gutter_utility != nil, component = v, on_line_expand = handle_expand_line},
	)
}

// ---------------------------------------------------------------------------------------------------------------------
// Files and annotations

@(private = "file")
make_data :: proc(file: ^File_Contents, annotations: []Line_Annotation) -> File_Render_Data {
	return {file_contents_retain(file), slice.clone(annotations, runtime.heap_allocator())}
}

@(private = "file")
set_data :: proc(slot: ^Maybe(File_Render_Data), next: Maybe(File_Render_Data)) {
	old, ok := slot.?
	slot^ = next
	if !ok do return
	file_contents_release(old.file)
	delete(old.annotations, runtime.heap_allocator())
}

// The displayed file, or nil. While a replacement is highlighted this is still the previous one.
file_view_get_rendered_file :: proc(v: ^File_View) -> ^File_Contents {
	data, _ := v.rendered.?
	return data.file
}

// The annotations of the displayed file. Borrowed until the next render.
@(private)
file_view_rendered_annotations :: proc(v: ^File_View) -> []Line_Annotation {
	data, _ := v.rendered.?
	return data.annotations
}

@(private)
file_view_latest_annotations :: proc(v: ^File_View) -> []Line_Annotation {
	if data, ok := v.pending.?; ok do return data.annotations
	return file_view_rendered_annotations(v)
}

// Pending annotations count only when their file is the one that renders.
@(private)
file_view_annotations_for :: proc(v: ^File_View, file: ^File_Contents) -> []Line_Annotation {
	if data, ok := v.pending.?; ok && are_file_targets_equal(file, data.file) do return data.annotations
	return file_view_rendered_annotations(v)
}

@(private)
file_view_is_new_annotations :: proc(v: ^File_View, annotations: []Line_Annotation) -> bool {
	return !are_line_annotations_equal(annotations, file_view_latest_annotations(v))
}

// Stores a new input. False when it is the same file.
@(private)
file_view_update_input_file :: proc(v: ^File_View, file: ^File_Contents, annotations: Maybe([]Line_Annotation)) -> bool {
	if are_file_targets_equal(v.file, file) do return false
	// A new file starts with its long lines cut off again.
	line_cuts_clear(&v.renderer.line_cuts)
	next := make_data(file, annotations.? or_else file_view_latest_annotations(v))
	file_contents_retain(file)
	file_contents_release(v.file)
	v.file = file
	set_data(&v.pending, next)
	return true
}

// Copies the annotations; the next render shows them.
file_view_set_line_annotations :: proc(v: ^File_View, annotations: []Line_Annotation) {
	if v.virtual != nil {
		if virtualized_file_sync_line_annotations(v.virtual, annotations) do v.force_render_override = true
		return
	}
	file_view_store_line_annotations(v, annotations)
}

@(private)
file_view_store_line_annotations :: proc(v: ^File_View, annotations: []Line_Annotation) {
	if v.file != nil do set_data(&v.pending, make_data(v.file, annotations))
}

// Records the file now on screen. Its pending annotations become the displayed ones; annotations of a file that still waits
// for its highlight stay pending.
@(private = "file")
adopt_render_data :: proc(v: ^File_View, file: ^File_Contents) {
	pending, has_pending := v.pending.?
	if has_pending && are_file_targets_equal(file, pending.file) {
		set_data(&v.rendered, make_data(file, pending.annotations))
		set_data(&v.pending, nil)
		return
	}
	if file_view_get_rendered_file(v) != file do set_data(&v.rendered, make_data(file, file_view_rendered_annotations(v)))
}

// The file the next render shows: the renderer keeps the previous file until the new one is highlighted. A collapsed file has
// no rows on screen, so it changes at once.
@(private)
file_view_get_file_for_next_render :: proc(v: ^File_View, file: ^File_Contents) -> ^File_Contents {
	return v.options.collapsed ? file : file_renderer_get_file_for_next_render(v.renderer, file)
}

// ---------------------------------------------------------------------------------------------------------------------
// Options and state

file_view_set_options :: proc(v: ^File_View, options: File_View_Options) {
	if v.virtual != nil {
		virtualized_file_set_options(v.virtual, options)
		return
	}
	file_view_store_options(v, options)
}

@(private)
file_view_store_options :: proc(v: ^File_View, options: File_View_Options) {
	v.options = options
	file_renderer_set_options(v.renderer, renderer_options(v))
	sync_interaction_options(v)
	v.managers_dirty = true
}

// Switches between light and dark without rendering the rows again.
file_view_set_theme_type :: proc(v: ^File_View, theme_type: Theme_Types) {
	assert(v.virtual == nil || v.virtual.host.simple != nil, "change the options of the Code_View instead")
	if v.options.theme_type == theme_type do return
	v.options.theme_type = theme_type
	shell_apply_cached_theme(&v.shell, theme_type, v.options.theme)
}

// The theme of the pool changed. Views with a pool notice by themselves.
file_view_on_theme_change :: proc(v: ^File_View) {
	file_view_rerender(v)
}

// From the first container until clean up. A Code_View renders its items again itself.
@(private = "file")
subscribe_to_theme :: proc(v: ^File_View) {
	if v.renderer.pool == nil || v.virtual != nil && v.virtual.host.advanced != nil do return
	worker_pool_manager_subscribe_to_theme_changes(v.renderer.pool, {v, proc(data: rawptr) {file_view_on_theme_change((^File_View)(data))}})
}

file_view_get_hovered_line :: proc(v: ^File_View) -> (line: Hovered_Line_Result, ok: bool) {
	return interaction_manager_get_hovered_line(&v.interaction_manager)
}

file_view_set_selected_lines :: proc(v: ^File_View, range: Maybe(Selected_Line_Range), options := Selection_Write_Options{}) {
	interaction_manager_set_selection(&v.interaction_manager, range, options)
}

// Marks the line the real editor is on. nil removes the mark.
file_view_set_editor_active_line :: proc(v: ^File_View, line_number: Maybe(int), line_number_only := false) {
	interaction_manager_set_editor_active_line(&v.interaction_manager, line_number, line_number_only, .Additions)
}

file_view_get_code_scroll_left :: proc(v: ^File_View) -> f64 {return code_columns_scroll_left(&v.code_columns)}
file_view_set_code_scroll_left :: proc(v: ^File_View, position: f64) {code_columns_set_scroll_left(&v.code_columns, position)}

file_view_flush_managers :: proc(v: ^File_View) {
	wrap := v.options.overflow == .Wrap
	apply := !wrap && len(file_view_rendered_annotations(v)) > 0
	shell_flush_managers(&v.shell, {overflow = v.options.overflow, disable_annotations = wrap, column_variables = apply ? .Apply : .Measure})
}

// Highlights the file ahead of showing it. Does nothing without a pool.
file_view_prime_highlight_cache :: proc(v: ^File_View, file: ^File_Contents = nil) {
	target := file != nil ? file : v.file
	if target != nil do file_renderer_prime_highlight_cache(v.renderer, target)
}

// Takes the file off the screen. With `recycle` the component keeps its input and highlight, and file_view_virtualized_setup
// makes it usable again.
file_view_clean_up :: proc(v: ^File_View, recycle := false) {
	if v.virtual != nil {
		virtualized_file_clean_up(v.virtual, recycle)
		return
	}
	file_view_clean_up_base(v, recycle)
}

@(private)
file_view_clean_up_base :: proc(v: ^File_View, recycle: bool) {
	shell_emit_post_render(&v.shell, v.options.data, v.options.on_post_render, true)
	if v.renderer.pool != nil do worker_pool_manager_unsubscribe_to_theme_changes(v.renderer.pool, v)
	v.render_range = nil
	shell_clean_up(&v.shell)
	if recycle {
		file_renderer_recycle(v.renderer)
	} else {
		file_renderer_clean_up(v.renderer)
		set_data(&v.rendered, nil)
		set_data(&v.pending, nil)
		file_contents_release(v.file)
		v.file = nil
	}
	v.enabled = false
}

@(private)
file_view_virtualized_setup :: proc(v: ^File_View) {v.enabled = true}

// ---------------------------------------------------------------------------------------------------------------------
// Rendering

file_view_rerender :: proc(v: ^File_View) {
	if v.virtual != nil {
		virtualized_file_rerender(v.virtual)
		return
	}
	if !v.enabled || v.file == nil do return
	file_view_render(v, {file = v.file, force_render = true, render_range = v.render_range})
}

// Brings the DOM in line with the file, annotations and options. False when nothing had to change or the file waits for its
// highlight.
file_view_render :: proc(v: ^File_View, props: File_View_Render_Props) -> bool {
	if v.virtual != nil do return virtualized_file_render(v.virtual, props)
	return file_view_render_base(v, props)
}

@(private)
file_view_render_base :: proc(v: ^File_View, props: File_View_Render_Props) -> bool {
	assert(v.enabled, "File_View: render after clean up")
	force_render := v.force_render_override || props.force_render
	v.force_render_override = false
	s := &v.shell
	o := &v.options

	next_range := o.collapsed ? nil : props.render_range
	theme_changed := shell_has_theme_changed(s, o.theme)
	annotations, has_annotations := props.line_annotations.?
	annotations_changed := has_annotations && file_view_is_new_annotations(v, annotations)
	file_changed := file_view_update_input_file(v, props.file, props.line_annotations)
	if !o.collapsed && !force_render && next_range == v.render_range && !file_changed && !annotations_changed && !theme_changed {
		rendered := shell_apply_cached_theme(s, o.theme_type, o.theme)
		if rendered do finalize_render(v)
		return rendered
	}

	v.render_range = next_range
	file_renderer_set_options(v.renderer, renderer_options(v))
	sync_interaction_options(v)
	if has_annotations && annotations_changed do file_view_store_line_annotations(v, annotations)
	if annotations_changed do v.managers_dirty = true
	next_file := file_view_get_file_for_next_render(v, v.file)
	file_renderer_set_line_annotations(v.renderer, file_view_annotations_for(v, next_file))

	if o.disable_file_header do shell_remove_header(s)
	shell_set_container(s, props.container, props.container_wrapper, o.unsafe_css, o.data, o.on_post_render)
	subscribe_to_theme(v)
	ensure_shadow_root(v.container)
	shell_apply_cached_theme(s, o.theme_type, o.theme)

	if o.collapsed {
		shell_remove_rendered_code(s)
		shell_clear_auxiliary_nodes(s)
		if result, ok := file_renderer_render_collapsed(v.renderer, v.file); ok {
			shell_apply_theme(s, result.theme_styles, o.theme_type, result.base_theme_type, o.theme)
			if header, shown := result.header.?; shown do apply_header(v, header, v.file)
		}
		adopt_render_data(v, v.file)
		shell_inject_unsafe_css(s, o.unsafe_css)
	} else {
		shell_get_or_create_pre(s)
		result, ok := file_renderer_render_file(v.renderer, v.file, next_range.? or_else DEFAULT_RENDER_RANGE)
		if !ok do return false
		shell_apply_theme(s, result.theme_styles, o.theme_type, result.base_theme_type, o.theme)
		if header, shown := result.header.?; shown do apply_header(v, header, result.file)
		apply_rows(v, &result)
		shell_apply_buffers(s, next_range, o.disable_virtualization_buffers || v.virtual != nil && v.virtual.host.advanced != nil)
		shell_inject_unsafe_css(s, o.unsafe_css)
		adopt_render_data(v, result.file)
		render_annotations(v)
		shell_render_gutter_utility(s, o.data, o.render_gutter_utility)
		if !props.defer_managers do file_view_flush_managers(v)
	}
	finalize_render(v)
	if !props.prevent_emit do shell_emit_post_render(s, o.data, o.on_post_render)
	return true
}

@(private = "file")
finalize_render :: proc(v: ^File_View) {
	if v.virtual != nil do virtualized_file_finalize_render(v.virtual)
}

@(private = "file")
apply_rows :: proc(v: ^File_View, result: ^File_Render_Result) {
	s := &v.shell
	o := &v.options
	shell_clean_up_error(s)
	shell_apply_pre_properties(
		s,
		{type = .File, diff_indicators = .None, disable_background = true, disable_line_numbers = o.disable_line_numbers, overflow = o.overflow, total_lines = result.total_lines},
	)
	code := shell_get_or_create_code(s, .Unified, "", nil, false)
	shell_write_column(s, .Unified, result.column, result.row_count, result.all_rows_changed)
	if code.parent != v.pre {
		dom.replace_children(v.pre, code)
		v.managers_dirty = true
	}
	v.last_row_count = result.row_count
}

@(private = "file")
apply_header :: proc(v: ^File_View, header: File_Header, file: ^File_Contents) {
	s := &v.shell
	o := &v.options
	shell_apply_header(s, header)
	custom := o.render_custom_header != nil
	call :: proc(o: ^File_View_Options, render: proc(data: rawptr, file: ^File_Contents) -> ^dom.Node, file: ^File_Contents) -> ^dom.Node {
		return render == nil ? nil : render(o.data, file)
	}
	shell_set_header_slot(s, .Custom, call(o, o.render_custom_header, file))
	shell_set_header_slot(s, .Prefix, custom ? nil : call(o, o.render_header_prefix, file))
	shell_set_header_slot(s, .Filename_Suffix, custom ? nil : call(o, o.render_header_filename_suffix, file))
	shell_set_header_slot(s, .Metadata, custom ? nil : call(o, o.render_header_metadata, file))
}

@(private = "file")
render_annotations :: proc(v: ^File_View) {
	data, ok := v.rendered.?
	requests := make([dynamic]Annotation_Request, context.temp_allocator)
	if ok && v.options.render_annotation != nil do for a in data.annotations {
		append(&requests, Annotation_Request{get_line_annotation_name(a, context.temp_allocator), {.Additions, a.line_number, a.metadata}})
	}
	shell_render_annotations(&v.shell, requests[:], data.file, v, proc(owner: rawptr, a: Diff_Line_Annotation) -> ^dom.Element {
		view := (^File_View)(owner)
		return view.options.render_annotation(view.options.data, {a.line_number, a.metadata}, file_view_get_rendered_file(view))
	})
}

// Shows an empty box of the given height, for a file outside the window.
@(private)
file_view_render_placeholder :: proc(v: ^File_View, height: f64) -> bool {
	return shell_render_placeholder(&v.shell, height, v.options.data, v.options.on_post_render)
}
