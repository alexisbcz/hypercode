// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/services/configurationResolver/{common/variableResolver,browser/baseConfigurationResolverService}.ts (MIT)
// ${variables} in settings, tasks.json and launch.json. The synchronous part knows everything that needs no answer from the user or
// a command; variables_resolve asks for `${input:...}` and runs `${command:...}` as well.
package wb_terminal

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import "hc:base"
import eb "hc:editor_browser"
import ec "hc:editor_common"
import "hc:platform"
import "hc:platform_ui"
import "hc:pty"
import wb "hc:workbench"

// Everything is borrowed.
@(private)
Variable_Context :: struct {
	w:       ^wb.Workbench,
	folder:  ^platform.Workspace_Folder, // nil = the one of the active file
	cwd:     string, // of ${cwd}; "" = the folder
	results: ^map[string]string, // of inputs and commands, by the text between the braces
	strict:  bool, // an unknown value is an error instead of staying as it is
}

// Replaces what it knows and leaves the rest as it is.
@(private)
variables_resolve_sync :: proc(w: ^wb.Workbench, folder: ^platform.Workspace_Folder, text: string, allocator := context.temp_allocator) -> string {
	out, err := variables_text({w = w, folder = folder}, text, allocator)
	base.error_destroy(err)
	return out
}

@(private)
variables_text :: proc(c: Variable_Context, text: string, allocator := context.temp_allocator) -> (string, base.Error) {
	if !strings.contains(text, "${") do return strings.clone(text, allocator), nil
	b := strings.builder_make(allocator)
	rest := text
	for {
		start := strings.index(rest, "${")
		if start < 0 do break
		length := strings.index_byte(rest[start:], '}')
		if length < 0 do break
		strings.write_string(&b, rest[:start])
		name := rest[start + 2:start + length]
		value, known, err := variable_value(c, name)
		if err != nil {
			strings.builder_destroy(&b)
			return "", err
		}
		strings.write_string(&b, value if known else rest[start:start + length + 1])
		rest = rest[start + length + 1:]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b), nil
}

// The path of the active text file, "" when there is none.
@(private)
active_file_path :: proc(w: ^wb.Workbench, allocator := context.temp_allocator) -> string {
	if w.editors.active_input == nil do return ""
	input := w.editors.active_input(w.editors.data)
	if input == nil do return ""
	uri, ok := input.resource.?
	if !ok || uri.scheme != "file" do return ""
	return base.uri_fs_path(uri, allocator)
}

@(private)
active_code_editor :: proc(w: ^wb.Workbench) -> ^eb.Code_Editor {
	if w.editors.active_code_editor == nil do return nil
	return w.editors.active_code_editor(w.editors.data)
}

// The selection of the active editor, "" without one.
@(private)
active_selection_text :: proc(w: ^wb.Workbench, allocator := context.temp_allocator) -> string {
	editor := active_code_editor(w)
	if editor == nil do return ""
	model := eb.code_editor_get_model(editor)
	selection, ok := eb.code_editor_get_selection(editor).?
	if model == nil || !ok do return ""
	return base.utf16_to_string(ec.text_model_get_value_in_range(model, selection.range, allocator = context.temp_allocator), allocator)
}

