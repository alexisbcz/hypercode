// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/browser/{debugSession,rawDebugSession}.ts (MIT).
// One debug session: the talk with its adapter, its threads and stack frames, and what stops, steps and ends it.
package wb_debug

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:dap"
import "hc:dom"
import ec "hc:editor_common"
import wb "hc:workbench"

@(private = "file")
TRIGGER_DELAY :: 1500 // how long a step waits until the breakpoints that depend on a hit one are set
@(private = "file")
RUNNING_FOCUS_DELAY :: 200 // a step that ends sooner does not take the focus from its frame
@(private = "file")
DISCONNECT_TIME :: 2000

// A `stopped` event that is being worked on, or that still holds.
@(private)
Stop :: struct {
	session:        Handle,
	serial:         int,
	reason, description, text: string, // owned
	thread:         Maybe(int),
	all:            bool,
	preserve_focus: bool,
	hit:            []int, // owned
	has_hit:        bool,
}

@(private)
Session_Options :: struct {
	name:         string,
	folder:       string,
	launch_name:  string,
	parent:       ^Session,
	compound:     ^Compound,
	merge_console, compact, managed: bool,
	no_debug:     bool,
	hide_toolbar, hide_status, hide_view: bool,
}

// Takes over nothing: configurations are copied.
@(private)
session_create :: proc(d: ^Debug, config, original: ^base.Js_Object, o: Session_Options) -> ^Session {
	h := heap()
	s := wb.sh_new(Session)
	s.d = d
	s.handle = handle_add(s)
	s.id = base.generate_uuid(h)
	s.name, s.folder, s.launch_name = wb.sh_clone(o.name), wb.sh_clone(o.folder), wb.sh_clone(o.launch_name)
	s.type = wb.sh_clone(js_text(config, "type"))
	s.config = base.js_value_clone(config, h).(^base.Js_Object)
	if original != nil do s.original = base.js_value_clone(original, h).(^base.Js_Object)
	s.is_attach = js_text(config, "request") == "attach"
	s.no_debug = o.no_debug
	s.compact, s.managed = o.compact, o.managed && o.parent != nil
	s.hide_toolbar, s.hide_status, s.hide_view = o.hide_toolbar, o.hide_status, o.hide_view
	s.compound = o.compound
	if s.compound != nil do s.compound.refs += 1
	s.own_console = true
	if o.parent != nil {
		s.parent = o.parent.handle
		if o.merge_console && o.parent.console != nil do s.console, s.own_console = o.parent.console, false
	}
	if s.own_console do s.console = console_create(d)
	else do s.console.refs += 1
	s.threads.allocator, s.loaded.allocator, s.sources.allocator, s.last_values.allocator = h, h, h, h
	s.stops.allocator, s.run_of.allocator, s.waiting.allocator = h, h, h
	s.caps_arena.backing_allocator = h
	s.error_tail = strings.builder_make(h)
	return s
}

// The session must have ended.
@(private)
session_destroy :: proc(s: ^Session) {
	h := heap()
	session_drop_transport(s)
	handle_remove(s.handle)
	wb.sh_clear_timer(&s.focus_timer)
	wb.sh_clear_timer(&s.threads_timer)
	wb.sh_clear_timer(&s.trigger_timer)
	for t in s.threads do thread_destroy(t)
	delete(s.threads)
	stops_clear(s)
	delete(s.stops)
	delete(s.run_of)
	delete(s.waiting)
	for _, source in s.sources do source_destroy(source)
	delete(s.sources)
	delete(s.loaded)
	for k, v in s.last_values {
		delete(k, h)
		delete(v, h)
	}
	delete(s.last_values)
	console_release(s.console)
	compound_release(s.compound)
	base.js_value_destroy(s.config, h)
	if s.original != nil do base.js_value_destroy(s.original, h)
	if s.caps_json != nil do base.js_value_destroy(s.caps_json, h)
	runtime.arena_destroy(&s.caps_arena)
	strings.builder_destroy(&s.error_tail)
	for text in ([?]string{s.id, s.name, s.type, s.folder, s.launch_name}) do delete(text, h)
	free(s, h)
}

@(private)
session_state :: proc(s: ^Session) -> State {
	if s.ended do return .Inactive
	if !s.initialized do return .Initializing
	if t := focused_thread(s.d); t != nil && t.session == s do return .Stopped if t.stopped else .Running
	for t in s.threads do if t.stopped do return .Stopped
	return .Running
}

@(private)
session_label :: proc(s: ^Session) -> string {
	if s.folder != "" && len(s.d.w.workspace.folders) > 1 do return fmt.tprintf("%s (%s)", s.name, base_of(s.folder))
	return s.name
}

// ---- Transport

@(private = "file")
session_drop_transport :: proc(s: ^Session) {
	c, t := s.connection, s.transport
	s.connection, s.transport = nil, nil
	if c != nil {
		dap.connection_close(c) // answers what is still open with errors
		base.set_timeout(0, c, proc(data: rawptr) {dap.connection_destroy((^dap.Connection)(data))})
	}
	if t != nil do base.set_timeout(0, t, proc(data: rawptr) {dap.transport_destroy((^dap.Transport)(data))})
}

@(private = "file")
on_transport :: proc(data: rawptr, event: dap.Transport_Event) {
	s := get_session(to_handle(data))
	if s == nil {
		dap.transport_event_destroy(event)
		return
	}
	switch e in event {
	case ^dap.Message:
		if s.connection != nil do dap.connection_handle_message(s.connection, e)
		else do dap.transport_event_destroy(event)
		return
	case dap.Error_Output: keep_tail(s, string(e))
	case dap.Server_Output: keep_tail(s, string(e))
	case dap.Protocol_Problem: keep_tail(s, string(e))
	case dap.Transport_Connected:
	case dap.Transport_Closed:
		text := ""
		if e.connect_failed do text = "Cannot connect to the debug adapter."
		else if e.has_process && e.status.code != 0 && !s.stopping && !s.terminated {
			text = fmt.tprintf("Debug adapter process has terminated unexpectedly (exit code %d).", e.status.code)
		}
		session_finish(s, text)
	}
	dap.transport_event_destroy(event)
}

// The end of what the adapter said outside of the protocol, for the message when it fails.
@(private = "file")
keep_tail :: proc(s: ^Session, text: string) {
	LIMIT :: 4096
	strings.write_string(&s.error_tail, text)
	buf := &s.error_tail.buf
	if len(buf) > 2 * LIMIT {
		copy(buf[:], buf[len(buf) - LIMIT:])
		resize(buf, LIMIT)
	}
}

// What went wrong at the start, with the last words of the adapter.
@(private)
session_failure :: proc(s: ^Session, err: base.Error) -> string {
	message := base.get_error_message(err)
	info, _ := err.?
	if info.code == dap.ERROR_CONNECTION_CLOSED {
		tail := strings.trim_space(strings.to_string(s.error_tail))
		if len(tail) > 1000 do tail = tail[len(tail) - 1000:]
		message = "The debug adapter ended before the session began."
		if tail != "" do message = fmt.tprintf("%s\n%s", message, tail)
	}
	return clipped(message, 2000)
}

