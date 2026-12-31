// Ported from vscode/src/vs/editor/contrib/stickyScroll/browser/{stickyScrollWidget.ts,stickyScroll.css} (MIT)
//
// Lines that stay the same while scrolling keep their nodes. Upstream names the class of a line after its number, which would
// grow the style system without end; nothing uses that class.
package editor_contrib

import "core:fmt"
import "core:slice"
import "core:strconv"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"

STICKY_SCROLL_WIDGET_ID :: "editor.contrib.stickyScrollWidget"

@(private = "file")
STICKY_INDEX_ATTR :: "data-sticky-line-index"
@(private = "file")
STICKY_IS_LINE_ATTR :: "data-sticky-is-line"
@(private = "file")
STICKY_IS_LINE_NUMBER_ATTR :: "data-sticky-is-line-number"
@(private = "file")
STICKY_IS_FOLDING_ICON_ATTR :: "data-sticky-is-folding-icon"

// Borrowed slices.
Sticky_Scroll_Widget_State :: struct {
	start_line_numbers:          []int,
	end_line_numbers:            []int,
	last_line_relative_position: f64,
	show_end_for_line:           Maybe(int), // an index
}

Sticky_Folding_Icon :: struct {
	dom_node:           ^dom.Element, // nil: the line has none
	is_collapsed:       bool,
	folding_start_line: int,
	folding_end_line:   int,
}

Rendered_Sticky_Line :: struct {
	line_dom_node:        ^dom.Element, // retained, like line_number_dom_node
	line_number_dom_node: ^dom.Element,
	folding_icon:         Sticky_Folding_Icon,
	character_mapping:    ec.Character_Mapping, // owned
	index:                int,
	line_number:          int,
	height:               f64,
}

Sticky_Scroll_Widget :: struct {
	height:                           f64,
	on_did_change_height:             base.Emitter(f64),
	// The rest is private.
	editor:                           ^eb.Code_Editor,
	overlay:                          eb.Overlay_Widget,
	root_dom_node:                    ^dom.Element, // these four are retained
	line_numbers_dom_node:            ^dom.Element,
	lines_dom_node_scrollable:        ^dom.Element,
	lines_dom_node:                   ^dom.Element,
	has_state:                        bool,
	state_start_line_numbers:         [dynamic]int, // of the state set last
	state_end_line_numbers:           [dynamic]int,
	state_relative_position:          f64,
	state_show_end_for_line:          Maybe(int),
	rendered_lines:                   [dynamic]Rendered_Sticky_Line,
	line_numbers:                     [dynamic]int,
	last_line_relative_position:      f64,
	min_content_width_in_px:          f64,
	is_on_glyph_margin:               bool,
	store:                            base.Disposable_Store,
}

