// Ported from vscode/src/vs/workbench/services/extensions/common/{extensionHostManager,abstractExtensionService}.ts and
// electron-browser/localProcessExtensionHost.ts (MIT)
// The life of the extension host of one window: when Node starts, the handshake, activation, crashes and the end.
//
// Node only runs when an extension with code is wanted: host_start_if_needed starts it for extensions that activate at the start,
// host_activate_by_event for the others. Main thread only. Every callback of Host_Options may call back into the host, except for
// host_destroy, which must not be called from on_connect and on_disconnect.
package ext_host

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "hc:base"
import "hc:lsp"

Host_State :: enum u8 {
	Stopped, // nothing wanted it yet, or host_stop
	Starting,
	Running,
	Stopping,
	Failed, // see `failure`; only host_restart starts it again
}

Failure :: enum u8 {
	None,
	No_Node,
	Node_Too_Old,
	Cannot_Start, // no socket, no script on the disk, or the program cannot be executed
	No_Answer, // the handshake did not come in time
	Crashed_Too_Often,
}

Log_Level :: enum u8 {
	Trace = 1,
	Debug = 2,
	Info = 3,
	Warning = 4,
	Error = 5,
}

// Everything is copied by host_create.
Host_Options :: struct {
	node_path:         string, // the setting extensions.nodePath; "" = search in PATH of `environment`
	environment:       []string, // of the login shell, "NAME=value"
	script_folder:     string, // where the host script is written
	logs_folder:       string,
	global_storage:    string,
	workspace_storage: string,
	app_name:          string,
	log_level:         Log_Level, // 0 = Info
	trace:             bool, // every message goes to on_log

	data:              rawptr,
	// The workspace for the init data, IStaticWorkspaceData or nil. From the temp allocator. Optional.
	workspace:         proc(data: rawptr) -> base.Js_Value,
	// A new connection: register the actors with rpc_set and send the first state. Runs after every start.
	on_connect:        proc(data: rawptr, rpc: ^Rpc),
	// The connection has ended; `rpc` is invalid afterwards.
	on_disconnect:     proc(data: rawptr, rpc: ^Rpc),
	on_state:          proc(data: rawptr, state: Host_State),
	on_responsive:     proc(data: rawptr, responsive: bool),
	on_log:            proc(data: rawptr, level: Log_Level, text: string), // borrowed
}

Host :: struct {
	options:       Host_Options,
	extensions:    [dynamic]^Extension,
	trusted:       bool,
	state:         Host_State,
	failure:       Failure,
	failure_text:  string, // owned; what to tell the user
	version_id:    int,
	rpc:           ^Rpc, // valid while Running
	run:           ^Run,
	crashes:       [dynamic]time.Tick,
	restart_timer: base.Timer,
	early_events:  [dynamic]^Activation, // wanted before the host was ready
	activations:   map[string]^Activation, // by event, of this run
	on_stopped:    [dynamic]^base.Promise(struct{}),
	started_at:    time.Tick,
	ready_after:   time.Duration, // from the start of Node to the end of the handshake
}

Activation :: struct {
	event:   string, // owned
	promise: ^base.Promise(struct{}),
}

// One Node process. It outlives the host until the process has ended.
@(private)
Run :: struct {
	refs:       int, // host, process callbacks; atomic
	host:       ^Host, // nil once the host does not care any more
	process:    ^lsp.Process,
	connection: ^Connection,
	initialized: bool,
	stopping:   bool,
	timeout:    base.Timer,
	kill:       base.Timer,
	mutex:      sync.Mutex,
	tail:       [dynamic]u8, // the last output, guarded by `mutex`
	status:     lsp.Process_Exit,
}

@(private = "file")
CRASH_LIMIT :: 3
@(private = "file")
CRASH_WINDOW :: 5 * time.Minute
@(private = "file")
HANDSHAKE_TIME :: 60_000
// The host gives extensions 5 seconds to say goodbye.
@(private = "file")
GOODBYE_TIME :: 6_000
@(private = "file")
TAIL :: 8 * 1024
@(private = "file")
EXIT_VERSION_MISMATCH :: 55
@(private = "file")
EXIT_NODE_TOO_OLD :: 56

