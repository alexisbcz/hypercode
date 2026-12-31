// Ported from vscode/src/vs/editor/browser/viewParts/viewCursors/viewCursor.ts (MIT)
package editor_browser

import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

View_Cursor_Render_Data :: struct {
	dom_node:     ^dom.Element, // borrowed from the cursor
	position:     ec.Position,
	content_left: f64,
	width:        f64,
	height:       f64,
}

Cursor_Plurality :: enum u8 {
	Single,
	Multi_Primary,
	Multi_Secondary,
}

@(private = "file")
Render_Data :: struct {
	top, left, padding_left, width, height: f64,
	text_content:                           string16, // in the memory of the frame
	presentation:                           ec.Token_Presentation, // `textContentClassName`
}

View_Cursor :: struct {
	ctx:                               ^ec.View_Context,
	dom_node:                          ^dom.Element, // owned until it is destroyed with the cursor
	cursor_style:                      ec.Text_Editor_Cursor_Style,
	line_cursor_width:                 f64,
	line_cursor_height:                f64,
	typical_halfwidth_character_width: f64,
	is_visible:                        bool,
	position:                          ec.Position,
	plurality:                         Cursor_Plurality,
	last_rendered_content:             [dynamic]u16,
	render_data:                       Maybe(Render_Data),
}

// Owned by the caller; end it with view_cursor_destroy.
view_cursor_create :: proc(ctx: ^ec.View_Context, doc: ^dom.Document, plurality: Cursor_Plurality) -> ^View_Cursor {
	c := new(View_Cursor)
	c.ctx, c.is_visible, c.position, c.plurality = ctx, true, {1, 1}, plurality
	c.last_rendered_content.allocator = context.allocator
	c.dom_node = dom.create_element(doc, "div")
	dom.set_class_name(c.dom_node, "cursor " + ui.MOUSE_CURSOR_TEXT_CSS_CLASS_NAME)
	dom.style_set_px(c.dom_node, .Height, ec.view_layout_get_line_height_for_line_number(ctx.view_layout, 1))
	dom.style_set_px(c.dom_node, .Top, 0)
	dom.style_set_px(c.dom_node, .Left, 0)
	dom.style_set(c.dom_node, .Display, "none")
	view_cursor_on_configuration_changed(c)
	return c
}

// Also destroys its node.
view_cursor_destroy :: proc(c: ^View_Cursor) {
	dom.destroy(c.dom_node)
	delete(c.last_rendered_content)
	free(c)
}

view_cursor_set_plurality :: proc(c: ^View_Cursor, plurality: Cursor_Plurality) {c.plurality = plurality}

view_cursor_show :: proc(c: ^View_Cursor) {
	if c.is_visible do return
	dom.style_set(c.dom_node, .Visibility, "inherit")
	c.is_visible = true
}

view_cursor_hide :: proc(c: ^View_Cursor) {
	if !c.is_visible do return
	dom.style_set(c.dom_node, .Visibility, "hidden")
	c.is_visible = false
}

view_cursor_on_configuration_changed :: proc(c: ^View_Cursor) {
	options := c.ctx.configuration.options
	c.cursor_style = options.effective_cursor_style
	c.typical_halfwidth_character_width = options.font_info.typical_halfwidth_character_width
	c.line_cursor_width = min(f64(options.cursor_width), c.typical_halfwidth_character_width)
	c.line_cursor_height = f64(options.cursor_height)
	apply_font_info(c.dom_node, options.font_info)
}

view_cursor_on_cursor_position_changed :: proc(c: ^View_Cursor, position: ec.Position, pause_animation: bool) {
	if pause_animation do dom.style_set(c.dom_node, .Transition_Property, "none")
	else do dom.style_remove(c.dom_node, .Transition_Property)
	c.position = position
}

// If the position is inside a grapheme, the position where the grapheme starts. Also the grapheme there.
@(private = "file")
get_grapheme_aware_position :: proc(c: ^View_Cursor) -> (position: ec.Position, grapheme: string16) {
	content := ec.view_model_get_line_content(c.ctx.view_model, c.position.line_number, context.temp_allocator)
	start, end := base.get_char_containing_offset(content, c.position.column - 1)
	return {c.position.line_number, start + 1}, content[min(start, len(content)):min(end, len(content))]
}

@(private = "file")
get_token_presentation :: proc(c: ^View_Cursor, position: ec.Position) -> ec.Token_Presentation {
	data := ec.view_model_get_view_line_data(c.ctx.view_model, position.line_number, context.temp_allocator)
	index := ec.view_line_tokens_find_token_index_at_offset(data.tokens, position.column - 1)
	return ec.view_line_tokens_get_presentation(data.tokens, index)
}