sticky_scroll_widget_create :: proc(editor: ^eb.Code_Editor) -> ^Sticky_Scroll_Widget {
	w := new(Sticky_Scroll_Widget, editing_heap())
	w.editor = editor
	w.height = -1
	w.store.items.allocator = editing_heap()
	w.state_start_line_numbers.allocator, w.state_end_line_numbers.allocator = editing_heap(), editing_heap()
	w.rendered_lines.allocator, w.line_numbers.allocator = editing_heap(), editing_heap()

	doc := eb.code_editor_get_container_dom_node(editor).doc // there is no view without a model, for example for a missing file
	div :: proc(doc: ^dom.Document, class: string) -> ^dom.Element {
		el := dom.node_retain(dom.create_element(doc, "div"))
		dom.set_class_name(el, class)
		return el
	}
	w.root_dom_node = div(doc, "sticky-widget")
	w.line_numbers_dom_node = div(doc, "sticky-widget-line-numbers")
	w.lines_dom_node_scrollable = div(doc, "sticky-widget-lines-scrollable")
	w.lines_dom_node = div(doc, "sticky-widget-lines")
	dom.set_attribute(w.line_numbers_dom_node, "role", "none")
	dom.set_attribute(w.lines_dom_node, "role", "list")
	dom.append_child(w.lines_dom_node_scrollable, w.lines_dom_node)
	dom.toggle_class(w.root_dom_node, "peek", eb.embedded_code_editor_get_parent_editor(editor) != nil)
	dom.append_child(w.root_dom_node, w.line_numbers_dom_node)
	dom.append_child(w.root_dom_node, w.lines_dom_node_scrollable)
	set_height(w, 0)

	w.overlay = {
		data = w,
		get_id = proc(_: rawptr) -> string {return STICKY_SCROLL_WIDGET_ID},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (cast(^Sticky_Scroll_Widget)data).root_dom_node},
		get_position = proc(_: rawptr) -> Maybe(eb.Overlay_Widget_Position) {return eb.Overlay_Widget_Position{preference = eb.Overlay_Widget_Position_Preference.Top_Center, stack_ordinal = 10}},
		get_min_content_width_in_px = proc(data: rawptr) -> f64 {return (cast(^Sticky_Scroll_Widget)data).min_content_width_in_px},
	}

	base.store_add(&w.store, base.subscribe(&editor.on_did_change_configuration, w, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Sticky_Scroll] do update_scroll_left_position(cast(^Sticky_Scroll_Widget)data)
	}))
	base.store_add(&w.store, base.subscribe(&editor.on_did_scroll_change, w, proc(data: rawptr, e: ec.Scroll_Event) {
		w := cast(^Sticky_Scroll_Widget)data
		if e.scroll_left_changed do update_scroll_left_position(w)
		if e.scroll_width_changed do update_widget_width(w)
	}))
	base.store_add(&w.store, base.subscribe(&editor.on_did_change_model, w, proc(data: rawptr, _: ec.Model_Changed_Event) {
		w := cast(^Sticky_Scroll_Widget)data
		update_scroll_left_position(w)
		update_widget_width(w)
	}))
	base.store_add(&w.store, base.subscribe(&editor.on_did_layout_change, w, proc(data: rawptr, _: ec.Editor_Layout_Info) {update_widget_width(cast(^Sticky_Scroll_Widget)data)}))

	// Folding icons show up while the mouse is over the line numbers
	base.store_add(&w.store, dom.add_listener(w.line_numbers_dom_node, .Mouse_Enter, w, proc(data: rawptr, _: ^dom.Event) {
		w := cast(^Sticky_Scroll_Widget)data
		if eb.code_editor_get_options(w.editor).show_folding_controls != .Mouseover do return
		w.is_on_glyph_margin = true
		set_folding_icons_visibility(w, true)
	}))
	base.store_add(&w.store, dom.add_listener(w.line_numbers_dom_node, .Mouse_Leave, w, proc(data: rawptr, _: ^dom.Event) {
		w := cast(^Sticky_Scroll_Widget)data
		w.is_on_glyph_margin = false
		if eb.code_editor_get_options(w.editor).show_folding_controls != .Mouseover do return
		use_folding_opacity_transition(w, true)
		set_folding_icons_visibility(w, false)
	}))
	update_scroll_left_position(w)
	update_widget_width(w)
	return w
}

// Remove it from the editor first.
sticky_scroll_widget_destroy :: proc(w: ^Sticky_Scroll_Widget) {
	if w == nil do return
	base.store_destroy(&w.store)
	remove_rendered_lines(w, 0)
	base.emitter_destroy(&w.on_did_change_height)
	dom.remove(w.root_dom_node)
	dom.node_release(w.lines_dom_node)
	dom.node_release(w.lines_dom_node_scrollable)
	dom.node_release(w.line_numbers_dom_node)
	dom.node_release(w.root_dom_node)
	delete(w.rendered_lines)
	delete(w.line_numbers)
	delete(w.state_start_line_numbers)
	delete(w.state_end_line_numbers)
	free(w, editing_heap())
}

