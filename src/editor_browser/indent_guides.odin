// Ported from vscode/src/vs/editor/browser/viewParts/indentGuides/indentGuides.ts (MIT)
package editor_browser

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import "hc:platform"

// Vertical lines that help identify the indentation level of the code, and lines between brackets. End it with
// dynamic_view_overlay_destroy.
Indent_Guides_Overlay :: struct {
	using overlay:              Dynamic_View_Overlay,
	primary_position:           Maybe(ec.Position),
	space_width:                f64,
	max_indent_left:            f64,
	bracket_pair_guide_options: ec.Internal_Guides_Options,
	result:                     Line_Outputs,
}

indent_guides_overlay_create :: proc(ctx: ^ec.View_Context) -> ^Indent_Guides_Overlay {
	o := new(Indent_Guides_Overlay)
	dynamic_view_overlay_init(&o.overlay, o, ctx)
	read_options(o)
	vp_render_after_changes(&o.handler)
	o.on_configuration_changed = proc(data: rawptr, _: ec.View_Configuration_Changed_Event) -> bool {
		read_options(cast(^Indent_Guides_Overlay)data)
		return true
	}
	o.on_cursor_state_changed = proc(data: rawptr, e: ec.View_Cursor_State_Changed_Event) -> bool {
		o := cast(^Indent_Guides_Overlay)data
		new_position := ec.selection_get_position(e.selections[0])
		if o.primary_position == new_position do return false
		o.primary_position = new_position
		return true
	}
	o.on_decorations_changed = vp_render_after_decorations_changed // true for inline decorations
	o.on_language_configuration_changed = proc(_: rawptr, _: ec.View_Language_Configuration_Event) -> bool {return true}
	o.prepare_render = prepare_render
	o.render = proc(data: rawptr, start_line_number, line_number: int, out: ^Overlay_Html) {
		line_outputs_render(&(cast(^Indent_Guides_Overlay)data).result, start_line_number, line_number, out)
	}
	o.destroy = proc(data: rawptr) {
		o := cast(^Indent_Guides_Overlay)data
		line_outputs_destroy(&o.result)
		free(o)
	}
	return o
}

@(private = "file")
read_options :: proc(o: ^Indent_Guides_Overlay) {
	options := o.ctx.configuration.options
	wrapping_column := options.wrapping_info.wrapping_column
	o.space_width = options.font_info.space_width
	o.max_indent_left = -1 if wrapping_column == -1 else f64(wrapping_column) * options.font_info.typical_halfwidth_character_width
	o.bracket_pair_guide_options = options.guides
}

@(private = "file")
prepare_render :: proc(data: rawptr, ctx: ^Rendering_Context) {
	o := cast(^Indent_Guides_Overlay)data
	if !o.bracket_pair_guide_options.indentation && o.bracket_pair_guide_options.bracket_pairs == .False {
		line_outputs_reset(&o.result, 0)
		return
	}
	left_of :: proc(ctx: ^Rendering_Context, line_number, column: int) -> (left: f64, ok: bool) {
		p := rendering_context_visible_range_for_position(ctx, {line_number, column}).? or_return
		return p.left, true
	}

	visible_start_line_number, visible_end_line_number := ctx.visible_range.start_line_number, ctx.visible_range.end_line_number
	line_outputs_reset(&o.result, visible_end_line_number - visible_start_line_number + 1)
	indents := get_guides_by_line(o, visible_start_line_number, min(visible_end_line_number + 1, ec.view_model_get_line_count(o.ctx.view_model)))

	for line_number in visible_start_line_number ..= visible_end_line_number {
		index := line_number - visible_start_line_number
		if index >= len(indents) || len(indents[index]) == 0 do continue
		out := &o.result.lines[index]
		left_offset, _ := left_of(ctx, line_number, 1)
		for guide in indents[index] {
			left: f64
			if guide.column == -1 {
				left = left_offset + f64(guide.visible_column - 1) * o.space_width
			} else {
				ok: bool
				if left, ok = left_of(ctx, line_number, guide.column); !ok do continue
			}
			if left > ctx.scroll_width || (o.max_indent_left > 0 && left > o.max_indent_left) do break

			class_name := " vertical"
			width := o.space_width
			if h, is_horizontal := guide.horizontal_line.?; is_horizontal {
				class_name = " horizontal-top" if h.top else " horizontal-bottom"
				if right, ok := left_of(ctx, line_number, h.end_column); ok do width = right - left
			}
			overlay_open(out, vp_div_atom(), strings.concatenate({"core-guide ", guide.class_name, class_name}, context.temp_allocator))
			overlay_style_px(out, .Left, left)
			overlay_style_px(out, .Width, width)
			overlay_close(out)
		}
	}
}

