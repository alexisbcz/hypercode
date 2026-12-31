// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/terminal/browser/{terminalInstance,terminalProcessManager}.ts (MIT)
// One terminal: its view, its session and process, its title, and what happens when the process ends.
package wb_terminal

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dom"
import "hc:platform"
import "hc:platform_ui"
import "hc:pty"
import "hc:terminal"
import tui "hc:terminal_ui"
import wb "hc:workbench"

// Makes a terminal that is in no group yet and starts it as soon as the environment is known. The launch is copied.
@(private)
instance_create :: proc(t: ^Terminals, launch: Launch) -> ^Instance {
	h := wb.sh_heap()
	context.allocator = h
	i := wb.sh_new(Instance)
	t.next_id += 1
	i.id, i.persistent_id, i.t = t.next_id, t.next_id, t
	i.launch = launch_clone(launch)
	i.statuses.allocator, i.queued.allocator, i.listeners.items.allocator = h, h, h
	doc := t.w.doc
	i.element = wb.sh_element(doc, "terminal-wrapper")
	i.host = wb.sh_append(i.element, "terminal-host")
	i.view = tui.view_create(doc, {
		font = t.settings.font, settings = t.settings.view, window = t.w.window, menus = platform_ui.context_menu_provider(t.w.services),
		on_event_data = i, on_event = view_event,
	}, h)
	dom.append_child(i.host, tui.view_element(i.view))
	instance_apply_theme(i)
	keys_attach(i)
	i.starting = true
	append(&t.instances, i)
	instance_update_title(i)
	return i
}

@(private)
instance_apply_theme :: proc(i: ^Instance) {
	background := "panel.background"
	if i.editor != nil do background = "editor.background"
	else if view := wb.views_get_view(i.t.w, VIEW_ID) if i.t.w.views != nil else nil; view != nil && view.container != nil && view.container.location != .Panel do background = "sideBar.background"
	app := wb.application()
	tui.view_set_theme(i.view, wb.application_theme(), app.themes.high_contrast, background)
}

@(private)
instance_apply_settings :: proc(i: ^Instance) {
	tui.view_set_settings(i.view, i.t.settings.view)
	tui.view_set_font(i.view, i.t.settings.font)
	if i.session != nil do terminal.session_set_settings(i.session, i.t.settings.session)
	instance_layout_fixed(i)
}

// ---------------------------------------------------------------------------------------------------------------------
// Start

@(private)
may_start :: proc(t: ^Terminals) -> bool {
	return wb.workspace_is_trusted(t.w) || wb.sh_bool(t.w, PREFIX + "allowInUntrustedWorkspace")
}