@(private = "file")
update_scroll_left_position :: proc(w: ^Sticky_Scroll_Widget) {
	scrolls := eb.code_editor_get_options(w.editor).sticky_scroll.scroll_with_editor
	dom.style_set_px(w.lines_dom_node, .Left, -max(eb.code_editor_get_scroll_left(w.editor), 0) if scrolls else 0)
}

@(private = "file")
update_widget_width :: proc(w: ^Sticky_Scroll_Widget) {
	layout := eb.code_editor_get_layout_info(w.editor)
	scrollbar := f64(layout.vertical_scrollbar_width)
	dom.style_set_px(w.line_numbers_dom_node, .Width, f64(layout.content_left))
	dom.style_set_px(w.lines_dom_node_scrollable, .Left, f64(layout.content_left)) // floats do not push absolute boxes here
	dom.style_set_property(w.lines_dom_node_scrollable, "--vscode-editorStickyScroll-scrollableWidth", px(eb.code_editor_get_scroll_width(w.editor) - scrollbar))
	dom.style_set_px(w.root_dom_node, .Width, f64(layout.width) - scrollbar)
}

@(private = "file")
px :: proc(value: f64) -> string {
	return fmt.tprintf("%.3fpx", value)
}

@(private = "file")
use_folding_opacity_transition :: proc(w: ^Sticky_Scroll_Widget, require_transitions: bool) {
	dom.style_set_property(w.line_numbers_dom_node, "--vscode-editorStickyScroll-foldingOpacityTransition", "opacity 0.5s" if require_transitions else "opacity 0s")
}

@(private = "file")
folding_icon_set_visible :: proc(icon: Sticky_Folding_Icon, visible: bool) {
	dom.style_set(icon.dom_node, .Cursor, "pointer" if visible else "default")
	dom.style_set(icon.dom_node, .Opacity, "1" if visible else "0")
}

@(private = "file")
set_folding_icons_visibility :: proc(w: ^Sticky_Scroll_Widget, all_visible: bool) {
	for line in w.rendered_lines do if line.folding_icon.dom_node != nil do folding_icon_set_visible(line.folding_icon, all_visible || line.folding_icon.is_collapsed)
}

sticky_scroll_widget_get_rendered_line :: proc(w: ^Sticky_Scroll_Widget, line_number: int) -> ^Rendered_Sticky_Line {
	for &line in w.rendered_lines do if line.line_number == line_number do return &line
	return nil
}

// nil: nothing to show. `rebuild_from_line`: lines from this number on look different now; 0 for all of them.
sticky_scroll_widget_set_state :: proc(w: ^Sticky_Scroll_Widget, state: Maybe(Sticky_Scroll_Widget_State), folding_model: ^Folding_Model, rebuild_from_line: Maybe(int) = nil) {
	new_state, has_state := state.?
	if rebuild_from_line == nil && has_state == w.has_state {
		if !has_state do return
		if new_state.last_line_relative_position == w.state_relative_position &&
		   new_state.show_end_for_line == w.state_show_end_for_line &&
		   slice.equal(new_state.start_line_numbers, w.state_start_line_numbers[:]) &&
		   slice.equal(new_state.end_line_numbers, w.state_end_line_numbers[:]) {
			return
		}
	}
	w.has_state = has_state
	clear(&w.state_start_line_numbers)
	clear(&w.state_end_line_numbers)
	append(&w.state_start_line_numbers, ..new_state.start_line_numbers)
	append(&w.state_end_line_numbers, ..new_state.end_line_numbers)
	w.state_relative_position, w.state_show_end_for_line = new_state.last_line_relative_position, new_state.show_end_for_line

	clear(&w.line_numbers)
	w.last_line_relative_position = 0
	if has_state do find_rendering_data(w)
	render_root_node(w, folding_model, rebuild_from_line)
}