// In the temporary allocator.
@(private = "file")
get_guides_by_line :: proc(o: ^Indent_Guides_Overlay, visible_start_line_number, visible_end_line_number: int) -> [][]ec.Indent_Guide {
	vm := o.ctx.view_model
	options := o.bracket_pair_guide_options
	bracket_guides: [][]ec.Indent_Guide
	if options.bracket_pairs != .False {
		horizontal_guides := ec.Horizontal_Guides_State.Disabled
		switch options.bracket_pairs_horizontal {
		case .True: horizontal_guides = .Enabled
		case .Active: horizontal_guides = .Enabled_For_Active
		case .False:
		}
		bracket_guides = ec.view_model_get_bracket_guides_in_range_by_line(
			vm,
			visible_start_line_number,
			visible_end_line_number,
			o.primary_position,
			{
				highlight_active = options.highlight_active_bracket_pair,
				horizontal_guides = horizontal_guides,
				include_inactive = options.bracket_pairs == .True,
			},
			context.temp_allocator,
		)
	}
	indent_guides: []int
	if options.indentation do indent_guides = ec.view_model_get_lines_indent_guides(vm, visible_start_line_number, visible_end_line_number, context.temp_allocator)

	active: ec.Active_Indent_Guide_Info
	if position, ok := o.primary_position.?; ok && options.highlight_active_indentation != .False {
		active = ec.view_model_get_active_indent_guide(vm, position.line_number, visible_start_line_number, visible_end_line_number)
	}
	indent_size := ec.text_model_get_options(vm.model).indent_size

	result := make([][]ec.Indent_Guide, max(0, visible_end_line_number - visible_start_line_number + 1), context.temp_allocator)
	for &line_result, index in result {
		line_number := visible_start_line_number + index
		line_guides := make([dynamic]ec.Indent_Guide, context.temp_allocator)
		bracket_guides_in_line: []ec.Indent_Guide
		if index < len(bracket_guides) do bracket_guides_in_line = bracket_guides[index]
		rest := bracket_guides_in_line
		count := indent_guides[index] if index < len(indent_guides) else 0

		for indent_level in 1 ..= count {
			indent_guide := (indent_level - 1) * indent_size + 1
			// Disable active indent guide if there are bracket guides.
			is_active :=
				(options.highlight_active_indentation == .Always || len(bracket_guides_in_line) == 0) &&
				active.start_line_number <= line_number &&
				line_number <= active.end_line_number &&
				indent_level == active.indent
			for len(rest) > 0 && rest[0].visible_column < indent_guide {
				append(&line_guides, rest[0])
				rest = rest[1:]
			}
			if len(rest) == 0 || rest[0].visible_column != indent_guide || rest[0].horizontal_line != nil {
				class_name := fmt.tprintf("core-guide-indent lvl-%d%s", (indent_level - 1) % 30, " indent-active" if is_active else "")
				append(&line_guides, ec.indent_guide_create(indent_guide, -1, class_name, nil, -1, -1))
			}
		}
		append(&line_guides, ..rest)
		line_result = line_guides[:]
	}
	return result
}

@(init, private = "file")
register :: proc "contextless" () {
	context = runtime.default_context()
	platform.register_theming_participant(nil, add_theme_rules)
}