@(private = "file")
prepare :: proc(c: ^View_Cursor, ctx: ^Rendering_Context) -> Maybe(Render_Data) {
	r: Render_Data
	position, next_grapheme := get_grapheme_aware_position(c)
	line_height := ec.view_layout_get_line_height_for_line_number(c.ctx.view_layout, position.line_number)
	top := rendering_context_get_vertical_offset_for_line_number(ctx, position.line_number) - ctx.big_numbers_delta

	if c.cursor_style == .Line || c.cursor_style == .Line_Thin {
		visible_range, ok := rendering_context_visible_range_for_position(ctx, position).?
		if !ok || visible_range.outside_rendered_line do return nil

		// 0 means that the cursor takes the full line height
		r.height = line_height if c.line_cursor_height == 0 else min(line_height, c.line_cursor_height)
		if c.cursor_style == .Line {
			r.width = ui.compute_screen_aware_size(c.dom_node.doc, c.line_cursor_width if c.line_cursor_width > 0 else 2)
			if r.width > 2 {
				r.text_content = next_grapheme
				r.presentation = get_token_presentation(c, position)
			}
		} else {
			r.width = ui.compute_screen_aware_size(c.dom_node.doc, 1)
		}
		r.left = visible_range.left
		if r.width >= 2 && r.left >= 1 {
			// shift the cursor a bit between the characters
			r.padding_left = 1
			r.left -= 1
		}
		r.top = top + (line_height - r.height) / 2
		return r
	}

	ranges := rendering_context_lines_visible_ranges_for_range(
		ctx,
		{position.line_number, position.column, position.line_number, position.column + len(next_grapheme)},
		false,
	)
	if len(ranges) == 0 || ranges[0].outside_rendered_line || len(ranges[0].ranges) == 0 do return nil

	range := ranges[0].ranges[0]
	r.left = range.left
	r.width = c.typical_halfwidth_character_width if next_grapheme == "\t" || range.width < 1 else range.width
	if c.cursor_style == .Block {
		r.text_content = next_grapheme
		r.presentation = get_token_presentation(c, position)
	}
	r.top, r.height = top, line_height
	// Underline might interfere with clicking
	if c.cursor_style == .Underline || c.cursor_style == .Underline_Thin {
		r.top += line_height - 2
		r.height = 2
	}
	return r
}

view_cursor_prepare_render :: proc(c: ^View_Cursor, ctx: ^Rendering_Context) {c.render_data = prepare(c, ctx)}

// nil: outside the viewport.
view_cursor_render :: proc(c: ^View_Cursor) -> Maybe(View_Cursor_Render_Data) {
	r, ok := c.render_data.?
	c.render_data = nil // its text belongs to this frame
	if !ok {
		dom.style_set(c.dom_node, .Display, "none")
		return nil
	}

	if string16(c.last_rendered_content[:]) != r.text_content {
		clear(&c.last_rendered_content)
		append(&c.last_rendered_content, ..base.text_units(r.text_content))
		dom.set_text(c.dom_node, r.text_content)
	}

	class := "cursor " + ui.MOUSE_CURSOR_TEXT_CSS_CLASS_NAME
	switch c.plurality {
	case .Single:
	case .Multi_Primary: class = "cursor cursor-primary " + ui.MOUSE_CURSOR_TEXT_CSS_CLASS_NAME
	case .Multi_Secondary: class = "cursor cursor-secondary " + ui.MOUSE_CURSOR_TEXT_CSS_CLASS_NAME
	}
	dom.set_class_name(c.dom_node, class)

	// The token classes. The colour of the text comes from the cursor.
	if r.presentation.italic do dom.style_set(c.dom_node, .Font_Style, "italic")
	else do dom.style_remove(c.dom_node, .Font_Style)
	if r.presentation.bold do dom.style_set(c.dom_node, .Font_Weight, "bold")
	else do dom.style_set(c.dom_node, .Font_Weight, c.ctx.configuration.options.font_info.font_weight)
	if r.presentation.underline || r.presentation.strikethrough {
		line := strings.concatenate(
			{"underline " if r.presentation.underline else "", "line-through" if r.presentation.strikethrough else ""},
			context.temp_allocator,
		)
		dom.style_set(c.dom_node, .Text_Decoration, line)
	} else {
		dom.style_remove(c.dom_node, .Text_Decoration)
	}

	dom.style_set(c.dom_node, .Display, "block")
	dom.style_set_px(c.dom_node, .Top, r.top)
	dom.style_set_px(c.dom_node, .Left, r.left)
	dom.style_set_px(c.dom_node, .Padding_Left, r.padding_left)
	dom.style_set_px(c.dom_node, .Width, r.width)
	dom.style_set_px(c.dom_node, .Line_Height, r.height)
	dom.style_set_px(c.dom_node, .Height, r.height)
	return View_Cursor_Render_Data{c.dom_node, c.position, r.left, 2, r.height}
}
