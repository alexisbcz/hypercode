// Ported from vscode/src/vs/editor/browser/controller/editContext/native/screenReaderSupport.ts (MIT)
//
// Describes the editor on the node of the edit context, as roles, `aria-*` attributes, text and the selection in it, for the
// accessibility bridge. It also places that node at the cursor.
package editor_browser

import "core:math"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"

Screen_Reader_Support :: struct {
	dom_node:                     ^dom.Element, // borrowed
	ctx:                          ^ec.View_Context,
	view_controller:              ^View_Controller,
	// Configuration values
	content_left:                 f64,
	content_width:                f64,
	content_height:               f64,
	div_width:                    f64,
	render_rich_content:          Maybe(bool),
	primary_selection:            ec.Selection, // in view coordinates
	primary_cursor_visible_range: Maybe(Horizontal_Position),
	content:                      Screen_Reader_Content, // `_state`
	// Where the node was placed last, relative to its parent.
	top, left:                    f64,
}

screen_reader_support_init :: proc(s: ^Screen_Reader_Support, dom_node: ^dom.Element, ctx: ^ec.View_Context, view_controller: ^View_Controller) {
	s^ = {
		dom_node = dom_node,
		ctx = ctx,
		view_controller = view_controller,
		primary_selection = ec.selection_create(1, 1, 1, 1),
	}
	instantiate_screen_reader_content(s)
	update_configuration_settings(s)
	update_dom_attributes(s)
}

screen_reader_support_destroy :: proc(s: ^Screen_Reader_Support) {
	if s.content.data != nil do s.content.dispose(s.content.data)
	s.content = {}
}

screen_reader_support_on_will_paste :: proc(s: ^Screen_Reader_Support) {s.content.on_will_paste(s.content.data)}

screen_reader_support_on_will_cut :: proc(s: ^Screen_Reader_Support) {s.content.on_will_cut(s.content.data)}

screen_reader_support_handle_focus_change :: proc(s: ^Screen_Reader_Support, focused: bool) {
	s.content.on_focus_change(s.content.data, focused)
	screen_reader_support_write_screen_reader_content(s)
}

screen_reader_support_on_configuration_changed :: proc(s: ^Screen_Reader_Support, e: ec.View_Configuration_Changed_Event) {
	instantiate_screen_reader_content(s)
	update_configuration_settings(s)
	update_dom_attributes(s)
	if ec.view_configuration_changed_event_has_changed(e, .Accessibility_Support) do screen_reader_support_write_screen_reader_content(s)
}

@(private = "file")
instantiate_screen_reader_content :: proc(s: ^Screen_Reader_Support) {
	rich := s.ctx.configuration.options.render_rich_screen_reader_content
	if current, ok := s.render_rich_content.?; ok && current == rich do return
	s.render_rich_content = rich
	screen_reader_support_destroy(s)
	if rich do s.content = rich_screen_reader_content_create(s.dom_node, s.ctx, s.view_controller)
	else do s.content = simple_screen_reader_content_create(s.dom_node, s.ctx, s.view_controller)
}

@(private = "file")
update_configuration_settings :: proc(s: ^Screen_Reader_Support) {
	options := s.ctx.configuration.options
	layout_info := &options.layout_info
	s.content_left = f64(layout_info.content_left)
	s.content_width = f64(layout_info.content_width)
	s.content_height = f64(layout_info.height)
	s.div_width = math.floor(f64(layout_info.wrapping_column) * options.font_info.typical_halfwidth_character_width + 0.5)
	s.content.on_configuration_changed(s.content.data, options)
}

@(private = "file")
update_dom_attributes :: proc(s: ^Screen_Reader_Support) {
	options := s.ctx.configuration.options
	node := s.dom_node
	dom.set_attribute(node, "role", "textbox")
	dom.set_attribute(node, "aria-required", "true" if options.aria_required else "false")
	dom.set_attribute(node, "aria-multiline", "true")
	dom.set_attribute(node, "aria-autocomplete", "none" if options.read_only else "both")
	dom.set_attribute(node, "aria-roledescription", "editor")
	dom.set_attribute(node, "aria-label", aria_label_for_screen_reader_content(options, screen_reader_keybinding_service))
	tab_size := ec.text_model_get_options(s.ctx.view_model.model).tab_size
	dom.style_set_px(node, .Tab_Size, f64(tab_size) * options.font_info.space_width)
	word_wrap := options.word_wrap
	override := options.word_wrap_override2
	if override == .Inherit do override = options.word_wrap_override1
	switch override {
	case .Inherit:
	case .Off: word_wrap = .Off
	case .On: word_wrap = .On
	}
	dom.style_set(node, .Text_Wrap, "nowrap" if word_wrap == .Off else "wrap")
}

