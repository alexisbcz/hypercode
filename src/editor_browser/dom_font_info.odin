// Ported from vscode/src/vs/editor/browser/config/domFontInfo.ts (MIT)
package editor_browser

import "hc:dom"
import ec "hc:editor_common"

apply_font_info :: proc(node: ^dom.Element, font_info: ec.Bare_Font_Info) {
	info := font_info
	dom.style_set(node, .Font_Family, ec.bare_font_info_get_massaged_font_family(&info, context.temp_allocator))
	dom.style_set(node, .Font_Weight, info.font_weight)
	dom.style_set_px(node, .Font_Size, info.font_size)
	dom.style_set(node, .Font_Feature_Settings, info.font_feature_settings)
	dom.style_set(node, .Font_Variation_Settings, info.font_variation_settings)
	dom.style_set_px(node, .Line_Height, f64(info.line_height))
	dom.style_set_px(node, .Letter_Spacing, info.letter_spacing)
}
