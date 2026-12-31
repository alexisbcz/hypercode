// Ported from vscode/src/vs/platform/terminal/common/capabilities/commandDetection/promptInputModel.ts (MIT)
// What the user has typed at the prompt so far, read back from the grid with the help of shell integration. A best guess.
// Indices are byte offsets into the UTF-8 `value`.
package hc_terminal

import "core:strings"
import "hc:ghostty"

Prompt_Input_State :: enum u8 {
	Unknown,
	Input,   // the user is typing
	Execute, // the command runs
}

Shell_Type :: enum u8 {
	Unknown,
	Bash,
	Zsh,
	Fish,
	Pwsh,
	Other,
}

Prompt_Input :: struct {
	state:               Prompt_Input_State,
	value:               string, // includes ghost text
	cursor:              int,    // -1 = unknown
	ghost:               int,    // start of the ghost text (suggestions), -1 = none
	start_x:             int,
	last_prompt_line:    string,
	continuation_prompt: string,
	has_continuation:    bool, // the shell reported its continuation prompt
	last_user_input:     string,
}

@(private)
prompt_input_init :: proc(s: ^Session) {
	s.prompt.ghost = -1
}

@(private)
prompt_input_destroy :: proc(s: ^Session) {
	p := &s.prompt
	delete(p.value, s.allocator)
	delete(p.last_prompt_line, s.allocator)
	delete(p.continuation_prompt, s.allocator)
	delete(p.last_user_input, s.allocator)
}

// The typed text without ghost text: before and after the cursor. Borrowed until more output is processed.
prompt_input_prefix :: proc(s: ^Session) -> string {
	return s.prompt.value[:clamp(s.prompt.cursor, 0, len(s.prompt.value))]
}
prompt_input_suffix :: proc(s: ^Session) -> string {
	p := &s.prompt
	end := len(p.value) if p.ghost < 0 else p.ghost
	start := clamp(p.cursor, 0, len(p.value))
	return p.value[start:max(start, end)]
}

// The input with '|' for the cursor and ghost text in brackets. The caller owns the string.
prompt_input_combined :: proc(s: ^Session, empty_when_empty := false, allocator := context.allocator) -> string {
	p := &s.prompt
	b := strings.builder_make(allocator)
	if empty_when_empty && p.value == "" do return ""
	write :: proc(b: ^strings.Builder, text: string) {
		for r in text do strings.write_rune(b, '⏎' if r == '\n' else r)
	}
	if p.cursor < 0 {
		write(&b, p.value)
		return strings.to_string(b)
	}
	write(&b, prompt_input_prefix(s))
	strings.write_byte(&b, '|')
	write(&b, prompt_input_suffix(s))
	if p.ghost >= 0 {
		strings.write_byte(&b, '[')
		write(&b, p.value[min(p.ghost, len(p.value)):])
		strings.write_byte(&b, ']')
	}
	return strings.to_string(b)
}

@(private = "file")
set_value :: proc(s: ^Session, value: string, cursor, ghost: int) {
	p := &s.prompt
	if p.value == value && p.cursor == cursor && p.ghost == ghost do return
	if p.value != value do replace_string(&p.value, value, s.allocator)
	p.cursor, p.ghost = cursor, ghost
	emit(s, Prompt_Input_Changed{})
}

@(private)
prompt_input_handle_user_input :: proc(s: ^Session, data: string) {
	if s.commands.enabled do replace_string(&s.prompt.last_user_input, data, s.allocator)
}

@(private)
prompt_input_set_continuation :: proc(s: ^Session, value: string) {
	replace_string(&s.prompt.continuation_prompt, value, s.allocator)
	s.prompt.has_continuation = true
	prompt_input_sync(s)
}

@(private)
prompt_input_set_last_prompt_line :: proc(s: ^Session, value: string) {
	replace_string(&s.prompt.last_prompt_line, value, s.allocator)
	prompt_input_sync(s)
}