// The value is in the temp allocator, or borrowed. `known` is false for a name that nobody defines.
@(private = "file")
variable_value :: proc(c: Variable_Context, name: string) -> (value: string, known: bool, err: base.Error) {
	w := c.w
	missing :: proc(c: Variable_Context, name, reason: string) -> (string, bool, base.Error) {
		if !c.strict do return "", false, nil
		return "", false, base.error_format(.Error, "Variable ${{%s}} can not be resolved. %s", name, reason, allocator = wb.sh_heap())
	}
	head, argument := name, ""
	has_argument := false
	if colon := strings.index_byte(name, ':'); colon >= 0 do head, argument, has_argument = name[:colon], name[colon + 1:], true

	file := ""
	if strings.has_prefix(head, "file") || strings.has_prefix(head, "relativeFile") do file = active_file_path(w)
	folder := c.folder
	if folder == nil do folder = folder_of_path(w, active_file_path(w))
	if folder == nil && len(w.workspace.folders) == 1 do folder = w.workspace.folders[0]
	if has_argument && head != "env" && head != "config" && head != "input" && head != "command" {
		folder = nil
		for f in w.workspace.folders do if f.name == argument do folder = f
		if folder == nil do return missing(c, name, "No such folder in the workspace.")
	}

	switch head {
	case "env":
		if !has_argument || argument == "" do return missing(c, name, "No environment variable name is given.")
		if t := terminals_of(w); t != nil {
			if text, ok := env_lookup(t.environment, argument); ok do return text, true, nil
		}
		return os.get_env(argument, context.temp_allocator), true, nil
	case "config":
		if !has_argument || argument == "" do return missing(c, name, "No settings name is given.")
		#partial switch v in platform.configuration_service_get_value(w.services.configuration, argument, overrides_for(folder)) {
		case string: return v, true, nil
		case f64, bool: return base.js_value_stringify(v, allocator = context.temp_allocator), true, nil
		case ^base.Js_Array, ^base.Js_Object: return missing(c, name, "The setting is a structured value.")
		}
		return missing(c, name, "The setting was not found.")
	case "input", "command":
		if c.results != nil {
			if text, ok := c.results[name]; ok do return text, true, nil
		}
		return missing(c, name, "It is not defined.")
	case "workspaceRoot", "workspaceFolder":
		if folder == nil do return missing(c, name, "Please open a folder.")
		return base.uri_fs_path(folder.uri, context.temp_allocator), true, nil
	case "workspaceRootFolderName", "workspaceFolderBasename":
		if folder == nil do return missing(c, name, "Please open a folder.")
		return base.posix_basename(base.uri_fs_path(folder.uri, context.temp_allocator)), true, nil
	case "cwd":
		if c.cwd != "" do return c.cwd, true, nil
		if folder != nil do return base.uri_fs_path(folder.uri, context.temp_allocator), true, nil
		return pty.home_directory(context.temp_allocator), true, nil
	case "userHome":
		return pty.home_directory(context.temp_allocator), true, nil
	case "execPath":
		if len(os.args) == 0 do return "", true, nil
		return os.args[0], true, nil
	case "pathSeparator", "/":
		return "/", true, nil
	case "lineNumber", "columnNumber":
		editor := active_code_editor(w)
		if editor == nil do return missing(c, name, "Make sure to have a line selected in the active editor.")
		position, ok := eb.code_editor_get_position(editor).?
		if !ok do return missing(c, name, "Make sure to have a line selected in the active editor.")
		return wb.sh_int(position.line_number if head == "lineNumber" else position.column), true, nil
	case "selectedText":
		editor := active_code_editor(w)
		if editor == nil do return missing(c, name, "Make sure to have some text selected in the active editor.")
		return active_selection_text(w), true, nil
	case "file", "fileWorkspaceFolder", "fileWorkspaceFolderBasename", "relativeFile", "relativeFileDirname", "fileDirname", "fileExtname", "fileBasename", "fileBasenameNoExtension", "fileDirnameBasename":
		if file == "" do return missing(c, name, "Please open an editor.")
		switch head {
		case "file": return file, true, nil
		case "fileDirname": return base.posix_dirname(file), true, nil
		case "fileDirnameBasename": return base.posix_basename(base.posix_dirname(file)), true, nil
		case "fileExtname": return base.posix_extname(file), true, nil
		case "fileBasename": return base.posix_basename(file), true, nil
		case "fileBasenameNoExtension":
			basename := base.posix_basename(file)
			return basename[:len(basename) - len(base.posix_extname(basename))], true, nil
		}
		owner := c.folder if c.folder != nil && (head == "relativeFile" || head == "relativeFileDirname") else folder_of_path(w, file)
		if owner == nil {
			if head == "relativeFile" do return file, true, nil
			if head == "relativeFileDirname" do return base.posix_dirname(file), true, nil
			return missing(c, name, "The file is in no folder of the workspace.")
		}
		root := base.uri_fs_path(owner.uri, context.temp_allocator)
		switch head {
		case "fileWorkspaceFolder": return root, true, nil
		case "fileWorkspaceFolderBasename": return base.posix_basename(root), true, nil
		case "relativeFile": return base.posix_relative(root, file, allocator = context.temp_allocator), true, nil
		}
		dir := base.posix_dirname(base.posix_relative(root, file, allocator = context.temp_allocator))
		return dir if dir != "" else ".", true, nil
	}
	return "", false, nil
}

