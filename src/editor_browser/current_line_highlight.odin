// Ported from vscode/src/vs/editor/browser/viewParts/currentLineHighlight/currentLineHighlight.ts (MIT)
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// `CurrentLineHighlightOverlay` and `CurrentLineMarginHighlightOverlay`: emphasize the current line, or its margin, with a background
// or a border. End it with dynamic_view_overlay_destroy.
Line_Highlight_Overlay :: struct {
	using overlay:                         Dynamic_View_Overlay,
	in_margin:                             bool,
	render_line_highlight:                 ec.Render_Line_Highlight,
	word_wrap:                             bool,
	content_left:                          f64,
	content_width:                         f64,
	selection_is_empty:                    bool,
	render_line_highlight_only_when_focus: bool,
	focused:                               bool,
	cursor_line_numbers:                   [dynamic]int, // unique sorted view line numbers which have cursors sitting on them
	result:                                Line_Outputs,
}

current_line_highlight_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Line_Highlight_Overlay {return create(ctx, false)}
current_line_margin_highlight_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Line_Highlight_Overlay {return create(ctx, true)}

@(private = "file")
create :: proc(ctx: ^ec.View_Context, in_margin: bool) -> ^Line_Highlight_Overlay {
	o := new(Line_Highlight_Overlay)
	dynamic_view_overlay_init(&o.overlay, o, ctx)
	o.in_margin = in_margin
	o.selection_is_empty = true
	o.cursor_line_numbers = make([dynamic]int)
	append(&o.cursor_line_numbers, 1)
	read_options(o)

	vp_render_after_changes(&o.handler)
	o.on_lines_changed = nil
	o.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		read_options(cast(^Line_Highlight_Overlay)data)
		return true
	}
	o.on_cursor_state_changed = proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
		return read_from_selections(cast(^Line_Highlight_Overlay)data, e.selections)
	}
	o.on_scroll_changed = proc(_: rawptr, e: ec.View_Scroll_Changed_Event) -> bool {return e.scroll_width_changed || e.scroll_top_changed}
	o.on_focus_changed = proc(data: rawptr, e: ec.View_Focus_Changed_Event) -> bool {
		o := cast(^Line_Highlight_Overlay)data
		if !o.render_line_highlight_only_when_focus do return false
		o.focused = e.is_focused
		return true
	}
	o.prepare_render = prepare_render
	o.render = proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html) {
		line_outputs_render(&(cast(^Line_Highlight_Overlay)data).result, start_line_number, line_number, out)
	}
	o.destroy = proc(data: rawptr) {
		o := cast(^Line_Highlight_Overlay)data
		delete(o.cursor_line_numbers)
		line_outputs_destroy(&o.result)
		free(o)
	}
	return o
}

@(private = "file")
read_options :: proc(o: ^Line_Highlight_Overlay) {
	options := o.ctx.configuration.options
	o.render_line_highlight = options.render_line_highlight
	o.render_line_highlight_only_when_focus = options.render_line_highlight_only_when_focus
	o.word_wrap = options.layout_info.is_viewport_wrapping
	o.content_left = f64(options.layout_info.content_left)
	o.content_width = f64(options.layout_info.content_width)
}

@(private = "file")
read_from_selections :: proc(o: ^Line_Highlight_Overlay, selections: []ec.Selection) -> bool {
	line_numbers := make([]int, len(selections), context.temp_allocator)
	selection_is_empty := true
	for s, i in selections {
		line_numbers[i] = s.position_line_number
		if !ec.range_is_empty(s.range) do selection_is_empty = false
	}
	slice.sort(line_numbers)
	line_numbers = slice.unique(line_numbers)

	has_changed := o.selection_is_empty != selection_is_empty
	o.selection_is_empty = selection_is_empty
	if !slice.equal(o.cursor_line_numbers[:], line_numbers) {
		clear(&o.cursor_line_numbers)
		append(&o.cursor_line_numbers, ..line_numbers)
		has_changed = true
	}
	return has_changed
}

@(private = "file")
should_render_in_margin :: proc(o: ^Line_Highlight_Overlay) -> bool {
	return (o.render_line_highlight == .Gutter || o.render_line_highlight == .All) && (!o.render_line_highlight_only_when_focus || o.focused)
}

@(private = "file")
should_render_in_content :: proc(o: ^Line_Highlight_Overlay) -> bool {
	return (o.render_line_highlight == .Line || o.render_line_highlight == .All) &&
		o.selection_is_empty &&
		(!o.render_line_highlight_only_when_focus || o.focused)
}