@(private = "file")
find_rendering_data :: proc(w: ^Sticky_Scroll_Widget) {
	view_model := eb.code_editor_get_view_model(w.editor)
	if view_model == nil do return
	append(&w.line_numbers, ..w.state_start_line_numbers[:])
	if index, ok := w.state_show_end_for_line.?; ok && index >= 0 && index < len(w.line_numbers) do w.line_numbers[index] = w.state_end_line_numbers[index]
	total_height: f64
	for line_number in w.line_numbers do if line_number <= ec.view_model_get_line_count(view_model) {
		total_height += eb.code_editor_get_line_height_for_position(w.editor, {line_number, 1})
	}
	if total_height == 0 do clear(&w.line_numbers)
	else do w.last_line_relative_position = w.state_relative_position
}

@(private = "file")
remove_rendered_lines :: proc(w: ^Sticky_Scroll_Widget, from: int) {
	for &line in w.rendered_lines[from:] {
		dom.remove(line.line_number_dom_node)
		dom.remove(line.line_dom_node)
		dom.node_release(line.line_number_dom_node)
		dom.node_release(line.line_dom_node)
		delete(line.character_mapping.columns)
	}
	resize(&w.rendered_lines, from)
}

@(private = "file")
render_root_node :: proc(w: ^Sticky_Scroll_Widget, folding_model: ^Folding_Model, rebuild_from_line: Maybe(int)) {
	view_model := eb.code_editor_get_view_model(w.editor)
	if view_model == nil || len(w.line_numbers) == 0 {
		remove_rendered_lines(w, 0)
		set_height(w, 0)
		return
	}
	// Lines before the first difference stay
	from := 0
	for from < len(w.rendered_lines) && from < len(w.line_numbers) {
		line := &w.rendered_lines[from]
		if line.line_number != w.line_numbers[from] do break
		if rebuild, ok := rebuild_from_line.?; ok && line.line_number >= rebuild do break
		icon, _ := find_folding_icon(w, folding_model, line.line_number)
		icon.dom_node = line.folding_icon.dom_node
		if icon != line.folding_icon do break
		from += 1
	}
	remove_rendered_lines(w, from)

	last_line_number := w.line_numbers[len(w.line_numbers) - 1]
	top: f64
	for &line in w.rendered_lines {
		update_position(w, &line, top, line.line_number == last_line_number)
		top += line.height
	}
	for i in from ..< len(w.line_numbers) {
		line_number := w.line_numbers[i]
		if line_number > ec.view_model_get_line_count(view_model) do continue
		line := render_line(w, view_model, i, line_number, folding_model)
		update_position(w, &line, top, line_number == last_line_number)
		top += line.height
		dom.append_child(w.lines_dom_node, line.line_dom_node)
		dom.append_child(w.line_numbers_dom_node, line.line_number_dom_node)
		append(&w.rendered_lines, line)
	}
	if folding_model != nil do use_folding_opacity_transition(w, !w.is_on_glyph_margin)

	// Upstream adds the scroll widths of lines that are not in the document, which are zero
	w.min_content_width_in_px = f64(eb.code_editor_get_layout_info(w.editor).vertical_scrollbar_width)
	set_height(w, top + w.last_line_relative_position)
	eb.code_editor_layout_overlay_widget(w.editor, &w.overlay)
}

@(private = "file")
set_height :: proc(w: ^Sticky_Scroll_Widget, height: f64) {
	if w.height == height do return
	w.height = height
	if height == 0 {
		dom.style_set(w.root_dom_node, .Display, "none")
	} else {
		dom.style_set(w.root_dom_node, .Display, "block")
		dom.style_set_px(w.line_numbers_dom_node, .Height, height)
		dom.style_set_px(w.lines_dom_node_scrollable, .Height, height)
		dom.style_set_px(w.root_dom_node, .Height, height)
	}
	base.fire(&w.on_did_change_height, height)
}

