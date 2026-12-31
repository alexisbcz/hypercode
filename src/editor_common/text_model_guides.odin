// Ported from vscode/src/vs/editor/common/textModelGuides.ts (MIT)
// `IGuidesTextModelPart` is `^Guides_Text_Model_Part` (guides_text_model_part.odin).
package editor_common

Active_Indent_Guide_Info :: struct {
	start_line_number: int,
	end_line_number:   int,
	indent:            int,
}

Horizontal_Guides_State :: enum u8 {
	Disabled,
	Enabled_For_Active,
	Enabled,
}

Bracket_Guide_Options :: struct {
	include_inactive:  bool,
	horizontal_guides: Horizontal_Guides_State,
	highlight_active:  bool,
}

// Build it with indent_guide_create. -1 = not given.
Indent_Guide :: struct {
	visible_column:                            int,
	column:                                    int,
	class_name:                                string,
	horizontal_line:                           Maybe(Indent_Guide_Horizontal_Line), // nil = vertical
	for_wrapped_lines_after_column:            int, // only for wrapped lines after this column
	for_wrapped_lines_before_or_at_column:     int,
}

Indent_Guide_Horizontal_Line :: struct {
	top:        bool,
	end_column: int,
}

// Exactly one of `visible_column` and `column` must be -1.
indent_guide_create :: proc(
	visible_column, column: int,
	class_name: string,
	horizontal_line: Maybe(Indent_Guide_Horizontal_Line),
	for_wrapped_lines_after_column, for_wrapped_lines_before_or_at_column: int,
) -> Indent_Guide {
	assert((visible_column != -1) != (column != -1))
	return {visible_column, column, class_name, horizontal_line, for_wrapped_lines_after_column, for_wrapped_lines_before_or_at_column}
}