@(private)
prompt_input_set_confident_line :: proc(s: ^Session, value: string) {
	if s.prompt.value != value do set_value(s, value, -1, -1)
}

@(private)
prompt_input_handle_start :: proc(s: ^Session) {
	p := &s.prompt
	if p.state == .Input do return
	p.state = .Input
	p.start_x = grid_cursor(s).x
	set_value(s, "", 0, p.ghost)
	emit(s, Prompt_Input_Started{})

	// The prompt may have been painted before the marker arrived; then its known text tells where the input starts.
	line, ok := marker_line(s.commands.current.start)
	if !ok || p.last_prompt_line == "" do return
	row := grid_row_text(s, line) or_else {}
	if !strings.has_prefix(row.text, p.last_prompt_line) do return
	column := 0
	for column < len(row.starts) - 1 && row.starts[column] < len(p.last_prompt_line) do column += 1
	if column != p.start_x {
		p.start_x = column
		prompt_input_sync(s)
	}
}

@(private)
prompt_input_handle_start_changed :: proc(s: ^Session) {
	if s.prompt.state != .Input do return
	s.prompt.start_x = grid_cursor(s).x
	emit(s, Prompt_Input_Changed{})
	prompt_input_sync(s)
}

@(private)
prompt_input_handle_executed :: proc(s: ^Session) {
	p := &s.prompt
	if p.state == .Execute do return
	value := p.value if p.ghost < 0 else p.value[:min(p.ghost, len(p.value))]
	interrupted := p.last_user_input == "\x03"
	if interrupted {
		replace_string(&p.last_user_input, "", s.allocator)
		s.commands.is_interrupted = true
	}
	p.state = .Execute
	set_value(s, clone_string(value, context.temp_allocator), -1, -1)
	emit(s, Prompt_Input_Finished{interrupted})
}

@(private)
prompt_input_handle_finished :: proc(s: ^Session) {
	set_value(s, "", s.prompt.cursor, s.prompt.ghost)
}

@(private = "file")
trim_end :: proc(text: string) -> string {return strings.trim_right_space(text)}

@(private = "file")
has_continuation_prompt :: proc(p: ^Prompt_Input, line: string) -> bool {
	return p.continuation_prompt != "" && strings.has_prefix(line, trim_end(p.continuation_prompt))
}

@(private = "file")
trim_continuation_prompt :: proc(p: ^Prompt_Input, line: string) -> string {
	return line[min(len(p.continuation_prompt), len(line)):] if has_continuation_prompt(p, line) else line
}