host_create :: proc(options: Host_Options, trusted: bool) -> ^Host {
	h := new(Host, heap())
	h.options = options
	o := &h.options
	for s in ([?]^string{&o.node_path, &o.script_folder, &o.logs_folder, &o.global_storage, &o.workspace_storage, &o.app_name}) do s^ = strings.clone(s^, heap())
	o.environment = make([]string, len(options.environment), heap())
	for entry, i in options.environment do o.environment[i] = strings.clone(entry, heap())
	if o.log_level == Log_Level(0) do o.log_level = .Info
	h.trusted = trusted
	h.extensions.allocator, h.crashes.allocator, h.early_events.allocator = heap(), heap(), heap()
	h.activations.allocator, h.on_stopped.allocator = heap(), heap()
	return h
}

// Ends Node without waiting for the extensions; call host_stop before, when there is time.
host_destroy :: proc(h: ^Host) {
	if h == nil do return
	base.clear_timeout(h.restart_timer)
	if h.run != nil do end_run(h, kill = true)
	h.options.on_state = nil
	finish_stopped(h)
	drop_activations(h)
	delete(h.activations)
	delete(h.early_events)
	delete(h.on_stopped)
	for e in h.extensions do extension_destroy(e)
	delete(h.extensions)
	delete(h.crashes)
	delete(h.failure_text, heap())
	o := h.options
	for s in ([?]string{o.node_path, o.script_folder, o.logs_folder, o.global_storage, o.workspace_storage, o.app_name}) do delete(s, heap())
	for entry in o.environment do delete(entry, heap())
	delete(o.environment, heap())
	free(h, heap())
}

// The process id, 0 when there is none.
host_process_id :: proc(h: ^Host) -> int {
	return lsp.process_id(h.run.process) if h.run != nil && h.run.process != nil else 0
}

host_is_responsive :: proc(h: ^Host) -> bool {
	return h.rpc == nil || h.rpc.state == .Responsive
}

@(private)
host_log :: proc(h: ^Host, level: Log_Level, format: string, args: ..any) {
	if h != nil && h.options.on_log != nil do h.options.on_log(h.options.data, level, fmt.tprintf(format, ..args))
}

@(private = "file")
set_state :: proc(h: ^Host, state: Host_State) {
	if h.state == state do return
	h.state = state
	if h.options.on_state != nil do h.options.on_state(h.options.data, state)
}

@(private = "file")
fail :: proc(h: ^Host, failure: Failure, format: string, args: ..any) {
	h.failure = failure
	delete(h.failure_text, heap())
	h.failure_text = fmt.aprintf(format, ..args, allocator = heap())
	host_log(h, .Error, "%s", h.failure_text)
	drop_activations(h)
	set_state(h, .Failed)
}

// ---------------------------------------------------------------------------------------------------------------------
// Extensions

// Whether its code may run in this window now.
extension_is_allowed :: proc(h: ^Host, e: ^Extension) -> bool {
	return e.has_code && (h.trusted || e.untrusted)
}

host_find_extension :: proc(h: ^Host, id: string) -> ^Extension {
	key := strings.to_lower(id, context.temp_allocator)
	for e in h.extensions do if e.key == key do return e
	return nil
}

// Replaces the list. New extensions join a running host; when one is gone or has changed, the host starts again.
host_set_extensions :: proc(h: ^Host, folders: []Extension_Folder) {
	old := h.extensions
	h.extensions = make([dynamic]^Extension, heap())
	added := make([dynamic]^Extension, context.temp_allocator)
	restart := false
	for folder in folders {
		e, problem := extension_read(folder)
		if e == nil {
			host_log(h, .Warning, "%s", problem)
			continue
		}
		if host_find_extension(h, e.id) != nil {
			host_log(h, .Warning, "%s is installed twice; %s is ignored", e.id, e.path)
			extension_destroy(e)
			continue
		}
		known := false
		for o, i in old do if o.key == e.key {
			known = o.path == e.path && js_text(o.manifest, "version") == js_text(e.manifest, "version")
			extension_destroy(o)
			unordered_remove(&old, i)
			if !known do restart = true
			break
		}
		append(&h.extensions, e)
		if !known do append(&added, e)
	}
	if len(old) > 0 do restart = true
	for o in old do extension_destroy(o)
	delete(old)

	if h.state != .Running && h.state != .Starting do return
	if restart || h.state == .Starting {
		host_restart(h)
	} else if len(added) > 0 {
		h.version_id += 1
		all, mine := js_array(), js_array()
		events := js_object()
		for e in added {
			append(&all.(^base.Js_Array).items, e.manifest)
			if !extension_is_allowed(h, e) do continue
			append(&mine.(^base.Js_Array).items, js_get(e.manifest, "identifier"))
			if len(e.events) > 0 do base.js_object_set(events.(^base.Js_Object), e.key, js_strings(e.events))
		}
		delta := js_object({"versionId", f64(h.version_id)}, {"toRemove", js_array()}, {"toAdd", all}, {"addActivationEvents", events}, {"myToRemove", js_array()}, {"myToAdd", mine})
		rpc_notify(h.rpc, .Ext_Extension_Service, "$deltaExtensions", rpc_json(delta))
		// What was wanted already, and what upstream only looks at during the start
		for e in added do if extension_is_allowed(h, e) do for event in e.events {
			if event in h.activations || event == "*" || event == "onStartupFinished" {
				reason := js_object({"startup", false}, {"extensionId", js_get(e.manifest, "identifier")}, {"activationEvent", event})
				rpc_notify(h.rpc, .Ext_Extension_Service, "$activate", rpc_json(js_get(e.manifest, "identifier")), rpc_json(reason))
				break
			}
		}
	}
}