@(private = "file")
update_position :: proc(w: ^Sticky_Scroll_Widget, line: ^Rendered_Sticky_Line, line_top: f64, is_last_line: bool) {
	top := line_top
	if is_last_line {
		top += w.last_line_relative_position
		if line.folding_icon.dom_node != nil && line.folding_icon.is_collapsed do top += 1
	}
	for node in ([2]^dom.Element{line.line_dom_node, line.line_number_dom_node}) {
		dom.style_set(node, .Z_Index, "0" if is_last_line else "1")
		dom.style_set_px(node, .Top, top)
	}
}

// Without a node.
@(private = "file")
find_folding_icon :: proc(w: ^Sticky_Scroll_Widget, folding_model: ^Folding_Model, line_number: int) -> (icon: Sticky_Folding_Icon, ok: bool) {
	if folding_model == nil || eb.code_editor_get_options(w.editor).show_folding_controls == .Never do return
	region := folding_model_get_region_at_line(folding_model, line_number) or_return
	if region.start_line_number != line_number do return
	return {nil, region.is_collapsed, region.start_line_number, region.end_line_number}, true
}

@(private = "file")
render_line :: proc(w: ^Sticky_Scroll_Widget, view_model: ^ec.View_Model, index, line_number: int, folding_model: ^Folding_Model) -> (line: Rendered_Sticky_Line) {
	editor := w.editor
	doc := w.root_dom_node.doc
	options := eb.code_editor_get_options(editor)
	layout := options.layout_info
	converter := view_model.coordinates_converter
	view_line_number := converter.convert_model_position_to_view_position(converter.data, {line_number, 1}).line_number
	data := ec.view_model_get_view_line_rendering_data(view_model, view_line_number, context.temp_allocator)
	line_height := eb.code_editor_get_line_height_for_position(editor, {line_number, 1})

	input := ec.Render_Line_Input {
		use_monospace_optimizations = true,
		can_use_halfwidth_rightwards_arrow = true,
		line_content = data.content,
		continues_with_wrapped_line = data.continues_with_wrapped_line,
		is_basic_ascii = data.is_basic_ascii,
		contains_rtl = data.contains_rtl,
		line_tokens = data.tokens,
		line_decorations = ec.line_decoration_filter(data.inline_decorations, view_line_number, data.min_column, data.max_column, context.temp_allocator),
		tab_size = data.tab_size,
		start_visible_column = data.start_visible_column,
		space_width = options.font_info.space_width,
		middot_width = 1,
		wsmiddot_width = 1,
		stop_rendering_line_after = 500,
		render_whitespace = .None,
		render_control_characters = true,
		font_ligatures = true,
		text_direction = data.text_direction,
		vertical_scrollbar_size = f64(options.scrollbar.vertical_scrollbar_size),
		use_two_cell_fullwidth_characters = options.effective_fullwidth_character_width == .Two_Cells,
	}
	ec.render_line_input_resolve(&input)
	output: ec.Render_Line_Output
	defer ec.render_line_output_destroy(&output)
	ec.render_view_line(&input, &output)
	line.character_mapping.columns = slice.clone_to_dynamic(output.character_mapping.columns[:], editing_heap())

	buffer: [24]u8
	index_text := strconv.write_int(buffer[:], i64(index), 10)

	content := dom.node_retain(dom.create_element(doc, "span"))
	dom.set_attribute(content, STICKY_INDEX_ATTR, index_text)
	dom.set_attribute(content, STICKY_IS_LINE_ATTR, "")
	dom.set_attribute(content, "role", "listitem")
	dom.set_attribute(content, "tabindex", "0")
	dom.set_class_name(content, "sticky-line-content")
	b := dom.build_begin(doc)
	dom.build_open(&b, "span")
	eb.view_line_build_runs(&output, &b)
	dom.build_close(&b)
	dom.build_replace_children(&b, content)

	number := dom.node_retain(dom.create_element(doc, "span"))
	dom.set_attribute(number, STICKY_INDEX_ATTR, index_text)
	dom.set_attribute(number, STICKY_IS_LINE_NUMBER_ATTR, "")
	dom.set_class_name(number, "sticky-line-number")
	dom.style_set_px(number, .Width, f64(layout.content_left))

	inner := dom.create_element(doc, "span")
	#partial switch options.line_numbers.render_type {
	case .On: dom.set_text_utf8(inner, strconv.write_int(buffer[:], i64(line_number), 10))
	case .Interval: if line_number % 10 == 0 do dom.set_text_utf8(inner, strconv.write_int(buffer[:], i64(line_number), 10))
	case .Relative:
		position := eb.code_editor_get_position(editor).? or_else ec.Position{1, 1}
		dom.set_text_utf8(inner, strconv.write_int(buffer[:], i64(abs(line_number - position.line_number)), 10))
	}
	dom.set_class_name(inner, "sticky-line-number-inner")
	dom.style_set_px(inner, .Width, f64(layout.line_numbers_width))
	dom.style_set_px(inner, .Padding_Left, f64(layout.line_numbers_left))
	dom.append_child(number, inner)

	if icon, ok := find_folding_icon(w, folding_model, line_number); ok {
		icon.dom_node = dom.create_element(doc, "div")
		dom.style_set_px(icon.dom_node, .Width, 26)
		dom.style_set_px(icon.dom_node, .Height, line_height)
		dom.style_set_px(icon.dom_node, .Line_Height, line_height)
		dom.style_set_px(icon.dom_node, .Left, f64(layout.line_numbers_width + layout.line_numbers_left))
		dom.set_class_name(icon.dom_node, base.theme_icon_as_class_name(FOLDING_COLLAPSED_ICON if icon.is_collapsed else FOLDING_EXPANDED_ICON, context.temp_allocator))
		dom.set_attribute(icon.dom_node, STICKY_IS_FOLDING_ICON_ATTR, "")
		folding_icon_set_visible(icon, w.is_on_glyph_margin || icon.is_collapsed || options.show_folding_controls == .Always)
		dom.append_child(number, icon.dom_node)
		line.folding_icon = icon
	}

	for node in ([2]^dom.Element{content, number}) {
		eb.code_editor_apply_font_info(editor, node)
		dom.style_set_px(node, .Line_Height, line_height)
		dom.style_set_px(node, .Height, line_height)
	}
	line.line_dom_node, line.line_number_dom_node = content, number
	line.index, line.line_number, line.height = index, line_number, line_height
	return
}

