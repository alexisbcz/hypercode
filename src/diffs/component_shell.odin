// Ported from pierre/packages/diffs/src/components/{File,FileDiff}.ts and utils/{hostTheme,scrollbarGutter,setWrapperNodeProps,getOrCreateCodeNode,replaceHeaderSlotContent,createAnnotationWrapperNode,createGutterUtilityContentNode}.ts (Apache-2.0)
// The parts File_View and File_Diff_View have in common: the container with its shadow root, the header and its slots, theme
// and extra styles, the pre element with its code columns, the virtualization buffers, annotations, the placeholder and
// the error message. Upstream repeats this code in both classes.
package diffs

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dom"

Post_Render_Proc :: proc(data: rawptr, node: ^dom.Element, phase: Post_Render_Phase)

@(private)
Annotation_Element :: struct {
	index:      int,
	name:       string, // slot name, owned
	element:    ^dom.Element, // the wrapper; owns the host's content
	annotation: Diff_Line_Annotation,
	subject:    rawptr, // the file or diff it was made for
}

@(private)
Annotation_Request :: struct {
	name:       string,
	annotation: Diff_Line_Annotation,
}

// What the managers were last attached with. flush_managers compares it with the current settings, so the managers only
// attach again when a setting or the DOM changed.
@(private)
Manager_Setup :: struct {
	overflow:            Overflow,
	split:               bool,
	disable_annotations: bool,
	column_variables:    Resize_Column_Variables,
}

@(private)
Component_Shell :: struct {
	doc:                 ^dom.Document,
	container:           ^dom.Element, // retained
	pre:                 ^dom.Element,
	code_columns:        Code_Columns,
	reconcilers:         [Code_Column_Type]Column_Reconciler,
	buffer_before:       ^dom.Element,
	buffer_after:        ^dom.Element,
	theme_style:         ^dom.Element,
	applied_theme:       Maybe(Applied_Theme_Style_Cache), // owns its strings
	has_adopted_theme:   bool,
	unsafe_style:        ^dom.Element,
	applied_unsafe_css:  string, // owned
	gutter_utility:      ^dom.Element,
	header_element:      ^dom.Element,
	applied_header:      Maybe(File_Header), // owns its strings
	header_slots:        [Header_Slot]^dom.Element,
	error_wrapper:       ^dom.Element,
	placeholder:         ^dom.Element,
	applied_pre:         Maybe(Pre_Properties_Config),
	last_row_count:      int,
	annotation_elements: [dynamic]Annotation_Element,
	resize_manager:      Resize_Manager,
	scroll_sync_manager: Scroll_Sync_Manager,
	interaction_manager: Interaction_Manager,
	managers_dirty:      bool,
	applied_setup:       Maybe(Manager_Setup),
	mounted:             bool,
	open_listeners:      [2]base.Disposable,
	owner:               rawptr, // the File_View or File_Diff_View
	// The user asked for a line of the code: a double click on its number, or a click with cmd on its text.
	open_line:           proc(owner: rawptr, line_number: int, side: Selection_Side),
}

// A place in the real file to open in the editor. This viewer does not edit.
Editor_Target :: struct {
	file_name:   string, // borrowed during the call
	line_number: int, // 1-based, in the new version of the file
}

@(private)
Header_Slot :: enum u8 {
	Prefix,
	Filename_Suffix,
	Metadata,
	Custom,
}

@(private = "file", rodata)
HEADER_SLOT_NAMES := [Header_Slot]string {
	.Prefix          = HEADER_PREFIX_SLOT_ID,
	.Filename_Suffix = HEADER_FILENAME_SUFFIX_SLOT_ID,
	.Metadata        = HEADER_METADATA_SLOT_ID,
	.Custom          = CUSTOM_HEADER_SLOT_ID,
}

@(private)
shell_init :: proc(s: ^Component_Shell, doc: ^dom.Document, mode: Interaction_Mode, owner: rawptr, open_line: proc(owner: rawptr, line_number: int, side: Selection_Side)) {
	s.doc = doc
	s.last_row_count = -1
	s.owner, s.open_line = owner, open_line
	s.annotation_elements.allocator = runtime.heap_allocator()
	interaction_manager_init(&s.interaction_manager, mode, runtime.heap_allocator())
}

