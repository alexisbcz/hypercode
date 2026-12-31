// Ported from vscode/src/vs/editor/contrib/hover/browser/{glyphHoverWidget,glyphHoverComputer}.ts (MIT)
//
// The hover of the glyph margin and of the line numbers.
package editor_contrib

import "core:math"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import pui "hc:platform_ui"

GLYPH_HOVER_WIDGET_ID :: "editor.contrib.modesGlyphHoverWidget"

@(private)
Glyph_Hover_Options :: struct {
	line_number: int,
	lane:        Maybe(ec.Glyph_Margin_Lane), // nil = the line numbers
}

@(private = "file")
Glyph_Hover_Message :: struct {
	using part: Hover_Part,
	value:      base.Markdown_String, // owned
}

@(private)
Glyph_Hover_Widget :: struct {
	editor:     ^eb.Code_Editor,
	widget:     eb.Overlay_Widget,
	hover:      ^ui.Hover_Widget,
	is_visible: bool,
	operation:  Hover_Operation(Glyph_Hover_Options),
	options:    Maybe(Glyph_Hover_Options),
	views:      [dynamic]^pui.Rendered_Markdown,
	store:      base.Disposable_Store,
}

@(private)
glyph_hover_widget_create :: proc(editor: ^eb.Code_Editor) -> ^Glyph_Hover_Widget {
	w := p2_new(Glyph_Hover_Widget)
	w.editor = editor
	w.views.allocator = p2_heap()
	w.hover = ui.hover_widget_create(p2_doc(editor), true)
	dom.add_class(w.hover.container_dom_node, "hidden")

	w.operation = {editor = editor, data = w, compute_sync = compute_sync, on_result = proc(data: rawptr, result: Hover_Result(Glyph_Hover_Options)) {
		self := cast(^Glyph_Hover_Widget)data
		if len(result.value) > 0 do render_messages(self, result.options, result.value)
		else do glyph_hover_widget_hide(self)
	}}
	hover_operation_init(&w.operation)

	p2_listen(&w.store, &editor.on_did_change_model_decorations, w, proc(data: rawptr, _: ec.Model_Decorations_Changed_Event) {
		self := cast(^Glyph_Hover_Widget)data
		options, ok := self.options.?
		if !self.is_visible || !ok do return
		// The hover is visible, so its text is computed again
		hover_operation_cancel(&self.operation)
		hover_operation_start(&self.operation, .Delayed, options)
	})
	p2_listen(&w.store, &editor.on_did_change_configuration, w, proc(data: rawptr, e: ec.Configuration_Changed_Event) {
		if e.values[.Font_Info] do update_font(cast(^Glyph_Hover_Widget)data)
	})
	p2_dom_listen(&w.store, w.hover.container_dom_node, .Mouse_Leave, w, proc(data: rawptr, e: ^dom.Event) {
		self := cast(^Glyph_Hover_Widget)data
		node := eb.code_editor_get_dom_node(self.editor)
		if node == nil || !is_mouse_position_within_element(node, e.client_x, e.client_y) do glyph_hover_widget_hide(self)
	})
	w.widget = {
		data = w,
		allow_editor_overflow = true,
		get_id = proc(data: rawptr) -> string {return GLYPH_HOVER_WIDGET_ID},
		get_dom_node = proc(data: rawptr) -> ^dom.Element {return (^Glyph_Hover_Widget)(data).hover.container_dom_node},
		get_position = proc(data: rawptr) -> Maybe(eb.Overlay_Widget_Position) {return nil},
	}
	eb.code_editor_add_overlay_widget(editor, &w.widget)
	return w
}

@(private)
glyph_hover_widget_destroy :: proc(w: ^Glyph_Hover_Widget) {
	w.options = nil
	eb.code_editor_remove_overlay_widget(w.editor, &w.widget)
	base.store_destroy(&w.store)
	hover_operation_destroy(&w.operation)
	clear_views(w)
	delete(w.views)
	ui.hover_widget_destroy(w.hover)
	p2_free_later(w)
}

@(private = "file")
clear_views :: proc(w: ^Glyph_Hover_Widget) {
	for view in w.views do pui.rendered_markdown_destroy(view)
	clear(&w.views)
}