// Starts the process, or waits for what it needs. Safe to call again.
@(private)
instance_start :: proc(i: ^Instance) {
	t := i.t
	if i.disposed || i.started || t.closing do return
	i.starting = true
	if i.loading do return // the scrollback of the last session; its reader comes back
	if !may_start(t) {
		ref := instance_ref(i)
		p := wb.workspace_request_trust(t.w, "Creating a terminal process requires executing code")
		defer base.promise_release(p)
		_ = wb.sh_then(p, ref, proc(data: rawptr, trusted: bool, _: base.Error) {
			instance := instance_resolve((^Instance_Ref)(data))
			if instance == nil do return
			if trusted do instance_start(instance)
			else {
				if instance.launch.hook.on_failure != nil do instance.launch.hook.on_failure(instance.launch.hook.data, instance, "The workspace is not trusted.")
				instance_dispose(instance)
			}
		}, free_ref)
		return
	}
	if !t.environment_ready do return // environment_load comes back

	folder := folder_of_path(t.w, i.launch.cwd) if i.launch.cwd != "" else active_folder(t.w)
	cwd := i.launch.cwd
	if cwd == "" do cwd = initial_directory(t, folder)
	if i.restored_cwd && !os.is_dir(cwd) do cwd = pty.home_directory(context.temp_allocator)
	wb.sh_assign(&i.last_context, base.uri_fs_path(folder.uri, context.temp_allocator) if folder != nil else "")

	i.starting, i.started, i.exited = false, true, false
	options := terminal.Options {
		shell = i.launch.shell, args = i.launch.args, login = i.launch.login, cwd = cwd,
		env = build_environment(t, folder, i.launch.env), version = wb.APPLICATION_VERSION,
		disable_shell_integration = i.launch.no_shell_integration || !wb.sh_bool(t.w, PREFIX + "shellIntegration.enabled", true),
		scrollback_lines = t.settings.scrollback, settings = t.settings.session,
		host = {data = i, clipboard_write = clipboard_write, clipboard_read = clipboard_read},
		on_event_data = i, on_event = session_event,
	}
	piped := i.launch.hook.on_output != nil
	if i.session == nil {
		if piped {
			options.no_process = true
			options.host.write = piped_input
		}
		session, err := tui.view_open(i.view, options, wb.sh_heap())
		if err != nil {
			instance_failed(i, create_error_text(err, i, cwd))
			return
		}
		i.session = session
		terminal.session_set_link_options(session, t.link_options)
		if i.restored_text != "" {
			terminal.session_feed(session, transmute([]u8)i.restored_text)
			terminal.session_feed(session, transmute([]u8)string("\x1b[0m\r\n\x1b[2m History restored \x1b[0m\r\n\r\n"))
			wb.sh_assign(&i.restored_text, "")
		}
	}
	if i.launch.initial_text != "" do terminal.session_feed(i.session, transmute([]u8)i.launch.initial_text)
	if piped {
		if err := piped_start(i, options); err != .None {
			instance_failed(i, create_error_text(err, i, cwd))
			return
		}
	} else if i.session.process != nil {
		i.shell_pid = pty.shell_pid(i.session.process)
	}
	if i.launch.hook.on_start != nil do i.launch.hook.on_start(i.launch.hook.data, i, i.shell_pid)
	// With shell integration the first prompt tells when the shell reads
	base.clear_timeout(i.ready_timer)
	i.ready_timer = base.set_timeout(500 if options.disable_shell_integration || piped else 3000, i, proc(data: rawptr) {
		instance := (^Instance)(data)
		instance.ready_timer = 0
		instance_set_ready(instance)
	})
	instance_update_title(i)
	context_keys_update(t)
}

@(private = "file")
create_error_text :: proc(err: terminal.Create_Error, i: ^Instance, cwd: string) -> string {
	shell := i.launch.shell if i.launch.shell != "" else pty.default_shell(context.temp_allocator)
	if e, ok := err.(pty.Error); ok {
		#partial switch e {
		case .Shell_Not_Found: return fmt.tprintf("Path to shell executable \"%s\" does not exist", shell)
		case .Working_Directory: return fmt.tprintf("Starting directory (cwd) \"%s\" does not exist", cwd)
		case .Exec_Failed: return fmt.tprintf("Shell executable \"%s\" cannot be executed", shell)
		case .No_Device: return "No pseudo-terminal is available"
		}
		return fmt.tprintf("%v", e)
	}
	return fmt.tprintf("%v", err)
}

@(private = "file")
instance_failed :: proc(i: ^Instance, reason: string) {
	i.exited = true
	if i.launch.hook.on_failure != nil do i.launch.hook.on_failure(i.launch.hook.data, i, reason)
	platform.notification_service_error(i.t.w.services.notification, fmt.tprintf("The terminal process failed to launch: %s.", reason))
	instance_dispose(i)
}

@(private)
instance_set_ready :: proc(i: ^Instance) {
	if i.ready || i.disposed do return
	i.ready = true
	base.clear_timeout(i.ready_timer)
	i.ready_timer = 0
	queued := i.queued
	i.queued = {}
	i.queued.allocator = wb.sh_heap()
	for q in queued {
		if i.session != nil && !i.disposed do terminal.session_send_text(i.session, q.text, q.execute, true)
		wb.sh_drop(q.text)
	}
	delete(queued)
}