// Frees what shell_clean_up leaves.
@(private)
shell_destroy :: proc(s: ^Component_Shell) {
	interaction_manager_destroy(&s.interaction_manager)
	for &r in s.reconcilers do column_reconciler_destroy(&r)
	forget_theme(s)
	forget_header(s)
	delete(s.applied_unsafe_css, runtime.heap_allocator())
	delete(s.annotation_elements)
}

@(private = "file")
drop :: proc(el: ^^dom.Element) {
	if el^ != nil do dom.destroy(el^)
	el^ = nil
}

// ---------------------------------------------------------------------------------------------------------------------
// Container

// The shadow root of a container, with the package's stylesheet.
@(private)
ensure_shadow_root :: proc(container: ^dom.Element) -> ^dom.Node {
	if root := dom.shadow_root(container); root != nil do return root
	root := dom.attach_shadow(container)
	dom.add_sheet(root, core_style_sheet())
	return root
}

// Moves to `container`, or to a new one when there is none yet, and into `parent` when given. Reports the unmount of the
// previous container first.
@(private)
shell_set_container :: proc(s: ^Component_Shell, container, parent: ^dom.Element, unsafe_css: string, data: rawptr, on_post_render: Post_Render_Proc) -> ^dom.Element {
	previous := s.container
	next := container != nil ? container : previous != nil ? previous : dom.create_element(s.doc, DIFFS_TAG_NAME)
	changed := previous != next
	if changed {
		shell_emit_post_render(s, data, on_post_render, true)
		s.container = dom.node_retain(next)
		s.doc = next.doc
		if previous != nil {
			// The header went with the previous container.
			forget_header(s)
			s.header_element = nil
			dom.node_release(previous)
		}
	}
	if parent != nil && next.parent != parent do dom.append_child(parent, next)
	if changed do adopt_reusable_shell_elements(s, next, unsafe_css)
	return next
}

// A container that comes from a pool keeps its style elements. CodeView applies the same theme and extra CSS to all items, so
// they are taken as they are.
@(private = "file")
adopt_reusable_shell_elements :: proc(s: ^Component_Shell, container: ^dom.Element, unsafe_css: string) {
	root := dom.shadow_root(container)
	if root == nil do return
	for el := dom.first_element(root); el != nil; el = dom.next_element(el) {
		if !is_tag(el, "style") do continue
		if dom.has_attribute(el, THEME_CSS_ATTRIBUTE) {
			if s.theme_style == nil do s.theme_style = el
			s.has_adopted_theme = true
		} else if dom.has_attribute(el, UNSAFE_CSS_ATTRIBUTE) {
			if s.unsafe_style == nil {
				s.unsafe_style = el
				set_applied_unsafe_css(s, unsafe_css)
			}
		}
	}
}

@(private)
shell_emit_post_render :: proc(s: ^Component_Shell, data: rawptr, on_post_render: Post_Render_Proc, unmount := false) {
	if unmount {
		if !s.mounted do return
		s.mounted = false
		if s.container != nil && on_post_render != nil do on_post_render(data, s.container, .Unmount)
		return
	}
	if s.container == nil do return
	phase: Post_Render_Phase = s.mounted ? .Update : .Mount
	s.mounted = true
	if on_post_render != nil do on_post_render(data, s.container, phase)
}

@(private)
shell_clean_up_managers :: proc(s: ^Component_Shell) {
	resize_manager_clean_up(&s.resize_manager)
	scroll_sync_manager_clean_up(&s.scroll_sync_manager)
	interaction_manager_clean_up(&s.interaction_manager)
	for &l in s.open_listeners do base.dispose(&l)
	s.applied_setup = nil
}

// Takes everything this component made out of the container and lets go of it. The style elements stay in a container that
// the caller reuses. A container that nobody else retained is destroyed.
@(private)
shell_clean_up :: proc(s: ^Component_Shell) {
	shell_clean_up_managers(s)
	s.managers_dirty = false
	shell_clear_auxiliary_nodes(s)
	drop_code(s)
	shell_remove_header(s)
	drop(&s.placeholder)
	drop(&s.error_wrapper)
	s.theme_style = nil
	forget_theme(s)
	s.has_adopted_theme = false
	s.unsafe_style = nil
	set_applied_unsafe_css(s, "")
	s.mounted = false
	if s.container != nil {
		if s.container.parent != nil do dom.remove(s.container)
		dom.node_release(s.container)
		s.container = nil
	}
}