// Runs the adapter in a terminal, then connects to it.
@(private = "file")
start_in_terminal :: proc(s: ^Session, launch: Adapter_Launch, adapter_id: string, data: rawptr, done: proc(data: rawptr, s: ^Session, problem: string)) {
	Start :: struct {
		s:                  Handle,
		socket, adapter_id: string, // owned
		connect_time_ms:    f64,
		data:               rawptr,
		done:               proc(data: rawptr, s: ^Session, problem: string),
	}
	start := wb.sh_new(Start)
	start^ = {s.handle, strings.clone(launch.options.endpoint.(dap.Unix_Endpoint).path, heap()), strings.clone(adapter_id, heap()), launch.options.connect_time_ms, data, done}
	request := Terminal_Request{session_id = s.id, title = one_line(s.name, 200), cwd = launch.cwd, args = launch.terminal, external = launch.external}
	hooks.run_in_terminal(s.d.w, request, start, proc(data: rawptr, result: Terminal_Answer) {
		start := (^Start)(data)^
		socket, adapter_id := strings.clone(start.socket, context.temp_allocator), strings.clone(start.adapter_id, context.temp_allocator)
		delete(start.socket, heap())
		delete(start.adapter_id, heap())
		free(data, heap())
		s := get_session(start.s)
		if s == nil || s.ended || s.stopping || result.error != "" {
			if s != nil do s.initialized = true
			start.done(start.data, s, result.error if result.error != "" else "The debug session has ended.")
			return
		}
		session_start(s, {options = {endpoint = dap.Unix_Endpoint{socket}, connect_time_ms = start.connect_time_ms}}, adapter_id, start.data, start.done)
	})
}

// Starts the adapter and says hello. `done` runs once, with "" when the session is ready for `launch`.
@(private)
session_start :: proc(s: ^Session, launch: Adapter_Launch, adapter_id: string, data: rawptr, done: proc(data: rawptr, s: ^Session, problem: string)) {
	if len(launch.terminal) > 0 {
		start_in_terminal(s, launch, adapter_id, data, done)
		return
	}
	transport, failure := dap.transport_start(launch.options, to_data(s.handle), on_transport)
	if failure != .None {
		s.initialized = true
		command := ""
		if p, ok := launch.options.process.?; ok do command = p.command
		reason: string
		#partial switch failure {
		case .Not_Found: reason = "the program does not exist"
		case .Working_Directory: reason = "its working directory does not exist"
		case .Exec_Failed: reason = "it cannot be executed"
		case: reason = fmt.tprint(failure)
		}
		done(data, s, fmt.tprintf("The debug adapter '%s' could not be started: %s.", command, reason))
		return
	}
	s.transport = transport
	c := dap.connection_create(transport, proc(data: rawptr, json: string) -> bool {return dap.transport_send((^dap.Transport)(data), json)}, heap())
	s.connection = c
	c.report_data = to_data(s.handle)
	c.report = proc(data: rawptr, text: string) {
		if s := get_session(to_handle(data)); s != nil {
			keep_tail(s, text)
			keep_tail(s, "\n")
		}
	}
	listen(s)
	arguments := dap.Initialize_Request_Arguments {
		client_id = "vscode", // adapters know this one and turn on what they would keep back otherwise
		client_name = "Hypercode",
		adapter_id = adapter_id,
		locale = "en",
		lines_start_at1 = true,
		columns_start_at1 = true,
		path_format = "path",
		supports_variable_type = true,
		supports_variable_paging = true,
		supports_run_in_terminal_request = hooks.run_in_terminal != nil,
		supports_memory_references = true,
		supports_progress_reporting = true,
		supports_invalidated_event = true,
		supports_memory_event = true,
		supports_args_can_be_interpreted_by_shell = true,
		supports_start_debugging_request = true,
		supports_ansi_styling = true,
	}
	Hello :: struct {
		s:    Handle,
		data: rawptr,
		done: proc(data: rawptr, s: ^Session, problem: string),
	}
	hello := wb.sh_new(Hello)
	hello^ = {s.handle, data, done}
	dap.connection_request_call(c, dap.INITIALIZE, arguments, hello, proc(data: rawptr, body: ^dap.Capabilities, err: base.Error) {
		hello := (^Hello)(data)^
		free(data, heap())
		s := get_session(hello.s)
		if s == nil || s.ended && err == nil {
			hello.done(hello.data, s, "The debug session has ended.")
			return
		}
		if err != nil {
			s.initialized = true
			problem := strings.clone(session_failure(s, err), context.temp_allocator)
			hello.done(hello.data, s, problem)
			return
		}
		merge_capabilities(s, dap.capabilities_to_js(body, context.temp_allocator).(^base.Js_Object) or_else nil)
		s.initialized = true
		exceptions_register(s.d, s, s.caps.exception_breakpoint_filters)
		modes_register(s.d, s.type, s.caps.breakpoint_modes)
		changed(s.d, {.State}, s)
		hello.done(hello.data, s, "")
	})
}

@(private = "file")
merge_capabilities :: proc(s: ^Session, more: ^base.Js_Object) {
	h := heap()
	if s.caps_json == nil do s.caps_json = base.js_object_create(h)
	if more != nil {
		cursor: base.Js_Map_Cursor
		for {
			key, item := base.js_map_next(&more.props, &cursor) or_break
			if old := base.js_object_get(s.caps_json, key); old != nil do base.js_value_destroy(old, h)
			base.js_object_set(s.caps_json, key, base.js_value_clone(item, h))
		}
	}
	runtime.arena_destroy(&s.caps_arena)
	s.caps_arena = {}
	s.caps_arena.backing_allocator = h
	s.caps = {}
	decoder := dap.Decoder{allocator = runtime.arena_allocator(&s.caps_arena)}
	dap.capabilities_from_js(&decoder, s.caps_json, &s.caps)
	if s.connection != nil do s.connection.supports_cancel = s.caps.supports_cancel_request
	update_keys(s.d)
}

// `launch` or `attach`. `done` gets "" on success. Some adapters answer only after `configurationDone`.
@(private)
session_launch :: proc(s: ^Session, data: rawptr, done: proc(data: rawptr, s: ^Session, problem: string)) {
	Launching :: struct {
		s:    Handle,
		data: rawptr,
		done: proc(data: rawptr, s: ^Session, problem: string),
	}
	l := wb.sh_new(Launching)
	l^ = {s.handle, data, done}
	arguments := base.js_value_clone(s.config, context.temp_allocator).(^base.Js_Object)
	base.js_object_set(arguments, "__sessionId", s.id)
	if s.no_debug do base.js_object_set(arguments, "noDebug", true)
	answered :: proc(data: rawptr, _: ^struct{}, err: base.Error) {
		l := (^Launching)(data)^
		free(data, heap())
		s := get_session(l.s)
		problem := ""
		if err != nil && s != nil && !s.stopping do problem = strings.clone(session_failure(s, err), context.temp_allocator)
		l.done(l.data, s, problem)
	}
	if s.is_attach do ask(s, dap.ATTACH, arguments, l, answered)
	else do ask(s, dap.LAUNCH, arguments, l, answered)
}

// ---- Events

