// The language servers of a window: the pool with the PATH of the login shell, the entry in the status bar, the hint about servers that are
// not installed, and their commands. Settings and commands of servers come from the user, never from a folder.
package wb_language

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "hc:base"
import "hc:dom"
import ec "hc:editor_common"
import "hc:editor_lsp"
import "hc:lsp"
import "hc:platform"
import "hc:platform_ui"
import wb "hc:workbench"

@(private)
SERVERS_FEATURE :: "language.servers"
@(private)
SERVER_TRACE_SETTING :: "hypercode.languageServerTrace"
@(private)
MISSING_HINT_SETTING :: "hypercode.languageServerInstallHints"

@(private)
Servers :: struct {
	w:           ^wb.Workbench,
	symbols:     editor_lsp.Workspace_Symbol_Registry,
	pool:        ^editor_lsp.Server_Pool, // nil until the PATH of the login shell is known
	connection:  base.Disposable,
	search_path: string, // owned
	item:        ^wb.Status_Bar_Item,
	view:        ^Server_View, // while it exists
	on_change:   base.Emitter(struct{}), // the pool, its servers, or the ones that are missing
	timer:       base.Timer,
	store:       base.Disposable_Store,
}

@(private)
servers_of :: proc(w: ^wb.Workbench) -> ^Servers {return cast(^Servers)wb.feature_instance(w, SERVERS_FEATURE)}

@(private = "file")
TRACE_VALUES := [?]base.Js_Value{"off", "messages", "verbose"}
@(private = "file")
TRACE_TEXTS := [?]string{"Log no messages.", "Log the names of the messages between the editor and the servers.", "Log the messages with their content."}

@(private)
register_servers :: proc() {
	editor_lsp.register_language_server_settings()
	settings := [?]wb.Setting {
		wb.setting_enum(SERVER_TRACE_SETTING, "What the Language Servers view logs about the communication with the servers.", "off", TRACE_VALUES[:], TRACE_TEXTS[:], .Application),
		wb.setting_bool(MISSING_HINT_SETTING, "Shows a notification when the language server for an open file is not installed. Hypercode never installs one itself.", true, .Application),
	}
	wb.register_settings("languageServers", "Language Servers", 12, settings[:])

	wb.register_feature({id = SERVERS_FEATURE, phase = .Ready, create = servers_create, destroy = servers_destroy})

	CATEGORY :: "Language Servers"
	command("hypercode.languageServers.show", "Show Language Servers", CATEGORY, proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		wb.views_open_view(w, SERVER_VIEW, true)
		return nil
	})
	command("hypercode.languageServers.restart", "Restart Language Server...", CATEGORY, proc(_: rawptr, w: ^wb.Workbench, args: []any) -> Value_Promise {
		pick_server(w, wb.sh_arg_string(args, 0), "Select a language server to restart", proc(p: ^editor_lsp.Server_Pool, s: ^editor_lsp.Pool_Server) {editor_lsp.server_pool_restart(p, s)})
		return nil
	})
	command("hypercode.languageServers.restartAll", "Restart All Language Servers", CATEGORY, proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		s := servers_of(w)
		if s == nil || s.pool == nil do return nil
		for server in editor_lsp.server_pool_get_servers(s.pool, context.temp_allocator) do editor_lsp.server_pool_restart(s.pool, server)
		return nil
	})
	command("hypercode.languageServers.stop", "Stop Language Server...", CATEGORY, proc(_: rawptr, w: ^wb.Workbench, args: []any) -> Value_Promise {
		pick_server(w, wb.sh_arg_string(args, 0), "Select a language server to stop", proc(p: ^editor_lsp.Server_Pool, s: ^editor_lsp.Pool_Server) {editor_lsp.server_pool_stop(p, s)})
		return nil
	})
	command("hypercode.languageServers.start", "Start Language Server...", CATEGORY, proc(_: rawptr, w: ^wb.Workbench, args: []any) -> Value_Promise {
		pick_server(w, wb.sh_arg_string(args, 0), "Select a language server to start", proc(p: ^editor_lsp.Server_Pool, s: ^editor_lsp.Pool_Server) {editor_lsp.server_pool_start(p, s)})
		return nil
	})
	command("hypercode.languageServers.find", "Look for Installed Language Servers Again", CATEGORY, proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		if s := servers_of(w); s != nil do servers_look_again(s)
		return nil
	})
	command("hypercode.languageServers.configure", "Configure Language Servers", CATEGORY, proc(_: rawptr, w: ^wb.Workbench, _: []any) -> Value_Promise {
		wb.run_command_by_id(w, "workbench.action.openSettings", editor_lsp.LANGUAGE_SERVERS_SETTING)
		return nil
	})
}

