// Ported from vscode/src/vs/editor/common/model/decorationProvider.ts (MIT)
//
// The interface `DecorationProvider` has one implementation left, colorized_bracket_pairs_decoration_provider.odin, which the
// model calls directly.
package editor_common

// Two of these with the same owner, decoration and line are the same.
Line_Height_Changing_Decoration :: struct {
	owner_id:      int,
	decoration_id: string,
	line_number:   int,
	line_height:   Maybe(f64), // nil: the custom line height is gone
}

Line_Font_Changing_Decoration :: struct {
	owner_id:      int,
	decoration_id: string,
	line_number:   int,
}
