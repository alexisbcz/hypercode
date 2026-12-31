// Ported from vscode/src/vs/workbench/browser/parts/editor/editorCommands.ts (registerOpenEditorAPICommands) and
// vscode/src/vs/workbench/browser/actions/workspaceCommands.ts (MIT)
// Commands behind `vscode.open`, `vscode.diff` and others, that the extension host calls by their private names.
package wb_ext_host

import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

// A resource is a text for commands of the editor, and an object when a button or a link brings it.
@(private = "file")
resource_arg :: proc(args: []any, index: int) -> (uri: base.Uri, ok: bool) {
	v := platform.command_arg_js(args, index)
	if text, is_text := v.(string); is_text do return base.uri_parse(text, allocator = context.temp_allocator)
	return x.uri_of(v)
}

// [column, options]
@(private = "file")
open_options :: proc(args: []any, index: int) -> (position: int, options: platform.Text_Editor_Options) {
	pair := x.js_items(platform.command_arg_js(args, index))
	position = ACTIVE_GROUP
	if len(pair) > 0 && pair[0] != nil do position = int(pair[0].(f64) or_else ACTIVE_GROUP)
	if len(pair) > 1 do options = show_options(pair[1])
	return
}

@(private = "file")
done :: proc(p: ^base.Promise($T)) -> Value_Promise {
	defer base.promise_release(p)
	return base.promise_map(p, nil, proc(_: rawptr, _: T) -> (base.Js_Value, base.Error) {return nil, nil})
}

@(private)
register_api_commands :: proc() {
	add :: proc(id: string, run: platform.Command_Handler) {
		if _, exists := platform.commands_registry_get_command(id); !exists do wb.register_disposable(platform.commands_registry_register_command(id, nil, run))
	}
	add("setContext", proc(_: rawptr, services: ^platform.Services, args: []any) -> Value_Promise {
		return platform.command_service_execute_command(services.commands, "_setContext", ..args)
	})
	add("_workbench.open", proc(_: rawptr, services: ^platform.Services, args: []any) -> Value_Promise {
		w := wb.workbench_of(services)
		uri, ok := resource_arg(args, 0)
		if !ok do return base.promise_rejected(base.Js_Value, base.error_create("Nothing to open: the resource is not valid."))
		position, options := open_options(args, 1)
		files := wb.editors_of(w).files
		if wb.text_files_can_open(files, uri) do return done(open_in_column(w, uri, options, position))
		return done(platform.opener_service_open(services.opener, uri, {open_external = true, from_user_gesture = true}))
	})
	add("_workbench.openWith", proc(_: rawptr, services: ^platform.Services, args: []any) -> Value_Promise {
		w := wb.workbench_of(services)
		uri, ok := resource_arg(args, 0)
		if !ok do return base.promise_rejected(base.Js_Value, base.error_create("Nothing to open: the resource is not valid."))
		position, options := open_options(args, 2)
		return done(open_in_column(w, uri, options, position))
	})
	add("_workbench.diff", proc(_: rawptr, services: ^platform.Services, args: []any) -> Value_Promise {
		w := wb.workbench_of(services)
		left, has_left := resource_arg(args, 0)
		right, has_right := resource_arg(args, 1)
		if !has_left || !has_right do return base.promise_rejected(base.Js_Value, base.error_create("A comparison needs two resources."))
		label := platform.command_arg_js(args, 2).(string) or_else ""
		position, options := open_options(args, 4)
		return done(wb.open_diff_editor(w, left, right, label, options, .Side_Group if position == SIDE_GROUP else .Active_Group))
	})
	add("_files.pickFolderAndOpen", proc(_: rawptr, services: ^platform.Services, _: []any) -> Value_Promise {
		return platform.command_service_execute_command(services.commands, "workbench.action.files.openFolder")
	})
	add("_files.windowOpen", proc(_: rawptr, services: ^platform.Services, args: []any) -> Value_Promise {
		options := platform.command_arg_js(args, 1)
		paths := make([dynamic]wb.Open_Path, context.temp_allocator)
		for item in x.js_items(platform.command_arg_js(args, 0)) {
			uri, ok := x.uri_of(x.js_get(item, "folderUri"))
			if !ok do uri, ok = x.uri_of(x.js_get(item, "workspaceUri"))
			if !ok do uri, ok = x.uri_of(x.js_get(item, "fileUri"))
			if ok && uri.scheme == base.SCHEMAS_FILE do append(&paths, wb.Open_Path{path = base.uri_fs_path(uri, context.temp_allocator)})
		}
		if len(paths) > 0 do wb.application_open_paths(paths[:], {window = wb.workbench_of(services).id, new_window = x.js_bool(options, "forceNewWindow"), reuse_window = x.js_bool(options, "forceReuseWindow")})
		return nil
	})
}