// Types text into the terminal, as soon as the shell reads it. `execute` adds Enter.
@(private)
instance_send_text :: proc(i: ^Instance, text: string, execute: bool) {
	if i.ready && i.session != nil && !i.exited {
		terminal.session_send_text(i.session, text, execute, true)
		return
	}
	append(&i.queued, Queued_Text{wb.sh_clone(text), execute})
}

// Sends bytes as they are, for key sequences.
@(private)
instance_send_raw :: proc(i: ^Instance, bytes: string) {
	if i.session != nil do terminal.session_send_input(i.session, bytes)
}

// Ends the process and starts a new one with the same launch in the same place, or with another one.
@(private)
instance_restart :: proc(i: ^Instance, launch: ^Launch = nil, keep_contents := false) {
	if launch != nil {
		next := launch_clone(launch^)
		launch_free(&i.launch)
		i.launch = next
	}
	piped_stop(i)
	if i.session != nil && !keep_contents {
		tui.view_detach(i.view)
		terminal.session_destroy(i.session)
		i.session = nil
	}
	i.started, i.exited, i.ready, i.progress = false, false, false, nil
	base.clear_timeout(i.ready_timer)
	i.ready_timer = 0
	for len(i.statuses) > 0 do status_clear(i, i.statuses[0].id)
	instance_start(i)
}

// ---------------------------------------------------------------------------------------------------------------------
// End

@(private)
instance_process_ended :: proc(i: ^Instance, code, signal: int) {
	if i.disposed do return
	t := i.t
	i.exited, i.exit_code, i.shell_pid = true, code, 0
	hook := i.launch.hook
	if hook.on_exit != nil do hook.on_exit(hook.data, i, code, signal)
	if i.disposed do return
	if i.launch.wait_on_exit != .No {
		message := ""
		switch i.launch.wait_on_exit {
		case .Key: message = "Press any key to close the terminal."
		case .Reuse: message = "Terminal will be reused by tasks, press any key to close it."
		case .No, .Silent:
		}
		if i.session != nil && message != "" do terminal.session_feed(i.session, transmute([]u8)message_line(message))
		instance_update_title(i)
		context_keys_update(t)
		fire_change(t)
		return
	}
	if code != 0 && signal == 0 && i.launch.kind != .Task && wb.sh_bool(t.w, PREFIX + "showExitAlert", true) {
		platform.notification_service_warn(t.w.services.notification, fmt.tprintf("The terminal process \"%s\" terminated with exit code: %d.", i.title, code))
	}
	instance_dispose(i)
}

// A line of the application between the output of programs.
@(private)
message_line :: proc(message: string, exclude_leading_new_line := false, allocator := context.temp_allocator) -> string {
	return strings.concatenate({"" if exclude_leading_new_line else "\r\n", "\x1b[0m\x1b[7m * \x1b[0m ", message, " \r\n"}, allocator)
}

