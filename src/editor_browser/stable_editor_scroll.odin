// Ported from vscode/src/vs/editor/browser/stableEditorScroll.ts (MIT)
package editor_browser

import ec "hc:editor_common"

// Keeps the first visible line in place while something changes above it.
Stable_Editor_Scroll_State :: struct {
	initial_scroll_top:            f64,
	initial_content_height:        f64,
	visible_position:              Maybe(ec.Position),
	visible_position_scroll_delta: f64,
	cursor_position:               Maybe(ec.Position),
}

stable_editor_scroll_state_capture :: proc(editor: ^Code_Editor) -> Stable_Editor_Scroll_State {
	s := Stable_Editor_Scroll_State {
		initial_scroll_top     = code_editor_get_scroll_top(editor),
		initial_content_height = code_editor_get_content_height(editor),
	}
	// Never mess with the scroll top if the editor is at the top of the file or if there is a pending scroll animation
	if s.initial_scroll_top == 0 || code_editor_has_pending_scroll_animation(editor) do return s

	if ranges := code_editor_get_visible_ranges(editor, context.temp_allocator); len(ranges) > 0 {
		position := ec.Position{ranges[0].start_line_number, ranges[0].start_column}
		s.visible_position = position
		s.visible_position_scroll_delta = s.initial_scroll_top - code_editor_get_top_for_position(editor, position.line_number, position.column)
	}
	s.cursor_position = code_editor_get_position(editor)
	return s
}

stable_editor_scroll_state_restore :: proc(s: Stable_Editor_Scroll_State, editor: ^Code_Editor) {
	if is_unchanged(editor, s.initial_scroll_top, s.initial_content_height) do return
	position, ok := s.visible_position.?
	if !ok do return
	code_editor_set_scroll_top(editor, code_editor_get_top_for_position(editor, position.line_number, position.column) + s.visible_position_scroll_delta)
}

stable_editor_scroll_state_restore_relative_vertical_position_of_cursor :: proc(s: Stable_Editor_Scroll_State, editor: ^Code_Editor) {
	if is_unchanged(editor, s.initial_scroll_top, s.initial_content_height) do return
	before, had_cursor := s.cursor_position.?
	now, has_cursor := code_editor_get_position(editor).?
	if !had_cursor || !has_cursor do return
	offset := code_editor_get_top_for_line_number(editor, now.line_number) - code_editor_get_top_for_line_number(editor, before.line_number)
	code_editor_set_scroll_top(editor, code_editor_get_scroll_top(editor) + offset, .Immediate)
}

// Keeps the last visible line in place while something changes below it.
Stable_Editor_Bottom_Scroll_State :: struct {
	initial_scroll_top:            f64,
	initial_content_height:        f64,
	visible_position:              Maybe(ec.Position),
	visible_position_scroll_delta: f64,
}

stable_editor_bottom_scroll_state_capture :: proc(editor: ^Code_Editor) -> Stable_Editor_Bottom_Scroll_State {
	s := Stable_Editor_Bottom_Scroll_State {
		initial_scroll_top     = code_editor_get_scroll_top(editor),
		initial_content_height = code_editor_get_content_height(editor),
	}
	// Never mess with the scroll if there is a pending scroll animation
	if code_editor_has_pending_scroll_animation(editor) do return s

	if ranges := code_editor_get_visible_ranges(editor, context.temp_allocator); len(ranges) > 0 {
		last := ranges[len(ranges) - 1]
		s.visible_position = ec.Position{last.end_line_number, last.end_column}
		s.visible_position_scroll_delta = code_editor_get_bottom_for_line_number(editor, last.end_line_number) - s.initial_scroll_top
	}
	return s
}

stable_editor_bottom_scroll_state_restore :: proc(s: Stable_Editor_Bottom_Scroll_State, editor: ^Code_Editor) {
	if is_unchanged(editor, s.initial_scroll_top, s.initial_content_height) do return
	position, ok := s.visible_position.?
	if !ok do return
	code_editor_set_scroll_top(editor, code_editor_get_bottom_for_line_number(editor, position.line_number) - s.visible_position_scroll_delta, .Immediate)
}

@(private = "file")
is_unchanged :: proc(editor: ^Code_Editor, scroll_top, content_height: f64) -> bool {
	return content_height == code_editor_get_content_height(editor) && scroll_top == code_editor_get_scroll_top(editor)
}