sticky_scroll_widget_focus_line_with_index :: proc(w: ^Sticky_Scroll_Widget, index: int) {
	if index >= 0 && index < len(w.rendered_lines) do dom.focus(w.rendered_lines[index].line_dom_node)
}

// Given a leaf dom node, tries to find the editor position.
sticky_scroll_widget_get_editor_position_from_node :: proc(w: ^Sticky_Scroll_Widget, span_dom_node: ^dom.Element) -> (position: ec.Position, ok: bool) {
	if span_dom_node == nil do return
	for n := span_dom_node.first; n != nil; n = n.next do if n.kind == .Element do return // This is not a leaf node
	line := rendered_line_from_child(w, span_dom_node)
	if line == nil do return
	return {line.line_number, eb.get_column_of_node_offset(&line.character_mapping, span_dom_node, 0)}, true
}

sticky_scroll_widget_get_line_number_from_child :: proc(w: ^Sticky_Scroll_Widget, node: ^dom.Element) -> (line_number: int, ok: bool) {
	line := rendered_line_from_child(w, node)
	if line == nil do return
	return line.line_number, true
}

@(private = "file")
rendered_line_from_child :: proc(w: ^Sticky_Scroll_Widget, node: ^dom.Element) -> ^Rendered_Sticky_Line {
	index, ok := sticky_scroll_widget_get_line_index_from_child(w, node)
	if !ok || index < 0 || index >= len(w.rendered_lines) do return nil
	return &w.rendered_lines[index]
}

