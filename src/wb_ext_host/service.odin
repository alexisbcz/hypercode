// The extension host of a window: which extensions it has, when it starts, what the user hears about it, and the actors that answer it.
// Behaviour follows vscode/src/vs/workbench/services/extensions/{common/abstractExtensionService,electron-browser/nativeExtensionService}.ts (MIT).
package wb_ext_host

import "core:fmt"
import "core:strings"
import "hc:base"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"

@(private)
FEATURE :: "workbench.extensionHost"
@(private)
NODE_PATH :: "extensions.nodePath"

@(private)
Service :: struct {
	w:           ^wb.Workbench,
	host:        ^x.Host, // nil until the environment of the login shell is known
	ready:       ^base.Promise(struct{}), // that moment
	rpc:         ^x.Rpc, // while connected
	connection:  base.Disposable_Store, // ends with the connection
	store:       base.Disposable_Store,
	closing:     bool,
	notice:      ^platform.Notification_Handle, // that the host does not answer

	commands:    map[string]base.Disposable, // of the extensions that run; owned keys
	documents:   Documents,
	diagnostics: Diagnostics,
	files:       Files,
	output:      Output,
	status_bar:  map[string]^wb.Status_Bar_Item, // owned keys
	storage:     map[string]bool, // extensions whose shared state is watched; owned keys
	urls:        map[string]int, // the handle by extension in lower case; owned keys
	watched:     bool, // events of the parts of the window are connected
}

@(private)
service_of :: proc(w: ^wb.Workbench) -> ^Service {return (^Service)(wb.feature_instance(w, FEATURE)) if w != nil else nil}

// For callbacks that may come after the window has gone.
@(private)
service_in :: proc(window: int) -> ^Service {return service_of(wb.application_get_window(window))}

@(private)
service_create :: proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
	s := wb.sh_new(Service)
	s.w = w
	h := heap()
	s.connection.items.allocator, s.store.items.allocator = h, h
	s.commands.allocator, s.status_bar.allocator, s.storage.allocator, s.urls.allocator = h, h, h, h
	s.ready = base.promise_create(struct{})
	s.ready.handled = true
	output_init(s)
	documents_init(s)
	diagnostics_init(s)
	files_init(s)
	return s
}

// The editors of the last session are open, so extensions find them.
@(private)
service_start :: proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
	s := service_of(w)
	environment := wb.application_shell_environment()
	defer base.promise_release(environment)
	_ = wb.sh_then(environment, rawptr(uintptr(w.id)), proc(data: rawptr, environment: []string, err: base.Error) {
		if s := service_in(int(uintptr(data))); s != nil && !s.closing do host_make(s, environment)
	})
	return nil
}

@(private = "file")
host_make :: proc(s: ^Service, environment: []string) {
	w := s.w
	data := w.app.paths.user_data
	s.host = x.host_create({
		node_path         = wb.sh_string(w, NODE_PATH),
		environment       = environment,
		script_folder     = fmt.tprintf("%s/extensionHost", data),
		logs_folder       = fmt.tprintf("%s/logs/window%d", data, w.id),
		global_storage    = fmt.tprintf("%s/globalStorage", data),
		workspace_storage = fmt.tprintf("%s/workspaceStorage", data),
		app_name          = "Hypercode",
		data              = s,
		workspace         = workspace_static,
		on_connect        = connect,
		on_disconnect     = disconnect,
		on_state          = on_state,
		on_responsive     = on_responsive,
		on_log            = proc(data: rawptr, level: x.Log_Level, text: string) {output_log((^Service)(data), level, text)},
	}, wb.workspace_is_trusted(w))
	x.host_set_extensions(s.host, folders[:])

	base.store_add(&s.store, base.subscribe(&w.trust.management.on_did_change_trust, s, proc(data: rawptr, trusted: bool) {
		s := (^Service)(data)
		x.host_set_trusted(s.host, trusted)
		if trusted do workspace_trust_granted(s)
		start_if_needed(s)
	}))
	languages := w.editor_services.languages
	base.store_add(&s.store, base.subscribe(&languages.on_did_request_rich_language_features, s, proc(data: rawptr, id: string) {activate_language((^Service)(data), id)}))
	base.store_add(&s.store, base.subscribe(&w.services.configuration.on_did_change_configuration, s, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		s := (^Service)(data)
		if !wb.sh_affects(e, NODE_PATH) do return
		host := s.host
		delete(host.options.node_path, heap())
		host.options.node_path = strings.clone(wb.sh_string(s.w, NODE_PATH), heap())
		if host.state != .Stopped do x.host_restart(host)
	}))
	base.promise_resolve(s.ready, struct{}{})
	start_if_needed(s)
	for id in languages.requested_rich_languages do activate_language(s, id)
}

