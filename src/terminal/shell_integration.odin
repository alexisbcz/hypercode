// Ported from vscode/src/vs/platform/terminal/common/xterm/shellIntegrationAddon.ts (MIT)
// Also from capabilities/{cwdDetection,bufferMark,shellEnvDetection,promptTypeDetection}Capability.ts.
// Turns the sequences of shell integration scripts (OSC 633, OSC 133) and working directory reports into session state.
package hc_terminal

import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:ghostty"

Shell_Integration_Status :: enum u8 {
	Off,
	Final_Term, // OSC 133 only
	Vscode,     // OSC 633
}

Cwd_Entry :: struct {
	path:  string,
	count: int,
}

Cwd_Detection :: struct {
	cwd:        string,
	is_trusted: bool, // reported with the nonce, or a repetition of a directory that was
	verified:   string,
	seen:       [dynamic]Cwd_Entry, // least recently used first
}

Mark :: struct {
	id:     string, // "" = anonymous
	marker: Marker,
	hidden: bool,
}

Shell_Environment :: struct {
	values:     map[string]string,
	is_trusted: bool,
}

@(private)
integration_init :: proc(s: ^Session) {
	s.cwd.is_trusted = true
	s.cwd.seen.allocator = s.allocator
	s.marks.allocator = s.allocator
	s.environment = {make(map[string]string, s.allocator), true}
	s.seen_sequences = make(map[string]struct{}, s.allocator)
}

@(private)
integration_destroy :: proc(s: ^Session) {
	delete(s.cwd.cwd, s.allocator)
	delete(s.cwd.verified, s.allocator)
	for entry in s.cwd.seen do delete(entry.path, s.allocator)
	delete(s.cwd.seen)
	for &mark in s.marks {
		delete(mark.id, s.allocator)
		marker_destroy(&mark.marker)
	}
	delete(s.marks)
	environment_destroy(s, &s.environment)
	if pending, ok := &s.pending_environment.?; ok do environment_destroy(s, pending)
	for name in s.seen_sequences do delete(name, s.allocator)
	delete(s.seen_sequences)
	delete(s.prompt_type, s.allocator)
}

@(private = "file")
mark_seen :: proc(s: ^Session, parts: ..string) {
	name := strings.concatenate(parts, context.temp_allocator)
	if name in s.seen_sequences do return
	s.seen_sequences[clone_string(name, s.allocator)] = {}
}

@(private = "file")
set_status :: proc(s: ^Session, status: Shell_Integration_Status) {
	if s.integration_status >= status do return
	s.integration_status = status
	emit(s, Integration_Status_Changed{status})
}

// OSC 133, already parsed by libghostty.
@(private)
integration_handle_semantic_prompt :: proc(s: ^Session, event: ^ghostty.Terminal_Semantic_Prompt) {
	s.commands.enabled = true
	switch event.kind {
	case .Invalid:
	case .Prompt_Start:
		mark_seen(s, "A")
		switch event.prompt_kind {
		case .Primary:                 commands_handle_prompt_start(s)
		case .Right:                   commands_handle_right_prompt_start(s)
		case .Continuation, .Secondary: commands_handle_continuation_start(s)
		}
	case .Input_Start:
		mark_seen(s, "B")
		if s.commands.current.continuation.ref != nil do commands_handle_continuation_end(s)
		else do commands_handle_command_start(s, ignore_command_line = true)
	case .Output_Start:
		mark_seen(s, "C")
		if event.command.len > 0 do commands_set_command_line(s, ghostty.from_string(event.command), false)
		commands_handle_executed(s)
	case .Command_End:
		mark_seen(s, "D")
		exit_code: Maybe(int)
		if event.has_exit_code do exit_code = int(event.exit_code)
		commands_handle_finished(s, exit_code)
	}
	set_status(s, .Final_Term)
}

// `data` is the content of an OSC sequence that libghostty does not implement. True if it was one of ours.
@(private)
integration_handle_osc :: proc(s: ^Session, data: string) -> bool {
	if !strings.has_prefix(data, "633;") do return false
	handle_vscode_sequence(s, data[len("633;"):])
	set_status(s, .Vscode)
	return true
}