// Given a child dom node, tries to find the line index attribute that was stored in the node.
sticky_scroll_widget_get_line_index_from_child :: proc(w: ^Sticky_Scroll_Widget, node: ^dom.Element) -> (index: int, ok: bool) {
	value := attribute_value(w, node, STICKY_INDEX_ATTR) or_return
	return strconv.parse_int(value, 10)
}

// Given a child dom node, tries to find if it is (contained in) a sticky line.
sticky_scroll_widget_is_in_sticky_line :: proc(w: ^Sticky_Scroll_Widget, node: ^dom.Element) -> bool {
	_, found := attribute_value(w, node, STICKY_IS_LINE_ATTR)
	return found
}

// Given a child dom node, tries to find if this dom node is (contained in) a sticky folding icon.
sticky_scroll_widget_is_in_folding_icon :: proc(w: ^Sticky_Scroll_Widget, node: ^dom.Element) -> bool {
	_, found := attribute_value(w, node, STICKY_IS_FOLDING_ICON_ATTR)
	return found
}

// Given the dom node, finds if it or its parent sequence contains the given attribute.
@(private = "file")
attribute_value :: proc(w: ^Sticky_Scroll_Widget, node: ^dom.Element, attribute: string) -> (string, bool) {
	for n := node; n != nil && n != w.root_dom_node; n = dom.parent_element(n) {
		if value, ok := dom.get_attribute(n, attribute); ok do return value, true
	}
	return "", false
}

// ---------------------------------------------------------------------------------------------------------------------

@(init, private = "file")
register_css :: proc "contextless" () {ui.register_widget_css("editor-contrib-sticky-scroll", CSS)}

@(private = "file")
CSS :: `
.monaco-editor .sticky-widget {
	overflow: hidden;
	border-bottom: 1px solid var(--vscode-editorStickyScroll-border);
	width: 100%;
	box-shadow: var(--vscode-editorStickyScroll-shadow) 0 4px 2px -2px;
	z-index: 4;
	right: initial !important;
	margin-left: 0px;
}

.monaco-editor .sticky-widget .sticky-widget-line-numbers {
	float: left;
	background-color: var(--vscode-editorStickyScrollGutter-background);
}

.monaco-editor .sticky-widget.peek .sticky-widget-line-numbers {
	background-color: var(--vscode-peekViewEditorStickyScrollGutter-background);
}

.monaco-editor .sticky-widget .sticky-widget-lines-scrollable {
	display: inline-block;
	position: absolute;
	overflow: hidden;
	width: var(--vscode-editorStickyScroll-scrollableWidth);
	background-color: var(--vscode-editorStickyScroll-background);
}

.monaco-editor .sticky-widget.peek .sticky-widget-lines-scrollable {
	background-color: var(--vscode-peekViewEditorStickyScroll-background);
}

.monaco-editor .sticky-widget .sticky-widget-lines {
	position: absolute;
	background-color: inherit;
}

.monaco-editor .sticky-widget .sticky-line-number,
.monaco-editor .sticky-widget .sticky-line-content {
	color: var(--vscode-editorLineNumber-foreground);
	white-space: nowrap;
	display: inline-block;
	position: absolute;
	background-color: inherit;
}

.monaco-editor .sticky-widget .sticky-line-number .codicon-folding-expanded,
.monaco-editor .sticky-widget .sticky-line-number .codicon-folding-collapsed {
	float: right;
	transition: var(--vscode-editorStickyScroll-foldingOpacityTransition);
	position: absolute;
	margin-left: 2px;
}

.monaco-editor .sticky-widget .sticky-line-content {
	width: var(--vscode-editorStickyScroll-scrollableWidth);
	background-color: inherit;
	white-space: nowrap;
}

.monaco-editor .sticky-widget .sticky-line-number-inner {
	display: inline-block;
	text-align: right;
}

.monaco-editor .sticky-widget .sticky-line-content:hover {
	background-color: var(--vscode-editorStickyScrollHover-background);
	cursor: pointer;
}
`
