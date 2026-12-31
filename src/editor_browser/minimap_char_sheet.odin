// Ported from vscode/src/vs/editor/browser/viewParts/minimap/minimapCharSheet.ts (MIT)
package editor_browser

@(private) MINIMAP_START_CH_CODE :: 32 // space
@(private) MINIMAP_END_CH_CODE :: 126 // ~
@(private) MINIMAP_UNKNOWN_CODE :: 65533 // replacement character
@(private) MINIMAP_CHAR_COUNT :: MINIMAP_END_CH_CODE - MINIMAP_START_CH_CODE + 2

@(private) MINIMAP_SAMPLED_CHAR_HEIGHT :: 16
@(private) MINIMAP_SAMPLED_CHAR_WIDTH :: 10

@(private) MINIMAP_BASE_CHAR_HEIGHT :: 2
@(private) MINIMAP_BASE_CHAR_WIDTH :: 1

@(private)
minimap_get_char_index :: proc(ch_code, font_scale: int) -> int {
	c := ch_code - MINIMAP_START_CH_CODE
	if c < 0 || c >= MINIMAP_CHAR_COUNT {
		// for smaller scales, we can get away with using any ASCII character...
		if font_scale <= 2 do return (c + MINIMAP_CHAR_COUNT) %% MINIMAP_CHAR_COUNT
		return MINIMAP_CHAR_COUNT - 1 // unknown symbol
	}
	return c
}
