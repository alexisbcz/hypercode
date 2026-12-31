// Ported from vscode/src/vs/editor/common/viewLayout/linePart.ts (MIT)
package editor_common

Line_Part_Metadata_Flag :: enum u8 {
	Is_Whitespace,
	Pseudo_Before,
	Pseudo_After,
}
Line_Part_Metadata :: bit_set[Line_Part_Metadata_Flag;u8]

// Upstream's `type` string holds the token classes followed by decoration classes. Here the token classes stay in their
// encoded form (`token_metadata`, valid when `has_token`), and `class_name` holds only the remaining, space separated classes.
Line_Part :: struct {
	end_index:      int, // last char index of this token (not inclusive)
	class_name:     string, // borrowed
	token_metadata: u32,
	metadata:       Line_Part_Metadata,
	has_token:      bool,
	contains_rtl:   bool,
}

line_part_is_whitespace :: proc(p: Line_Part) -> bool {return .Is_Whitespace in p.metadata}
line_part_is_pseudo_after :: proc(p: Line_Part) -> bool {return .Pseudo_After in p.metadata}

line_part_same_type :: proc(a, b: Line_Part) -> bool {
	return a.has_token == b.has_token && (!a.has_token || a.token_metadata == b.token_metadata) && a.class_name == b.class_name
}