// Reads the input again. Called after output was processed.
@(private)
prompt_input_sync :: proc(s: ^Session) {
	p := &s.prompt
	if p.state != .Input do return
	start_y := marker_line(s.commands.current.start) or_else -1
	if start_y < 0 do return
	is_fish := s.shell_type == .Fish
	cursor := grid_cursor(s)

	row, has_row := grid_row_text(s, start_y)
	line := row_slice(row, p.start_x) if has_row else ""
	index := -1
	if is_fish && line == "" {
		if next, ok := grid_row_text(s, start_y + 1); ok {
			start_y += 1
			row, has_row = next, true
			line = row_slice(row)
			index = cursor.x if cursor.y == start_y else len(trim_end(line))
		}
	}
	if !has_row do return

	value := make([dynamic]u8, context.temp_allocator)
	append(&value, line)
	if index < 0 {
		index = min(cursor_offset(row, p.start_x, cursor.x), len(line)) if cursor.y == start_y else len(trim_end(line))
	}

	// From the first line to the line of the cursor.
	for y in start_y + 1 ..= cursor.y {
		next := grid_row_text(s, y) or_break
		text := row_slice(next)
		if text == "" do continue
		if next.wrapped || cursor.y == y && p.continuation_prompt != "" && !has_continuation_prompt(p, text) {
			append(&value, text)
			index += cursor_offset(next, 0, cursor.x) if y == cursor.y else len(text)
		} else if is_fish {
			trimmed := strings.trim_space(text)
			if len(value) > 0 && value[len(value) - 1] == '\\' {
				pop(&value)
				append(&value, trimmed)
				index += len(trimmed) - 1
			} else if strings.has_prefix(text, "      ") {
				// Most likely a new line, which fish indents.
				append(&value, '\n')
				append(&value, trimmed)
				index += len(trimmed) + 1
			} else {
				append(&value, text)
				index += len(text)
			}
		} else if !p.has_continuation || has_continuation_prompt(p, text) {
			// Without the continuation prompt the user most likely just pressed enter.
			trimmed := trim_continuation_prompt(p, text)
			append(&value, '\n')
			append(&value, trimmed)
			if y == cursor.y {
				column := 0
				if has_continuation_prompt(p, text) {
					for column < len(next.starts) - 1 && next.starts[column] < len(p.continuation_prompt) do column += 1
				}
				index += cursor_offset(next, column, cursor.x) + 1
			} else {
				index += len(trimmed) + 1
			}
		}
	}

	// Below the cursor.
	for y in cursor.y + 1 ..< grid_base_row(s) + grid_rows(s) {
		next := grid_row_text(s, y) or_break
		text := row_slice(next)
		if text == "" do break
		if is_fish || p.has_continuation && !has_continuation_prompt(p, text) {
			append(&value, text)
		} else {
			append(&value, '\n')
			append(&value, trim_continuation_prompt(p, text))
		}
	}

	final := adjust_trailing_whitespace(s, string(value[:]), index)
	ghost := scan_for_ghost_text(s, final, row, start_y, cursor, index)
	if ghost > -1 && ghost <= len(final) && strings.has_suffix(final[ghost:], " ") {
		final = strings.trim_space(final)
		if ghost >= len(final) do ghost = -1
	}
	set_value(s, final, index, ghost)
}

@(private = "file")
cursor_offset :: proc(row: Row_Text, start_x, cursor_x: int) -> int {
	return len(row_slice(row, start_x, cursor_x, trim = false))
}

// The grid cannot tell typed spaces at the end from empty cells: they follow from the cursor and the last key.
@(private = "file")
adjust_trailing_whitespace :: proc(s: ^Session, value: string, index: int) -> string {
	p := &s.prompt
	old_trimmed := len(trim_end(p.value))
	trailing := len(p.value) - old_trimmed
	take_input :: proc(session: ^Session, key: string) -> bool {
		if session.prompt.last_user_input != key do return false
		replace_string(&session.prompt.last_user_input, "", session.allocator)
		return true
	}
	if take_input(s, "\x7f") && index == p.cursor - 1 {
		new_trimmed := len(trim_end(value))
		if old_trimmed > new_trimmed && new_trimmed <= index {
			// Removing the last visible character leaves the spaces before it at the end.
			trailing = max(len(p.value) - 1 - new_trimmed, 0)
		} else {
			trailing = max(trailing - 1, 0)
		}
	}
	if take_input(s, "\x1b[3~") && index == p.cursor do trailing = max(trailing - 1, 0)

	lines := strings.split(value, "\n", context.temp_allocator)
	if len(lines) == 1 {
		trimmed := len(trim_end(value))
		if trimmed < len(value) || index > trimmed {
			if take_input(s, " ") && index > trimmed && index > p.cursor do trailing += 1
			trailing = max(index - trimmed, trailing, 0)
		}
		// A character typed in the middle of the spaces at the end.
		before := value[index - 1] if index > 0 && index <= len(value) else 0
		if trailing > 0 && index == p.cursor + 1 && p.last_user_input != "" && before != ' ' && before != 0 {
			trailing = max(len(p.value) - p.cursor, 0)
		}
	} else {
		trailing = max(0, index - len(value) - (len(lines) - 1) * len(p.continuation_prompt))
	}

	b := strings.builder_make(context.temp_allocator)
	for line, i in lines {
		if i > 0 do strings.write_byte(&b, '\n')
		strings.write_string(&b, trim_end(line))
	}
	for _ in 0 ..< trailing do strings.write_byte(&b, ' ')
	return strings.to_string(b)
}

