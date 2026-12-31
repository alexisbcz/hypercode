// Ported from vscode/src/vs/platform/terminal/common/capabilities/commandDetectionCapability.ts (MIT)
// Also from commandDetection/terminalCommand.ts: the shell commands that ran in a session, found through shell integration.
package hc_terminal

import "core:strings"
import "core:time"
import "hc:base"

Confidence :: enum u8 {
	Low,    // read from the screen, may contain other text
	Medium, // read from the screen, a single line after a known prompt
	High,   // reported by the shell
}

Continuation :: struct {
	marker: Marker,
	end:    int, // column
}

// A command that is being typed, is running or has finished. Owned by the session; pointers stay valid until the command is
// reported in a Commands_Invalidated event (included) or the session is destroyed.
Command :: struct {
	id:                 string,
	command_line:       string,
	has_command_line:   bool,
	confidence:         Confidence,
	is_trusted:         bool, // the command line was sent with the session's nonce
	cwd:                string, // "" = unknown
	exit_code:          Maybe(int),
	timestamp:          time.Time, // when it finished
	duration:           time.Duration,
	finished:           bool,
	was_replayed:       bool,
	is_invalid:         bool,

	prompt_start:       Marker,
	start:              Marker, // where the user types
	start_x:            int,    // -1 = unknown
	executed:           Marker, // first line of the output
	executed_x:         int,    // -1 = unknown
	end:                Marker, // line after the output
	right_prompt_start: int,    // columns, -1 = none
	right_prompt_end:   int,
	continuation:       Marker,
	continuations:      [dynamic]Continuation,
	executed_tick:      time.Tick,
	has_executed_tick:  bool,
}

Command_Detection :: struct {
	enabled:              bool, // a sequence was seen
	list:                 [dynamic]^Command, // finished, oldest first
	current:              ^Command,
	removed:              [dynamic]^Command, // freed once the events that mention them were delivered
	cwd:                  string,
	prompt_terminator:    string,
	next_command_id:      string,
	ignore_command_line:  bool, // set by FinalTerm sequences, whose positions are unreliable (powerlevel10k)
	storage_disabled:     bool,
	has_rich_detection:   bool,
	is_windows_pty:       bool,
	is_interrupted:       bool,
	cursor_check:         base.Run_Once_Scheduler,
}

@(private = "file")
command_create :: proc(s: ^Session) -> ^Command {
	c := new(Command, s.allocator)
	c.id = base.generate_uuid(s.allocator)
	c.start_x, c.executed_x, c.right_prompt_start, c.right_prompt_end = -1, -1, -1, -1
	c.continuations.allocator = s.allocator
	return c
}

@(private = "file")
command_destroy :: proc(s: ^Session, c: ^Command) {
	if c == nil do return
	delete(c.id, s.allocator)
	delete(c.command_line, s.allocator)
	delete(c.cwd, s.allocator)
	for m in ([]^Marker{&c.prompt_start, &c.start, &c.executed, &c.end, &c.continuation}) do marker_destroy(m)
	for &continuation in c.continuations do marker_destroy(&continuation.marker)
	delete(c.continuations)
	free(c, s.allocator)
}

@(private)
commands_init :: proc(s: ^Session) {
	d := &s.commands
	d.list.allocator = s.allocator
	d.removed.allocator = s.allocator
	d.current = command_create(s)
	base.run_once_scheduler_init(&d.cursor_check, s, proc(data: rawptr) {commands_check_cursor(cast(^Session)data)}, 500)
}

@(private)
commands_destroy :: proc(s: ^Session) {
	d := &s.commands
	base.run_once_scheduler_destroy(&d.cursor_check)
	for c in d.list do command_destroy(s, c)
	delete(d.list)
	commands_free_removed(s)
	delete(d.removed)
	command_destroy(s, d.current)
	delete(d.cwd, s.allocator)
	delete(d.prompt_terminator, s.allocator)
	delete(d.next_command_id, s.allocator)
}

@(private)
commands_free_removed :: proc(s: ^Session) {
	for c in s.commands.removed do command_destroy(s, c)
	clear(&s.commands.removed)
}