@(private = "file")
servers_create :: proc(_: rawptr, w: ^wb.Workbench) -> rawptr {
	s := wb.sh_new(Servers)
	s.w = w
	s.store.items.allocator = heap()
	s.item = wb.status_bar_add_entry(w, {name = "Language Server"}, "status.languageServer", .Right, 100.05)
	wb.sh_show(s.item.element, false)
	base.store_add(&s.store, base.subscribe(&s.on_change, s, proc(data: rawptr, _: struct{}) {schedule_status(cast(^Servers)data)}))
	base.store_add(&s.store, base.subscribe(&w.editors.on_did_active_editor_change, s, proc(data: rawptr, _: struct{}) {schedule_status(cast(^Servers)data)}))
	base.store_add(&s.store, base.subscribe(&w.services.configuration.on_did_change_configuration, s, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		s := cast(^Servers)data
		if s.pool != nil && wb.sh_affects(e, SERVER_TRACE_SETTING) do editor_lsp.server_pool_set_trace(s.pool, trace_of(s.w))
	}))

	// Servers are installed where the shell of the user finds them, which an application started from the Finder does not know
	p := wb.application_shell_environment()
	defer base.promise_release(p)
	_ = base.promise_then(p, rawptr(uintptr(w.id)), proc(data: rawptr, environment: []string, _: base.Error) {
		w := wb.application_get_window(int(uintptr(data)))
		if w == nil || w.closing do return
		s := servers_of(w)
		if s == nil || s.pool != nil do return
		for variable in environment do if strings.has_prefix(variable, "PATH=") do wb.sh_assign(&s.search_path, variable[len("PATH="):])
		pool_open(s)
	})
	return s
}

@(private = "file")
trace_of :: proc(w: ^wb.Workbench) -> lsp.Trace_Values {
	switch wb.sh_string(w, SERVER_TRACE_SETTING, "off") {
	case "messages": return .Messages
	case "verbose": return .Verbose
	}
	return .Off
}

@(private = "file")
pool_open :: proc(s: ^Servers) {
	w := s.w
	to := editor_lsp.Feature_Services {
		features          = w.editor_services.language_features,
		models            = w.editor_services.models,
		services          = w.services,
		workspace_symbols = &s.symbols,
		semantic_styling  = w.editor_services.semantic_styling,
	}
	s.pool = editor_lsp.server_pool_create(to, wb.workspace_edit_service_of(w), {
		search_path = s.search_path, client_version = wb.APPLICATION_VERSION, locale = "en", trace = trace_of(w),
	})
	s.connection = wb.connect_language_servers(w, s.pool)
	base.store_add(&s.store, base.subscribe(&s.pool.on_did_change_servers, s, proc(data: rawptr, _: struct{}) {
		base.fire(&(cast(^Servers)data).on_change, struct{}{})
	}))
	base.store_add(&s.store, base.subscribe(&s.pool.on_did_miss_server, s, proc(data: rawptr, m: editor_lsp.Missing_Server) {
		s := cast(^Servers)data
		show_hint(s, m)
		base.fire(&s.on_change, struct{}{})
	}))
	// The pool looked at the open documents before anybody listened
	for m in s.pool.missing do show_hint(s, m)
	base.fire(&s.on_change, struct{}{})
}