@(private = "file")
listen :: proc(s: ^Session) {
	c, data := s.connection, to_data(s.handle)
	_ = dap.connection_on_event(c, dap.INITIALIZED_EVENT, data, proc(data: rawptr, _: ^struct{}) {
		s := get_session(to_handle(data))
		if s == nil do return
		s.ready = true
		dom.announce(s.d.w.doc, "Started running without debugging." if s.no_debug else "Debugging started.", false)
		session_send_all_breakpoints(s, to_data(s.handle), proc(data: rawptr) {
			s := get_session(to_handle(data))
			if s == nil || s.ended do return
			if !s.caps.supports_configuration_done_request {
				after_configuration(s)
				return
			}
			ask(s, dap.CONFIGURATION_DONE, dap.Configuration_Done_Arguments{}, to_data(s.handle), proc(data: rawptr, _: ^struct{}, err: base.Error) {
				s := get_session(to_handle(data))
				if s == nil || s.ended do return
				if err != nil {
					wb.sh_report(s.d.w, err)
					session_disconnect(s)
					return
				}
				after_configuration(s)
			})
		})
	})
	_ = dap.connection_on_event(c, dap.CAPABILITIES_EVENT, data, proc(data: rawptr, body: ^dap.Capabilities_Event_Body) {
		s := get_session(to_handle(data))
		if s == nil do return
		merge_capabilities(s, body.capabilities)
		if len(s.caps.exception_breakpoint_filters) > 0 do exceptions_register(s.d, s, s.caps.exception_breakpoint_filters)
		changed(s.d, {.State}, s)
	})
	_ = dap.connection_on_event(c, dap.STOPPED_EVENT, data, proc(data: rawptr, body: ^dap.Stopped_Event_Body) {
		s := get_session(to_handle(data))
		if s == nil do return
		h := heap()
		stop := Stop{session = s.handle, reason = strings.clone(body.reason, h), description = strings.clone(body.description, h), text = strings.clone(body.text, h)}
		stop.thread, stop.all = body.thread_id, body.all_threads_stopped.? or_else false
		stop.preserve_focus = body.preserve_focus_hint.? or_else false
		stop.hit, stop.has_hit = slice.clone(body.hit_breakpoint_ids, h), body.hit_breakpoint_ids != nil
		handle_stop(s, stop)
	})
	_ = dap.connection_on_event(c, dap.CONTINUED_EVENT, data, proc(data: rawptr, body: ^dap.Continued_Event_Body) {
		if s := get_session(to_handle(data)); s != nil do handle_continued(s, body.thread_id, body.all_threads_continued.? or_else true)
	})
	_ = dap.connection_on_event(c, dap.THREAD_EVENT, data, proc(data: rawptr, body: ^dap.Thread_Event_Body) {
		s := get_session(to_handle(data))
		if s == nil do return
		if body.reason == "started" do schedule_threads(s)
		else if body.reason == "exited" {
			was_focused := focused_thread(s.d) != nil && focused_thread(s.d).session == s && focused_thread(s.d).id == body.thread_id
			for t, i in s.threads do if t.id == body.thread_id {
				thread_bury(t)
				ordered_remove(&s.threads, i)
				break
			}
			if was_focused do focus(s.d, nil, nil, s)
			changed(s.d, {.Call_Stack}, s)
		}
	})
	_ = dap.connection_on_event(c, dap.TERMINATED_EVENT, data, proc(data: rawptr, body: ^dap.Terminated_Event_Body) {
		s := get_session(to_handle(data))
		if s == nil do return
		dom.announce(s.d.w.doc, "Debugging stopped.", false)
		restart := body.restart
		if restart != nil && !base.js_value_is_falsy(restart) && !s.stopping {
			restart_session(s.d, s, restart)
			return
		}
		session_disconnect(s)
	})
	_ = dap.connection_on_event(c, dap.EXITED_EVENT, data, proc(data: rawptr, body: ^dap.Exited_Event_Body) {
		if s := get_session(to_handle(data)); s != nil do s.exit_code = body.exit_code
	})
	_ = dap.connection_on_event(c, dap.PROCESS_EVENT, data, proc(data: rawptr, body: ^dap.Process_Event_Body) {
		if s := get_session(to_handle(data)); s != nil do s.system_pid = maybe_int(body.system_process_id)
	})
	_ = dap.connection_on_event(c, dap.OUTPUT_EVENT, data, proc(data: rawptr, body: ^dap.Output_Event_Body) {
		if s := get_session(to_handle(data)); s != nil do handle_output(s, body)
	})
	_ = dap.connection_on_event(c, dap.BREAKPOINT_EVENT, data, proc(data: rawptr, body: ^dap.Breakpoint_Event_Body) {
		if s := get_session(to_handle(data)); s != nil do handle_breakpoint_event(s, body)
	})
	_ = dap.connection_on_event(c, dap.LOADED_SOURCE_EVENT, data, proc(data: rawptr, body: ^dap.Loaded_Source_Event_Body) {
		s := get_session(to_handle(data))
		if s == nil do return
		source := session_source(s, body.source)
		at, known := slice.linear_search(s.loaded[:], source)
		if body.reason == .Removed {
			if known do ordered_remove(&s.loaded, at)
		} else if !known do append(&s.loaded, source)
		if body.reason == .Changed && source.uri.scheme == SCHEME {
			if files := wb.editors_of(s.d.w).files; files != nil do wb.text_files_refresh_virtual(files, source.uri)
		}
		changed(s.d, {.Sources}, s)
	})
	_ = dap.connection_on_event(c, dap.PROGRESS_START_EVENT, data, proc(data: rawptr, body: ^dap.Progress_Start_Event_Body) {
		if s := get_session(to_handle(data)); s != nil do progress_start(s, body)
	})
	_ = dap.connection_on_event(c, dap.PROGRESS_UPDATE_EVENT, data, proc(data: rawptr, body: ^dap.Progress_Update_Event_Body) {
		if s := get_session(to_handle(data)); s != nil do progress_update(s, body.progress_id, body.message, body.percentage)
	})
	_ = dap.connection_on_event(c, dap.PROGRESS_END_EVENT, data, proc(data: rawptr, body: ^dap.Progress_End_Event_Body) {
		if s := get_session(to_handle(data)); s != nil do progress_end(s, body.progress_id, body.message)
	})
	_ = dap.connection_on_event(c, dap.MEMORY_EVENT, data, proc(data: rawptr, body: ^dap.Memory_Event_Body) {
		if s := get_session(to_handle(data)); s != nil do memory_invalidated(s, body.memory_reference, body.offset, body.count)
	})
	_ = dap.connection_on_event(c, dap.INVALIDATED_EVENT, data, proc(data: rawptr, body: ^dap.Invalidated_Event_Body) {
		s := get_session(to_handle(data))
		if s == nil do return
		stacks := len(body.areas) == 0
		for a in body.areas do if a == "all" || a == "threads" || a == "stacks" do stacks = true
		if stacks {
			for t in s.threads do thread_bury_frames(t)
			old := slice.clone(s.stops[:], context.temp_allocator)
			clear(&s.stops)
			for stop in old {
				again := stop
				again.preserve_focus = false
				again.has_hit = true // nothing was hit again
				again.hit = nil
				delete(stop.hit, heap())
				handle_stop(s, again)
			}
			if len(old) == 0 do schedule_threads(s)
		}
		if focused_session(s.d) == s do reload_values(s.d)
	})
	_ = dap.connection_on_request(c, dap.RUN_IN_TERMINAL, data, proc(data: rawptr, arguments: ^dap.Run_In_Terminal_Request_Arguments, responder: dap.Responder(dap.Run_In_Terminal_Response_Body)) {
		s := get_session(to_handle(data))
		if s == nil || hooks.run_in_terminal == nil || !wb.workspace_is_trusted(s.d.w) || len(arguments.args) == 0 {
			dap.connection_respond_error(responder, "The program cannot run in a terminal here.")
			return
		}
		env := make([dynamic]dap.Env_Var, context.temp_allocator)
		if arguments.env != nil {
			cursor: base.Js_Map_Cursor
			for {
				key, item := base.js_map_next(&arguments.env.props, &cursor) or_break
				if key == "" || strings.contains_rune(key, '=') do continue
				if text, ok := plain_text(item); ok do append(&env, dap.Env_Var{key, text})
				else do append(&env, dap.Env_Var{key, nil})
			}
		}
		Answer :: struct {
			session:   Handle,
			responder: dap.Responder(dap.Run_In_Terminal_Response_Body),
		}
		answer := wb.sh_new(Answer)
		answer^ = {s.handle, responder}
		request := Terminal_Request {
			session_id = s.id, title = one_line(arguments.title if arguments.title != "" else s.name, 200), args = arguments.args, env = env[:],
			cwd = arguments.cwd if os.is_absolute_path(arguments.cwd) else "", external = arguments.kind == .External,
			interpreted_by_shell = arguments.args_can_be_interpreted_by_shell.? or_else false,
		}
		hooks.run_in_terminal(s.d.w, request, answer, proc(data: rawptr, result: Terminal_Answer) {
			answer := (^Answer)(data)^
			free(data, heap())
			// The responder ends with the connection
			if s := get_session(answer.session); s == nil || s.connection == nil do return
			if result.error != "" do dap.connection_respond_error(answer.responder, result.error)
			else do dap.connection_respond(answer.responder, dap.Run_In_Terminal_Response_Body{process_id = result.process_id, shell_process_id = result.shell_process_id})
		})
	})
	_ = dap.connection_on_request(c, dap.START_DEBUGGING, data, proc(data: rawptr, arguments: ^dap.Start_Debugging_Request_Arguments, responder: dap.Responder(struct{})) {
		s := get_session(to_handle(data))
		if s == nil || arguments.configuration == nil || !start_child(s.d, s, arguments.configuration, arguments.request == .Attach) {
			dap.connection_respond_error(responder, "Cannot start a nested debug session.")
			return
		}
		dap.connection_respond(responder, struct{}{})
	})
}