@(private = "file")
set_command_line :: proc(s: ^Session, c: ^Command, text: string, confidence: Confidence) {
	replace_string(&c.command_line, text, s.allocator)
	c.has_command_line = true
	c.confidence = confidence
}

// ---------------------------------------------------------------------------------------------------------------------
// Sequence handlers. They run inside terminal_vt_write: they only read the grid, move markers and queue events.

@(private)
commands_handle_prompt_start :: proc(s: ^Session) {
	d := &s.commands
	d.is_interrupted = false
	cursor := grid_cursor(s)
	commands_drop_erased(s)
	previous_end: Marker
	if len(d.list) > 0 {
		last := d.list[len(d.list) - 1]
		// The end `D` normally sits where the next prompt starts. Move it below the first output line when it does not.
		end, has_end := marker_line(last.end)
		executed, has_executed := marker_line(last.executed)
		if has_end && has_executed && end == executed && executed < cursor.y {
			marker_destroy(&last.end)
			last.end = marker_create(s, executed + 1)
		}
		previous_end = last.end
	}
	marker_destroy(&d.current.prompt_start)
	// After the display was cleared the cursor is above the old end, which is then no longer where the prompt starts.
	end, has_end := marker_line(previous_end)
	d.current.prompt_start = marker_create(s, end if has_end && end <= cursor.y else cursor.y)
}

@(private)
commands_handle_continuation_start :: proc(s: ^Session) {
	marker_destroy(&s.commands.current.continuation)
	s.commands.current.continuation = marker_at_cursor(s)
}

@(private)
commands_handle_continuation_end :: proc(s: ^Session) {
	c := s.commands.current
	if c.continuation.ref == nil do return
	append(&c.continuations, Continuation{c.continuation, grid_cursor(s).x})
	c.continuation = {}
}

@(private)
commands_handle_right_prompt_start :: proc(s: ^Session) {s.commands.current.right_prompt_start = grid_cursor(s).x}
@(private)
commands_handle_right_prompt_end :: proc(s: ^Session) {s.commands.current.right_prompt_end = grid_cursor(s).x}

@(private)
commands_handle_command_start :: proc(s: ^Session, ignore_command_line := false) {
	d := &s.commands
	c := d.current
	d.ignore_command_line = ignore_command_line
	replace_string(&c.cwd, d.cwd, s.allocator)
	cursor := grid_cursor(s)
	if line, ok := marker_line(c.start); ok && line == cursor.y {
		// The prompt was redrawn on the same line: only the column changes.
		c.start_x = cursor.x
		prompt_input_handle_start_changed(s)
		return
	}
	marker_destroy(&c.start)
	c.start = marker_create(s, cursor.y, cursor.x)
	c.start_x = cursor.x
	marker_destroy(&c.executed)
	c.executed_x = -1
	prompt_input_handle_start(s)
	emit(s, Command_Started{c})
}

@(private)
commands_handle_executed :: proc(s: ^Session) {
	d := &s.commands
	c := d.current
	if d.next_command_id != "" {
		delete(c.id, s.allocator)
		c.id = d.next_command_id
		d.next_command_id = ""
	}
	cursor := grid_cursor(s)
	marker_destroy(&c.executed)
	c.executed = marker_create(s, cursor.y)
	c.executed_x = cursor.x
	if c.start.ref != nil && c.executed.ref != nil && c.start_x >= 0 {
		if c.confidence != .High {
			text := command_extract_line(s, c)
			confidence := Confidence.Low
			if c.prompt_start.ref != nil && strings.index_byte(text, '\n') < 0 && c.start_x > 0 do confidence = .Medium
			set_command_line(s, c, text, confidence)
		}
		prompt_input_handle_executed(s)
		emit(s, Command_Executed{c})
	}
	if !c.has_executed_tick {
		c.executed_tick = time.tick_now()
		c.has_executed_tick = true
	}
}