@(private)
shell_clear_auxiliary_nodes :: proc(s: ^Component_Shell) {
	for &a in s.annotation_elements do drop_annotation(&a)
	clear(&s.annotation_elements)
	drop(&s.gutter_utility)
}

// The pre element, the code in it and the buffers around it.
@(private = "file")
drop_code :: proc(s: ^Component_Shell) {
	code_columns_clean_up(&s.code_columns)
	for &r in s.reconcilers do column_reconciler_destroy(&r)
	drop(&s.buffer_before)
	drop(&s.buffer_after)
	drop(&s.pre)
	s.applied_pre = nil
	s.last_row_count = -1
}

@(private)
shell_remove_rendered_code :: proc(s: ^Component_Shell) {
	shell_clean_up_managers(s)
	drop_code(s)
}

// Shows an empty box of the given height instead of the content.
@(private)
shell_render_placeholder :: proc(s: ^Component_Shell, height: f64, data: rawptr, on_post_render: Post_Render_Proc) -> bool {
	if s.container == nil do return false
	shell_emit_post_render(s, data, on_post_render, true)
	shell_remove_rendered_code(s)
	shell_clear_auxiliary_nodes(s)
	shell_remove_header(s)
	drop(&s.error_wrapper)
	drop(&s.theme_style)
	forget_theme(s)
	s.has_adopted_theme = false
	drop(&s.unsafe_style)
	set_applied_unsafe_css(s, "")
	if s.placeholder == nil {
		s.placeholder = create_div(s.doc, "data-placeholder")
		dom.append_child(ensure_shadow_root(s.container), s.placeholder)
	}
	return shell_set_placeholder_height(s, height)
}