// Closes the terminal at once, without asking. It is freed after the running callbacks have returned.
@(private)
instance_dispose :: proc(i: ^Instance) {
	if i.disposed do return
	t := i.t
	i.disposed = true
	if index, ok := slice.linear_search(t.instances[:], i); ok do ordered_remove(&t.instances, index)
	if i.launch.hook.on_dispose != nil do i.launch.hook.on_dispose(i.launch.hook.data, i)
	was_focused := i.view.focused
	group := i.group
	if group != nil do group_remove(group, i)
	if editor := i.editor; editor != nil {
		i.editor = nil
		editor.instance = nil
		if !t.closing do base.promise_release(t.w.editors.close_input(t.w.editors.data, &editor.input))
	}
	if i.element.parent != nil do dom.remove(i.element)
	if t.last_editor == i do t.last_editor = nil
	if t.active == i {
		t.active = nil
		if t.active_group != nil do t.active = t.active_group.active
		if t.active == nil && t.last_editor != nil do t.active = t.last_editor
		if t.active == nil && len(t.instances) > 0 do t.active = t.instances[len(t.instances) - 1]
	}
	append(&t.dying, i)
	if t.dying_timer == 0 && !t.closing do t.dying_timer = base.set_timeout(0, t, proc(data: rawptr) {
		terminals := (^Terminals)(data)
		terminals.dying_timer = 0
		instances_bury(terminals)
	})
	if t.closing do return
	id := i.id
	context_keys_update(t)
	fire_change(t)
	base.fire(&t.on_did_dispose, id)
	if len(t.groups) == 0 && group != nil {
		if wb.sh_bool(t.w, PREFIX + "hideOnLastClosed", true) && wb.views_is_view_visible(t.w, VIEW_ID) && !t.restoring {
			view := wb.views_get_view(t.w, VIEW_ID)
			if view != nil && view.container != nil do wb.views_close_container(t.w, view.container.descriptor.id)
		}
	} else if was_focused && group != nil && t.active_group != nil && t.active_group.active != nil do tui.view_focus(t.active_group.active.view)
}

@(private)
instances_bury :: proc(t: ^Terminals) {
	dying := t.dying
	t.dying = {}
	t.dying.allocator = wb.sh_heap()
	for i in dying do instance_free(i)
	delete(dying)
}

@(private = "file")
instance_free :: proc(i: ^Instance) {
	base.store_destroy(&i.listeners)
	base.clear_timeout(i.ready_timer)
	piped_stop(i)
	tui.view_detach(i.view)
	terminal.session_destroy(i.session)
	tui.view_destroy(i.view)
	wb.sh_release(&i.element)
	for &s in i.statuses {
		base.clear_timeout(s.timer)
		wb.sh_drop(s.tooltip)
	}
	delete(i.statuses)
	for q in i.queued do wb.sh_drop(q.text)
	delete(i.queued)
	launch_free(&i.launch)
	for s in ([]string{i.title, i.description, i.static_title, i.icon, i.color, i.restored_text, i.last_context}) do wb.sh_drop(s)
	base.emitter_destroy(&i.on_did_change_title)
	free(i, wb.sh_heap())
}

// Whether a program runs that would end with the terminal.
@(private)
instance_is_busy :: proc(i: ^Instance) -> bool {
	if i.exited || !i.started do return false
	if i.process != nil do return true
	if i.session == nil || !terminal.session_is_busy(i.session) do return false
	ignored := js_strings(platform.configuration_service_get_value(i.t.w.services.configuration, PREFIX + "confirmIgnoreProcesses"))
	return !contains_string(ignored, i.session.process_name)
}

// ---------------------------------------------------------------------------------------------------------------------
// Titles

@(private)
instance_update_title :: proc(i: ^Instance) {
	w := i.t.w
	fixed := i.static_title if i.static_title != "" else i.launch.name
	title, description: string
	if i.session != nil {
		c := terminal.Title_Context {
			separator = wb.sh_string(w, PREFIX + "tabs.separator", " - "), static_title = fixed, workspace_folder = i.last_context,
			is_multi_root = len(w.workspace.folders) > 1, is_task = i.launch.kind == .Task, fixed_cols = i.fixed_cols, fixed_rows = i.fixed_rows, progress = i.progress,
		}
		for f in w.workspace.folders do if i.last_context != "" && base.uri_fs_path(f.uri, context.temp_allocator) == i.last_context do c.workspace_folder_name = f.name
		title = terminal.format_title(i.session, wb.sh_string(w, PREFIX + "tabs.title", terminal.DEFAULT_TITLE_TEMPLATE), c, true, context.temp_allocator)
		c.static_title = ""
		description = terminal.format_title(i.session, wb.sh_string(w, PREFIX + "tabs.description", terminal.DEFAULT_DESCRIPTION_TEMPLATE), c, false, context.temp_allocator)
	}
	if title == "" do title = fixed
	if title == "" do title = i.launch.profile
	if title == "" do title = base.posix_basename(i.launch.shell if i.launch.shell != "" else pty.default_shell(context.temp_allocator))
	if title == i.title && description == i.description do return
	wb.sh_assign(&i.title, title)
	wb.sh_assign(&i.description, description)
	tui.view_set_accessible_name(i.view, fmt.tprintf("Terminal %d, %s", i.id, title))
	base.fire(&i.on_did_change_title, struct{}{})
	if i.editor != nil do base.fire(&i.editor.on_did_change_label, struct{}{})
	if i.t.panel != nil do panel_update(i.t.panel)
}

