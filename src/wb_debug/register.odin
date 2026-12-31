// Written for Hypercode; the containers and views follow vscode/src/vs/workbench/contrib/debug/browser/{debug.contribution,welcomeView}.ts and
// vscode/src/vs/workbench/contrib/debug/browser/debugService.ts (MIT).
// The entry point: the application calls register_debug once, before the first window opens, and set_hooks when it has a terminal.
package wb_debug

import "hc:base"
import "hc:platform"
import wb "hc:workbench"

@(private)
VIEWLET :: "workbench.view.debug"

@(private = "file")
STOP_TIME :: 4000.0 // milliseconds that the programs have to end when the window closes

register_debug :: proc() {
	keys_register()
	settings_register()
	colors_register()
	views_register()
	commands_register()
	process_picker_register()
	quick_access_register()
	disassembly_register()
	memory_register()
	wb.register_feature({id = FEATURE, phase = .Starting, create = create, destroy = destroy})
	wb.register_feature({id = FEATURE + ".parts", phase = .Ready, create = create_parts})
	wb.register_close_participant({id = FEATURE, before_close = before_close, will_close = will_close})
}

@(private = "file")
views_register :: proc() {
	wb.register_view_container({
		id = VIEWLET, title = "Run and Debug", icon = {id = "debug-alt"}, order = 3, location = .Side_Bar,
		open_command = wb.View_Open_Command{id = VIEWLET, title = "Run and Debug", mnemonic_title = "&&Run", keybinding = {primary = CMD | SHIFT | code(.Key_D)}},
	})
	normal := is(.Ux, "default")
	wb.register_view({
		id = VARIABLES_VIEW, container_id = VIEWLET, name = "Variables", icon = {id = "debug-alt"}, order = 10, weight = 40, when_ = normal, create = variables_view_create,
		focus_command = wb.View_Open_Command{id = "workbench.debug.action.focusVariablesView", title = "Focus on Variables View"},
	})
	wb.register_view({
		id = WATCH_VIEW, container_id = VIEWLET, name = "Watch", icon = {id = "debug-alt"}, order = 20, weight = 10, when_ = normal, create = watch_view_create,
		focus_command = wb.View_Open_Command{id = "workbench.debug.action.focusWatchView", title = "Focus on Watch View"},
	})
	wb.register_view({
		id = CALL_STACK_VIEW, container_id = VIEWLET, name = "Call Stack", icon = {id = "debug-alt"}, order = 30, weight = 30, when_ = normal, create = call_stack_view_create,
		focus_command = wb.View_Open_Command{id = "workbench.debug.action.focusCallStackView", title = "Focus on Call Stack View"},
	})
	wb.register_view({
		id = LOADED_VIEW, container_id = VIEWLET, name = "Loaded Scripts", icon = {id = "debug-alt"}, order = 35, weight = 5, collapsed = true,
		when_ = all(has(.Loaded_Scripts_Supported), normal), create = loaded_view_create,
	})
	wb.register_view({
		id = BREAKPOINTS_VIEW, container_id = VIEWLET, name = "Breakpoints", icon = {id = "debug-alt"}, order = 40, weight = 20,
		when_ = any_of(has(.Breakpoints_Exist), normal, has(.Has_Debugged)), create = breakpoints_view_create,
		focus_command = wb.View_Open_Command{id = "workbench.debug.action.focusBreakpointsView", title = "Focus on Breakpoints View"},
	})

	welcome :: "workbench.debug.welcome"
	wb.register_view({id = welcome, container_id = VIEWLET, name = "Run", icon = {id = "debug-alt"}, order = 1, weight = 40, when_ = is(.Ux, "simple")})
	folder := platform.context_key_expr_not_equals("workbenchState", "empty")
	no_folder := platform.context_key_expr_equals("workbenchState", "empty")
	wb.register_view_welcome_content({view_id = welcome, content = "[Run and Debug](command:workbench.action.debug.start)", order = 1})
	wb.register_view_welcome_content({view_id = welcome, content = "To customize Run and Debug [create a launch.json file](command:debug.addConfiguration).", when_ = folder, order = 2})
	wb.register_view_welcome_content({view_id = welcome, content = "To customize Run and Debug, [open a folder](command:workbench.action.files.openFolder) and create a launch.json file.", when_ = no_folder, order = 3})

	wb.register_view_container({
		id = REPL_CONTAINER, title = "Debug Console", icon = {id = "debug-console"}, order = 2, location = .Panel, hide_if_empty = true, merge_single_view = true,
		open_command = wb.View_Open_Command{id = "workbench.debug.action.toggleRepl", title = "Debug Console", mnemonic_title = "De&&bug Console", keybinding = {primary = CMD | SHIFT | code(.Key_Y)}},
	})
	wb.register_view({id = REPL_VIEW, container_id = REPL_CONTAINER, name = "Debug Console", icon = {id = "debug-console"}, cannot_hide = true, create = console_view_create})
}