@(private)
commands_handle_finished :: proc(s: ^Session, exit_code: Maybe(int)) {
	d := &s.commands
	if d.current.executed.ref == nil do commands_handle_executed(s)
	c := d.current
	if c.has_executed_tick do c.duration = time.tick_since(c.executed_tick)

	code := exit_code
	// Some versions of bash merge identical commands in `history` and then report no exit code: reuse the previous one.
	// A cancelled command keeps an unknown exit code.
	if _, has_code := code.?; !has_code && !d.is_interrupted && len(d.list) > 0 {
		last := d.list[len(d.list) - 1]
		if c.command_line != "" && last.command_line == c.command_line do code = last.exit_code
	}
	if c.start.ref == nil do return

	marker_destroy(&c.end)
	c.end = marker_at_cursor(s)
	c.exit_code = code
	c.timestamp = time.now()
	c.finished = true
	if d.ignore_command_line do set_command_line(s, c, "", .Low)
	replace_string(&c.cwd, d.cwd, s.allocator)
	d.ignore_command_line = false
	prompt_input_handle_finished(s)

	d.current = command_create(s)
	if strings.has_prefix(c.command_line, "\\") {
		// Aliased or escaped lines that the shell did not run as a command of its own.
		append(&d.removed, c)
		return
	}
	append(&d.list, c)
	if d.storage_disabled do set_command_line(s, c, "", .Low)
	emit(s, Command_Finished{c})
}

@(private)
commands_set_command_line :: proc(s: ^Session, text: string, is_trusted: bool) {
	set_command_line(s, s.commands.current, text, .High)
	s.commands.current.is_trusted = is_trusted
	if is_trusted do prompt_input_set_confident_line(s, text)
}

@(private)
commands_set_cwd :: proc(s: ^Session, cwd: string) {
	replace_string(&s.commands.cwd, cwd, s.allocator)
}

@(private)
commands_set_prompt :: proc(s: ^Session, prompt: string) {
	last_line := prompt[strings.last_index_byte(prompt, '\n') + 1:]
	terminator := last_line
	// A single character is the whole prompt, e.g. "❯ ".
	if strings.rune_count(strings.trim_space(last_line)) != 1 {
		if space := strings.last_index_byte(last_line, ' '); space >= 0 do terminator = last_line[space:]
	}
	if terminator == "" do return
	replace_string(&s.commands.prompt_terminator, terminator, s.allocator)
	prompt_input_set_last_prompt_line(s, last_line)
}

// ---------------------------------------------------------------------------------------------------------------------
// Invalidation

@(private = "file")
remove_from :: proc(s: ^Session, index: int) {
	d := &s.commands
	if index >= len(d.list) do return
	removed := make([]^Command, len(d.list) - index, s.allocator)
	copy(removed, d.list[index:])
	append(&d.removed, ..removed)
	resize(&d.list, index)
	emit(s, Commands_Invalidated{removed})
}

// libghostty does not report CSI 2 J. Commands of the active area whose first line is now empty were erased.
@(private)
commands_drop_erased :: proc(s: ^Session) {
	d := &s.commands
	if grid_is_alternate(s) do return
	base_row := grid_base_row(s)
	first := len(d.list)
	for i := len(d.list) - 1; i >= 0; i -= 1 {
		line, ok := marker_line(d.list[i].start)
		if ok && line < base_row do break
		if !ok {
			first = i
			continue
		}
		if row, exists := grid_row_text(s, line); !exists || row.content == 0 do first = i
	}
	remove_from(s, first)
	// Lines that left the scrollback take their commands with them.
	gone := 0
	for gone < len(d.list) {
		if _, ok := marker_line(d.list[gone].start); ok do break
		gone += 1
	}
	if gone == 0 do return
	removed := make([]^Command, gone, s.allocator)
	copy(removed, d.list[:gone])
	append(&d.removed, ..removed)
	remove_range(&d.list, 0, gone)
	emit(s, Commands_Invalidated{removed})
}

// Runs once the cursor was quiet for a while. A cursor above the current command means that the screen was rewritten from
// the top (tsc --watch, early conpty), so the commands on it are gone.
@(private = "file")
commands_check_cursor :: proc(s: ^Session) {
	d := &s.commands
	if s.closed || grid_is_alternate(s) do return
	line, ok := marker_line(d.current.start)
	if !ok || grid_cursor(s).y >= line do return
	base_row := grid_base_row(s)
	first := len(d.list)
	for first > 0 {
		if start, exists := marker_line(d.list[first - 1].start); exists && start < base_row do break
		first -= 1
	}
	remove_from(s, first)
	d.current.is_invalid = true
	emit(s, Current_Command_Invalidated{})
	dispatch_events(s)
}