// "" gives the title back to the settings.
@(private)
instance_rename :: proc(i: ^Instance, name: string) {
	wb.sh_assign(&i.static_title, name)
	if name == "" do wb.sh_assign(&i.launch.name, "")
	instance_update_title(i)
}

@(private)
instance_icon :: proc(i: ^Instance) -> base.Theme_Icon {
	id := i.icon if i.icon != "" else i.launch.icon
	if id == "" do id = wb.sh_string(i.t.w, PREFIX + "tabs.defaultIcon", "terminal")
	if id == "" do id = "terminal"
	return {id = id}
}

// The id of a theme colour, or "".
@(private)
instance_color :: proc(i: ^Instance) -> string {
	id := i.color if i.color != "" else i.launch.color
	return id if id != "" else wb.sh_string(i.t.w, PREFIX + "tabs.defaultColor")
}

// ---------------------------------------------------------------------------------------------------------------------
// Status

@(private)
status_set :: proc(i: ^Instance, status: Status, duration: f64 = 0) {
	status_remove(i, status.id)
	s := status
	s.tooltip = wb.sh_clone(status.tooltip)
	if duration > 0 {
		// Only the bell goes away by itself
		s.timer = base.set_timeout(duration, i, proc(data: rawptr) {status_clear((^Instance)(data), "bell")})
	}
	append(&i.statuses, s)
	status_changed(i)
}

@(private = "file")
status_remove :: proc(i: ^Instance, id: string) -> bool {
	for &s, index in i.statuses do if s.id == id {
		base.clear_timeout(s.timer)
		wb.sh_drop(s.tooltip)
		ordered_remove(&i.statuses, index)
		return true
	}
	return false
}

@(private)
status_clear :: proc(i: ^Instance, id: string) {
	if status_remove(i, id) do status_changed(i)
}

// The most severe one, the latest of those.
@(private)
status_primary :: proc(i: ^Instance) -> (s: ^Status) {
	for &status in i.statuses do if s == nil || status.severity >= s.severity do s = &status
	return
}

@(private = "file")
status_changed :: proc(i: ^Instance) {
	if i.editor != nil do base.fire(&i.editor.on_did_change_label, struct{}{})
	if i.t.panel != nil do panel_update(i.t.panel)
}

// ---------------------------------------------------------------------------------------------------------------------
// Fixed size

// Gives the grid a size of its own; 0 = as large as the pane. The pane scrolls when it is smaller.
@(private)
instance_set_fixed_size :: proc(i: ^Instance, cols, rows: int) {
	i.fixed_cols, i.fixed_rows = cols, rows
	instance_layout_fixed(i)
	instance_update_title(i)
	context_keys_update(i.t)
}

@(private)
instance_layout_fixed :: proc(i: ^Instance) {
	width, height := tui.view_size_for_grid(i.view, i.fixed_cols, i.fixed_rows)
	if i.fixed_cols > 0 do dom.style_set_px(i.host, .Width, width + 0.5)
	else do dom.style_remove(i.host, .Width)
	if i.fixed_rows > 0 do dom.style_set_px(i.host, .Height, height + 0.5)
	else do dom.style_remove(i.host, .Height)
	dom.toggle_class(i.element, "fixed-dims", i.fixed_cols > 0 || i.fixed_rows > 0)
}

