// Ported from vscode/src/vs/editor/browser/viewParts/minimap/minimapCharRendererFactory.ts (MIT)
// `createSampleData`: `gfx` draws text on the GPU only, except for this sample.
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
	characters: [MINIMAP_CHAR_COUNT]u16
	for &c, i in characters do c = u16(MINIMAP_START_CH_CODE + i) if i < MINIMAP_CHAR_COUNT - 1 else MINIMAP_UNKNOWN_CODE
	WIDTH :: MINIMAP_CHAR_COUNT * MINIMAP_SAMPLED_CHAR_WIDTH
	gfx.font_draw_sample(families[:], MINIMAP_SAMPLED_CHAR_HEIGHT, 700, characters[:], MINIMAP_SAMPLED_CHAR_WIDTH, out, WIDTH, MINIMAP_SAMPLED_CHAR_HEIGHT)
}