// ---------------------------------------------------------------------------------------------------------------------
// With questions

// nil: the user cancelled. The value is borrowed from the promise.
Resolved_Variables :: struct {
	value:     base.Js_Value,
	cancelled: bool,
	arena:     ^mem.Dynamic_Arena,
}

@(private = "file")
Resolving :: struct {
	window:  int,
	folder:  int, // index, -1 = none
	arena:   ^mem.Dynamic_Arena, // goes to the result
	value:   base.Js_Value,
	inputs:  []base.Js_Value,
	cwd:     string,
	names:   [dynamic]string, // still to ask for
	next:    int,
	results: map[string]string,
	out:     ^base.Promise(Resolved_Variables),
}

// Replaces the variables in every string of a JSON value, for tasks.json and launch.json. `inputs` is the "inputs" array of that file,
// or nil. Rejects when a variable has no value. Do not call it in an untrusted folder: it may run commands.
variables_resolve :: proc(w: ^wb.Workbench, folder: ^platform.Workspace_Folder, value: base.Js_Value, inputs: base.Js_Value = nil, cwd := "") -> ^base.Promise(Resolved_Variables) {
	h := wb.sh_heap()
	r := wb.sh_new(Resolving)
	r.arena = wb.sh_new(mem.Dynamic_Arena)
	mem.dynamic_arena_init(r.arena, h, h)
	a := mem.dynamic_arena_allocator(r.arena)
	r.window, r.folder = w.id, -1
	for f, i in w.workspace.folders do if f == folder do r.folder = i
	r.value = base.js_value_clone(value, a)
	if list, ok := base.js_value_clone(inputs, a).(^base.Js_Array); ok do r.inputs = list.items[:]
	r.cwd = strings.clone(cwd, a)
	r.names.allocator, r.results.allocator = a, a
	collect_questions(r.value, &r.names)
	r.out = base.promise_create(Resolved_Variables, proc(value: Resolved_Variables) {
		if value.arena == nil do return
		mem.dynamic_arena_destroy(value.arena)
		free(value.arena, wb.sh_heap())
	})
	out := base.promise_retain(r.out)
	resolve_next(r)
	return out
}

@(private = "file")
collect_questions :: proc(value: base.Js_Value, names: ^[dynamic]string) {
	#partial switch v in value {
	case string:
		rest := v
		for {
			start := strings.index(rest, "${")
			if start < 0 do return
			length := strings.index_byte(rest[start:], '}')
			if length < 0 do return
			name := rest[start + 2:start + length]
			if (strings.has_prefix(name, "input:") || strings.has_prefix(name, "command:") || name == "defaultBuildTask") && !contains_string(names[:], name) do append(names, name)
			rest = rest[start + length + 1:]
		}
	case ^base.Js_Array:
		for item in v.items do collect_questions(item, names)
	case ^base.Js_Object:
		cursor: base.Js_Map_Cursor
		for {
			_, item := base.js_map_next(&v.props, &cursor) or_break
			collect_questions(item, names)
		}
	}
}

@(private = "file")
resolve_end :: proc(r: ^Resolving, err: base.Error, cancelled := false) {
	if err != nil do base.promise_reject(r.out, err)
	else if cancelled do base.promise_resolve(r.out, Resolved_Variables{cancelled = true})
	if err != nil || cancelled {
		mem.dynamic_arena_destroy(r.arena)
		free(r.arena, wb.sh_heap())
	}
	base.promise_release(r.out)
	free(r, wb.sh_heap())
}