// Trust can only be given while a host runs; taking it away starts the host again without the extensions that need it.
host_set_trusted :: proc(h: ^Host, trusted: bool) {
	if h.trusted == trusted do return
	h.trusted = trusted
	for e in h.extensions do if e.has_code && !e.untrusted {
		if h.state == .Running || h.state == .Starting do host_restart(h)
		return
	}
}

@(private = "file")
contains_event :: proc(h: ^Host, event: string) -> bool {
	for e in h.extensions do if extension_is_allowed(h, e) do for other in e.events do if other == event do return true
	return false
}

// Starts Node when an extension activates with the window. `folders` are the open folders, for workspaceContains.
host_start_if_needed :: proc(h: ^Host, folders: []string) {
	if h.state != .Stopped do return
	for e in h.extensions do if extension_is_allowed(h, e) do for event in e.events {
		wanted := event == "*" || event == "onStartupFinished"
		if strings.has_prefix(event, "workspaceContains:") {
			name := event[len("workspaceContains:"):]
			// The host searches for patterns itself
			if strings.contains_any(name, "*?{[") do wanted = wanted || len(folders) > 0
			else do for folder in folders do if os.exists(fmt.tprintf("%s/%s", folder, name)) do wanted = true
		}
		if wanted {
			host_start(h)
			return
		}
	}
}

// Resolves when the extensions that wait for `event` are active, at once when there are none. A failed activation does not reject:
// on_connect's actors hear about it. Rejects with a cancellation when the host ends. The promise is owned by the caller.
// `immediate`: do not wait for the start of the other extensions.
host_activate_by_event :: proc(h: ^Host, event: string, immediate := false) -> ^base.Promise(struct{}) {
	if known, ok := h.activations[event]; ok do return base.promise_retain(known.promise)
	if h.state == .Failed || h.state == .Stopping || !contains_event(h, event) do return base.promise_resolved(struct{}{})
	a := new(Activation, heap())
	a.event = strings.clone(event, heap())
	a.promise = base.promise_create(struct{})
	a.promise.handled = true
	h.activations[a.event] = a
	out := base.promise_retain(a.promise)
	if h.state == .Running {
		send_activation(h, a, immediate)
	} else {
		append(&h.early_events, a)
		if h.state == .Stopped do host_start(h)
	}
	return out
}

@(private = "file")
send_activation :: proc(h: ^Host, a: ^Activation, immediate: bool) {
	answer := rpc_call(h.rpc, .Ext_Extension_Service, "$activateByEvent", rpc_json(a.event), rpc_json(1.0 if immediate else 0.0))
	defer base.promise_release(answer)
	base.promise_then(answer, base.promise_retain(a.promise), proc(data: rawptr, _: Rpc_Value, err: base.Error) {
		p := (^base.Promise(struct{}))(data)
		if err != nil do base.promise_reject(p, err)
		else do base.promise_resolve(p, struct{}{})
		base.promise_release(p)
	}, proc(data: rawptr) {base.promise_release((^base.Promise(struct{}))(data))})
}

@(private = "file")
drop_activations :: proc(h: ^Host) {
	clear(&h.early_events)
	list := h.activations
	h.activations = make(map[string]^Activation, heap())
	for _, a in list {
		base.promise_reject(a.promise, base.cancellation_error())
		base.promise_release(a.promise)
		delete(a.event, heap())
		free(a, heap())
	}
	delete(list)
}