commands_clear :: proc(s: ^Session) {
	remove_from(s, 0)
	dispatch_events(s)
}

// ---------------------------------------------------------------------------------------------------------------------
// Queries

// Finished commands, oldest first. Borrowed until more output is processed.
commands_list :: proc(s: ^Session) -> []^Command {return s.commands.list[:]}

// The command that is running. nil at the prompt.
commands_executing :: proc(s: ^Session) -> ^Command {
	c := s.commands.current
	return c if c.executed.ref != nil else nil
}

// The id of the next command, for callers that send a command line and want to recognise its events.
commands_set_next_id :: proc(s: ^Session, id: string) {
	replace_string(&s.commands.next_command_id, id, s.allocator)
}

@(private = "file")
first_line :: proc(c: ^Command) -> (int, bool) {
	if line, ok := marker_line(c.prompt_start); ok do return line, true
	return marker_line(c.start)
}

// The command whose prompt, input or output contains the row; may be the current one.
commands_for_row :: proc(s: ^Session, y: int) -> ^Command {
	d := &s.commands
	if line, ok := marker_line(d.current.prompt_start); ok && y >= line do return d.current
	#reverse for c in d.list {
		if line, ok := first_line(c); ok && line <= y do return c
	}
	return nil
}

// "" = unknown.
commands_cwd_for_row :: proc(s: ^Session, y: int) -> string {
	c := commands_for_row(s, y)
	if c == nil do return ""
	return c.cwd if c.finished else s.commands.cwd
}

@(private = "file")
command_extract_line :: proc(s: ^Session, c: ^Command) -> string {
	first := marker_line(c.start) or_else -1
	last := marker_line(c.executed) or_else -1
	if first < 0 || last < first || c.start_x < 0 || c.executed_x < 0 do return ""
	bytes := make([dynamic]u8, context.temp_allocator)
	for y in first ..= last {
		row := grid_row_text(s, y) or_break
		append(&bytes, row_slice(row, c.start_x if y == first else 0, c.executed_x if y == last else max(int)))
	}
	return string(bytes[:])
}

command_has_output :: proc(c: ^Command) -> bool {
	first, has_first := marker_line(c.executed)
	last, has_last := marker_line(c.end)
	return has_first && has_last && first < last
}

// Output with one '\n' after each logical line. The caller owns the string.
command_output :: proc(s: ^Session, c: ^Command, allocator := context.allocator) -> (output: string, ok: bool) {
	if !command_has_output(c) do return
	first, _ := marker_line(c.executed)
	last, _ := marker_line(c.end)
	bytes := make([dynamic]u8, allocator)
	for y in first ..< last {
		row := grid_row_text(s, y) or_break
		is_wrapped := y + 1 < last && grid_row_is_wrapped(s, y + 1)
		append(&bytes, row_slice(row, trim = !is_wrapped))
		if !is_wrapped do append(&bytes, '\n')
	}
	return string(bytes[:]), true
}

Output_Matcher :: struct {
	from_bottom: bool,
	offset:      int, // rows to skip at that end
	length:      int, // logical lines to look at
	data:        rawptr,
	matches:     proc(data: rawptr, line: string) -> bool,
}

// Looks for a line of the output that matches, for quick fixes. `lines` are the lines that were read, in screen order, and
// belong to the caller together with their array.
command_match_output :: proc(s: ^Session, c: ^Command, m: Output_Matcher, allocator := context.allocator) -> (lines: []string, ok: bool) {
	first, has_first := marker_line(c.executed)
	last, has_last := marker_line(c.end)
	if !has_first || !has_last do return
	found := make([dynamic]string, allocator)
	cap_rows := max(1, 4096 / max(1, grid_columns(s)))
	if m.from_bottom {
		for y := last - m.offset; y >= first && len(found) < max(m.length, 1); y -= 1 {
			end := y
			for y > first && grid_row_is_wrapped(s, y) do y -= 1
			text := grid_line_text(s, y, min(end, y + cap_rows)).text
			inject_at(&found, 0, clone_string(text, allocator))
			if m.matches(m.data, text) do ok = true
		}
	} else {
		for y := first + m.offset; y < last && len(found) < max(m.length, 1); y += 1 {
			start := y
			for y + 1 < last && grid_row_is_wrapped(s, y + 1) do y += 1
			text := grid_line_text(s, start, min(y, start + cap_rows)).text
			append(&found, clone_string(text, allocator))
			if m.matches(m.data, text) do ok = true
		}
	}
	if !ok {
		for line in found do delete(line, allocator)
		delete(found)
		return nil, false
	}
	return found[:], true
}

