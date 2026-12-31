// Ported from vscode/src/vs/editor/browser/viewParts/viewLines/viewLineOptions.ts (MIT)
package editor_browser

import "core:strings"
import ec "hc:editor_common"
import "hc:platform"

View_Line_Options :: struct {
	theme_type:                         platform.Color_Scheme,
	render_whitespace:                  ec.Render_Whitespace,
	experimental_whitespace_rendering:  ec.Experimental_Whitespace_Rendering,
	render_control_characters:          bool,
	space_width:                        f64,
	middot_width:                       f64,
	wsmiddot_width:                     f64,
	use_monospace_optimizations:        bool,
	can_use_halfwidth_rightwards_arrow: bool,
	line_height:                        f64,
	stop_rendering_line_after:          int,
	font_ligatures:                     string,
	vertical_scrollbar_size:            int,
	use_two_cell_fullwidth_characters:  bool,
}

// `font_ligatures` is borrowed from the configuration.
view_line_options_create :: proc(config: ^ec.Editor_Configuration, theme_type: platform.Color_Scheme) -> View_Line_Options {
	options := config.options
	font_info := &options.font_info
	return {
		theme_type = theme_type,
		render_whitespace = options.render_whitespace,
		experimental_whitespace_rendering = options.experimental_whitespace_rendering,
		render_control_characters = options.render_control_characters,
		space_width = font_info.space_width,
		middot_width = font_info.middot_width,
		wsmiddot_width = font_info.wsmiddot_width,
		use_monospace_optimizations = font_info.is_monospace && !options.disable_monospace_optimizations,
		can_use_halfwidth_rightwards_arrow = font_info.can_use_halfwidth_rightwards_arrow,
		line_height = options.line_height,
		stop_rendering_line_after = options.stop_rendering_line_after,
		font_ligatures = options.font_ligatures,
		vertical_scrollbar_size = options.scrollbar.vertical_scrollbar_size,
		use_two_cell_fullwidth_characters = options.effective_fullwidth_character_width == .Two_Cells,
	}
}

// Replaces `o` by a copy of `new` that owns its string.
view_line_options_assign :: proc(o: ^View_Line_Options, new: View_Line_Options) {
	old := o.font_ligatures
	o^ = new
	o.font_ligatures = strings.clone(new.font_ligatures)
	delete(old)
}