// ---------------------------------------------------------------------------------------------------------------------
// Start

host_start :: proc(h: ^Host) {
	if h.state != .Stopped do return
	base.clear_timeout(h.restart_timer)
	h.restart_timer = 0
	h.failure = .None
	node, found := find_node(h.options.node_path, h.options.environment)
	if !found {
		if h.options.node_path != "" do fail(h, .No_Node, "Extensions need Node.js, and there is no program at %s (setting extensions.nodePath).", h.options.node_path)
		else do fail(h, .No_Node, "Extensions need Node.js 22.15 or newer, and it was not found in the PATH of your shell. Install it, or set extensions.nodePath.")
		return
	}
	path := write_script(h.options.script_folder)
	if path == "" {
		fail(h, .Cannot_Start, "The extension host could not be written to %s.", h.options.script_folder)
		return
	}

	r := new(Run, heap())
	r.refs = 1
	r.host = h
	r.tail.allocator = heap()
	r.connection = connection_create(r, on_message, on_close)
	if r.connection == nil {
		run_release(r)
		fail(h, .Cannot_Start, "The extension host could not be started: no socket.")
		return
	}
	h.run = r
	h.started_at = time.tick_now()
	home := base.home_folder() when ODIN_OS == .Windows else lsp.environment_get(h.options.environment, "HOME")
	sync.atomic_add(&r.refs, 1) // for on_exit
	process, err := lsp.process_spawn({
		command = node,
		arguments = {path, "--skipWorkspaceStorageLock"},
		working_directory = home if os.is_directory(home) else base.win_system_folder() when ODIN_OS == .Windows else "/",
		environment = host_environment(h.options.environment, r.connection.path),
		data = r,
		on_output = on_output,
		on_error_output = on_output,
		on_exit = on_exit,
	}, heap())
	if err != .None {
		run_release(r)
		h.run = nil
		r.host = nil
		connection_destroy(r.connection)
		r.connection = nil
		run_release(r)
		fail(h, .Cannot_Start, "%s could not be started (%v).", node, err)
		return
	}
	r.process = process
	connection_start(r.connection, lsp.process_id(process))
	r.timeout = base.set_timeout(HANDSHAKE_TIME, r, proc(data: rawptr) {
		r := (^Run)(data)
		r.timeout = 0
		h := r.host
		if h == nil do return
		end_run(h, kill = true)
		fail(h, .No_Answer, "The extension host did not answer within a minute.")
	})
	host_log(h, .Info, "Extension host started with %s, process %d", node, lsp.process_id(process))
	set_state(h, .Starting)
}

@(private = "file")
on_message :: proc(data: rawptr, message: []u8) {
	r := (^Run)(data)
	h := r.host
	if h == nil do return
	if r.initialized {
		if h.rpc != nil do rpc_receive(h.rpc, message)
		return
	}
	if len(message) != 1 {
		host_log(h, .Error, "Unexpected message of %d bytes during the handshake", len(message))
		return
	}
	switch message[0] {
	case 2: // Ready
		text := strings.builder_make(heap())
		defer strings.builder_destroy(&text)
		json_write(&text, init_data(h))
		connection_send(r.connection, text.buf[:])
	case 1: // Initialized
		base.clear_timeout(r.timeout)
		r.timeout = 0
		r.initialized = true
		h.ready_after = time.tick_since(h.started_at)
		h.rpc = rpc_create(r.connection)
		h.rpc.trace = h.options.trace
		h.rpc.log_data = h
		h.rpc.log = proc(data: rawptr, text: string) {host_log((^Host)(data), .Debug if strings.has_prefix(text, "<-") || strings.has_prefix(text, "->") else .Warning, "%s", text)}
		base.subscribe(&h.rpc.on_did_change_state, h, proc(data: rawptr, state: Responsive_State) {
			h := (^Host)(data)
			host_log(h, .Warning if state == .Unresponsive else .Info, "Extension host is %s", "unresponsive" if state == .Unresponsive else "responsive")
			if h.options.on_responsive != nil do h.options.on_responsive(h.options.data, state == .Responsive)
		})
		if h.options.on_connect != nil do h.options.on_connect(h.options.data, h.rpc)
		early := h.early_events
		h.early_events = make([dynamic]^Activation, heap())
		for a in early do send_activation(h, a, false)
		delete(early)
		set_state(h, .Running)
	}
}