// Rows of the prompt including the row where the command starts, without leading empty rows. For sticky scroll.
command_prompt_row_count :: proc(s: ^Session, c: ^Command) -> int {
	start, has_start := marker_line(c.start)
	prompt, has_prompt := marker_line(c.prompt_start)
	if !has_start || !has_prompt do return 1
	for prompt < start {
		if row, ok := grid_row_text(s, prompt); ok && row.content > 0 do break
		prompt += 1
	}
	return max(1, start - prompt + 1)
}

// Rows that the typed command covers.
command_row_count :: proc(c: ^Command) -> int {
	start, has_start := marker_line(c.start)
	executed, has_executed := marker_line(c.executed)
	if !has_start || !has_executed do return 1
	rows := executed - start
	// The shell usually reports the execution on the line after the input.
	return max(1, rows if c.executed_x == 0 else rows + 1)
}

// ---------------------------------------------------------------------------------------------------------------------
// Persistence, together with session_snapshot

Serialized_Command :: struct {
	id, command_line, cwd: string,
	confidence:            Confidence,
	is_trusted:            bool,
	exit_code:             Maybe(int),
	timestamp:             time.Time,
	duration:              time.Duration,
	prompt_start_row:      int, // -1 = none
	start_row, start_x:    int,
	executed_row:          int,
	executed_x:            int,
	end_row:               int, // -1 = the command was still being typed
}

// Finished commands and the current one. The strings are borrowed from the session; the array belongs to the caller.
commands_serialize :: proc(s: ^Session, allocator := context.allocator) -> []Serialized_Command {
	out := make([dynamic]Serialized_Command, allocator)
	serialize :: proc(c: ^Command, cwd: string) -> Serialized_Command {
		return {
			c.id, c.command_line, cwd, c.confidence, c.is_trusted, c.exit_code, c.timestamp, c.duration,
			marker_line(c.prompt_start) or_else -1, marker_line(c.start) or_else -1, c.start_x,
			marker_line(c.executed) or_else -1, c.executed_x, marker_line(c.end) or_else -1,
		}
	}
	for c in s.commands.list do append(&out, serialize(c, c.cwd))
	if s.commands.current.start.ref != nil {
		partial := serialize(s.commands.current, s.commands.cwd)
		partial.command_line = ""
		partial.end_row = -1
		append(&out, partial)
	}
	return out[:]
}

// Call after session_restore, with the rows of the same snapshot.
commands_deserialize :: proc(s: ^Session, commands: []Serialized_Command) {
	d := &s.commands
	d.enabled = true
	for item in commands {
		if item.start_row < 0 do continue
		c := command_create(s) if item.end_row >= 0 else d.current
		c.prompt_start = marker_create(s, item.prompt_start_row)
		c.start = marker_create(s, item.start_row, max(item.start_x, 0))
		c.start_x = item.start_x
		if item.end_row < 0 {
			commands_set_cwd(s, item.cwd)
			prompt_input_handle_start(s)
			emit(s, Command_Started{c})
			continue
		}
		replace_string(&c.id, item.id, s.allocator)
		set_command_line(s, c, "" if d.storage_disabled else item.command_line, item.confidence)
		replace_string(&c.cwd, item.cwd, s.allocator)
		c.is_trusted, c.exit_code, c.timestamp, c.duration = item.is_trusted, item.exit_code, item.timestamp, item.duration
		c.executed = marker_create(s, item.executed_row)
		c.executed_x = item.executed_x
		c.end = marker_create(s, item.end_row)
		c.finished, c.was_replayed = true, true
		append(&d.list, c)
		emit(s, Command_Finished{c})
	}
	if d.cwd != "" do update_cwd(s, clone_string(d.cwd, context.temp_allocator), false)
	dispatch_events(s)
}