@(private)
service_destroy :: proc(instance: rawptr) {
	s := (^Service)(instance)
	s.closing = true
	if s.host != nil do x.host_destroy(s.host)
	base.store_destroy(&s.store)
	base.store_destroy(&s.connection)
	diagnostics_destroy(s)
	documents_destroy(s)
	output_destroy(s)
	files_destroy(s)
	delete(s.commands)
	delete(s.status_bar)
	delete(s.storage)
	delete(s.urls)
	base.promise_reject(s.ready, base.cancellation_error())
	base.promise_release(s.ready)
	wb.sh_free_later(s)
}

// Extensions may write something in `deactivate`.
@(private)
service_will_close :: proc(w: ^wb.Workbench, _: wb.Close_Reason) -> ^base.Promise(struct{}) {
	s := service_of(w)
	if s == nil || s.host == nil do return nil
	s.closing = true
	return x.host_stop(s.host)
}

@(private)
start_if_needed :: proc(s: ^Service) {
	if s.host == nil || s.closing do return
	paths := make([dynamic]string, context.temp_allocator)
	for f in s.w.workspace.folders do if f.uri.scheme == base.SCHEMAS_FILE do append(&paths, base.uri_fs_path(f.uri, context.temp_allocator))
	x.host_start_if_needed(s.host, paths[:])
}

// Resolves when the extensions that wait for the event are active; the caller releases it.
@(private)
activate :: proc(s: ^Service, event: string) -> ^base.Promise(struct{}) {
	if s.closing do return base.promise_rejected(struct{}, base.cancellation_error())
	if s.host != nil do return x.host_activate_by_event(s.host, event)
	Early :: struct {
		window: int,
		event:  string,
		out:    ^base.Promise(struct{}),
	}
	e := wb.sh_new(Early)
	e^ = {s.w.id, wb.sh_clone(event), base.promise_create(struct{})}
	out := base.promise_retain(e.out)
	_ = wb.sh_then(s.ready, e, proc(data: rawptr, _: struct{}, err: base.Error) {
		e := (^Early)(data)
		s := service_in(e.window)
		if err != nil || s == nil || s.host == nil {
			base.promise_reject(e.out, base.cancellation_error())
			return
		}
		p := x.host_activate_by_event(s.host, e.event)
		base.promise_follow(e.out, p)
		base.promise_release(p)
	}, proc(data: rawptr) {
		e := (^Early)(data)
		wb.sh_drop(e.event)
		base.promise_release(e.out)
		free(e, heap())
	})
	return out
}

@(private)
activate_quietly :: proc(s: ^Service, event: string) {
	p := activate(s, event)
	p.handled = true
	base.promise_release(p)
}

@(private = "file")
activate_language :: proc(s: ^Service, id: string) {
	if s.host == nil do return // the list of requested languages follows
	activate_quietly(s, fmt.tprintf("onLanguage:%s", id))
	activate_quietly(s, "onLanguage")
}

// ---------------------------------------------------------------------------------------------------------------------
// The connection

@(private = "file")
connect :: proc(data: rawptr, rpc: ^x.Rpc) {
	s := (^Service)(data)
	s.rpc = rpc
	x.rpc_set(rpc, .Main_Commands, s, commands_methods[:])
	x.rpc_set(rpc, .Main_Configuration, s, configuration_methods[:])
	x.rpc_set(rpc, .Main_Extension_Service, s, extension_service_methods[:])
	x.rpc_set(rpc, .Main_Logger, s, logger_methods[:])
	x.rpc_set(rpc, .Main_Console, s, console_methods[:])
	x.rpc_set(rpc, .Main_Errors, s, errors_methods[:])
	x.rpc_set(rpc, .Main_Message_Service, s, message_service_methods[:])
	x.rpc_set(rpc, .Main_Documents, s, documents_methods[:])
	x.rpc_set(rpc, .Main_Text_Editors, s, text_editors_methods[:])
	x.rpc_set(rpc, .Main_Bulk_Edits, s, bulk_edits_methods[:])
	x.rpc_set(rpc, .Main_Workspace, s, workspace_methods[:])
	x.rpc_set(rpc, .Main_Storage, s, storage_methods[:])
	x.rpc_set(rpc, .Main_Window, s, window_methods[:])
	x.rpc_set(rpc, .Main_Status_Bar, s, status_bar_methods[:])
	x.rpc_set(rpc, .Main_Output_Service, s, output_methods[:])
	x.rpc_set(rpc, .Main_Document_Content_Providers, s, content_provider_methods[:])
	x.rpc_set(rpc, .Main_File_System, s, file_system_methods[:])
	x.rpc_set(rpc, .Main_File_System_Event_Service, s, file_system_event_methods[:])
	x.rpc_set(rpc, .Main_Diagnostics, s, diagnostics_methods[:])
	x.rpc_set(rpc, .Main_Languages, s, languages_methods[:])
	x.rpc_set(rpc, .Main_Telemetry, s, telemetry_methods[:])
	x.rpc_set(rpc, .Main_Localization, s, localization_methods[:])
	x.rpc_set(rpc, .Main_Clipboard, s, clipboard_methods[:])
	x.rpc_set(rpc, .Main_Urls, s, urls_methods[:])
	startup_calls_connect(rpc)

	// What an extension may ask for while it activates; the order is that of upstream's customers
	configuration_connect(s)
	workspace_connect(s)
	documents_connect(s)
	file_system_connect(s)
	file_system_events_connect(s)
	diagnostics_connect(s)
	languages_connect(s)
	storage_connect(s)
	window_connect(s)
	output_connect(s)
	telemetry_connect(s)
	notify(s, .Ext_Status_Bar, "$acceptStaticEntries", x.js_array())
}