// The columns that the longest of the last lines needs.
@(private)
instance_content_columns :: proc(i: ^Instance) -> int {
	if i.session == nil do return 0
	longest, line := 0, 0
	last := terminal.grid_total_rows(i.session)
	for y in max(0, last - 1000) ..< last {
		row := terminal.grid_row_text(i.session, y) or_continue
		line = line + row.content if row.wrapped else row.content
		longest = max(longest, line)
	}
	return longest
}

// ---------------------------------------------------------------------------------------------------------------------
// Events

@(private = "file")
view_event :: proc(data: rawptr, event: tui.View_Event) {
	i := (^Instance)(data)
	if i.disposed do return
	t := i.t
	w := t.w
	switch e in event {
	case tui.Open_Link: link_open(i, e.link, e.mods)
	case tui.Open_Menu: instance_menu(i, e.x, e.y, e.sticky_header)
	case tui.Focus_Changed:
		if e.focused do set_active(i)
		context_keys_update(t)
	case tui.Run_Recent_Command: history_pick(i, .Command)
	case tui.Go_To_Recent_Directory: history_pick(i, .Directory)
	case tui.Learn_About_Shell_Integration:
		base.promise_release(platform.opener_service_open(w.services.opener, "https://code.visualstudio.com/docs/terminal/shell-integration", {from_user_gesture = true, open_external = true}))
	case tui.Paste_Warning_Disabled: wb.setting_update(w, PREFIX + "enableMultiLinePasteWarning", "never")
	case tui.Find_Visibility_Changed: context_keys_update(t)
	case tui.Bell_Rang:
		if wb.sh_bool(w, PREFIX + "enableVisualBell") do status_set(i, {id = "bell", icon = base.CODICON_BELL, severity = .Warning, tooltip = "Bell"}, max(wb.sh_number(w, PREFIX + "bellDuration", 1000), 1))
	case tui.Grid_Changed: piped_resize(i)
	}
}

@(private = "file")
session_event :: proc(data: rawptr, event: terminal.Event) {
	i := (^Instance)(data)
	if i.disposed do return
	#partial switch e in event {
	case terminal.Title_Changed, terminal.Cwd_Changed, terminal.Process_Changed, terminal.Program_Status_Changed, terminal.Command_Executed:
		instance_update_title(i)
		if _, ok := event.(terminal.Cwd_Changed); ok do history_add_directory(i)
	case terminal.Command_Started: instance_set_ready(i)
	case terminal.Command_Finished:
		instance_update_title(i)
		history_add_command(i, e.command)
	case terminal.Prompt_Input_Changed:
		if strings.contains(wb.sh_string(i.t.w, PREFIX + "tabs.title"), "shellPromptInput") || strings.contains(wb.sh_string(i.t.w, PREFIX + "tabs.description"), "shellPromptInput") do instance_update_title(i)
	case terminal.Selection_Changed, terminal.Integration_Status_Changed, terminal.Reset: context_keys_update(i.t)
	case terminal.Frame_Needed: if i.t.active == i do context_keys_alt_buffer(i.t)
	case terminal.Size_Changed: piped_resize(i)
	case terminal.Links_Checked: search_link_checked(i)
	case terminal.Progress:
		i.progress = nil if e.state == .Remove else e
		if e.state == .Remove do status_clear(i, "progress")
		else if value, ok := e.value.?; ok do status_set(i, {id = "progress", icon = {id = "loading~spin"}, severity = .Error if e.state == .Error else .Info, tooltip = fmt.tprintf("%d%%", value)})
		else do status_set(i, {id = "progress", icon = {id = "loading~spin"}, severity = .Info, tooltip = "In progress"})
		instance_update_title(i)
	case terminal.Notification:
		if i.view.focused do return
		text := e.body if e.title == "" else strings.concatenate({e.title, ": ", e.body}, context.temp_allocator)
		platform.notification_service_info(i.t.w.services.notification, fmt.tprintf("%s (%s)", text, i.title))
	case terminal.Exited:
		if i.process == nil do instance_process_ended(i, e.status, e.signal)
	}
}