// IExtensionHostInitData, from the temp allocator. No identity of the user or the machine is in it.
@(private = "file")
init_data :: proc(h: ^Host) -> base.Js_Value {
	folder :: proc(path: string) -> base.Js_Value {
		return js_uri(base.uri_file(path, context.temp_allocator))
	}
	all, mine := js_array(), js_array()
	events := js_object()
	development := js_array()
	for e in h.extensions {
		append(&all.(^base.Js_Array).items, e.manifest)
		if e.folder.under_development do append(&development.(^base.Js_Array).items, folder(e.path))
		if !extension_is_allowed(h, e) do continue
		append(&mine.(^base.Js_Array).items, js_get(e.manifest, "identifier"))
		if len(e.events) > 0 do base.js_object_set(events.(^base.Js_Object), e.key, js_strings(e.events))
	}
	h.version_id += 1
	null: base.Js_Value = base.Js_Null{}
	workspace := h.options.workspace(h.options.data) if h.options.workspace != nil else nil
	environment := js_object(
		{"isExtensionDevelopmentDebug", false}, {"appName", h.options.app_name}, {"appHost", "desktop"}, {"appLanguage", "en"},
		{"appRoot", folder(h.options.script_folder)}, {"isExtensionTelemetryLoggingOnly", false}, {"appUriScheme", "hypercode"},
		{"globalStorageHome", folder(h.options.global_storage)}, {"workspaceStorageHome", folder(h.options.workspace_storage)},
		{"extensionDevelopmentLocationURI", development if len(js_items(development)) > 0 else nil},
	)
	return js_object(
		{"version", HOST_VERSION}, {"quality", "stable"},
		{"parentPid", f64(os.get_pid())}, // the host ends when this process is gone
		{"environment", environment}, {"workspace", workspace if workspace != nil else null},
		{"extensions", js_object({"versionId", f64(h.version_id)}, {"allExtensions", all}, {"activationEvents", events}, {"myExtensions", mine})},
		// The API promises strings. These are the values that VS Code uses when there is no telemetry.
		{"telemetryInfo", js_object({"sessionId", "someValue.sessionId"}, {"machineId", "someValue.machineId"}, {"sqmId", ""}, {"devDeviceId", "someValue.devDeviceId"}, {"firstSessionDate", ""})},
		{"logLevel", f64(h.options.log_level)}, {"loggers", js_array()}, {"logsLocation", folder(h.options.logs_folder)}, {"autoStart", true},
		{"remote", js_object({"isRemote", false}, {"connectionData", null})},
		{"consoleForward", js_object({"includeStack", false}, {"logNative", false})}, {"uiKind", 1.0},
	)
}

// ---------------------------------------------------------------------------------------------------------------------
// End

// Lets extensions deactivate; resolves when Node is gone, after 6 seconds at the latest. The promise is owned by the caller.
host_stop :: proc(h: ^Host) -> ^base.Promise(struct{}) {
	base.clear_timeout(h.restart_timer)
	h.restart_timer = 0
	if h.run == nil {
		if h.state != .Failed do set_state(h, .Stopped)
		return base.promise_resolved(struct{}{})
	}
	p := base.promise_create(struct{})
	append(&h.on_stopped, base.promise_retain(p))
	if h.state != .Stopping {
		set_state(h, .Stopping)
		end_run(h, kill = !h.run.initialized || !host_is_responsive(h), detach = false)
	}
	return p
}

// Also after a failure. The crashes of the past are forgotten.
host_restart :: proc(h: ^Host) {
	clear(&h.crashes)
	if h.run != nil do end_run(h, kill = !h.run.initialized || !host_is_responsive(h))
	finish_stopped(h)
	h.state = .Stopped
	host_start(h)
}

@(private = "file")
finish_stopped :: proc(h: ^Host) {
	list := h.on_stopped
	h.on_stopped = make([dynamic]^base.Promise(struct{}), heap())
	for p in list {
		base.promise_resolve(p, struct{}{})
		base.promise_release(p)
	}
	delete(list)
}