// ---- A window

@(private = "file")
create :: proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
	h := heap()
	d := wb.sh_new(Debug)
	d.w = w
	d.handle = handle_add(d)
	d.activated, d.selected = true, -1
	d.store.items.allocator, d.launch_watch.items.allocator = h, h
	d.sessions.allocator, d.breakpoints.allocator, d.modes.allocator, d.watches.allocator = h, h, h, h
	d.launches.allocator, d.editors.allocator, d.progress.allocator = h, h, h
	d.send_on_save.allocator = h
	launches_init(d)
	breakpoints_load(d)
	watches_load(d)
	breakpoints_listen(d)
	sessions_listen(d)
	toolbar_items_register(d) // before the title of the side bar asks for its items
	update_keys(d)
	base.store_add(&d.store, base.subscribe(&d.on_did_change, d, proc(data: rawptr, _: Change) {update_keys((^Debug)(data))}))
	return d
}

// The editor area and the bars exist now.
@(private = "file")
create_parts :: proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
	d := debug_of(w)
	sources_register(d)
	editors_start(d)
	toolbar_create(d)
	status_create(d)
	return nil
}

@(private = "file")
destroy :: proc(instance: rawptr) {
	d := (^Debug)(instance)
	d.closing = true
	d.start_token += 1
	base.store_destroy(&d.store)
	if d.status != nil do status_destroy(d)
	if d.toolbar != nil do toolbar_destroy(d)
	editors_stop(d)
	#reverse for s in d.sessions do progress_end_all(s)
	delete(d.progress)
	sessions_destroy(d)
	watches_destroy(d)
	for b in d.breakpoints do breakpoint_destroy(b)
	delete(d.breakpoints)
	for m in d.modes {
		wb.sh_drop(m.mode)
		wb.sh_drop(m.label)
		wb.sh_drop(m.description)
	}
	delete(d.modes)
	for key in d.send_on_save do delete(key, heap())
	delete(d.send_on_save)
	launches_destroy(d)
	for entry in d.environment do delete(entry, heap())
	delete(d.environment, heap())
	for text in ([?]string{d.selected_name, d.selected_type, d.run_to, d.target_breakpoint, d.replaced_breakpoint}) do wb.sh_drop(text)
	keys_destroy(d)
	base.emitter_destroy(&d.on_did_change)
	handle_remove(d.handle)
	wb.sh_free_later(d)
}

// ---- Closing

// Asks only. The sessions go on until everybody has agreed.
@(private = "file")
before_close :: proc(w: ^wb.Workbench, reason: wb.Close_Reason) -> ^base.Promise(bool) {
	d := debug_of(w)
	if d == nil || wb.sh_string(w, "debug.confirmOnExit", "always") == "never" do return nil
	count := 0
	for s in live_sessions(d) do if s.parent == 0 do count += 1
	if count == 0 && d.starting == 0 do return nil
	dialog := w.services.dialog
	p := dialog.confirm(dialog.data, {
		type = .Warning, primary_button = "&&Stop Debugging",
		message = "There are active debug sessions, are you sure you want to stop them?" if count > 1 else "There is an active debug session, are you sure you want to stop it?",
	})
	defer base.promise_release(p)
	return base.promise_map(p, nil, proc(_: rawptr, answer: platform.Confirmation_Result) -> (bool, base.Error) {return !answer.confirmed, nil})
}

// Nobody objected: the programs get a moment to end by themselves. What is left dies with its adapter.
@(private = "file")
will_close :: proc(w: ^wb.Workbench, reason: wb.Close_Reason) -> ^base.Promise(struct{}) {
	d := debug_of(w)
	if d == nil do return nil
	d.closing = true
	d.start_token += 1
	// A program that ran before the debugger came goes on without it
	for s in live_sessions(d) do stop_session(d, s, s.is_attach)
	if len(live_sessions(d)) == 0 do return nil
	Wait :: struct {
		d:    Handle,
		left: int,
		out:  ^base.Promise(struct{}),
	}
	wait := wb.sh_new(Wait)
	wait^ = {d.handle, int(STOP_TIME / 50), base.promise_create(struct{})}
	out := base.promise_retain(wait.out)
	look :: proc(data: rawptr) {
		wait := (^Wait)(data)
		d := get_debug(wait.d)
		wait.left -= 1
		if d != nil && wait.left > 0 && len(live_sessions(d)) > 0 {
			base.set_timeout(50, wait, look)
			return
		}
		base.promise_resolve(wait.out, struct{}{})
		base.promise_release(wait.out)
		free(wait, heap())
	}
	base.set_timeout(50, wait, look)
	return out
}