@(private = "file")
servers_destroy :: proc(instance: rawptr) {
	s := cast(^Servers)instance
	if s.view != nil do server_view_detach(s.view)
	wb.sh_clear_timer(&s.timer)
	wb.status_bar_remove_entry(s.item)
	base.store_destroy(&s.store)
	if s.pool != nil {
		base.dispose(&s.connection)
		editor_lsp.server_pool_destroy(s.pool)
	}
	editor_lsp.workspace_symbol_registry_destroy(&s.symbols)
	base.emitter_destroy(&s.on_change)
	wb.sh_drop(s.search_path)
	free(s, heap())
}

// After the user has installed one. The PATH is read once per session; a new entry in it needs a new start of the application.
@(private)
servers_look_again :: proc(s: ^Servers) {
	if s.pool == nil do return
	editor_lsp.server_pool_set_search_path(s.pool, s.search_path)
	base.fire(&s.on_change, struct{}{})
}

// The program that a missing server needs, as the user would type it.
@(private)
command_of_missing :: proc(s: ^Servers, id: string) -> string {
	if s.pool == nil do return id
	if d := lsp.server_registry_get(s.pool.registry, id); d != nil && d.command != "" do return d.command
	return id
}

@(private)
open_home_page :: proc(w: ^wb.Workbench, home_page: string) {
	if home_page == "" do return
	base.promise_release(platform.opener_service_open(w.services.opener, home_page, {open_external = true, from_user_gesture = true}))
}

@(private = "file")
Hint :: struct {
	window:    int,
	home_page: string,
}

// One notification per server and session, and none after "Don't Show Again".
@(private = "file")
show_hint :: proc(s: ^Servers, m: editor_lsp.Missing_Server) {
	if !wb.sh_bool(s.w, MISSING_HINT_SETTING, true) do return
	for other in s.pool.missing do if other.id == m.id && other.language_id != m.language_id do return
	h := wb.sh_new(Hint)
	h^ = {s.w.id, wb.sh_clone(m.home_page)}
	language := ec.language_service_get_language_name(s.w.editor_services.languages, m.language_id)
	if language == "" do language = m.language_id
	message := fmt.tprintf("%s is not installed. For completions, diagnostics and navigation in %s files, install it so that the command '%s' is on the PATH of your shell.", m.name, language, command_of_missing(s, m.id))
	choices := make([dynamic]platform.Prompt_Choice, context.temp_allocator)
	// In variables: a compiler bug loses the parameters of a procedure in a typed literal inside of a call
	instructions := platform.Prompt_Choice{label = "Open Instructions", keep_open = true, data = h, run = proc(data: rawptr) {
		h := cast(^Hint)data
		if w := wb.application_get_window(h.window); w != nil do open_home_page(w, h.home_page)
	}}
	if m.home_page != "" do append(&choices, instructions)
	again := platform.Prompt_Choice{label = "Look Again", data = h, run = proc(data: rawptr) {
		w := wb.application_get_window((cast(^Hint)data).window)
		if w == nil do return
		if s := servers_of(w); s != nil do servers_look_again(s)
	}}
	append(&choices, again)
	options: platform.Prompt_Options
	options.never_show_again = platform.Never_Show_Again_Options{id = fmt.tprintf("languageServers.notInstalled.%s", m.id), is_secondary = true, scope = .Application}
	s.w.services.notification.prompt(s.w.services.notification.data, .Info, message, choices[:], options, h, proc(data: rawptr) {
		h := cast(^Hint)data
		wb.sh_drop(h.home_page)
		free(h, heap())
	})
}

// ---- Status bar

@(private = "file")
schedule_status :: proc(s: ^Servers) {
	if s.timer != 0 do return
	s.timer = base.set_timeout(50, s, proc(data: rawptr) {
		s := cast(^Servers)data
		s.timer = 0
		update_status(s)
	})
}