@(private = "file")
after_configuration :: proc(s: ^Session) {
	request_threads(s, 0)
	if s.caps.supports_loaded_sources_request {
		ask(s, dap.LOADED_SOURCES, dap.Loaded_Sources_Arguments{}, to_data(s.handle), proc(data: rawptr, body: ^dap.Loaded_Sources_Response_Body, err: base.Error) {
			s := get_session(to_handle(data))
			if s == nil || err != nil do return
			for raw in body.sources {
				source := session_source(s, raw)
				if !slice.contains(s.loaded[:], source) do append(&s.loaded, source)
			}
			changed(s.d, {.Sources}, s)
		})
	}
}

// ---- Threads

@(private = "file")
schedule_threads :: proc(s: ^Session) {
	if s.threads_timer != 0 do return
	s.threads_timer = base.set_timeout(100, to_data(s.handle), proc(data: rawptr) {
		s := get_session(to_handle(data))
		if s == nil do return
		s.threads_timer = 0
		if s.connection != nil do request_threads(s, 0)
	})
}

@(private = "file")
Threads_Wait :: struct {
	s:    Handle,
	stop: int, // serial of the stop that waits for it, 0 = none
}

@(private = "file")
request_threads :: proc(s: ^Session, stop: int) {
	wait := wb.sh_new(Threads_Wait)
	wait^ = {s.handle, stop}
	ask(s, dap.THREADS, struct{}{}, wait, proc(data: rawptr, body: ^dap.Threads_Response_Body, err: base.Error) {
		wait := (^Threads_Wait)(data)^
		free(data, heap())
		s := get_session(wait.s)
		if s == nil || s.ended do return
		if err == nil do update_threads(s, body.threads)
		if wait.stop != 0 {
			for i in 0 ..< len(s.stops) do if s.stops[i].serial == wait.stop {
				apply_stop(s, i, err != nil)
				break
			}
		}
		changed(s.d, {.Call_Stack, .State}, s)
	})
}

@(private = "file")
update_threads :: proc(s: ^Session, list: []dap.Thread) {
	for i := 0; i < len(s.threads); {
		gone := true
		for raw in list do if raw.id == s.threads[i].id do gone = false
		if gone {
			thread_bury(s.threads[i])
			ordered_remove(&s.threads, i)
		} else do i += 1
	}
	for raw in list {
		if t := session_thread(s, raw.id); t != nil {
			if raw.name != "" && raw.name != t.name do wb.sh_assign(&t.name, raw.name)
		} else do add_thread(s, raw.id, raw.name)
	}
}

@(private = "file")
add_thread :: proc(s: ^Session, id: int, name: string) -> ^Thread {
	t := wb.sh_new(Thread)
	t.session, t.id, t.name = s, id, wb.sh_clone(name if name != "" else fmt.tprintf("Thread %d", id))
	t.frames.allocator = heap()
	t.handle = handle_add(t)
	append(&s.threads, t)
	return t
}

// Views show the old frames until the next ones are there, so they die a little later.
@(private = "file")
thread_bury_frames :: proc(t: ^Thread) {
	if len(t.frames) > 0 {
		Grave :: struct {
			frames: [dynamic]^Frame,
		}
		grave := wb.sh_new(Grave)
		grave.frames = t.frames
		t.frames = make([dynamic]^Frame, heap())
		// A dead frame has no thread that could go away before it
		for f in grave.frames do handle_remove(f.handle)
		base.set_timeout(1000, grave, proc(data: rawptr) {
			grave := (^Grave)(data)
			for f in grave.frames do frame_destroy(f)
			delete(grave.frames)
			free(grave, heap())
		})
	}
	t.reached_end, t.loading = false, false
	exception_destroy(t.exception)
	t.exception = nil
}

@(private = "file")
thread_bury :: proc(t: ^Thread) {
	thread_bury_frames(t)
	thread_destroy(t)
}

@(private = "file")
stop_free :: proc(stop: Stop) {
	h := heap()
	delete(stop.reason, h)
	delete(stop.description, h)
	delete(stop.text, h)
	delete(stop.hit, h)
}

@(private = "file")
stops_clear :: proc(s: ^Session) {
	for stop in s.stops do stop_free(stop)
	clear(&s.stops)
}

// Takes over the strings of the stop.
@(private = "file")
handle_stop :: proc(s: ^Session, stop: Stop) {
	stop := stop
	s.clock += 1
	stop.serial = s.clock
	wb.sh_clear_timer(&s.focus_timer)
	append(&s.stops, stop)
	if stop.has_hit do enable_dependents(s, stop.hit)
	request_threads(s, stop.serial)
}

