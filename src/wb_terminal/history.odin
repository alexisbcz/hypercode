// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/terminalContrib/history/{browser/terminalRunRecentQuickPick,common/history}.ts (MIT)
// Commands and directories of all terminals, also of earlier sessions and of the history files of the shells.
package wb_terminal

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "hc:base"
import "hc:platform"
import "hc:platform_ui"
import "hc:pty"
import "hc:terminal"
import wb "hc:workbench"

History_Kind :: enum u8 {
	Command,
	Directory,
}

@(private)
History :: struct {
	w:       ^wb.Workbench,
	entries: [History_Kind][dynamic]string, // owned, the newest last
}

@(private = "file")
STORAGE := [History_Kind]string {
	.Command = "terminal.history.entries.commands",
	.Directory = "terminal.history.entries.dirs",
}

@(private = "file")
FILE_LIMIT :: 1000

@(private)
history_create :: proc(w: ^wb.Workbench) -> ^History {
	h := wb.sh_new(History)
	h.w = w
	for &list in h.entries do list.allocator = wb.sh_heap()
	history_load(h)
	return h
}

@(private)
history_destroy :: proc(h: ^History) {
	for &list in h.entries {
		for s in list do wb.sh_drop(s)
		delete(list)
	}
	free(h, wb.sh_heap())
}

// Other windows add to the same history.
@(private = "file")
history_load :: proc(h: ^History) {
	for &list, kind in h.entries {
		stored := js_strings(platform.storage_service_get_object(h.w.services.storage, STORAGE[kind], .Application, context.temp_allocator))
		for s in list do wb.sh_drop(s)
		clear(&list)
		for s in stored do append(&list, wb.sh_clone(s))
	}
}

@(private = "file")
history_store :: proc(h: ^History, kind: History_Kind) {
	a := base.js_array_create(context.temp_allocator)
	for s in h.entries[kind] do append(&a.items, base.Js_Value(s))
	platform.storage_service_store(h.w.services.storage, STORAGE[kind], a, .Application, .Machine)
}

@(private = "file")
history_add :: proc(h: ^History, kind: History_Kind, text: string) {
	limit := int(wb.sh_number(h.w, PREFIX + "shellIntegration.history", 100))
	if limit <= 0 || text == "" do return
	history_load(h)
	list := &h.entries[kind]
	for s, i in list do if s == text {
		wb.sh_drop(s)
		ordered_remove(list, i)
		break
	}
	append(list, wb.sh_clone(text))
	for len(list) > limit {
		wb.sh_drop(list[0])
		ordered_remove(list, 0)
	}
	history_store(h, kind)
}

@(private)
history_add_command :: proc(i: ^Instance, c: ^terminal.Command) {
	// As in the shells, a space in front keeps a command out of the history
	if i.launch.kind != .Shell || c == nil || strings.has_prefix(c.command_line, " ") do return
	history_add(i.t.history, .Command, strings.trim_space(c.command_line))
}

@(private)
history_add_directory :: proc(i: ^Instance) {
	if i.launch.kind != .Shell || i.session == nil do return
	history_add(i.t.history, .Directory, terminal.session_current_directory(i.session, context.temp_allocator))
}

@(private)
history_clear :: proc(h: ^History) {
	for &list, kind in h.entries {
		for s in list do wb.sh_drop(s)
		clear(&list)
		platform.storage_service_remove(h.w.services.storage, STORAGE[kind], .Application)
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Files of the shells

@(private = "file")
Shell_File :: struct {
	path:  string, // owned
	shell: terminal.Shell_Type,
}

// The newest first, without repetitions, in `allocator`.
@(private)
parse_shell_history :: proc(bytes: []u8, shell: terminal.Shell_Type, limit: int, allocator := context.allocator) -> []string {
	all := make([dynamic]string, context.temp_allocator)
	text := string(bytes)
	#partial switch shell {
	case .Fish:
		for line in strings.split_lines_iterator(&text) {
			if !strings.has_prefix(line, "- cmd: ") do continue
			command, _ := strings.replace_all(line[7:], "\\n", "\n", context.temp_allocator)
			command, _ = strings.replace_all(command, "\\\\", "\\", context.temp_allocator)
			append(&all, command)
		}
	case .Zsh:
		// zsh writes some bytes as 0x83 and the byte xor 32
		plain := make([dynamic]u8, 0, len(bytes), context.temp_allocator)
		for i := 0; i < len(bytes); i += 1 {
			if bytes[i] == 0x83 && i + 1 < len(bytes) {
				i += 1
				append(&plain, bytes[i] ~ 32)
			} else do append(&plain, bytes[i])
		}
		text = string(plain[:])
		joined := strings.builder_make(context.temp_allocator)
		for line in strings.split_lines_iterator(&text) {
			l := line
			if strings.builder_len(joined) == 0 && strings.has_prefix(l, ": ") {
				if semicolon := strings.index_byte(l, ';'); semicolon > 0 do l = l[semicolon + 1:]
			}
			if strings.has_suffix(l, "\\") {
				strings.write_string(&joined, l[:len(l) - 1])
				strings.write_byte(&joined, '\n')
				continue
			}
			strings.write_string(&joined, l)
			append(&all, strings.clone(strings.to_string(joined), context.temp_allocator))
			strings.builder_reset(&joined)
		}
	case:
		for line in strings.split_lines_iterator(&text) do if !strings.has_prefix(line, "#") do append(&all, line)
	}
	seen := make(map[string]struct{}, context.temp_allocator)
	out := make([dynamic]string, allocator)
	#reverse for command in all {
		trimmed := strings.trim_space(command)
		if trimmed == "" || trimmed in seen do continue
		seen[trimmed] = {}
		append(&out, strings.clone(trimmed, allocator))
		if len(out) >= limit do break
	}
	return out[:]
}