@(private = "file")
handle_vscode_sequence :: proc(s: ^Session, data: string) {
	parts := strings.split(data, ";", context.temp_allocator)
	command, args := parts[0], parts[1:]
	arg :: proc(args: []string, i: int) -> string {return args[i] if i < len(args) else ""}
	is_trusted :: proc(s: ^Session, args: []string, i: int) -> bool {return i < len(args) && args[i] == s.nonce && s.nonce != ""}
	mark_seen(s, command)

	switch command {
	case "A", "B", "C", "D", "E", "F", "G", "H", "I":
		s.commands.enabled = true
	}
	switch command {
	case "A": commands_handle_prompt_start(s)
	case "B": commands_handle_command_start(s)
	case "C": commands_handle_executed(s)
	case "D":
		exit_code: Maybe(int)
		if value, ok := parse_int_prefix(arg(args, 0)); ok do exit_code = value
		commands_handle_finished(s, exit_code)
	case "E": commands_set_command_line(s, osc_message_decode(arg(args, 0)), is_trusted(s, args, 1))
	case "F": commands_handle_continuation_start(s)
	case "G": commands_handle_continuation_end(s)
	case "H": commands_handle_right_prompt_start(s)
	case "I": commands_handle_right_prompt_end(s)
	case "P": handle_property(s, args)
	case "SetMark":
		mark := Mark{marker = marker_at_cursor(s)}
		for property in args {
			if property == "Hidden" do mark.hidden = true
			if strings.has_prefix(property, "Id=") do mark.id = property[len("Id="):]
		}
		add_mark(s, mark)
	case "EnvJson":
		if len(args) > 0 do environment_set_json(s, osc_message_decode(args[0]), is_trusted(s, args, 1))
	case "EnvSingleStart":
		environment_start(s, arg(args, 0) == "1", is_trusted(s, args, 1))
	case "EnvSingleEntry":
		if len(args) >= 2 do environment_change(s, args[0], osc_message_decode(args[1]), is_trusted(s, args, 2))
	case "EnvSingleDelete":
		if len(args) >= 2 do environment_change(s, args[0], nil, is_trusted(s, args, 2))
	case "EnvSingleEnd":
		environment_end(s, is_trusted(s, args, 0))
	}
}

@(private = "file")
handle_property :: proc(s: ^Session, args: []string) {
	if len(args) == 0 do return
	assignment := osc_message_decode(args[0])
	separator := strings.index_byte(assignment, '=')
	if separator < 0 do return
	key, value := assignment[:separator], assignment[separator + 1:]
	switch key {
	case "Cwd":
		update_cwd(s, value, len(args) > 1 && s.nonce != "" && args[1] == s.nonce)
	case "ContinuationPrompt":
		s.commands.enabled = true
		prompt_input_set_continuation(s, remove_prompt_escapes(value))
	case "Prompt":
		s.commands.enabled = true
		commands_set_prompt(s, remove_sgr(value))
	case "IsWindows":
		s.commands.is_windows_pty = value == "True"
	case "HasRichCommandDetection":
		s.commands.has_rich_detection = value == "True"
		emit(s, Rich_Command_Detection_Changed{s.commands.has_rich_detection})
	case "PromptType":
		replace_string(&s.prompt_type, value, s.allocator)
		emit(s, Prompt_Type_Changed{})
	case "Task":
		// Tasks mark their output and must not appear in the command history.
		s.commands.storage_disabled = true
	}
}

@(private = "file")
parse_int_prefix :: proc(text: string) -> (value: int, ok: bool) {
	end := 0
	if end < len(text) && (text[end] == '-' || text[end] == '+') do end += 1
	digits := end
	for end < len(text) && text[end] >= '0' && text[end] <= '9' do end += 1
	if end == digits do return
	return strconv.parse_int(text[:end], 10)
}

// Decodes `\\` and `\xAB`. Temporary memory.
osc_message_decode :: proc(message: string, allocator := context.temp_allocator) -> string {
	out := make([dynamic]u8, 0, len(message), allocator)
	for i := 0; i < len(message); i += 1 {
		if message[i] == '\\' && i + 1 < len(message) {
			if message[i + 1] == '\\' {
				append(&out, '\\')
				i += 1
				continue
			}
			if message[i + 1] | 0x20 == 'x' && i + 3 < len(message) {
				if value, ok := strconv.parse_uint(message[i + 2:i + 4], 16); ok {
					append(&out, u8(value))
					i += 3
					continue
				}
			}
		}
		append(&out, message[i])
	}
	return string(out[:])
}