@(private = "file")
resolve_next :: proc(r: ^Resolving) {
	w := wb.application_get_window(r.window)
	if w == nil {
		resolve_end(r, nil, true)
		return
	}
	a := mem.dynamic_arena_allocator(r.arena)
	folder := w.workspace.folders[r.folder] if r.folder >= 0 && r.folder < len(w.workspace.folders) else nil
	if r.next >= len(r.names) {
		c := Variable_Context{w = w, folder = folder, cwd = r.cwd, results = &r.results, strict = true}
		value, err := replace_all(c, r.value, a)
		if err != nil {
			resolve_end(r, err)
			base.error_destroy(err)
			return
		}
		base.promise_resolve(r.out, Resolved_Variables{value = value, arena = r.arena})
		resolve_end(r, nil)
		return
	}
	name := r.names[r.next]
	if strings.has_prefix(name, "command:") {
		run_command(r, w, name[len("command:"):], nil)
		return
	}
	if name == "defaultBuildTask" {
		ts := tasks_in(r.window)
		if ts == nil {
			resolve_end(r, nil, true)
			return
		}
		Question :: struct {
			r: ^Resolving, // nil once answered
		}
		q := wb.sh_new(Question)
		q.r = r
		tasks_fetch(ts, q, proc(ts: ^Tasks, set: ^Task_Set, data: rawptr) {
			question := (^Question)(data)
			resolving := question.r
			question.r = nil
			for t in set.tasks do if t.group == "build" && t.is_default {
				answered(resolving, t.label)
				return
			}
			failure := base.error_format(.Error, "There is no default build task for the variable ${{defaultBuildTask}}.", allocator = context.temp_allocator)
			resolve_end(resolving, failure)
		}, proc(data: rawptr) {
			question := (^Question)(data)
			if question.r != nil do resolve_end(question.r, nil, true)
			free(question, wb.sh_heap())
		})
		return
	}
	id := name[len("input:"):]
	input: ^base.Js_Object
	for item in r.inputs do if o, ok := item.(^base.Js_Object); ok && js_text(o, "id") == id do input = o
	if input == nil {
		err := base.error_format(.Error, "Undefined input variable '%s' encountered. Remove or define '%s' to continue.", id, id, allocator = context.temp_allocator)
		resolve_end(r, err)
		return
	}
	ask_input(r, w, folder, id, input)
}

@(private = "file")
answered :: proc(r: ^Resolving, value: string) {
	r.results[r.names[r.next]] = strings.clone(value, mem.dynamic_arena_allocator(r.arena))
	r.next += 1
	resolve_next(r)
}

@(private = "file")
run_command :: proc(r: ^Resolving, w: ^wb.Workbench, command: string, args: base.Js_Value) {
	p: ^base.Promise(base.Js_Value)
	if args != nil do p = platform.command_service_execute_command(w.services.commands, command, args)
	else do p = platform.command_service_execute_command(w.services.commands, command)
	defer base.promise_release(p)
	_ = base.promise_then(p, r, proc(data: rawptr, value: base.Js_Value, err: base.Error) {
		resolving := (^Resolving)(data)
		name := resolving.names[resolving.next]
		if err != nil {
			if base.is_cancellation_error(err) do resolve_end(resolving, nil, true)
			else do resolve_end(resolving, err)
			return
		}
		#partial switch v in value {
		case string: answered(resolving, v)
		case nil, base.Js_Null: resolve_end(resolving, nil, true)
		case:
			failure := base.error_format(.Error, "Cannot substitute command variable '%s' because command did not return a result of type string.", name, allocator = context.temp_allocator)
			resolve_end(resolving, failure)
		}
	}, proc(data: rawptr) {resolve_end((^Resolving)(data), nil, true)})
}

@(private = "file")
INPUTS_KEY :: "configresolver.inputs"

@(private = "file")
input_remembered :: proc(w: ^wb.Workbench, id: string, allocator: runtime.Allocator) -> string {
	stored := platform.storage_service_get_object(w.services.storage, INPUTS_KEY, .Workspace, context.temp_allocator)
	if o, ok := stored.(^base.Js_Object); ok do return strings.clone(js_text(o, id), allocator)
	return ""
}

@(private = "file")
input_remember :: proc(w: ^wb.Workbench, id, value: string) {
	stored := platform.storage_service_get_object(w.services.storage, INPUTS_KEY, .Workspace, context.temp_allocator)
	o, ok := stored.(^base.Js_Object)
	if !ok do o = base.js_object_create(context.temp_allocator)
	base.js_object_set(o, id, value)
	platform.storage_service_store(w.services.storage, INPUTS_KEY, o, .Workspace, .Machine)
}

