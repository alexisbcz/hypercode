// Ported from vscode/src/vs/base/browser/fastDomNode.ts (MIT)
// `dom` already skips writes that do not change a style or class, so this only keeps upstream's shape: number arguments are pixels,
// strings are CSS values and "" removes the property.
package base_ui

import "hc:dom"

// A plain value; the node is borrowed.
Fast_Dom_Node :: struct {
	dom_node: ^dom.Element,
}

create_fast_dom_node :: proc(node: ^dom.Element) -> Fast_Dom_Node {return {node}}

fast_dom_node_focus :: proc(n: Fast_Dom_Node) {dom.focus(n.dom_node)}

fast_dom_node_set_max_width_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Max_Width, value)}
fast_dom_node_set_max_width_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Max_Width, value)}
fast_dom_node_set_max_width :: proc {fast_dom_node_set_max_width_px, fast_dom_node_set_max_width_css}
fast_dom_node_set_width_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Width, value)}
fast_dom_node_set_width_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Width, value)}
fast_dom_node_set_width :: proc {fast_dom_node_set_width_px, fast_dom_node_set_width_css}
fast_dom_node_set_height_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Height, value)}
fast_dom_node_set_height_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Height, value)}
fast_dom_node_set_height :: proc {fast_dom_node_set_height_px, fast_dom_node_set_height_css}
fast_dom_node_set_top_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Top, value)}
fast_dom_node_set_top_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Top, value)}
fast_dom_node_set_top :: proc {fast_dom_node_set_top_px, fast_dom_node_set_top_css}
fast_dom_node_set_left_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Left, value)}
fast_dom_node_set_left_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Left, value)}
fast_dom_node_set_left :: proc {fast_dom_node_set_left_px, fast_dom_node_set_left_css}
fast_dom_node_set_bottom_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Bottom, value)}
fast_dom_node_set_bottom_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Bottom, value)}
fast_dom_node_set_bottom :: proc {fast_dom_node_set_bottom_px, fast_dom_node_set_bottom_css}
fast_dom_node_set_right_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Right, value)}
fast_dom_node_set_right_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Right, value)}
fast_dom_node_set_right :: proc {fast_dom_node_set_right_px, fast_dom_node_set_right_css}
fast_dom_node_set_padding_top_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Padding_Top, value)}
fast_dom_node_set_padding_top_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Padding_Top, value)}
fast_dom_node_set_padding_top :: proc {fast_dom_node_set_padding_top_px, fast_dom_node_set_padding_top_css}
fast_dom_node_set_padding_left_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Padding_Left, value)}
fast_dom_node_set_padding_left_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Padding_Left, value)}
fast_dom_node_set_padding_left :: proc {fast_dom_node_set_padding_left_px, fast_dom_node_set_padding_left_css}
fast_dom_node_set_padding_bottom_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Padding_Bottom, value)}
fast_dom_node_set_padding_bottom_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Padding_Bottom, value)}
fast_dom_node_set_padding_bottom :: proc {fast_dom_node_set_padding_bottom_px, fast_dom_node_set_padding_bottom_css}
fast_dom_node_set_padding_right_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Padding_Right, value)}
fast_dom_node_set_padding_right_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Padding_Right, value)}
fast_dom_node_set_padding_right :: proc {fast_dom_node_set_padding_right_px, fast_dom_node_set_padding_right_css}
fast_dom_node_set_font_size_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Font_Size, value)}
fast_dom_node_set_font_size_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Font_Size, value)}
fast_dom_node_set_font_size :: proc {fast_dom_node_set_font_size_px, fast_dom_node_set_font_size_css}
fast_dom_node_set_line_height_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Line_Height, value)}
fast_dom_node_set_line_height_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Line_Height, value)}
fast_dom_node_set_line_height :: proc {fast_dom_node_set_line_height_px, fast_dom_node_set_line_height_css}
fast_dom_node_set_letter_spacing_px :: proc(n: Fast_Dom_Node, value: f64) {dom.style_set_px(n.dom_node, .Letter_Spacing, value)}
fast_dom_node_set_letter_spacing_css :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Letter_Spacing, value)}
fast_dom_node_set_letter_spacing :: proc {fast_dom_node_set_letter_spacing_px, fast_dom_node_set_letter_spacing_css}

fast_dom_node_set_font_family :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Font_Family, value)}
fast_dom_node_set_font_weight :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Font_Weight, value)}
fast_dom_node_set_font_style :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Font_Style, value)}
fast_dom_node_set_font_feature_settings :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Font_Feature_Settings, value)}
fast_dom_node_set_font_variation_settings :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Font_Variation_Settings, value)}
fast_dom_node_set_display :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Display, value)}
fast_dom_node_set_position :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Position, value)}
fast_dom_node_set_visibility :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Visibility, value)}
fast_dom_node_set_color :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Color, value)}
fast_dom_node_set_background_color :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Background_Color, value)}
fast_dom_node_set_box_shadow :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Box_Shadow, value)}
fast_dom_node_set_contain :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Contain, value)}
fast_dom_node_set_text_decoration :: proc(n: Fast_Dom_Node, value: string) {dom.style_set(n.dom_node, .Text_Decoration, value)}

fast_dom_node_set_layer_hinting :: proc(n: Fast_Dom_Node, layer_hint: bool) {
	dom.style_set(n.dom_node, .Transform, "translate3d(0px, 0px, 0px)" if layer_hint else "")
}

fast_dom_node_set_class_name :: proc(n: Fast_Dom_Node, class_name: string) {dom.set_class_name(n.dom_node, class_name)}
fast_dom_node_toggle_class_name :: proc(n: Fast_Dom_Node, class_name: string, should_have_it: Maybe(bool) = nil) {
	dom.toggle_class(n.dom_node, class_name, should_have_it)
}
fast_dom_node_set_attribute :: proc(n: Fast_Dom_Node, name, value: string) {dom.set_attribute(n.dom_node, name, value)}
fast_dom_node_remove_attribute :: proc(n: Fast_Dom_Node, name: string) {dom.remove_attribute(n.dom_node, name)}
fast_dom_node_append_child :: proc(n, child: Fast_Dom_Node) {dom.append_child(n.dom_node, child.dom_node)}
// The caller owns the child afterwards.
fast_dom_node_remove_child :: proc(n, child: Fast_Dom_Node) {dom.remove_child(n.dom_node, child.dom_node)}