screen_reader_support_on_cursor_state_changed :: proc(s: ^Screen_Reader_Support, e: ec.View_Cursor_State_Changed_Event) {
	s.primary_selection = e.selections[0] if len(e.selections) > 0 else ec.selection_create(1, 1, 1, 1)
}

screen_reader_support_prepare_render :: proc(s: ^Screen_Reader_Support, ctx: ^Rendering_Context) {
	s.primary_cursor_visible_range = rendering_context_visible_range_for_position(ctx, ec.selection_get_position(s.primary_selection))
}

screen_reader_support_render :: proc(s: ^Screen_Reader_Support, ctx: ^Restricted_Rendering_Context) {
	// Upstream writes it while preparing, which must not touch the tree here.
	screen_reader_support_write_screen_reader_content(s)
	visible_range, visible := s.primary_cursor_visible_range.?
	if !visible {
		// The primary cursor is outside the viewport => place the node to the top left
		render_at_top_left(s)
		return
	}
	layout := s.ctx.view_layout
	left := s.content_left + visible_range.left - ec.view_layout_get_current_scroll_left(layout)
	if left < s.content_left || left > s.content_left + s.content_width {
		// cursor is outside the viewport
		render_at_top_left(s)
		return
	}
	line_number := s.primary_selection.position_line_number
	top := ec.view_layout_get_vertical_offset_for_line_number(layout, line_number) - ec.view_layout_get_current_scroll_top(layout)
	if top < 0 || top > s.content_height {
		// cursor is outside the viewport
		render_at_top_left(s)
		return
	}
	// The node where we render the screen reader content does not support variable line heights, all the lines must have the same
	// height. We use the line height of the cursor position as the line height for all lines.
	do_render(s, top, s.content_left, s.div_width, ec.view_layout_get_line_height_for_line_number(layout, line_number))
	s.content.update_scroll_top(s.content.data, s.primary_selection)
}

@(private = "file")
render_at_top_left :: proc(s: ^Screen_Reader_Support) {do_render(s, 0, 0, s.content_width, 1)}

@(private = "file")
do_render :: proc(s: ^Screen_Reader_Support, top, left, width, height: f64) {
	// For correct alignment of the screen reader content, we need to apply the correct font
	apply_font_info(s.dom_node, s.ctx.configuration.options.font_info)
	s.top, s.left = top, left
	dom.style_set_px(s.dom_node, .Top, top)
	dom.style_set_px(s.dom_node, .Left, left)
	if width >= 0 do dom.style_set_px(s.dom_node, .Width, width) // without wrapping it is negative, which CSS ignores
	dom.style_set_px(s.dom_node, .Height, height)
	dom.style_set_px(s.dom_node, .Line_Height, height)
}

screen_reader_support_set_aria_options :: proc(s: ^Screen_Reader_Support, options: Editor_Aria_Options) {
	if options.active_descendant != "" {
		dom.set_attribute(s.dom_node, "aria-haspopup", "true")
		dom.set_attribute(s.dom_node, "aria-autocomplete", "list")
		dom.set_attribute(s.dom_node, "aria-activedescendant", options.active_descendant)
	} else {
		dom.set_attribute(s.dom_node, "aria-haspopup", "false")
		dom.set_attribute(s.dom_node, "aria-autocomplete", "both")
		dom.remove_attribute(s.dom_node, "aria-activedescendant")
	}
	if options.role != "" do dom.set_attribute(s.dom_node, "role", options.role)
}

screen_reader_support_write_screen_reader_content :: proc(s: ^Screen_Reader_Support) {
	s.content.update_screen_reader_content(s.content.data, s.primary_selection)
}