@(private)
shell_set_placeholder_height :: proc(s: ^Component_Shell, height: f64) -> bool {
	if s.placeholder == nil do return false
	dom.style_set_px(s.placeholder, .Height, height)
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// Styles

@(private = "file")
forget_theme :: proc(s: ^Component_Shell) {
	a := runtime.heap_allocator()
	if applied, ok := s.applied_theme.?; ok {
		delete(applied.theme_styles, a)
		delete(applied.theme.single, a)
		delete(applied.theme.dark, a)
		delete(applied.theme.light, a)
	}
	s.applied_theme = nil
}

@(private)
shell_has_theme_changed :: proc(s: ^Component_Shell, theme: Themes_Type) -> bool {
	applied := s.applied_theme.? or_return
	return !are_themes_equal(applied.theme, theme)
}

@(private = "file")
measured_scrollbar_gutter: Maybe(f64)

// The height of the horizontal scrollbar of a code pane, measured once. The hidden probe matches the same rules as real code
// panes. nil while the container is not in a document.
@(private = "file")
get_measured_scrollbar_gutter :: proc(root: ^dom.Node) -> Maybe(f64) {
	if measured_scrollbar_gutter != nil do return measured_scrollbar_gutter
	if !dom.is_connected(dom.shadow_host(root)) do return nil
	wrapper := create_div(root.doc, "data-code")
	dom.set_attribute(wrapper, DIFFS_SCROLLBAR_MEASURE_ATTRIBUTE, "true")
	child := dom.create_element(root.doc, "div")
	dom.style_set_css_text(child, "position: relative; width: 200%; height: 200%")
	dom.append_child(wrapper, child)
	dom.append_child(root, wrapper)
	measured_scrollbar_gutter = max(dom.offset_height(wrapper) - dom.client_height(wrapper), 0)
	dom.destroy(wrapper)
	return measured_scrollbar_gutter
}

@(private)
shell_apply_theme :: proc(s: ^Component_Shell, theme_styles: string, theme_type: Theme_Types, base_theme_type: Maybe(Base_Theme_Type), current_theme: Themes_Type) {
	if theme_styles == "" do return
	a := runtime.heap_allocator()
	root := ensure_shadow_root(s.container)
	effective := effective_theme_type(theme_type, base_theme_type)
	theme := effective_theme(current_theme)
	gutter := get_measured_scrollbar_gutter(root)
	attached := s.theme_style != nil && s.theme_style.parent == root
	applied, has_applied := s.applied_theme.?
	unchanged := has_applied && applied.theme_styles == theme_styles && applied.theme_type == effective && applied.scrollbar_gutter == gutter
	if attached && unchanged && applied.theme == theme do return

	next := Applied_Theme_Style_Cache {
		theme            = {strings.clone(theme.single, a), strings.clone(theme.dark, a), strings.clone(theme.light, a)},
		theme_styles     = strings.clone(theme_styles, a),
		theme_type       = effective,
		base_theme_type  = base_theme_type,
		scrollbar_gutter = gutter,
	}
	forget_theme(s)
	s.applied_theme = next
	if attached && unchanged do return
	if attached && s.has_adopted_theme {
		s.has_adopted_theme = false
		return
	}
	if s.theme_style == nil {
		s.theme_style = dom.create_element(s.doc, "style")
		dom.set_attribute(s.theme_style, THEME_CSS_ATTRIBUTE, "")
	}
	dom.set_text_utf8(s.theme_style, wrap_theme_css(next.theme_styles, effective, gutter, context.temp_allocator))
	if !attached do dom.append_child(root, s.theme_style)
}

@(private = "file")
effective_theme_type :: proc(theme_type: Theme_Types, base_theme_type: Maybe(Base_Theme_Type)) -> Theme_Types {
	base_type, ok := base_theme_type.?
	if !ok do return theme_type
	return base_type == .Dark ? .Dark : .Light
}

// Switches between light and dark with the styles of the last render. True when something changed.
@(private)
shell_apply_cached_theme :: proc(s: ^Component_Shell, theme_type: Theme_Types, theme: Themes_Type) -> bool {
	if theme.single != "" || s.container == nil do return false
	applied := s.applied_theme.? or_return
	if applied.theme_type == effective_theme_type(theme_type, applied.base_theme_type) do return false
	styles := strings.clone(applied.theme_styles, context.temp_allocator)
	shell_apply_theme(s, styles, theme_type, applied.base_theme_type, theme)
	return true
}

@(private = "file")
set_applied_unsafe_css :: proc(s: ^Component_Shell, css: string) {
	if s.applied_unsafe_css == css do return
	delete(s.applied_unsafe_css, runtime.heap_allocator())
	s.applied_unsafe_css = strings.clone(css, runtime.heap_allocator())
}

@(private)
shell_inject_unsafe_css :: proc(s: ^Component_Shell, css: string) {
	if s.pre != nil do dom.toggle_attribute(s.pre, "data-custom-styles", css != "")
	if s.container == nil do return
	root := dom.shadow_root(s.container)
	if root == nil do return
	if css == "" {
		drop(&s.unsafe_style)
		set_applied_unsafe_css(s, "")
		return
	}
	if s.unsafe_style != nil && s.unsafe_style.parent == root && s.applied_unsafe_css == css do return
	if s.unsafe_style == nil {
		s.unsafe_style = dom.create_element(s.doc, "style")
		dom.set_attribute(s.unsafe_style, UNSAFE_CSS_ATTRIBUTE, "")
	}
	dom.set_text_utf8(s.unsafe_style, wrap_unsafe_css(css, context.temp_allocator))
	if s.unsafe_style.parent != root do dom.append_child(root, s.unsafe_style)
	set_applied_unsafe_css(s, css)
}

// ---------------------------------------------------------------------------------------------------------------------
// Header

@(private = "file")
forget_header :: proc(s: ^Component_Shell) {
	if header, ok := s.applied_header.?; ok {
		delete(header.name, runtime.heap_allocator())
		delete(header.prev_name, runtime.heap_allocator())
	}
	s.applied_header = nil
}

@(private)
shell_remove_header :: proc(s: ^Component_Shell) {
	drop(&s.header_element)
	forget_header(s)
	for &slot in s.header_slots do drop(&slot)
}

// Shows `header`, rebuilding the element only when something in it changed.
@(private)
shell_apply_header :: proc(s: ^Component_Shell, header: File_Header) {
	shell_clean_up_error(s)
	drop(&s.placeholder)
	if applied, ok := s.applied_header.?; ok && applied == header && s.header_element != nil do return
	el := create_file_header_element(s.doc, header)
	root := ensure_shadow_root(s.container)
	if s.header_element != nil && s.header_element.parent == root {
		dom.insert_before(root, el, s.header_element)
		dom.destroy(s.header_element)
	} else {
		drop(&s.header_element)
		dom.prepend_child(root, el)
	}
	s.header_element = el
	next := header
	next.name = strings.clone(header.name, runtime.heap_allocator())
	next.prev_name = strings.clone(header.prev_name, runtime.heap_allocator())
	forget_header(s)
	s.applied_header = next
}

// Puts a node of the host into a header slot; nil empties the slot. The slot owns the node: it is destroyed when another one
// replaces it, unless the host retained it.
@(private)
shell_set_header_slot :: proc(s: ^Component_Shell, slot: Header_Slot, content: ^dom.Node) {
	el := &s.header_slots[slot]
	if content == nil {
		drop(el)
		return
	}
	if el^ == nil {
		el^ = dom.create_element(s.doc, "div")
		dom.set_attribute(el^, "slot", HEADER_SLOT_NAMES[slot])
	}
	if el^.parent != s.container do dom.append_child(s.container, el^)
	if el^.first == content && el^.last == content do return
	dom.replace_children(el^, content)
}

// ---------------------------------------------------------------------------------------------------------------------
// Annotations and the gutter utility

@(private = "file")
drop_annotation :: proc(a: ^Annotation_Element) {
	dom.destroy(a.element)
	delete(a.name, runtime.heap_allocator())
}

// Shows a node of the host in a slot of a row. Returns the wrapper, which owns the node.
@(private)
shell_append_slotted :: proc(s: ^Component_Shell, name: string, content: ^dom.Node) -> ^dom.Element {
	wrapper := create_div(s.doc, "data-annotation-slot")
	dom.set_attribute(wrapper, "slot", name)
	dom.style_set(wrapper, .White_Space, "normal")
	dom.append_child(wrapper, content)
	dom.append_child(s.container, wrapper)
	return wrapper
}

// Brings the annotation elements in line with `requests`. `create` returns the content for one, or nil for none; the wrapper
// owns it. Elements whose annotation and subject are unchanged stay.
@(private)
shell_render_annotations :: proc(s: ^Component_Shell, requests: []Annotation_Request, subject: rawptr, data: rawptr, create: proc(data: rawptr, annotation: Diff_Line_Annotation) -> ^dom.Element) {
	next := make([dynamic]Annotation_Element, 0, len(requests), runtime.heap_allocator())
	outer: for request, index in requests {
		for &old, i in s.annotation_elements {
			if old.index != index || old.name != request.name do continue
			if old.subject != subject || old.annotation != request.annotation do break
			append(&next, old)
			unordered_remove(&s.annotation_elements, i)
			continue outer
		}
		content := create(data, request.annotation)
		if content == nil do continue
		wrapper := shell_append_slotted(s, request.name, content)
		append(&next, Annotation_Element{index, strings.clone(request.name, runtime.heap_allocator()), wrapper, request.annotation, subject})
	}
	for &old in s.annotation_elements do drop_annotation(&old)
	delete(s.annotation_elements)
	s.annotation_elements = next
}

// Mounts the host's gutter utility, once. The mounted element stays until `render` is nil or returns nil.
@(private)
shell_render_gutter_utility :: proc(s: ^Component_Shell, data: rawptr, render: proc(data: rawptr) -> ^dom.Element) {
	if s.container == nil || render == nil {
		drop(&s.gutter_utility)
		return
	}
	if s.gutter_utility != nil do return
	content := render(data)
	if content == nil do return
	wrapper := dom.create_element(s.doc, "div")
	dom.set_attribute(wrapper, "slot", "gutter-utility-slot")
	dom.style_set_css_text(wrapper, "position: absolute; top: 0; bottom: 0; text-align: center; white-space: normal")
	dom.append_child(wrapper, content)
	dom.append_child(s.container, wrapper)
	s.gutter_utility = wrapper
}

// ---------------------------------------------------------------------------------------------------------------------
// Code

@(private)
shell_get_or_create_pre :: proc(s: ^Component_Shell) -> ^dom.Element {
	root := ensure_shadow_root(s.container)
	if s.pre == nil {
		code_columns_clean_up(&s.code_columns)
		s.pre = dom.create_element(s.doc, "pre")
		s.applied_pre = nil
		dom.append_child(root, s.pre)
		s.managers_dirty = true
	} else if s.pre.parent != root {
		dom.append_child(root, s.pre)
		s.applied_pre = nil
		s.managers_dirty = true
	}
	drop(&s.placeholder)
	return s.pre
}

@(private)
shell_apply_pre_properties :: proc(s: ^Component_Shell, config: Pre_Properties_Config) {
	if s.applied_pre == config do return
	pre := s.pre
	diff := config.type == .Diff
	dom.toggle_attribute(pre, "data-has-merge-conflict", config.has_merge_conflict)
	dom.toggle_attribute(pre, "data-diff", diff)
	dom.toggle_attribute(pre, "data-file", !diff)
	switch config.diff_indicators {
	case .Bars: dom.set_attribute(pre, "data-indicators", "bars")
	case .Classic: dom.set_attribute(pre, "data-indicators", "classic")
	case .None: dom.remove_attribute(pre, "data-indicators")
	}
	dom.toggle_attribute(pre, "data-disable-line-numbers", config.disable_line_numbers)
	dom.toggle_attribute(pre, "data-background", !config.disable_background)
	if diff do dom.set_attribute(pre, "data-diff-type", config.split ? "split" : "single")
	else do dom.remove_attribute(pre, "data-diff-type")
	dom.set_attribute(pre, "data-overflow", config.overflow == .Wrap ? "wrap" : "scroll")
	dom.style_set_property(pre, "--diffs-min-number-column-width-default", fmt.tprintf("%dch", len(int_text(config.total_lines))))
	s.applied_pre = config
}

// The code element of a column, created when missing. It is not in `pre` until shell_mount_code_columns.
@(private)
shell_get_or_create_code :: proc(s: ^Component_Shell, role: Code_Column_Type, attribute: string, row_span: Maybe(int), container_size: bool) -> ^dom.Element {
	code := code_columns_get(&s.code_columns, role)
	if code == nil {
		code = dom.create_element(s.doc, "code")
		dom.set_attribute(code, "data-code", "")
		if attribute != "" do dom.set_attribute(code, attribute, "")
		code_columns_set(&s.code_columns, role, code)
		column_reconciler_destroy(&s.reconcilers[role])
	}
	if span, ok := row_span.?; ok do dom.style_set(code, .Grid_Row, fmt.tprintf("span %d", span))
	else do dom.style_remove(code, .Grid_Row)
	dom.toggle_attribute(code, "data-container-size", container_size)
	return code
}

@(private)
shell_drop_code :: proc(s: ^Component_Shell, role: Code_Column_Type) {
	code := code_columns_get(&s.code_columns, role)
	if code == nil do return
	code_columns_set(&s.code_columns, role, nil)
	column_reconciler_destroy(&s.reconcilers[role])
	dom.destroy(code)
}

// Drops the rows a column is about to lose, before any column gains rows.
@(private)
shell_remove_stale_rows :: proc(s: ^Component_Shell, role: Code_Column_Type, column: Layout_Column) {
	if column.shown && code_columns_get(&s.code_columns, role) != nil do column_reconciler_remove_stale(&s.reconcilers[role], column.specs)
}

// Writes a column's rows into its code element. The first write creates the gutter and content elements. Later writes patch
// rows by key, so rows that stayed keep their elements; a new highlight result rewrites every row.
@(private)
shell_write_column :: proc(s: ^Component_Shell, role: Code_Column_Type, specs: []Row_Spec, row_count: int, all_rows_changed: bool) {
	code := code_columns_get(&s.code_columns, role)
	r := &s.reconcilers[role]
	if r.gutter == nil {
		gutter, content := create_div(s.doc, "data-gutter"), create_div(s.doc, "data-content")
		dom.clear_children(code)
		dom.append_child(code, gutter)
		dom.append_child(code, content)
		column_reconciler_init(r, gutter, content)
		set_row_span(r, row_count)
		s.managers_dirty = true
	} else if row_count != s.last_row_count {
		set_row_span(r, row_count)
	}
	if all_rows_changed {
		column_reconciler_replace_all(r, specs)
		interaction_manager_set_selection_dirty(&s.interaction_manager)
		s.managers_dirty = true
		return
	}
	result := column_reconciler_reconcile(r, specs)
	if result.attributes_reset do interaction_manager_set_selection_dirty(&s.interaction_manager)
	if result.changed_non_line || result.attributes_reset || result.gutter_rewritten do s.managers_dirty = true
}

@(private = "file")
set_row_span :: proc(r: ^Column_Reconciler, row_count: int) {
	span := fmt.tprintf("span %d", row_count)
	dom.style_set(r.gutter, .Grid_Row, span)
	dom.style_set(r.content, .Grid_Row, span)
}

// Room for the rows outside the window, before and after the pre element.
@(private)
shell_apply_buffers :: proc(s: ^Component_Shell, render_range: Maybe(Render_Range), disabled: bool) {
	range, ok := render_range.?
	if !ok || disabled || s.pre == nil {
		drop(&s.buffer_before)
		drop(&s.buffer_after)
		return
	}
	apply :: proc(s: ^Component_Shell, el: ^^dom.Element, name: string, height: f64, before: bool) {
		if height <= 0 {
			drop(el)
			return
		}
		if el^ == nil {
			el^ = create_div(s.doc, "data-virtualizer-buffer", name)
			dom.style_set(el^, .Contain, "strict")
			dom.insert_before(s.pre.parent, el^, before ? s.pre : s.pre.next)
		}
		dom.style_set_px(el^, .Height, height)
	}
	apply(s, &s.buffer_before, "before", range.buffer_before, true)
	apply(s, &s.buffer_after, "after", range.buffer_after, false)
}

// Sets the managers up again when the DOM they watch changed (`managers_dirty`) or when what they are set up with changed.
@(private)
shell_flush_managers :: proc(s: ^Component_Shell, setup: Manager_Setup) {
	if s.pre == nil {
		s.managers_dirty = false
		return
	}
	if !s.managers_dirty && s.applied_setup == setup do return
	interaction_manager_setup(&s.interaction_manager, s.pre)
	for &l in s.open_listeners do base.dispose(&l)
	s.open_listeners = {dom.add_listener(s.pre, .Dblclick, s, handle_open_line), dom.add_listener(s.pre, .Click, s, handle_open_line)}
	resize_manager_setup(&s.resize_manager, s.pre, {setup.disable_annotations, setup.column_variables})
	if setup.overflow == .Scroll && setup.split {
		scroll_sync_manager_setup(&s.scroll_sync_manager, s.pre, code_columns_get(&s.code_columns, .Deletions), code_columns_get(&s.code_columns, .Additions))
	} else {
		scroll_sync_manager_clean_up(&s.scroll_sync_manager)
	}
	s.applied_setup = setup
	s.managers_dirty = false
}

@(private = "file")
handle_open_line :: proc(data: rawptr, e: ^dom.Event) {
	s := (^Component_Shell)(data)
	attribute := e.type == .Dblclick ? "data-column-number" : "data-line"
	if e.default_prevented || e.type == .Click && !e.meta_key do return
	line_number, side := 0, Selection_Side.Additions
	for n in e.path {
		if n.kind != .Element do continue
		if line_number == 0 {
			line_number = int_attribute(n, attribute, 0)
			if type, _ := dom.get_attribute(n, "data-line-type"); line_number > 0 && type == "change-deletion" do side = .Deletions
		}
		if dom.has_attribute(n, "data-deletions") do side = .Deletions
		if n == s.pre do break
	}
	if line_number > 0 do s.open_line(s.owner, line_number, side)
}

// ---------------------------------------------------------------------------------------------------------------------
// Errors

// Shows a message in place of the code.
@(private)
shell_apply_error :: proc(s: ^Component_Shell, message: string) {
	shell_clean_up_error(s)
	shell_remove_rendered_code(s)
	s.error_wrapper = create_div(s.doc, "data-error-wrapper")
	text := create_div(s.doc, "data-error-message")
	dom.set_text_utf8(text, message)
	dom.append_child(s.error_wrapper, text)
	dom.append_child(ensure_shadow_root(s.container), s.error_wrapper)
}

@(private)
shell_clean_up_error :: proc(s: ^Component_Shell) {drop(&s.error_wrapper)}

// ---------------------------------------------------------------------------------------------------------------------
// Geometry shared by the virtualized components

// The y position of an element's top edge in the viewport.
@(private)
layout_top :: proc(el: ^dom.Element) -> f64 {return dom.get_bounding_client_rect(el).y}

@(private)
layout_height :: proc(el: ^dom.Element) -> f64 {return dom.get_bounding_client_rect(el).h}

// Rounds to a whole device pixel.
@(private)
round_to_device_pixel :: proc(value, device_pixel_ratio: f64) -> f64 {
	ratio := device_pixel_ratio > 0 ? device_pixel_ratio : 1
	return base.js_round(value * ratio) / ratio
}