@(private = "file")
disconnect :: proc(data: rawptr, _: ^x.Rpc) {
	s := (^Service)(data)
	s.rpc = nil
	base.store_clear(&s.connection)
	commands_disconnect(s)
	documents_disconnect(s)
	diagnostics_disconnect(s)
	files_disconnect(s)
	output_disconnect(s)
	status_bar_disconnect(s)
	clear_keys(&s.storage)
	clear_keys(&s.urls)
	close_notice(s)
}

@(private)
clear_keys :: proc(m: ^map[string]$T) {
	for key in m do delete(key, heap())
	clear(m)
}

// ---------------------------------------------------------------------------------------------------------------------
// What the user hears

@(private = "file")
on_state :: proc(data: rawptr, state: x.Host_State) {
	s := (^Service)(data)
	if !s.closing do base.fire(&on_did_change_state, struct{}{})
	if state != .Failed || s.closing do return
	message := s.host.failure_text
	#partial switch s.host.failure {
	case .No_Node, .Node_Too_Old: choose(s, .Warning, message, "Open Settings", proc(s: ^Service) {wb.run_command_by_id(s.w, "workbench.action.openSettings", NODE_PATH)}, "Try Again", restart)
	case: choose(s, .Error, message, "Restart Extension Host", restart, "Show Log", proc(s: ^Service) {output_show(s, HOST_CHANNEL, false)})
	}
}

@(private = "file")
on_responsive :: proc(data: rawptr, responsive: bool) {
	s := (^Service)(data)
	if s.closing do return
	if responsive {
		close_notice(s)
	} else if s.notice == nil {
		s.notice = choose(s, .Warning, "An extension keeps the extension host busy. Features of all extensions wait until it is done.", "Restart Extension Host", restart, "Show Log", proc(s: ^Service) {output_show(s, HOST_CHANNEL, false)})
		if s.notice != nil {
			base.store_add(&s.connection, base.subscribe(&s.notice.on_did_close, rawptr(uintptr(s.w.id)), proc(data: rawptr, _: struct{}) {
				if s := service_in(int(uintptr(data))); s != nil do s.notice = nil
			}))
		}
	}
}

@(private = "file")
close_notice :: proc(s: ^Service) {
	n := s.notice
	s.notice = nil
	if n != nil do n.close(n.data)
}

@(private)
restart :: proc(s: ^Service) {
	if s.host != nil && !s.closing do x.host_restart(s.host)
}

@(private = "file")
choose :: proc(s: ^Service, severity: base.Severity, message, first: string, run_first: proc(s: ^Service), second: string, run_second: proc(s: ^Service)) -> ^platform.Notification_Handle {
	Choice :: struct {
		window: int,
		run:    [2]proc(s: ^Service),
	}
	service := s.w.services.notification
	if service == nil do return nil
	c := wb.sh_new(Choice)
	c^ = {s.w.id, {run_first, run_second}}
	choices := [2]platform.Prompt_Choice{
		{label = first, data = c, run = proc(data: rawptr) {
			c := (^Choice)(data)
			if s := service_in(c.window); s != nil do c.run[0](s)
		}},
		{label = second, data = c, run = proc(data: rawptr) {
			c := (^Choice)(data)
			if s := service_in(c.window); s != nil do c.run[1](s)
		}},
	}
	return service.prompt(service.data, severity, message, choices[:], {}, c, proc(data: rawptr) {free(data, heap())})
}