@(private = "file")
render_one :: proc(o: ^Line_Highlight_Overlay, out: ^Overlay_Html, scroll_width: f64, exact: bool) {
	in_margin := should_render_in_margin(o)
	class: string
	if o.in_margin {
		class = strings.concatenate({
			"current-line",
			" current-line-margin" if in_margin else "",
			" current-line-margin-both" if should_render_in_content(o) else "",
			" current-line-exact-margin" if in_margin && exact else "",
		}, context.temp_allocator)
	} else {
		class = strings.concatenate({"current-line", " current-line-both" if in_margin else "", " current-line-exact" if exact else ""}, context.temp_allocator)
	}
	overlay_html_clear(out)
	overlay_open(out, vp_div_atom(), class)
	overlay_style_px(out, .Width, o.content_left if o.in_margin else max(scroll_width, o.content_width))
	overlay_close(out)
}

@(private = "file")
prepare_render :: proc(data: rawptr, ctx: ^Rendering_Context) {
	o := cast(^Line_Highlight_Overlay)data
	if !o.in_margin && !should_render_in_content(o) {
		line_outputs_reset(&o.result, 0)
		return
	}
	visible_start_line_number, visible_end_line_number := ctx.visible_range.start_line_number, ctx.visible_range.end_line_number
	line_outputs_reset(&o.result, visible_end_line_number - visible_start_line_number + 1)

	if o.word_wrap {
		// do a first pass to render wrapped lines
		for cursor_line_number in o.cursor_line_numbers {
			model_line_number := vp_convert_view_position_to_model_position(o.ctx, {cursor_line_number, 1}).line_number
			max_column := ec.text_model_get_line_max_column(o.ctx.view_model.model, model_line_number)
			first := vp_convert_model_position_to_view_position(o.ctx, {model_line_number, 1}).line_number
			last := vp_convert_model_position_to_view_position(o.ctx, {model_line_number, max_column}).line_number
			for line_number in max(first, visible_start_line_number) ..= min(last, visible_end_line_number) {
				render_one(o, &o.result.lines[line_number - visible_start_line_number], ctx.scroll_width, false)
			}
		}
	}
	// do a second pass to render exact lines
	for line_number in o.cursor_line_numbers {
		if line_number < visible_start_line_number || line_number > visible_end_line_number do continue
		render_one(o, &o.result.lines[line_number - visible_start_line_number], ctx.scroll_width, true)
	}
}

@(init, private = "file")
register :: proc "contextless" () {
	context = runtime.default_context()
	platform.register_theming_participant(nil, proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
		rule :: proc(c: platform.Css_Style_Collector, format: string, args: ..any) {
			c.add_rule(c.data, fmt.tprintf(format, ..args))
		}
		line_highlight, has_line_highlight := platform.color_theme_get_color(theme, ec.EDITOR_LINE_HIGHLIGHT).?
		// Apply active line highlight when editor is focused
		if has_line_highlight {
			css := vp_color_css(line_highlight)
			rule(collector, ".monaco-editor.focused .view-overlays .current-line {{ background-color: %s; }}", css)
			rule(collector, ".monaco-editor.focused .margin-view-overlays .current-line-margin {{ background-color: %s; border: none; }}", css)
		}
		// Apply inactive line highlight when editor is not focused
		if inactive, ok := platform.color_theme_get_color(theme, ec.EDITOR_INACTIVE_LINE_HIGHLIGHT).?; ok {
			css := vp_color_css(inactive)
			rule(collector, ".monaco-editor .view-overlays .current-line {{ background-color: %s; }}", css)
			rule(collector, ".monaco-editor .margin-view-overlays .current-line-margin {{ background-color: %s; border: none; }}", css)
		}
		if has_line_highlight && !base.color_is_transparent(line_highlight) && !platform.color_theme_defines(theme, ec.EDITOR_LINE_HIGHLIGHT_BORDER) do return
		border, ok := platform.color_theme_get_color(theme, ec.EDITOR_LINE_HIGHLIGHT_BORDER).?
		if !ok do return
		css := vp_color_css(border)
		rule(collector, ".monaco-editor .view-overlays .current-line-exact {{ border: 2px solid %s; }}", css)
		rule(collector, ".monaco-editor .margin-view-overlays .current-line-exact-margin {{ border: 2px solid %s; }}", css)
		if platform.is_high_contrast(theme.type) {
			rule(collector, ".monaco-editor .view-overlays .current-line-exact {{ border-width: 1px; }}")
			rule(collector, ".monaco-editor .margin-view-overlays .current-line-exact-margin {{ border-width: 1px; }}")
		}
	})
}