@(private)
state_text :: proc(server: ^editor_lsp.Pool_Server) -> string {
	switch editor_lsp.pool_server_get_state(server) {
	case .Stopped: return "Stopped" if server.is_stopped_by_user else "Not running"
	case .Starting: return "Starting"
	case .Running: return "Running"
	case .Restarting: return "Restarting after a crash"
	case .Stopping: return "Stopping"
	case .Failed: return "Failed"
	}
	return ""
}

@(private)
work_text :: proc(work: ^editor_lsp.Server_Work) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, work.title)
	if work.message != "" {
		if work.title != "" do strings.write_string(&b, ": ")
		strings.write_string(&b, work.message)
	}
	if percentage, ok := work.percentage.?; ok do fmt.sbprintf(&b, " (%d%%)", percentage)
	return strings.to_string(b)
}

@(private = "file")
update_status :: proc(s: ^Servers) {
	model := active_model(s.w)
	server: ^editor_lsp.Pool_Server
	entry := wb.Status_Bar_Entry{name = "Language Server", command = "hypercode.languageServers.show"}
	visible := false
	if s.pool != nil && model != nil {
		server = editor_lsp.server_pool_get_server_for_model(s.pool, model)
		if server != nil {
			visible = true
			entry.text = server.name
			tooltip := fmt.tprintf("%s: %s", server.name, state_text(server))
			switch editor_lsp.pool_server_get_state(server) {
			case .Running:
				if server.host != nil do for work in editor_lsp.host_get_work(server.host, context.temp_allocator) {
					entry.show_progress = true
					tooltip = fmt.tprintf("%s\n%s", tooltip, work_text(work))
				}
				if !entry.show_progress do entry.text = fmt.tprintf("$(check) %s", server.name)
			case .Starting, .Restarting, .Stopping: entry.show_progress = true
			case .Stopped: entry.text = fmt.tprintf("$(circle-slash) %s", server.name)
			case .Failed:
				entry.text = fmt.tprintf("$(error) %s", server.name)
				entry.kind = .Error
			}
			entry.tooltip = tooltip
		} else {
			language := ec.text_model_get_language_id(model)
			for m in s.pool.missing do if m.language_id == language {
				visible = true
				entry.text = fmt.tprintf("$(warning) %s", m.name)
				entry.tooltip = fmt.tprintf("%s is not installed: the command '%s' was not found", m.name, command_of_missing(s, m.id))
				break
			}
		}
	}
	entry.aria_label = entry.tooltip
	if visible do wb.status_bar_update_entry(s.item, entry)
	wb.sh_show(s.item.element, visible)
}

// ---- Choosing a server

@(private)
root_label :: proc(server: ^editor_lsp.Pool_Server) -> string {
	return filepath.base(server.root.path) if server.root.path != "/" else "/"
}

// The ones of a call are found again by id and root, because the pool may have changed since the list was made.
@(private = "file")
Server_Pick :: struct {
	window:  int,
	servers: [dynamic]string, // owned
	run:     proc(p: ^editor_lsp.Server_Pool, s: ^editor_lsp.Pool_Server),
}

@(private)
server_key :: proc(server: ^editor_lsp.Pool_Server) -> string {return fmt.tprintf("%s %s", server.id, uri_key(server.root))}

@(private)
server_by_key :: proc(s: ^Servers, key: string) -> ^editor_lsp.Pool_Server {
	if s == nil || s.pool == nil do return nil
	for server in editor_lsp.server_pool_get_servers(s.pool, context.temp_allocator) do if server_key(server) == key do return server
	return nil
}