@(private = "file")
ask_input :: proc(r: ^Resolving, w: ^wb.Workbench, folder: ^platform.Workspace_Folder, id: string, input: ^base.Js_Object) {
	default := variables_resolve_sync(w, folder, js_text(input, "default"))
	description := js_text(input, "description")
	remembered := input_remembered(w, id, context.temp_allocator)
	switch js_text(input, "type") {
	case "promptString":
		if description == "" {
			resolve_end(r, invalid_input(id, "description"))
			return
		}
		Prompt :: struct {
			r:        ^Resolving,
			id:       string,
			password: bool,
		}
		password := js_flag(input, "password")
		p := wb.sh_new(Prompt)
		p^ = {r, strings.clone(id, wb.sh_heap()), password}
		value := remembered if remembered != "" && !password else default
		result := platform_ui.quick_input_service_input(w.ui.quick_input, {prompt = description, value = value, password = password, ignore_focus_lost = true})
		defer base.promise_release(result)
		_ = base.promise_then(result, p, proc(data: rawptr, value: Maybe(string), err: base.Error) {
			prompt := (^Prompt)(data)
			resolving := prompt.r
			text, ok := value.?
			window := wb.application_get_window(resolving.window)
			if ok && err == nil && window != nil && !prompt.password do input_remember(window, prompt.id, text)
			wb.sh_drop(prompt.id)
			free(prompt, wb.sh_heap())
			if ok && err == nil do answered(resolving, text)
			else do resolve_end(resolving, nil, true)
		}, proc(data: rawptr) {
			prompt := (^Prompt)(data)
			resolve_end(prompt.r, nil, true)
			wb.sh_drop(prompt.id)
			free(prompt, wb.sh_heap())
		})
	case "pickString":
		options := js_items(input, "options")
		if len(options) == 0 {
			resolve_end(r, invalid_input(id, "options"))
			return
		}
		l := pick_list_create()
		preferred := remembered if remembered != "" else default
		// The remembered or default choice comes first
		for pass in 0 ..< 2 do for option in options {
			label, value := "", ""
			#partial switch v in option {
			case string: label, value = v, v
			case ^base.Js_Object: label, value = js_text(v, "label"), js_text(v, "value")
			case: continue
			}
			first := value == preferred
			if first != (pass == 0) do continue
			description_text := ""
			if first do description_text = "(Default)" if value == default else "(Last Used)"
			pick_list_add(l, value, label if label != "" else value, description_text)
		}
		Pick :: struct {
			r:        ^Resolving,
			id:       string,
			answered: bool,
		}
		p := wb.sh_new(Pick)
		p^ = {r = r, id = strings.clone(id, wb.sh_heap())}
		pick_show(w, l, {placeholder = description, match_on_detail = true, ignore_focus_lost = true, sort_by_label = false}, p, proc(data: rawptr, window: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
			pick := (^Pick)(data)
			if item == nil do return
			pick.answered = true
			input_remember(window, pick.id, item.id)
			answered(pick.r, item.id)
		}, proc(data: rawptr) {
			pick := (^Pick)(data)
			if !pick.answered do resolve_end(pick.r, nil, true)
			wb.sh_drop(pick.id)
			free(pick, wb.sh_heap())
		})
	case "command":
		command := js_text(input, "command")
		if command == "" {
			resolve_end(r, invalid_input(id, "command"))
			return
		}
		run_command(r, w, command, base.js_object_get(input, "args"))
	case:
		resolve_end(r, base.error_format(.Error, "Input variable '%s' can only be of type 'promptString', 'pickString', or 'command'.", id, allocator = context.temp_allocator))
	}
}

@(private = "file")
invalid_input :: proc(id, field: string) -> base.Error {
	return base.error_format(.Error, "Input variable '%s' must include '%s'.", id, field, allocator = context.temp_allocator)
}

@(private = "file")
replace_all :: proc(c: Variable_Context, value: base.Js_Value, allocator: runtime.Allocator) -> (out: base.Js_Value, err: base.Error) {
	#partial switch v in value {
	case string:
		return variables_text(c, v, allocator)
	case ^base.Js_Array:
		for &item in v.items do item = replace_all(c, item, allocator) or_return
		return v, nil
	case ^base.Js_Object:
		result := base.js_object_create(allocator)
		cursor: base.Js_Map_Cursor
		for {
			key, item := base.js_map_next(&v.props, &cursor) or_break
			base.js_object_set(result, key, replace_all(c, item, allocator) or_return)
		}
		return result, nil
	}
	return value, nil
}