// The threads are known: marks those that stand still. A thread that ran again after the event, or that stopped anew, is left alone.
@(private = "file")
apply_stop :: proc(s: ^Session, index: int, no_threads: bool) {
	stop := s.stops[index]
	target, has_target := stop.thread.?
	// An adapter without `threads` still says which one stopped
	if no_threads && has_target && session_thread(s, target) == nil do add_thread(s, target, "")
	affected := make([dynamic]^Thread, context.temp_allocator)
	for t in s.threads {
		if !stop.all && (!has_target || t.id != target) do continue
		if s.run_all > stop.serial || s.run_of[t.id] > stop.serial || t.details.serial > stop.serial do continue
		h := heap()
		old_reason := strings.clone(t.details.reason, context.temp_allocator)
		stopped_clear(&t.details)
		t.details.serial = stop.serial
		if !has_target || t.id == target {
			t.details.reason, t.details.description, t.details.text = strings.clone(stop.reason, h), strings.clone(stop.description, h), strings.clone(stop.text, h)
			t.details.hit_breakpoints = slice.clone(stop.hit, h)
		} else do t.details.reason = strings.clone(old_reason, h)
		t.stopped = true
		thread_bury_frames(t)
		append(&affected, t)
	}
	ff := focused_thread(s.d)
	if ff == nil && s.d.thread != 0 && s.d.session == s.handle do focus(s.d, nil, nil, nil, {})
	many := !has_target && len(s.threads) > 10
	for t in affected {
		if has_target && t.id != target do continue // the others load when somebody opens them
		request_frames(t, stop.serial, stop.preserve_focus, stop.has_hit, many)
	}
}

@(private = "file")
Frames_Wait :: struct {
	thread:         Handle,
	serial:         int,
	start:          int,
	levels:         int, // 0 = all
	first:          bool, // of a stop: the frame that shows
	preserve_focus: bool,
	has_hit:        bool,
	only_top:       bool,
}

@(private = "file")
request_frames :: proc(t: ^Thread, serial: int, preserve_focus, has_hit, only_top: bool) {
	delayed := t.session.caps.supports_delayed_stack_trace_loading
	send_stack_trace(t, {thread = t.handle, serial = serial, levels = 1 if delayed else 0, first = true, preserve_focus = preserve_focus, has_hit = has_hit, only_top = only_top})
}

@(private = "file")
send_stack_trace :: proc(t: ^Thread, wait: Frames_Wait) {
	w := wb.sh_new(Frames_Wait)
	w^ = wait
	t.loading = true
	arguments := dap.Stack_Trace_Arguments{thread_id = t.id, start_frame = wait.start}
	if wait.levels > 0 do arguments.levels = wait.levels
	ask(t.session, dap.STACK_TRACE, arguments, w, on_stack_trace)
}

@(private = "file")
on_stack_trace :: proc(data: rawptr, body: ^dap.Stack_Trace_Response_Body, err: base.Error) {
	wait := (^Frames_Wait)(data)^
	free(data, heap())
	t := get_thread(wait.thread)
	if t == nil || !t.stopped || t.details.serial != wait.serial do return
	s := t.session
	d := s.d
	t.loading = false
	if err != nil {
		if !base.is_cancellation_error(err) do wb.sh_assign(&t.details.frames_error, base.get_error_message(err))
		t.reached_end = true
		changed(d, {.Call_Stack}, s)
		return
	}
	if wait.start < len(t.frames) {
		// Somebody else asked for the same ones
		for f in t.frames[wait.start:] do frame_destroy(f)
		resize(&t.frames, wait.start)
	}
	for raw, i in body.stack_frames {
		f := wb.sh_new(Frame)
		f.thread, f.id, f.index, f.name = t, raw.id, wait.start + i, wb.sh_clone(raw.name)
		if source, ok := raw.source.?; ok && (source.path != "" || source.name != "" || maybe_int(source.source_reference) > 0) do f.source = session_source(s, source)
		f.range = ec.Range{raw.line, raw.column, maybe_int(raw.end_line, raw.line), maybe_int(raw.end_column, raw.column)}
		f.hint = raw.presentation_hint.? or_else .Normal
		f.can_restart = raw.can_restart.? or_else true
		f.instruction = wb.sh_clone(raw.instruction_pointer_reference)
		f.handle = handle_add(f)
		append(&t.frames, f)
	}
	t.details.total_frames = body.total_frames
	t.reached_end = wait.levels == 0 || len(body.stack_frames) < wait.levels
	if total, ok := body.total_frames.?; ok && total <= len(t.frames) do t.reached_end = true
	if wait.first {
		if !wait.has_hit do dependents_of_frame(t)
		automatic_focus(t, wait.preserve_focus)
		if wait.levels == 1 && !wait.only_top && !t.reached_end {
			More :: struct {
				wait: Frames_Wait,
			}
			more := wb.sh_new(More)
			more.wait = wait
			base.set_timeout(420, more, proc(data: rawptr) {
				wait := (^More)(data).wait
				free(data, heap())
				t := get_thread(wait.thread)
				if t == nil || !t.stopped || t.details.serial != wait.serial || len(t.frames) != 1 do return
				wait.first, wait.start, wait.levels = false, 1, 19
				wait.only_top = true // of this wait: look at the focus again
				send_stack_trace(t, wait)
			})
		}
	} else if wait.only_top {
		f := focused_frame(d)
		if !d.explicit && (f == nil || (f.thread == t && (frame_is_deemphasized(f) || !frame_source_available(f)))) do automatic_focus(t, wait.preserve_focus)
	}
	changed(d, {.Call_Stack, .State}, s)
}

// More frames for the call stack view.
@(private)
thread_load_more :: proc(t: ^Thread, levels := 20) {
	if !t.stopped || t.loading || t.reached_end do return
	delayed := t.session.caps.supports_delayed_stack_trace_loading
	count := 0
	if delayed {
		count = levels
		if total, ok := t.details.total_frames.?; ok && total > len(t.frames) do count = min(levels, total - len(t.frames))
	}
	send_stack_trace(t, {thread = t.handle, serial = t.details.serial, start = len(t.frames) if delayed else 0, levels = count})
}

@(private = "file")
automatic_focus :: proc(t: ^Thread, preserve: bool) {
	d, s := t.session.d, t.session
	if preserve || len(t.frames) == 0 do return
	now := focused_frame(d)
	if now != nil && now.thread.session != s do return
	keep := !wb.sh_bool(d.w, "debug.focusEditorOnBreak", true)
	focus(d, nil, t, nil, {preserve_focus = keep})
	if t.details.reason == "breakpoint" && !s.hide_view && wb.sh_string(d.w, "debug.openDebug", "openOnDebugBreak") == "openOnDebugBreak" {
		wb.views_open_container(d.w, VIEWLET, false)
	}
	if wb.sh_bool(d.w, "debug.focusWindowOnBreak", true) do window_to_front(d.w)
}

@(private = "file")
handle_continued :: proc(s: ^Session, thread: int, all: bool) {
	s.clock += 1
	if all do s.run_all = s.clock
	else do s.run_of[thread] = s.clock
	for i := 0; i < len(s.stops); {
		stop := s.stops[i]
		if all || (stop.thread == thread) {
			stop_free(stop)
			ordered_remove(&s.stops, i)
		} else do i += 1
	}
	for t in s.threads do if all || t.id == thread {
		t.stopped = false
		stopped_clear(&t.details)
		thread_bury_frames(t)
	}
	if s.threads_timer != 0 || (!all && session_thread(s, thread) == nil) {
		wb.sh_clear_timer(&s.threads_timer)
		request_threads(s, 0)
	}
	// A short step would make the highlight and the variables flicker
	wb.sh_clear_timer(&s.focus_timer)
	s.focus_timer = base.set_timeout(RUNNING_FOCUS_DELAY, to_data(s.handle), proc(data: rawptr) {
		s := get_session(to_handle(data))
		if s == nil do return
		s.focus_timer = 0
		d := s.d
		if d.session != s.handle do return
		// Another thread that stands still, or the one that runs
		t := focused_thread(d)
		if t == nil || !t.stopped {
			other: ^Thread
			for x in s.threads do if x.stopped && other == nil do other = x
			if other != nil {
				if len(other.frames) == 0 do thread_load_more(other)
				focus(d, nil, other, nil, {preserve_focus = true})
			} else do focus(d, nil, t, s, {preserve_focus = true})
		}
	})
	update_keys(s.d)
	changed(s.d, {.Call_Stack, .State}, s)
}