// `id` names a definition ("rust-analyzer"); "" asks, unless there is one server only.
@(private = "file")
pick_server :: proc(w: ^wb.Workbench, id, placeholder: string, run: proc(p: ^editor_lsp.Server_Pool, s: ^editor_lsp.Pool_Server)) {
	s := servers_of(w)
	if s == nil || s.pool == nil do return
	servers := editor_lsp.server_pool_get_servers(s.pool, context.temp_allocator)
	if id != "" {
		for server in servers do if server.id == id do run(s.pool, server)
		return
	}
	if len(servers) == 0 {
		platform.notification_service_info(w.services.notification, "No language server runs in this window.")
		return
	}
	if len(servers) == 1 {
		run(s.pool, servers[0])
		return
	}
	c := wb.sh_new(Server_Pick)
	c.window, c.run = w.id, run
	c.servers.allocator = heap()
	entries := make([dynamic]Pick, context.temp_allocator)
	for server in servers {
		append(&c.servers, wb.sh_clone(server_key(server)))
		append(&entries, Pick{label = server.name, description = root_label(server), detail = state_text(server)})
	}
	pick(w, entries[:], placeholder, 0, c, proc(data: rawptr, index: int) {
		c := cast(^Server_Pick)data
		defer {
			for key in c.servers do wb.sh_drop(key)
			delete(c.servers)
			free(c, heap())
		}
		w := wb.application_get_window(c.window)
		if w == nil || index < 0 do return
		s := servers_of(w)
		if server := server_by_key(s, c.servers[index]); server != nil do c.run(s.pool, server)
	})
}

// ---- A plain list to choose from

@(private)
Pick :: struct {
	label, description, detail: string,
	separator: bool,
}

// Calls back exactly once: with the index, or -1 when the user gave up. The entries are borrowed for the call.
@(private)
pick :: proc(w: ^wb.Workbench, entries: []Pick, placeholder: string, active: int, data: rawptr, call: proc(data: rawptr, index: int)) {
	State :: struct {
		data:  rawptr,
		call:  proc(data: rawptr, index: int),
		picks: ^base.Promise([]^platform_ui.Quick_Pick_Item), // keeps the items
	}
	h := heap()
	items := make([]^platform_ui.Quick_Pick_Item, len(entries), h)
	for e, i in entries {
		item := new(platform_ui.Quick_Pick_Item, h)
		item.type = .Separator if e.separator else .Item
		item.label = base.string_to_utf16(e.label, h)
		item.description = base.string_to_utf16(e.description, h)
		item.detail = base.string_to_utf16(e.detail, h)
		item.ignore_icons = true
		item.data = rawptr(uintptr(i))
		items[i] = item
	}
	picks := base.promise_create([]^platform_ui.Quick_Pick_Item, proc(items: []^platform_ui.Quick_Pick_Item) {
		h := heap()
		for item in items {
			base.text_delete_utf16(item.label, h)
			base.text_delete_utf16(item.description, h)
			base.text_delete_utf16(item.detail, h)
			free(item, h)
		}
		delete(items, h)
	})
	base.promise_resolve(picks, items)
	options := platform_ui.Quick_Pick_Options{placeholder = placeholder, match_on_description = true, match_on_detail = true}
	if active >= 0 && active < len(items) do options.active_item = base.promise_resolved(items[active])
	defer if options.active_item != nil do base.promise_release(options.active_item)
	state := new(State, h)
	state^ = {data, call, picks}
	end :: proc(state: ^State, index: int) {
		state.call(state.data, index)
		base.promise_release(state.picks)
		free(state, heap())
	}
	result := platform_ui.quick_input_service_pick(w.ui.quick_input, picks, options)
	defer base.promise_release(result)
	_ = base.promise_then(result, state, proc(data: rawptr, r: platform_ui.Quick_Pick_Result, err: base.Error) {
		end(cast(^State)data, int(uintptr(r.items[0].data)) if err == nil && r.accepted && len(r.items) > 0 else -1)
	}, proc(data: rawptr) {end(cast(^State)data, -1)})
}

@(private)
element_anchor :: proc(el: ^dom.Element) -> base.Anchor {
	r := dom.get_bounding_client_rect(el)
	return {x = r.x, y = r.y, width = r.w, height = r.h}
}
