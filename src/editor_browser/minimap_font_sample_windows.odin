// Ported from vscode/src/vs/editor/browser/viewParts/minimap/minimapCharRendererFactory.ts (MIT)
// `createSampleData`: `gfx` draws text on the GPU only, except for gfx.text_mask.
package editor_browser

import "core:strings"
import "hc:gfx"

// Draws every minimap character in bold, 16px, vertically centred, as white coverage. `out` is zeroed, one byte per pixel.
@(private)
minimap_os_sample_font :: proc(font_family: string, out: []u8) {
	families := make([dynamic]string, context.temp_allocator)
	rest := font_family
	for part in strings.split_iterator(&rest, ",") {
		if name := strings.trim(part, " \t\"'"); name != "" do append(&families, name)
	}
	append(&families, "monospace")
	font := gfx.font_get({families = families[:], size = MINIMAP_SAMPLED_CHAR_HEIGHT, weight = 700})

	// textBaseline = 'middle': the middle of the em square is on the middle line
	metrics := gfx.font_metrics(font)
	baseline := MINIMAP_SAMPLED_CHAR_HEIGHT / 2 + (metrics.ascent - metrics.descent) / 2
	WIDTH :: MINIMAP_CHAR_COUNT * MINIMAP_SAMPLED_CHAR_WIDTH
	for i in 0 ..< MINIMAP_CHAR_COUNT {
		character := [1]u16{u16(MINIMAP_START_CH_CODE + i) if i < MINIMAP_CHAR_COUNT - 1 else MINIMAP_UNKNOWN_CODE}
		run := gfx.shape(font, transmute(string16)character[:], context.temp_allocator) // one by one: no ligatures
		gfx.text_mask(run, 1, {f32(i * MINIMAP_SAMPLED_CHAR_WIDTH), baseline}, out, WIDTH, MINIMAP_SAMPLED_CHAR_HEIGHT)
	}
}