// Disconnects from the running process. It ends by itself, or is ended after GOODBYE_TIME. Unless it is detached, `exited` tells the
// host when that has happened.
@(private = "file")
end_run :: proc(h: ^Host, kill: bool, detach := true) {
	r := h.run
	if detach {
		h.run = nil
		r.host = nil
	}
	base.clear_timeout(r.timeout)
	r.timeout = 0
	if h.rpc != nil {
		rpc := h.rpc
		h.rpc = nil
		if h.options.on_disconnect != nil do h.options.on_disconnect(h.options.data, rpc)
		rpc_destroy(rpc)
	}
	drop_activations(h)
	if !r.stopping && !kill do connection_send(r.connection, []u8{3}) // Terminate
	r.stopping = true
	connection_destroy(r.connection)
	r.connection = nil
	base.clear_timeout(r.kill)
	r.kill = 0
	if kill {
		lsp.process_terminate(r.process)
	} else {
		r.kill = base.set_timeout(GOODBYE_TIME, r, proc(data: rawptr) {
			r := (^Run)(data)
			r.kill = 0
			lsp.process_terminate(r.process)
		})
	}
}

@(private = "file")
run_release :: proc(r: ^Run) {
	if sync.atomic_sub(&r.refs, 1) != 1 do return
	delete(r.tail)
	free(r, heap())
}

@(private = "file")
on_close :: proc(data: rawptr) {
	r := (^Run)(data)
	if r.host == nil || r.stopping do return
	// A host without its socket is useless; the exit does the rest
	r.kill = base.set_timeout(1000, r, proc(data: rawptr) {
		r := (^Run)(data)
		r.kill = 0
		lsp.process_terminate(r.process)
	})
}

// I/O thread. The host sends its console through the protocol, so this only matters for errors of Node itself.
@(private = "file")
on_output :: proc(data: rawptr, bytes: []u8) {
	r := (^Run)(data)
	sync.mutex_guard(&r.mutex)
	append(&r.tail, ..bytes)
	if extra := len(r.tail) - TAIL; extra > 0 {
		copy(r.tail[:], r.tail[extra:])
		resize(&r.tail, TAIL)
	}
}

@(private = "file")
on_exit :: proc(data: rawptr, status: lsp.Process_Exit) {
	r := (^Run)(data)
	r.status = status
	base.main_queue_post(r, exited)
}

@(private = "file")
exited :: proc(data: rawptr) {
	r := (^Run)(data)
	base.clear_timeout(r.kill)
	base.clear_timeout(r.timeout)
	r.kill, r.timeout = 0, 0
	lsp.process_destroy(r.process)
	r.process = nil
	h := r.host
	defer run_release(r) // of on_exit
	if h == nil {
		run_release(r)
		return
	}
	status := r.status
	if h.state == .Stopping {
		h.run = nil
		r.host = nil
		run_release(r)
		set_state(h, .Stopped)
		finish_stopped(h)
		return
	}

	// A crash
	tail := strings.trim_space(strings.clone(string(r.tail[:]), context.temp_allocator))
	was_ready := r.initialized
	h.run = nil
	r.host = nil
	if h.rpc != nil {
		rpc := h.rpc
		h.rpc = nil
		if h.options.on_disconnect != nil do h.options.on_disconnect(h.options.data, rpc)
		rpc_destroy(rpc)
	}
	drop_activations(h)
	connection_destroy(r.connection)
	r.connection = nil
	run_release(r)
	h.state = .Stopped
	switch {
	case status.code == EXIT_NODE_TOO_OLD && !was_ready:
		version := tail[strings.last_index_byte(tail, ' ') + 1:]
		fail(h, .Node_Too_Old, "Extensions need Node.js 22.15 or newer; this one is %s. Update it, or set extensions.nodePath.", version if version != "" else "older")
		return
	case status.code == EXIT_VERSION_MISMATCH:
		fail(h, .Cannot_Start, "The extension host belongs to another version of Hypercode.")
		return
	}
	host_log(h, .Error, "Extension host ended unexpectedly, code %d, signal %d. %s", status.code, status.signal, tail)
	now := time.tick_now()
	for len(h.crashes) > 0 && time.tick_diff(h.crashes[0], now) > CRASH_WINDOW do ordered_remove(&h.crashes, 0)
	append(&h.crashes, now)
	if len(h.crashes) >= CRASH_LIMIT {
		fail(h, .Crashed_Too_Often, "Extension host terminated unexpectedly %d times within the last 5 minutes.", CRASH_LIMIT)
		return
	}
	if h.options.on_state != nil do h.options.on_state(h.options.data, .Stopped)
	if h.state == .Stopped && h.run == nil && h.restart_timer == 0 do h.restart_timer = base.set_timeout(200, h, proc(data: rawptr) {
		h := (^Host)(data)
		h.restart_timer = 0
		host_start(h)
	})
}