@(private = "file")
shell_history_path :: proc(i: ^Instance) -> string {
	home := pty.home_directory(context.temp_allocator)
	#partial switch i.session.shell_type {
	case .Zsh, .Bash:
		if path, ok := env_lookup(i.t.environment, "HISTFILE"); ok && path != "" && base.path_is_absolute(path) do return path
		return base.path_join(home, ".zsh_history" if i.session.shell_type == .Zsh else ".bash_history", allocator = context.temp_allocator)
	case .Fish:
		if path, ok := env_lookup(i.t.environment, "XDG_DATA_HOME"); ok && path != "" do return base.path_join(path, "fish/fish_history", allocator = context.temp_allocator)
		return base.path_join(home, ".local/share/fish/fish_history", allocator = context.temp_allocator)
	case .Pwsh:
		if base.IS_WINDOWS {
			data, _ := env_lookup(i.t.environment, "APPDATA")
			return base.path_join(data, "Microsoft/Windows/PowerShell/PSReadLine/ConsoleHost_history.txt", allocator = context.temp_allocator) if data != "" else ""
		}
		return base.path_join(home, ".local/share/powershell/PSReadLine/ConsoleHost_history.txt", allocator = context.temp_allocator)
	}
	return ""
}

// ---------------------------------------------------------------------------------------------------------------------
// Pickers

@(private = "file")
Recent :: struct {
	instance:    int,
	kind:        History_Kind,
	insert_only: bool,
	window:      int,
}

@(private = "file")
OUTPUT_BUTTON := platform_ui.Quick_Input_Button{icon_class = "codicon codicon-output", tooltip = "View Command Output"}
@(private = "file")
OUTPUT_BUTTONS := [?]^platform_ui.Quick_Input_Button{&OUTPUT_BUTTON}

@(private)
history_pick :: proc(i: ^Instance, kind: History_Kind) {
	if i.session == nil do return
	r := wb.sh_new(Recent)
	r^ = {instance = i.id, kind = kind, window = i.t.w.id}
	path := shell_history_path(i) if kind == .Command else ""
	if path == "" {
		recent_show(r, nil)
		return
	}
	file := wb.sh_new(Shell_File)
	file^ = {wb.sh_clone(path), i.session.shell_type}
	p := base.promise_from_job(file, proc(data: rawptr, _: ^base.Job) -> ([]string, base.Error) {
		file := (^Shell_File)(data)
		bytes, err := os.read_entire_file(file.path, context.temp_allocator)
		if err != nil do return nil, nil // no history yet
		return parse_shell_history(bytes, file.shell, FILE_LIMIT, wb.sh_heap()), nil
	}, proc(data: rawptr) {
		file := (^Shell_File)(data)
		wb.sh_drop(file.path)
		free(file, wb.sh_heap())
	}, nil, proc(list: []string) {list_free(list)})
	defer base.promise_release(p)
	_ = base.promise_then(p, r, proc(data: rawptr, list: []string, _: base.Error) {recent_show((^Recent)(data), list)}, free_ref)
}

