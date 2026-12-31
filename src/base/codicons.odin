// Ported from vscode/src/vs/base/common/codiconsUtil.ts (MIT)
// The CODICON_* icons, ALL_CODICONS and CODICON_FONT_CHARACTERS are in codicons_data.odin.
package base

import "core:slice"

// The character of the Codicon font for an icon id without modifier.
codicon_font_character :: proc(id: string) -> (character: rune, ok: bool) #optional_ok {
	i := slice.binary_search_by(
		CODICON_FONT_CHARACTERS[:],
		id,
		proc(e: Codicon_Font_Character, id: string) -> slice.Ordering {return slice.cmp(e.id, id)},
	) or_return
	return CODICON_FONT_CHARACTERS[i].character, true
}