// ---- Breakpoints that wait for another

@(private = "file")
enable_dependents :: proc(s: ^Session, hit: []int) {
	found := make([dynamic]^Breakpoint, context.temp_allocator)
	for b in s.d.breakpoints do if v := breakpoint_verdict_in(b, s.handle); v != nil {
		if id, ok := v.id.?; ok && slice.contains(hit, id) do append(&found, b)
	}
	trigger(s, found[:])
}

@(private = "file")
dependents_of_frame :: proc(t: ^Thread) {
	f := thread_top_frame(t)
	if f == nil || f.source == nil || t.details.reason != "breakpoint" do return
	found := make([dynamic]^Breakpoint, context.temp_allocator)
	for b in t.session.d.breakpoints do if b.kind == .Source && breakpoint_shown_key(t.session.d, b) == f.source.key {
		line, column := breakpoint_place(t.session.d, b)
		if line < f.range.start_line_number || line > f.range.end_line_number do continue
		if column > 0 && (column < f.range.start_column || column > f.range.end_column) do continue
		append(&found, b)
	}
	trigger(t.session, found[:])
}

@(private = "file")
trigger :: proc(s: ^Session, hit: []^Breakpoint) {
	keys := make([dynamic]string, context.temp_allocator)
	for b in s.d.breakpoints do if b.enabled && b.triggered_by != "" && !slice.contains(b.triggered_in[:], s.handle) {
		for other in hit do if other.id == b.triggered_by {
			append(&b.triggered_in, s.handle)
			if !contains_string(keys[:], b.key) do append(&keys, b.key)
		}
	}
	for key in keys {
		s.triggers += 1
		session_send_source_breakpoints(s, key, false, to_data(s.handle), proc(data: rawptr) {
			s := get_session(to_handle(data))
			if s == nil do return
			s.triggers = max(s.triggers - 1, 0)
			if s.triggers == 0 do run_waiting(s)
		})
	}
	if len(keys) > 0 {
		wb.sh_clear_timer(&s.trigger_timer)
		s.trigger_timer = base.set_timeout(TRIGGER_DELAY, to_data(s.handle), proc(data: rawptr) {
			s := get_session(to_handle(data))
			if s == nil do return
			s.trigger_timer, s.triggers = 0, 0
			run_waiting(s)
		})
	}
}

@(private = "file")
run_waiting :: proc(s: ^Session) {
	list := slice.clone(s.waiting[:], context.temp_allocator)
	clear(&s.waiting)
	for step in list do send_step(s, step)
}

// ---- Running on

@(private)
Step_Kind :: enum u8 {
	Continue,
	Next,
	In,
	Out,
	Back,
	Reverse,
	Restart_Frame,
	Goto,
}

@(private)
Step :: struct {
	kind:        Step_Kind,
	thread:      int,
	granularity: Maybe(dap.Stepping_Granularity),
	target:      int, // of Step_Kind.In and Goto, the frame of Restart_Frame
}

@(private)
session_step :: proc(s: ^Session, step: Step) {
	if s == nil || s.connection == nil do return
	if t := session_thread(s, step.thread); t != nil && step.kind != .Continue && step.kind != .Goto do t.last_granularity = step.granularity
	if s.triggers > 0 {
		append(&s.waiting, step)
		return
	}
	send_step(s, step)
}

@(private = "file")
send_step :: proc(s: ^Session, step: Step) {
	Sent :: struct {
		s:      Handle,
		thread: int,
		clock:  int,
	}
	sent := wb.sh_new(Sent)
	sent^ = {s.handle, step.thread, s.clock}
	// Adapters do not have to say that the program runs on when it was asked to
	ran :: proc(data: rawptr, err: base.Error, all: bool) {
		sent := (^Sent)(data)^
		free(data, heap())
		s := get_session(sent.s)
		if s == nil || s.ended do return
		if err != nil {
			wb.sh_report(s.d.w, err)
			return
		}
		if s.clock == sent.clock do handle_continued(s, sent.thread, all)
	}
	// A step of one thread lets the others run too, unless the adapter says otherwise
	stepped :: proc(data: rawptr, _: ^struct{}, err: base.Error) {ran(data, err, false)}
	granularity := step.granularity if s.caps.supports_stepping_granularity else nil
	switch step.kind {
	case .Continue:
		ask(s, dap.CONTINUE, dap.Continue_Arguments{thread_id = step.thread}, sent, proc(data: rawptr, body: ^dap.Continue_Response_Body, err: base.Error) {
			ran(data, err, body.all_threads_continued.? or_else true)
		})
	case .Next: ask(s, dap.NEXT, dap.Next_Arguments{thread_id = step.thread, granularity = granularity}, sent, stepped)
	case .In: ask(s, dap.STEP_IN, dap.Step_In_Arguments{thread_id = step.thread, target_id = step.target if step.target != 0 else nil, granularity = granularity}, sent, stepped)
	case .Out: ask(s, dap.STEP_OUT, dap.Step_Out_Arguments{thread_id = step.thread, granularity = granularity}, sent, stepped)
	case .Back: ask(s, dap.STEP_BACK, dap.Step_Back_Arguments{thread_id = step.thread, granularity = granularity}, sent, stepped)
	case .Reverse: ask(s, dap.REVERSE_CONTINUE, dap.Reverse_Continue_Arguments{thread_id = step.thread}, sent, stepped)
	case .Restart_Frame: ask(s, dap.RESTART_FRAME, dap.Restart_Frame_Arguments{frame_id = step.target}, sent, stepped)
	case .Goto:
		ask(s, dap.GOTO, dap.Goto_Arguments{thread_id = step.thread, target_id = step.target}, sent, proc(data: rawptr, _: ^struct{}, err: base.Error) {
			sent := (^Sent)(data)^
			free(data, heap())
			// The program stands still elsewhere; a `stopped` event follows
			if s := get_session(sent.s); s != nil && err != nil do wb.sh_report(s.d.w, err)
		})
	}
}

@(private)
session_pause :: proc(s: ^Session, thread: int) {
	ask(s, dap.PAUSE, dap.Pause_Arguments{thread_id = thread}, to_data(s.handle), proc(data: rawptr, _: ^struct{}, err: base.Error) {
		if s := get_session(to_handle(data)); s != nil && err != nil do wb.sh_report(s.d.w, err)
	})
}

@(private)
session_terminate_threads :: proc(s: ^Session, threads: []int) {
	ask(s, dap.TERMINATE_THREADS, dap.Terminate_Threads_Arguments{thread_ids = threads}, to_data(s.handle), proc(data: rawptr, _: ^struct{}, err: base.Error) {
		if s := get_session(to_handle(data)); s != nil && err != nil do wb.sh_report(s.d.w, err)
	})
}

// ---- Breakpoints

@(private = "file")
After :: struct {
	data: rawptr,
	call: proc(data: rawptr),
}

@(private = "file")
Sent_Breakpoints :: struct {
	s:     Handle,
	ids:   []string, // owned
	after: After,
}

