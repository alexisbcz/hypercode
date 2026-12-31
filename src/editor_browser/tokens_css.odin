// Ported from vscode/src/vs/editor/common/languages/supports/tokenization.ts (generateTokensCSSForColorMap) (MIT)
//
// Upstream's theme services write these rules. Here the view lines do, because they are the ones that use the classes `mtk<N>`: one
// global sheet that follows the colour map of the tokenization registry. It is made by the first editor and stays.
package editor_browser

import "core:fmt"
import "core:strings"
import "hc:base"
import ui "hc:base_ui"
import "hc:dom"
import ec "hc:editor_common"

generate_tokens_css_for_color_map :: proc(color_map: []base.Color, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for color, i in color_map do if i > 0 do fmt.sbprintf(&b, ".mtk%d {{ color: %s; }}\n", i, vp_color_css(color))
	strings.write_string(&b, `.mtki { font-style: italic; }
.mtkb { font-weight: bold; }
.mtku { text-decoration: underline; text-underline-position: under; }
.mtks { text-decoration: line-through; }
.mtks.mtku { text-decoration: underline line-through; text-underline-position: under; }
`)
	return strings.to_string(b)
}

@(private = "file")
sheet: ^dom.Sheet

@(private)
tokens_css_ensure :: proc() {
	if sheet != nil do return
	r := &ec.tokenization_registry
	sheet = ui.create_style_sheet(css = generate_tokens_css_for_color_map(ec.tokenization_registry_get_color_map(r)))
	_ = base.subscribe(&r.on_did_change, nil, proc(_: rawptr, e: ec.Tokenization_Support_Changed_Event) {
		if !e.changed_color_map do return
		color_map := ec.tokenization_registry_get_color_map(&ec.tokenization_registry)
		dom.sheet_set_text(sheet, generate_tokens_css_for_color_map(color_map))
	})
}