@(private = "file")
add_theme_rules :: proc(_: rawptr, theme: ^platform.Color_Theme, collector: platform.Css_Style_Collector) {
	Colors :: struct {
		normal, active: base.Color,
	}
	rule :: proc(c: platform.Css_Style_Collector, format: string, args: ..any) {
		c.add_rule(c.data, fmt.tprintf(format, ..args))
	}
	// A transparent colour counts as not given.
	get :: proc(theme: ^platform.Color_Theme, id: platform.Color_Identifier) -> (color: base.Color, ok: bool) {
		color = platform.color_theme_get_color(theme, id).? or_return
		return color, !base.color_is_transparent(color)
	}

	bracket_colors := [?][3]platform.Color_Identifier {
		{ec.EDITOR_BRACKET_HIGHLIGHTING_FOREGROUND1, ec.EDITOR_BRACKET_PAIR_GUIDE_BACKGROUND1, ec.EDITOR_BRACKET_PAIR_GUIDE_ACTIVE_BACKGROUND1},
		{ec.EDITOR_BRACKET_HIGHLIGHTING_FOREGROUND2, ec.EDITOR_BRACKET_PAIR_GUIDE_BACKGROUND2, ec.EDITOR_BRACKET_PAIR_GUIDE_ACTIVE_BACKGROUND2},
		{ec.EDITOR_BRACKET_HIGHLIGHTING_FOREGROUND3, ec.EDITOR_BRACKET_PAIR_GUIDE_BACKGROUND3, ec.EDITOR_BRACKET_PAIR_GUIDE_ACTIVE_BACKGROUND3},
		{ec.EDITOR_BRACKET_HIGHLIGHTING_FOREGROUND4, ec.EDITOR_BRACKET_PAIR_GUIDE_BACKGROUND4, ec.EDITOR_BRACKET_PAIR_GUIDE_ACTIVE_BACKGROUND4},
		{ec.EDITOR_BRACKET_HIGHLIGHTING_FOREGROUND5, ec.EDITOR_BRACKET_PAIR_GUIDE_BACKGROUND5, ec.EDITOR_BRACKET_PAIR_GUIDE_ACTIVE_BACKGROUND5},
		{ec.EDITOR_BRACKET_HIGHLIGHTING_FOREGROUND6, ec.EDITOR_BRACKET_PAIR_GUIDE_BACKGROUND6, ec.EDITOR_BRACKET_PAIR_GUIDE_ACTIVE_BACKGROUND6},
	}
	color_values := make([dynamic]Colors, context.temp_allocator)
	for ids in bracket_colors {
		bracket, has_bracket := get(theme, ids[0])
		normal, has_normal := get(theme, ids[1])
		if !has_normal && has_bracket {
			normal = base.color_transparent(bracket, 0.3)
			has_normal = !base.color_is_transparent(normal)
		}
		active, has_active := get(theme, ids[2])
		if !has_active do active, has_active = bracket, has_bracket
		if has_normal && has_active do append(&color_values, Colors{normal, active})
	}

	indent_colors := [?][2]platform.Color_Identifier {
		{ec.EDITOR_INDENT_GUIDE1, ec.EDITOR_ACTIVE_INDENT_GUIDE1},
		{ec.EDITOR_INDENT_GUIDE2, ec.EDITOR_ACTIVE_INDENT_GUIDE2},
		{ec.EDITOR_INDENT_GUIDE3, ec.EDITOR_ACTIVE_INDENT_GUIDE3},
		{ec.EDITOR_INDENT_GUIDE4, ec.EDITOR_ACTIVE_INDENT_GUIDE4},
		{ec.EDITOR_INDENT_GUIDE5, ec.EDITOR_ACTIVE_INDENT_GUIDE5},
		{ec.EDITOR_INDENT_GUIDE6, ec.EDITOR_ACTIVE_INDENT_GUIDE6},
	}
	indent_color_values := make([dynamic]Colors, context.temp_allocator)
	for ids in indent_colors {
		normal, has_normal := get(theme, ids[0])
		active, has_active := get(theme, ids[1])
		if has_normal && has_active do append(&indent_color_values, Colors{normal, active})
	}

	if len(color_values) > 0 {
		for level in 0 ..< 30 {
			c := color_values[level % len(color_values)]
			class, _ := strings.replace_all(ec.bracket_pair_guides_class_name(level), " ", ".", context.temp_allocator)
			rule(collector, ".monaco-editor .%s {{ --guide-color: %s; --guide-color-active: %s; }}", class, vp_color_css(c.normal), vp_color_css(c.active))
		}
		ACTIVE :: ec.BRACKET_PAIR_GUIDES_ACTIVE_CLASS_NAME
		rule(collector, ".monaco-editor .vertical {{ box-shadow: 1px 0 0 0 var(--guide-color) inset; }}")
		rule(collector, ".monaco-editor .horizontal-top {{ border-top: 1px solid var(--guide-color); }}")
		rule(collector, ".monaco-editor .horizontal-bottom {{ border-bottom: 1px solid var(--guide-color); }}")
		rule(collector, ".monaco-editor .vertical.%s {{ box-shadow: 1px 0 0 0 var(--guide-color-active) inset; }}", ACTIVE)
		rule(collector, ".monaco-editor .horizontal-top.%s {{ border-top: 1px solid var(--guide-color-active); }}", ACTIVE)
		rule(collector, ".monaco-editor .horizontal-bottom.%s {{ border-bottom: 1px solid var(--guide-color-active); }}", ACTIVE)
	}
	if len(indent_color_values) > 0 {
		for level in 0 ..< 30 {
			c := indent_color_values[level % len(indent_color_values)]
			rule(
				collector,
				".monaco-editor .lines-content .core-guide-indent.lvl-%d {{ --indent-color: %s; --indent-color-active: %s; }}",
				level,
				vp_color_css(c.normal),
				vp_color_css(c.active),
			)
		}
		rule(collector, ".monaco-editor .lines-content .core-guide-indent {{ box-shadow: 1px 0 0 0 var(--indent-color) inset; }}")
		rule(collector, ".monaco-editor .lines-content .core-guide-indent.indent-active {{ box-shadow: 1px 0 0 0 var(--indent-color-active) inset; }}")
	}
}