@(private = "file")
compute_sync :: proc(data: rawptr, options: Glyph_Hover_Options, result: ^[dynamic]^Hover_Part) {
	w := cast(^Glyph_Hover_Widget)data
	model := eb.code_editor_get_model(w.editor)
	if model == nil || options.line_number > ec.text_model_get_line_count(model) do return
	wanted_lane, is_lane := options.lane.?
	for d in eb.code_editor_get_line_decorations(w.editor, options.line_number, context.temp_allocator) {
		lane := ec.Glyph_Margin_Lane.Center
		if glyph_margin, ok := d.options.glyph_margin.?; ok do lane = glyph_margin.position
		if is_lane && lane != wanted_lane do continue
		messages := d.options.glyph_margin_hover_message if is_lane else d.options.line_number_hover_message
		if base.is_empty_markdown_string(messages) do continue
		for message in messages {
			m := p2_new(Glyph_Hover_Message)
			hover_part_init(m, nil, d.range)
			m.value = base.markdown_string_clone(message, p2_heap())
			m.destroy = proc(part: ^Hover_Part) {
				self := cast(^Glyph_Hover_Message)part
				base.markdown_string_destroy(&self.value)
				free(self, p2_heap())
			}
			append(result, m)
		}
	}
}

@(private = "file")
update_font :: proc(w: ^Glyph_Hover_Widget) {
	for node in dom.get_elements_by_class(w.hover.contents_dom_node, "code") do eb.code_editor_apply_font_info(w.editor, node)
}

// Whether the hover shows or will show for this event; starts it.
@(private)
glyph_hover_widget_shows_or_will_show :: proc(w: ^Glyph_Hover_Widget, e: ^eb.Editor_Mouse_Event) -> bool {
	position, ok := e.target.position.?
	if !ok do return false
	#partial switch e.target.type {
	case .Gutter_Glyph_Margin:
		detail, _ := e.target.detail.(eb.Mouse_Target_Margin_Data)
		if detail.glyph_margin_lane == nil do return false
		start_showing_at(w, {position.line_number, detail.glyph_margin_lane})
		return true
	case .Gutter_Line_Numbers:
		start_showing_at(w, {position.line_number, nil})
		return true
	}
	return false
}

@(private = "file")
start_showing_at :: proc(w: ^Glyph_Hover_Widget, options: Glyph_Hover_Options) {
	if current, ok := w.options.?; ok && current == options do return // the widget is there already
	glyph_hover_widget_hide(w)
	w.options = options
	hover_operation_start(&w.operation, .Delayed, options)
}

@(private)
glyph_hover_widget_hide :: proc(w: ^Glyph_Hover_Widget) {
	w.options = nil
	hover_operation_cancel(&w.operation)
	if !w.is_visible do return
	w.is_visible = false
	dom.add_class(w.hover.container_dom_node, "hidden")
}

@(private = "file")
render_messages :: proc(w: ^Glyph_Hover_Widget, options: Glyph_Hover_Options, messages: []^Hover_Part) {
	clear_views(w)
	contents := w.hover.contents_dom_node
	dom.clear_children(contents)
	for message in messages {
		row := ui.append_emmet(contents, ".hover-row.markdown-hover")
		view := pui.render_markdown(w.editor.services, contents.doc, (^Glyph_Hover_Message)(message).value)
		append(&w.views, view)
		dom.append_child(ui.append_emmet(row, ".hover-contents"), view.view.element)
	}
	update_font(w)
	show_at(w, options)
}

@(private = "file")
show_at :: proc(w: ^Glyph_Hover_Widget, options: Glyph_Hover_Options) {
	node := w.hover.container_dom_node
	w.is_visible = true
	dom.remove_class(node, "hidden")

	layout := eb.code_editor_get_layout_info(w.editor)
	editor_options := eb.code_editor_get_options(w.editor)
	height := dom.client_height(node)
	top := eb.code_editor_get_top_for_line_number(w.editor, options.line_number) - eb.code_editor_get_scroll_top(w.editor) - (height - f64(editor_options.line_height)) / 2
	left := f64(layout.glyph_margin_left) + f64(layout.glyph_margin_width)
	if options.lane == nil do left += f64(layout.line_numbers_width)
	// Stay within the editor
	top = max(0, min(math.round(top), f64(layout.height) - height))

	position := "absolute"
	if editor_options.fixed_overflow_widgets {
		// Relative to the viewport
		editor_node := eb.code_editor_get_dom_node(w.editor)
		if editor_node != nil {
			rect := ui.get_dom_node_page_position(editor_node)
			left += rect.left
			top += rect.top
			position = "fixed"
		}
	}
	dom.style_set(node, .Position, position)
	dom.style_set_px(node, .Left, left)
	dom.style_set_px(node, .Top, top)
	dom.style_set(node, .Z_Index, "11") // 1 more than the zone widget at 10
	ui.hover_widget_on_contents_changed(w.hover)
}