@(private = "file")
recent_show :: proc(r: ^Recent, file: []string) {
	w := wb.application_get_window(r.window)
	i := instance_from_id(terminals_of(w), r.instance) if w != nil else nil
	if i == nil || i.session == nil {
		free(r, wb.sh_heap())
		return
	}
	t := i.t
	history_load(t.history)
	l := pick_list_create()
	seen := make(map[string]struct{}, context.temp_allocator)
	one_line :: proc(command: string) -> string {
		out, _ := strings.replace_all(command, "\n", "⏎", context.temp_allocator)
		return out
	}
	if r.kind == .Command {
		if c := terminal.commands_executing(i.session); c != nil && c.command_line != "" {
			pick_list_separator(l, "currently executing")
			item := pick_list_add(l, c.command_line, one_line(c.command_line), c.cwd)
			item.icon_class = "codicon codicon-play"
			seen[c.command_line] = {}
		}
		first := true
		#reverse for c, index in terminal.commands_list(i.session) {
			line := strings.trim_space(c.command_line)
			if line == "" || line in seen do continue
			seen[line] = {}
			if first do pick_list_separator(l, "recent commands")
			first = false
			description := c.cwd
			code, has_code := c.exit_code.?
			ok := !has_code || code == 0
			if !ok do description = fmt.tprintf("failed (%d) %s", code, c.cwd)
			item := pick_list_add(l, line, one_line(line), description)
			item.icon_class = "codicon codicon-pass" if ok else "codicon codicon-error"
			item.buttons = OUTPUT_BUTTONS[:]
			item.data = rawptr(uintptr(index + 1))
		}
	}
	first := true
	#reverse for s in t.history.entries[r.kind] {
		if s in seen do continue
		seen[s] = {}
		if first do pick_list_separator(l, "previous sessions" if r.kind == .Command else "recent directories")
		first = false
		pick_list_add(l, s, one_line(s))
	}
	first = true
	for s in file {
		if s in seen do continue
		seen[s] = {}
		if first do pick_list_separator(l, "shell history")
		first = false
		pick_list_add(l, s, one_line(s))
	}
	if len(l.items) == 0 {
		pick_list_destroy(l)
		free(r, wb.sh_heap())
		platform.notification_service_info(w.services.notification, "There are no recent commands yet." if r.kind == .Command else "There are no recent directories yet.")
		return
	}
	context_keys_picker(t, true)
	pick_show(w, l, {
		placeholder = "Select a command to run (hold Option-key to edit the command)" if r.kind == .Command else "Select a directory to go to (hold Option-key to edit the command)",
		match_on_description = true, sort_by_label = false, data = r,
		on_key_mods = proc(data: rawptr, mods: platform_ui.Key_Mods) {(^Recent)(data).insert_only = mods.alt},
		on_did_trigger_item_button = proc(data: rawptr, pick: ^platform_ui.Quick_Pick, e: platform_ui.Quick_Pick_Item_Button_Event) {
			recent := (^Recent)(data)
			window := wb.application_get_window(recent.window)
			instance := instance_from_id(terminals_of(window), recent.instance) if window != nil else nil
			if instance == nil || instance.session == nil do return
			index := int(uintptr(e.item.data)) - 1
			list := terminal.commands_list(instance.session)
			if index < 0 || index >= len(list) do return
			show_command_output(instance, list[index])
			platform_ui.quick_input_hide(pick)
		},
	}, r, proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
		recent := (^Recent)(data)
		instance := instance_from_id(terminals_of(w), recent.instance)
		if item == nil || instance == nil || instance.session == nil do return
		text := item.id
		if recent.kind == .Directory do text = cd_command(shell_name(instance), text)
		// What the user typed so far would mix with it
		if instance.session.shell_type != .Unknown && instance.session.shell_type != .Other do instance_send_raw(instance, "\x15" if instance.session.shell_type != .Pwsh else "\x03")
		instance_send_text(instance, text, !recent.insert_only)
		instance_show(instance)
	}, proc(data: rawptr) {
		recent := (^Recent)(data)
		if window := wb.application_get_window(recent.window); window != nil do if terminals := terminals_of(window); terminals != nil do context_keys_picker(terminals, false)
		free(recent, wb.sh_heap())
	})
}

// In an editor without a file.
@(private)
show_command_output :: proc(i: ^Instance, c: ^terminal.Command) {
	output, ok := terminal.command_output(i.session, c, context.temp_allocator)
	if !ok || output == "" {
		platform.notification_service_info(i.t.w.services.notification, "The command has no output.")
		return
	}
	when_ := ""
	if c.finished do when_ = fmt.tprintf("%s (%v)", c.command_line, time.duration_round(c.duration, time.Millisecond))
	w := i.t.w
	base.promise_release(w.editors.open(w.editors.data, {contents = output, language_id = "plaintext", label = when_}, .Active_Group))
}

@(private = "file")
cd_command :: proc(shell, folder: string) -> string {
	text := strings.concatenate({"cd ", shell_quote(folder)}, context.temp_allocator)
	when ODIN_OS == .Windows do switch shell_kind(shell) {
	case .Cmd: text = strings.concatenate({"cd /d ", cmd_quote(folder)}, context.temp_allocator)
	case .Power_Shell: text = strings.concatenate({"cd ", power_shell_quote(folder)}, context.temp_allocator)
	case .Posix:
	}
	return text
}

// For POSIX shells and fish: safe text stays as it is, the rest gets single quotes.
@(private)
shell_quote :: proc(text: string, allocator := context.temp_allocator) -> string {
	safe := text != ""
	for c in text do switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '/', '.', '_', '-', '+', ',', ':', '@', '%', '=':
	case: safe = false
	}
	if safe && text[0] != '=' do return strings.clone(text, allocator)
	inner, _ := strings.replace_all(text, "'", "'\\''", context.temp_allocator)
	return strings.concatenate({"'", inner, "'"}, allocator)
}