// The reverse: escapes '\', ';' and everything up to the space.
osc_message_encode :: proc(message: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	HEX := "0123456789abcdef"
	for i in 0 ..< len(message) {
		c := message[i]
		switch {
		case c == '\\': strings.write_string(&b, `\\`)
		case c == ';' || c <= 0x20:
			strings.write_string(&b, `\x`)
			strings.write_byte(&b, HEX[c >> 4])
			strings.write_byte(&b, HEX[c & 15])
		case: strings.write_byte(&b, c)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
remove_sgr :: proc(text: string) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	for i := 0; i < len(text); {
		if strings.has_prefix(text[i:], "\x1b[") {
			end := i + 2
			for end < len(text) && (text[end] >= '0' && text[end] <= '9' || text[end] == ';') do end += 1
			if end < len(text) && text[end] == 'm' {
				i = end + 1
				continue
			}
		}
		append(&out, text[i])
		i += 1
	}
	return string(out[:])
}

// Removes all escape sequences, and the `\[ \]` with which bash marks them (removeAnsiEscapeCodesFromPrompt).
@(private = "file")
remove_prompt_escapes :: proc(text: string) -> string {
	out := make([dynamic]u8, context.temp_allocator)
	for i := 0; i < len(text); {
		if text[i] == 0x1b && i + 1 < len(text) {
			i += 1
			switch text[i] {
			case '[': // CSI: parameters, intermediates, final byte
				i += 1
				for i < len(text) && text[i] >= 0x20 && text[i] < 0x40 do i += 1
				i += 1
			case ']': // OSC: up to BEL or ST
				for i < len(text) && text[i] != 0x07 && text[i] != 0x1b do i += 1
				i += 2 if i < len(text) && text[i] == 0x1b else 1
			case:
				for i < len(text) && text[i] >= 0x20 && text[i] < 0x30 do i += 1
				i += 1
			}
			continue
		}
		if strings.has_prefix(text[i:], `\[`) || strings.has_prefix(text[i:], `\]`) {
			i += 2
			continue
		}
		append(&out, text[i])
		i += 1
	}
	return string(out[:])
}

// ---------------------------------------------------------------------------------------------------------------------
// Working directory

// OSC 7, OSC 9;9 and OSC 1337;CurrentDir. libghostty keeps the raw value, a file URI or a path. None of them has a nonce.
@(private)
integration_handle_pwd :: proc(s: ^Session) {
	value := get_string(s.vt, .Pwd)
	if value == "" do return
	if strings.contains(value, "://") {
		if !strings.has_prefix(value, "file://") && !strings.has_prefix(value, "kitty-shell-cwd://") do return
		uri := base.uri_parse(value, allocator = context.temp_allocator) or_else {}
		if uri.path == "" do return
		value = base.uri_fs_path(uri, context.temp_allocator) if base.IS_WINDOWS else uri.path
	}
	update_cwd(s, value, false)
}

@(private)
update_cwd :: proc(s: ^Session, value: string, trusted: bool) {
	cwd, is_trusted := value, trusted
	if len(cwd) >= 2 && (cwd[0] == '"' || cwd[0] == '\'') && (cwd[len(cwd) - 1] == '"' || cwd[len(cwd) - 1] == '\'') {
		cwd = cwd[1:len(cwd) - 1]
	}
	if base.IS_WINDOWS && cwd != "" do cwd = base.path_normalize(cwd, context.temp_allocator)
	d := &s.cwd
	if is_trusted {
		replace_string(&d.verified, cwd, s.allocator)
	} else if d.is_trusted && d.verified != "" && cwd == d.verified {
		is_trusted = true // a prompt that repeats the directory in its own way
	}
	changed := d.cwd != cwd || d.is_trusted != is_trusted
	d.is_trusted = is_trusted
	if d.cwd != cwd do replace_string(&d.cwd, cwd, s.allocator)

	entry := Cwd_Entry{count = 1}
	for seen, i in d.seen {
		if seen.path != cwd do continue
		entry = {seen.path, seen.count + 1}
		ordered_remove(&d.seen, i)
		break
	}
	if entry.path == "" do entry.path = clone_string(cwd, s.allocator)
	append(&d.seen, entry)
	commands_set_cwd(s, cwd)
	if changed do emit(s, Cwd_Changed{})
}

// ---------------------------------------------------------------------------------------------------------------------
// Marks

@(private = "file")
add_mark :: proc(s: ^Session, mark: Mark) {
	#reverse for &old, i in s.marks {
		_, alive := marker_line(old.marker)
		if alive && (mark.id == "" || old.id != mark.id) do continue
		delete(old.id, s.allocator)
		marker_destroy(&old.marker)
		ordered_remove(&s.marks, i)
	}
	added := mark
	added.id = clone_string(mark.id, s.allocator)
	append(&s.marks, added)
	emit(s, Mark_Added{len(s.marks) - 1})
}

// Places a mark at a row, like OSC 633;SetMark at the cursor. An existing mark with the same id moves.
session_add_mark :: proc(s: ^Session, y: int, id := "", hidden := false) {
	add_mark(s, {id, marker_create(s, y), hidden})
	dispatch_events(s)
}

session_mark_row :: proc(s: ^Session, id: string) -> (y: int, ok: bool) {
	for mark in s.marks do if mark.id == id do return marker_line(mark.marker)
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Environment variables of the shell

@(private = "file")
environment_destroy :: proc(s: ^Session, e: ^Shell_Environment) {
	for key, value in e.values {
		delete(key, s.allocator)
		delete(value, s.allocator)
	}
	delete(e.values)
	e^ = {}
}

@(private = "file")
environment_put :: proc(s: ^Session, e: ^Shell_Environment, name: string, value: Maybe(string)) {
	if name in e.values {
		old_key, old_value := delete_key(&e.values, name)
		delete(old_key, s.allocator)
		delete(old_value, s.allocator)
	}
	if text, ok := value.?; ok do e.values[clone_string(name, s.allocator)] = clone_string(text, s.allocator)
}

@(private = "file")
environment_install :: proc(s: ^Session, fresh: Shell_Environment) {
	next := fresh
	same := len(next.values) == len(s.environment.values)
	if same do for key, value in next.values {
		if old, ok := s.environment.values[key]; !ok || old != value {
			same = false
			break
		}
	}
	if same {
		environment_destroy(s, &next)
		return
	}
	environment_destroy(s, &s.environment)
	s.environment = next
	emit(s, Environment_Changed{})
}

@(private = "file")
environment_set_json :: proc(s: ^Session, text: string, is_trusted: bool) {
	parsed, err := json.parse_string(text, allocator = context.temp_allocator)
	object, is_object := parsed.(json.Object)
	if err != .None || !is_object do return
	fresh := Shell_Environment{make(map[string]string, s.allocator), is_trusted}
	for key, value in object {
		if value_text, ok := value.(json.String); ok do environment_put(s, &fresh, key, string(value_text))
	}
	environment_install(s, fresh)
}

@(private = "file")
environment_start :: proc(s: ^Session, clear_all, is_trusted: bool) {
	if old, ok := &s.pending_environment.?; ok do environment_destroy(s, old)
	fresh := Shell_Environment{make(map[string]string, s.allocator), is_trusted}
	if !clear_all {
		fresh.is_trusted = is_trusted && s.environment.is_trusted
		for key, value in s.environment.values do environment_put(s, &fresh, key, value)
	}
	s.pending_environment = fresh
}

@(private = "file")
environment_change :: proc(s: ^Session, name: string, value: Maybe(string), is_trusted: bool) {
	pending := (&s.pending_environment.?) or_else nil
	if pending == nil do return
	environment_put(s, pending, name, value)
	pending.is_trusted &&= is_trusted
}

@(private = "file")
environment_end :: proc(s: ^Session, is_trusted: bool) {
	pending, is_pending := s.pending_environment.?
	if !is_pending do return
	s.pending_environment = nil
	pending.is_trusted &&= is_trusted
	environment_install(s, pending)
}
