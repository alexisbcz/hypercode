// Written for Hypercode; behaviour follows the process pickers of vscode-python and vscode-go (MIT).
// `${command:pickProcess}` of launch configurations: the user chooses the process to attach to.
package wb_debug

import "core:os"
import "core:strconv"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

// Upstream each adapter brings its own command; the names of the common ones work as well.
@(private = "file")
PICKERS := [?]string{"pickProcess", "extension.pickNativeProcess", "debugpy.pickLocalProcess", "go.debug.pickProcess"}

@(private)
process_picker_register :: proc() {
	for id in PICKERS do _ = platform.commands_registry_register_command_handler(id, nil, pick_process)
}

@(private = "file")
pick_process :: proc(_: rawptr, services: ^platform.Services, _: []any) -> ^base.Promise(base.Js_Value) {
	w := platform.services_get(services, wb.Workbench)
	if w == nil do return base.promise_rejected(base.Js_Value, base.error_create("There is no window to choose a process in."))
	names, arguments := list_processes("comm"), list_processes("args")
	if len(names) == 0 do return base.promise_rejected(base.Js_Value, base.error_create("The running processes cannot be listed."))
	list := pick_list_create()
	own := os.get_pid()
	#reverse for p in names do if p.pid != own { // the newest first
		detail := p.text
		for a in arguments do if a.pid == p.pid do detail = a.text
		pick_list_add(list, p.id, p.text[strings.last_index_byte(p.text, '/') + 1:], p.id, detail)
	}
	out := platform.command_result_create()
	pick_show(w, list, platform_ui.Quick_Pick_Options{placeholder = "Select the process to attach to", match_on_description = true, match_on_detail = true}, base.promise_retain(out),
		proc(data: rawptr, _: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
			p := (^base.Promise(base.Js_Value))(data)
			if item != nil do base.promise_resolve(p, base.js_string(item.id, platform.command_result_allocator()))
			else do base.promise_resolve(p, nil)
		},
		proc(data: rawptr) {base.promise_release((^base.Promise(base.Js_Value))(data))})
	return out
}

@(private = "file")
Process_Line :: struct {
	pid:  int,
	id:   string,
	text: string,
}

// The processes of the user, in the order of their numbers.
@(private = "file")
list_processes :: proc(column: string) -> []Process_Line {
	when ODIN_OS == .Windows do return nil
	else {
		// One option per column: everything after "=" is a heading. `os` cannot wait for ps itself, which runs as another
		// user on macOS, so a shell does (the exit keeps it from becoming ps).
		script := strings.concatenate({"/bin/ps -xww -o pid= -o ", column, "=; exit 0"}, context.temp_allocator)
		_, output, _, err := os.process_exec({command = {"/bin/sh", "-c", script}}, context.temp_allocator)
		if err != nil do return nil
		out := make([dynamic]Process_Line, context.temp_allocator)
		text := string(output)
		for line in strings.split_lines_iterator(&text) {
			entry := strings.trim_space(line)
			space := strings.index_byte(entry, ' ')
			if space <= 0 do continue
			pid := strconv.parse_int(entry[:space], 10) or_continue
			append(&out, Process_Line{pid, entry[:space], strings.trim_space(entry[space:])})
		}
		return out[:]
	}
}