// ---------------------------------------------------------------------------------------------------------------------
// Ghost text: a suggestion that the shell paints after the cursor in another style

@(private = "file")
cell_text :: proc(row: Row_Text, x: int) -> string {
	if x < 0 || x >= row.content do return ""
	return row.text[row.starts[x]:row.starts[x + 1]]
}

@(private = "file")
is_visible :: proc(text: string) -> bool {return strings.trim_space(text) != ""}

@(private = "file")
cell_style :: proc(s: ^Session, x, y: int) -> ghostty.Style {
	style, _ := grid_cell_style(s, x, y)
	return style
}

@(private = "file")
scan_for_ghost_text :: proc(s: ^Session, value: string, row: Row_Text, row_y: int, cursor: Position, index: int) -> int {
	if strings.trim_space(value) == "" do return -1
	FADED :: ghostty.STYLE_FLAG_ITALIC | ghostty.STYLE_FLAG_FAINT

	// The last visible character before the cursor must not look like ghost text itself.
	proceed := false
	for x := min(cursor.x, row.content) - 1; x >= 0; x -= 1 {
		if !is_visible(cell_text(row, x)) do continue
		proceed = cell_style(s, x, row_y).flags & FADED == 0
		break
	}
	if proceed {
		offset := 0
		for x in cursor.x ..< row.content {
			if cell_style(s, x, row_y).flags & FADED != 0 do return index + offset
			offset += len(cell_text(row, x))
		}
	}
	return scan_for_ghost_text_by_style(s, row, row_y, cursor, index)
}

// Ghost text that is neither italic nor faint: a run of cells in the style of the last visible cell, which starts at the
// cursor and appears nowhere before it.
@(private = "file")
scan_for_ghost_text_by_style :: proc(s: ^Session, row: Row_Text, row_y: int, cursor: Position, index: int) -> int {
	p := &s.prompt
	last := -1
	for x in cursor.x ..< row.content do if is_visible(cell_text(row, x)) do last = x
	if last < 0 do return -1
	ghost_style := cell_style(s, last, row_y)
	if cell_style(s, p.start_x, row_y) == ghost_style do return -1

	first, previous := -1, -1
	for x in cursor.x ..< row.content {
		if row.starts[x] == row.starts[x + 1] || cell_style(s, x, row_y) != ghost_style do continue
		if first < 0 do first = x
		else if x != previous + 1 && !(x == previous + 2 && row.starts[x - 1] == row.starts[x]) do return -1 // syntax highlighting
		previous = x
	}
	if first < 0 do return -1
	if first > cursor.x + 1 && is_right_prompt(p, row, first) do return -1
	for x := min(cursor.x, row.content - 1); x >= p.start_x; x -= 1 {
		if x < first && cell_text(row, x) != "" && cell_style(s, x, row_y) == ghost_style do return -1
	}
	on_first_line := cursor.y == (marker_line(s.commands.current.start) or_else -1)
	ghost := len(row_slice(row, p.start_x if on_first_line else 0, first, trim = false))
	return ghost if ghost >= index else -1
}

// Five or more empty cells before the text mean that it is a prompt at the right edge.
@(private = "file")
is_right_prompt :: proc(p: ^Prompt_Input, row: Row_Text, position: int) -> bool {
	count := 0
	for x := position - 1; x >= p.start_x; x -= 1 {
		if is_visible(cell_text(row, x)) {
			count = 0
			continue
		}
		count += 1
		if count >= 5 do return true
	}
	return false
}