@(private = "file")
sent_create :: proc(s: ^Session, list: []^Breakpoint, after: After) -> ^Sent_Breakpoints {
	sent := wb.sh_new(Sent_Breakpoints)
	sent.s, sent.after = s.handle, after
	sent.ids = make([]string, len(list), heap())
	for b, i in list do sent.ids[i] = wb.sh_clone(b.id)
	return sent
}

@(private = "file")
sent_answered :: proc(data: rawptr, answers: []dap.Breakpoint, err: base.Error) {
	sent := (^Sent_Breakpoints)(data)
	if s := get_session(sent.s); s != nil && !s.ended {
		if err == nil {
			for id, i in sent.ids do if i < len(answers) {
				if b := breakpoint_by_id(s.d, id); b != nil do breakpoint_set_verdict(b, s, &answers[i])
			}
			if len(sent.ids) > 0 do changed(s.d, {.Breakpoints}, s)
		} else if !base.is_cancellation_error(err) {
			console_error(s, fmt.tprintf("Breakpoints could not be set: %s\n", base.get_error_message(err)))
		}
	}
	after := sent.after
	for id in sent.ids do wb.sh_drop(id)
	delete(sent.ids, heap())
	free(sent, heap())
	if after.call != nil do after.call(after.data)
}

@(private = "file")
finish :: proc(after: After) {if after.call != nil do after.call(after.data)}

// All breakpoints of one document, which replace those the adapter has. `call` runs once in any case.
@(private)
session_send_source_breakpoints :: proc(s: ^Session, key: string, modified: bool, data: rawptr = nil, call: proc(data: rawptr) = nil) {
	after := After{data, call}
	if !s.ready || s.no_debug || s.connection == nil {
		finish(after)
		return
	}
	list := make([dynamic]^Breakpoint, context.temp_allocator)
	if s.d.activated do for b in s.d.breakpoints do if b.kind == .Source && b.enabled && b.key == key {
		if b.triggered_by != "" && !slice.contains(b.triggered_in[:], s.handle) do continue
		append(&list, b)
	}
	// Those that are not sent have nothing to say any longer
	for b in s.d.breakpoints do if b.kind == .Source && b.key == key && !slice.contains(list[:], b) do breakpoint_set_verdict(b, s, nil)
	source := raw_source(s, key)
	if source.adapter_data == nil && len(list) > 0 do source.adapter_data = list[0].adapter_data
	arguments := dap.Set_Breakpoints_Arguments{source = source, source_modified = modified}
	arguments.breakpoints = make([]dap.Source_Breakpoint, len(list), context.temp_allocator)
	arguments.lines = make([]int, len(list), context.temp_allocator)
	for b, i in list do arguments.breakpoints[i], arguments.lines[i] = to_source_breakpoint(b), b.line
	ask(s, dap.SET_BREAKPOINTS, arguments, sent_create(s, list[:], after), proc(data: rawptr, body: ^dap.Set_Breakpoints_Response_Body, err: base.Error) {
		sent_answered(data, body.breakpoints, err)
	})
}

// The breakpoints of a kind that has one request for all of them.
@(private)
session_send_breakpoints :: proc(s: ^Session, kind: Breakpoint_Kind, data: rawptr = nil, call: proc(data: rawptr) = nil) {
	after := After{data, call}
	caps := &s.caps
	possible: bool
	#partial switch kind {
	case .Function: possible = caps.supports_function_breakpoints
	case .Data: possible = caps.supports_data_breakpoints
	case .Instruction: possible = caps.supports_instruction_breakpoints
	case .Exception:
		// Adapters without `configurationDone` take this request as the end of the configuration
		possible = len(caps.exception_breakpoint_filters) > 0 || !caps.supports_configuration_done_request
	}
	if !s.ready || s.no_debug || s.connection == nil || !possible {
		finish(after)
		return
	}
	a := context.temp_allocator
	list := make([dynamic]^Breakpoint, a)
	for b in s.d.breakpoints do if b.kind == kind {
		on := b.enabled && (s.d.activated || kind == .Exception)
		if kind == .Exception && !slice.contains(b.supported_in[:], s.handle) do on = false
		if on do append(&list, b)
		else do breakpoint_set_verdict(b, s, nil)
	}
	#partial switch kind {
	case .Function:
		arguments: dap.Set_Function_Breakpoints_Arguments
		arguments.breakpoints = make([]dap.Function_Breakpoint, len(list), a)
		for b, i in list do arguments.breakpoints[i] = {name = b.name, condition = b.condition, hit_condition = b.hit_condition}
		ask(s, dap.SET_FUNCTION_BREAKPOINTS, arguments, sent_create(s, list[:], after), proc(data: rawptr, body: ^dap.Set_Function_Breakpoints_Response_Body, err: base.Error) {
			sent_answered(data, body.breakpoints, err)
		})
	case .Instruction:
		arguments: dap.Set_Instruction_Breakpoints_Arguments
		arguments.breakpoints = make([]dap.Instruction_Breakpoint, len(list), a)
		for b, i in list do arguments.breakpoints[i] = {instruction_reference = b.reference, offset = b.offset if b.offset != 0 else nil, condition = b.condition, hit_condition = b.hit_condition, mode = b.mode}
		ask(s, dap.SET_INSTRUCTION_BREAKPOINTS, arguments, sent_create(s, list[:], after), proc(data: rawptr, body: ^dap.Set_Instruction_Breakpoints_Response_Body, err: base.Error) {
			sent_answered(data, body.breakpoints, err)
		})
	case .Exception:
		arguments: dap.Set_Exception_Breakpoints_Arguments
		arguments.filters = {}
		if caps.supports_exception_filter_options {
			arguments.filters = make([]string, 0, a)
			arguments.filter_options = make([]dap.Exception_Filter_Options, len(list), a)
			for b, i in list do arguments.filter_options[i] = {filter_id = b.filter, condition = b.condition, mode = b.mode}
		} else {
			arguments.filters = make([]string, len(list), a)
			for b, i in list do arguments.filters[i] = b.filter
		}
		ask(s, dap.SET_EXCEPTION_BREAKPOINTS, arguments, sent_create(s, list[:], after), proc(data: rawptr, body: ^dap.Set_Exception_Breakpoints_Response_Body, err: base.Error) {
			sent_answered(data, body.breakpoints, err)
		})
	case .Data:
		send_data_breakpoints(s, list[:], after)
	}
}

// Addresses need an id of the session first.
@(private = "file")
send_data_breakpoints :: proc(s: ^Session, list: []^Breakpoint, after: After) {
	for b in list do if b.data_id == "" && s.handle not_in b.address_ids {
		Question :: struct {
			s:     Handle,
			id:    string, // of the breakpoint
			after: After,
		}
		q := wb.sh_new(Question)
		q^ = {s.handle, wb.sh_clone(b.id), after}
		arguments := dap.Data_Breakpoint_Info_Arguments{name = b.address, bytes = b.bytes if b.bytes > 0 else nil, as_address = true, mode = b.mode}
		ask(s, dap.DATA_BREAKPOINT_INFO, arguments, q, proc(data: rawptr, body: ^dap.Data_Breakpoint_Info_Response_Body, err: base.Error) {
			q := (^Question)(data)^
			free(data, heap())
			s := get_session(q.s)
			b := breakpoint_by_id(s.d, q.id) if s != nil else nil
			wb.sh_drop(q.id)
			if s == nil || s.ended {
				finish(q.after)
				return
			}
			// "" = this address cannot be watched; it is not asked for again
			if b != nil do b.address_ids[s.handle] = wb.sh_clone(body.data_id if err == nil else "")
			session_send_breakpoints(s, .Data, q.after.data, q.after.call)
		})
		return
	}
	valid := make([dynamic]^Breakpoint, context.temp_allocator)
	points := make([dynamic]dap.Data_Breakpoint, context.temp_allocator)
	for b in list {
		id := b.data_id if b.data_id != "" else b.address_ids[s.handle]
		if id == "" do continue
		append(&valid, b)
		append(&points, dap.Data_Breakpoint{data_id = id, access_type = b.access, condition = b.condition, hit_condition = b.hit_condition})
	}
	ask(s, dap.SET_DATA_BREAKPOINTS, dap.Set_Data_Breakpoints_Arguments{points[:]}, sent_create(s, valid[:], after), proc(data: rawptr, body: ^dap.Set_Data_Breakpoints_Response_Body, err: base.Error) {
		sent_answered(data, body.breakpoints, err)
	})
}

// Sends them all; the exceptions go last. `call` runs when every request was answered.
@(private)
session_send_all_breakpoints :: proc(s: ^Session, data: rawptr, call: proc(data: rawptr)) {
	All :: struct {
		s:       Handle,
		waiting: int,
		after:   After,
	}
	all := wb.sh_new(All)
	all^ = {s.handle, 1, {data, call}}
	one :: proc(data: rawptr) {
		all := (^All)(data)
		all.waiting -= 1
		if all.waiting > 0 do return
		after, handle := all.after, all.s
		free(all, heap())
		s := get_session(handle)
		if s == nil {
			finish(after)
			return
		}
		session_send_breakpoints(s, .Exception, after.data, after.call)
	}
	keys := make([dynamic]string, context.temp_allocator)
	for b in s.d.breakpoints do if b.kind == .Source && !contains_string(keys[:], b.key) do append(&keys, strings.clone(b.key, context.temp_allocator))
	for key in keys {
		all.waiting += 1
		session_send_source_breakpoints(s, key, false, all, one)
	}
	for kind in ([?]Breakpoint_Kind{.Function, .Data, .Instruction}) {
		all.waiting += 1
		session_send_breakpoints(s, kind, all, one)
	}
	one(all)
}

@(private = "file")
handle_breakpoint_event :: proc(s: ^Session, body: ^dap.Breakpoint_Event_Body) {
	d := s.d
	found: ^Breakpoint
	if id, ok := body.breakpoint.id.?; ok {
		for b in d.breakpoints do if v := breakpoint_verdict_in(b, s.handle); v != nil && v.id == id do found = b
	}
	switch body.reason {
	case "new":
		source, has_source := body.breakpoint.source.?
		line := maybe_int(body.breakpoint.line)
		if found != nil || !has_source || line <= 0 do return
		b := breakpoint_create(.Source)
		breakpoint_set_uri(b, source_uri(source, s.id))
		b.line, b.column = line, maybe_int(body.breakpoint.column)
		append(&d.breakpoints, b)
		breakpoint_set_verdict(b, s, &body.breakpoint)
	case "removed":
		if found == nil || found.kind == .Exception do return
		breakpoints_remove(d, {found})
		return
	case "changed":
		if found == nil do return
		// The column of a breakpoint on the whole line is of no interest
		if found.kind == .Source && found.column == 0 do body.breakpoint.column = nil
		breakpoint_set_verdict(found, s, &body.breakpoint)
	case: return
	}
	breakpoints_changed(d)
}

// ---- Output

@(private = "file")
handle_output :: proc(s: ^Session, body: ^dap.Output_Event_Body) {
	if body.category == "telemetry" do return
	severity := base.Severity.Info
	if body.category == "stderr" do severity = .Error
	else if body.category == "console" do severity = .Warning
	place: Console_Place
	if raw, ok := body.source.?; ok && maybe_int(body.line) > 0 {
		place = {key = session_source(s, raw).key, line = maybe_int(body.line), column = maybe_int(body.column, 1)}
	}
	important := body.category == "important"
	if group, ok := body.group.?; ok {
		if group != .End {
			console_start_group(s, body.output, group == .Start, place)
			return
		}
		console_end_group(s)
		if body.output == "" do return
	}
	if reference := maybe_int(body.variables_reference); reference > 0 do console_append_values(s, body.output, reference, severity, place)
	else if body.output != "" do console_append(s, body.output, severity, place)
	if important {
		text := one_line(ansi_plain(body.output), 500)
		notify(s.d.w, severity, fmt.tprintf("%s: %s", s.name, text))
	}
}

// ---- The end

// Asks the program to end, and forces it the second time.
@(private)
session_terminate :: proc(s: ^Session, restart := false) {
	if s.ended do return
	if s.managed do if parent := get_session(s.parent); parent != nil && !parent.ended {
		session_terminate(parent, restart)
		return
	}
	s.stopping = true
	if s.connection == nil || !s.initialized {
		session_finish(s, "")
	} else if s.caps.supports_terminate_request && !s.terminated && (!s.is_attach || s.caps.support_terminate_debuggee) {
		s.terminated = true
		ask(s, dap.TERMINATE, dap.Terminate_Arguments{restart = restart}, to_data(s.handle), proc(data: rawptr, _: ^struct{}, err: base.Error) {
			if s := get_session(to_handle(data)); s != nil && err != nil && !s.ended do session_disconnect(s, terminate = true)
		})
		changed(s.d, {.State}, s)
	} else do session_disconnect(s, restart, true)
	if !restart do compound_stopped(s)
}

// Leaves the program. Without `terminate` it is up to the adapter whether that runs on.
@(private)
session_disconnect :: proc(s: ^Session, restart := false, terminate: Maybe(bool) = nil, suspend := false) {
	if s.ended || s.disconnecting do return
	s.stopping, s.disconnecting = true, true
	if s.connection == nil {
		session_finish(s, "")
		return
	}
	arguments := dap.Disconnect_Arguments{restart = restart if restart else nil}
	if s.caps.support_terminate_debuggee {
		arguments.terminate_debuggee = terminate
		if s.caps.support_suspend_debuggee do arguments.suspend_debuggee = suspend
	}
	ask(s, dap.DISCONNECT, arguments, to_data(s.handle), proc(data: rawptr, _: ^struct{}, err: base.Error) {
		if s := get_session(to_handle(data)); s != nil do session_finish(s, "")
	}, {timeout_ms = DISCONNECT_TIME})
}

@(private = "file")
compound_stopped :: proc(s: ^Session) {
	c := s.compound
	if c == nil || !c.stop_all || c.stopped do return
	c.stopped = true
	for other in live_sessions(s.d) do if other != s && other.compound == c do session_terminate(other)
}

// The adapter is gone, or has to go. Runs once.
@(private)
session_finish :: proc(s: ^Session, problem: string) {
	if s.ended do return
	s.ended, s.initialized, s.ready = true, true, false
	d := s.d
	last_problem := strings.clone(problem, context.temp_allocator)
	session_drop_transport(s)
	wb.sh_clear_timer(&s.focus_timer)
	wb.sh_clear_timer(&s.threads_timer)
	wb.sh_clear_timer(&s.trigger_timer)
	for t in s.threads do thread_bury(t)
	clear(&s.threads)
	stops_clear(s)
	clear(&s.waiting)
	progress_end_all(s)
	exceptions_forget(d, s)
	breakpoints_forget_session(d, s)
	session_ended(d, s, last_problem)
}
