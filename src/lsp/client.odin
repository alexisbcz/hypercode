// Ported from monaco-editor/monaco-lsp-client/src/adapters/LspClient.ts (MIT)
// One language server: its process, the handshake, restarts after crashes, the log, and what it asks from the editor.
// Main thread only.
//
// client_create -> client_add_document (any time) -> client_start -> client_request(client, TEXT_DOCUMENT_HOVER, params) ...
// -> client_stop -> client_destroy. Features register for capabilities with capabilities_registry_register_handler; the
// registrations and the documents survive a restart of the server.
package lsp

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "hc:base"

Client_State :: enum u8 {
	Stopped,
	Starting, // until the server has answered `initialize`
	Running,
	Restarting, // waits after a crash
	Stopping,
	Failed, // could not be started or crashed too often; client_start tries again
}

Refresh_Kind :: enum u8 {
	Semantic_Tokens,
	Inlay_Hints,
	Code_Lenses,
	Folding_Ranges,
	Inline_Values,
	Diagnostics, // the client asks for the diagnostics itself
}

// What a server may ask from the editor. Every procedure is optional. Parameters are borrowed: until the returned promise
// settles, or else for the duration of the call. Returned promises are references that the client releases.
Client_Host :: struct {
	data:                 rawptr,
	show_message:         proc(data: rawptr, client: ^Client, type: Message_Type, message: string),
	show_message_request: proc(data: rawptr, client: ^Client, params: ^Show_Message_Request_Params, token: base.Cancellation_Token) -> ^base.Promise(Maybe(Message_Action_Item)),
	// The server is untrusted: ask before opening something outside the editor.
	show_document:        proc(data: rawptr, client: ^Client, params: ^Show_Document_Params, token: base.Cancellation_Token) -> ^base.Promise(Show_Document_Result),
	apply_workspace_edit: proc(data: rawptr, client: ^Client, params: ^Apply_Workspace_Edit_Params, token: base.Cancellation_Token) -> ^base.Promise(Apply_Workspace_Edit_Result),
	// The value of one setting, from `allocator`; ok = false looks it up in Client_Options.settings.
	get_configuration:    proc(data: rawptr, client: ^Client, item: Configuration_Item, allocator: runtime.Allocator) -> (value: base.Js_Value, ok: bool),
	telemetry:            proc(data: rawptr, client: ^Client, event: base.Js_Value),
}

// Copied by client_create, except for `host.data`.
Client_Options :: struct {
	name:                    string, // for messages and the log
	command:                 string, // absolute path, see find_executable
	arguments:               []string,
	environment:             []Env_Var, // on top of the environment of the editor
	root:                    base.Uri, // working directory and rootUri; the zero value = no folder
	workspace_folders:       []Workspace_Folder, // empty: the root is the only folder
	language_ids:            []string, // of the documents to send; empty = all
	initialization_options:  base.Js_Value,
	settings:                base.Js_Value, // see client_set_settings
	allowed_local_commands:  []string, // see Command_Policy
	position_encodings:      []Position_Encoding, // in order of preference; empty = UTF-16, then UTF-8
	trace:                   Trace_Values,
	locale:                  string, // "" = "en"
	client_version:          string,
	initialize_timeout_ms:   f64, // 0 = 60 s
	request_timeout_ms:      f64, // for requests without their own; 0 = no limit
	host:                    Client_Host,
}

Log_Kind :: enum u8 {
	Client, // what the client did or noticed
	Error_Output, // a line from the stderr of the server
	Log_Message, // window/logMessage and $/logTrace
	Trace, // the messages, see Client_Options.trace
}

Log_Entry :: struct {
	kind: Log_Kind,
	type: Message_Type,
	text: string, // owned by the log
}

Progress_Event :: struct {
	token: Int_Or_String,
	value: Work_Done_Progress,
}

@(private = "file")
Server_Progress :: struct {
	client:       ^Client,
	token:        Int_Or_String, // owned
	subscription: base.Disposable,
}

@(private = "file")
INITIALIZE_TIMEOUT_MS :: 60_000
@(private = "file")
SHUTDOWN_TIMEOUT_MS :: 2_000
// How long the server may take to end after `exit`.
@(private = "file")
EXIT_TIMEOUT_MS :: 2_000
@(private = "file")
RESTART_DELAY_MS :: 1_000 // doubles with every crash
@(private = "file")
MAX_CRASHES :: 5
@(private = "file")
CRASH_WINDOW :: 3 * time.Minute
@(private = "file")
MAX_LOG_ENTRIES :: 2_000

Client :: struct {
	allocator:           runtime.Allocator,
	arena:               runtime.Arena, // holds the copied options
	options:             Client_Options,
	settings:            base.Js_Value, // owned
	workspace_folders:   []Workspace_Folder, // owned
	trace:               Trace_Values,

	state:               Client_State,
	transport:           ^Transport,
	connection:          ^Connection,
	capabilities:        ^Capabilities_Registry,
	synchronizer:        ^Text_Document_Synchronizer,
	diagnostics:         ^Diagnostics,
	commands:            Command_Policy,
	// While running: the answer to `initialize`, borrowed.
	server:              ^Initialize_Result,

	server_message:      ^base.Promise(^Message), // holds `server`
	timer:               base.Timer, // restart or forced exit
	crashes:             [dynamic]time.Tick,
	start_after_stop:    bool,
	error_line:          strings.Builder, // incomplete line of stderr
	log:                 [dynamic]Log_Entry, // the newest entries, oldest first
	progress:            [dynamic]^Server_Progress,
	subscriptions:       base.Disposable_Store,

	on_did_change_state: base.Emitter(Client_State),
	on_did_log:          base.Emitter(Log_Entry),
	on_did_progress:     base.Emitter(Progress_Event), // for tokens that the server created
	on_did_refresh:      base.Emitter(Refresh_Kind), // the server wants the editor to ask again
}

// Owned by the caller. Does not start the server.
client_create :: proc(options: Client_Options, allocator := context.allocator) -> ^Client {
	c := new(Client, allocator)
	c.allocator = allocator
	c.arena.backing_allocator = allocator
	c.options = clone_options(options, runtime.arena_allocator(&c.arena))
	c.settings = base.js_value_clone(options.settings, allocator)
	c.workspace_folders = clone_folders(c.options.workspace_folders, allocator)
	c.trace = options.trace
	c.crashes.allocator = allocator
	c.log.allocator = allocator
	c.progress.allocator = allocator
	c.error_line = strings.builder_make(allocator)

	c.connection = connection_create(c, proc(data: rawptr, json: string) -> bool {
		client := cast(^Client)data
		return client.transport != nil && transport_send(client.transport, json)
	}, allocator)
	c.connection.closed = true // until there is a process
	c.connection.default_timeout_ms = options.request_timeout_ms
	c.connection.report_data = c
	c.connection.report = proc(data: rawptr, text: string) {client_log(cast(^Client)data, .Client, .Warning, text)}
	c.capabilities = capabilities_registry_create(c.connection, allocator)
	c.synchronizer = text_document_synchronizer_create(c.connection, c.capabilities, c.options.language_ids, allocator)
	c.diagnostics = diagnostics_create(c.synchronizer, allocator)
	command_policy_init(&c.commands, c.options.allowed_local_commands, allocator)
	base.store_add(&c.subscriptions, add_client_capabilities(c.capabilities, c.options.position_encodings))
	base.store_add(&c.subscriptions, capabilities_registry_register_handler(c.capabilities, CAPABILITY_WORKSPACE_EXECUTE_COMMAND, true, c, proc(data: rawptr, options: ^Execute_Command_Registration_Options) -> base.Disposable {
		return command_policy_add_server_commands(&(cast(^Client)data).commands, options.commands)
	}))
	register_server_requests(c)
	update_trace(c)
	return c
}

// Ends the server without waiting for it. Do not call it from a callback of this client; use base.main_queue_post then.
client_destroy :: proc(c: ^Client) {
	if c == nil do return
	if c.state == .Running do connection_notify(c.connection, EXIT, struct {}{})
	c.state = .Stopped
	drop_server(c)
	base.store_destroy(&c.subscriptions)
	diagnostics_destroy(c.diagnostics)
	text_document_synchronizer_destroy(c.synchronizer)
	capabilities_registry_destroy(c.capabilities)
	connection_destroy(c.connection)
	command_policy_destroy(&c.commands)
	base.emitter_destroy(&c.on_did_change_state)
	base.emitter_destroy(&c.on_did_log)
	base.emitter_destroy(&c.on_did_progress)
	base.emitter_destroy(&c.on_did_refresh)
	for entry in c.log do delete(entry.text, c.allocator)
	delete(c.log)
	delete(c.progress)
	delete(c.crashes)
	strings.builder_destroy(&c.error_line)
	base.js_value_destroy(c.settings, c.allocator)
	delete_folders(c.workspace_folders, c.allocator)
	runtime.arena_destroy(&c.arena)
	free(c, c.allocator)
}

@(private = "file")
clone_options :: proc(options: Client_Options, allocator: runtime.Allocator) -> Client_Options {
	clone_strings :: proc(list: []string, allocator: runtime.Allocator) -> []string {
		out := make([]string, len(list), allocator)
		for s, i in list do out[i] = strings.clone(s, allocator)
		return out
	}
	o := options
	o.name = strings.clone(options.name, allocator)
	o.command = strings.clone(options.command, allocator)
	o.arguments = clone_strings(options.arguments, allocator)
	o.environment = make([]Env_Var, len(options.environment), allocator)
	for v, i in options.environment {
		o.environment[i].name = strings.clone(v.name, allocator)
		if value, ok := v.value.?; ok do o.environment[i].value = strings.clone(value, allocator)
	}
	o.root = base.uri_clone(options.root, allocator)
	if len(options.workspace_folders) == 0 && options.root != {} {
		folder := []Workspace_Folder{{uri = base.uri_to_string(options.root, false, allocator), name = base.resources_basename_or_authority(o.root)}}
		o.workspace_folders = clone_folders(folder, allocator)
	} else {
		o.workspace_folders = clone_folders(options.workspace_folders, allocator)
	}
	o.language_ids = clone_strings(options.language_ids, allocator)
	o.initialization_options = base.js_value_clone(options.initialization_options, allocator)
	o.settings = nil // see Client.settings
	o.allowed_local_commands = clone_strings(options.allowed_local_commands, allocator)
	encodings := options.position_encodings if len(options.position_encodings) > 0 else []Position_Encoding{.Utf16, .Utf8}
	o.position_encodings = make([]Position_Encoding, len(encodings), allocator)
	copy(o.position_encodings, encodings)
	o.locale = strings.clone(options.locale if options.locale != "" else base.LANGUAGE_DEFAULT, allocator)
	o.client_version = strings.clone(options.client_version, allocator)
	if o.initialize_timeout_ms <= 0 do o.initialize_timeout_ms = INITIALIZE_TIMEOUT_MS
	return o
}

@(private = "file")
clone_folders :: proc(folders: []Workspace_Folder, allocator: runtime.Allocator) -> []Workspace_Folder {
	out := make([]Workspace_Folder, len(folders), allocator)
	for f, i in folders do out[i] = {strings.clone(f.uri, allocator), strings.clone(f.name, allocator)}
	return out
}

@(private = "file")
delete_folders :: proc(folders: []Workspace_Folder, allocator: runtime.Allocator) {
	for f in folders {
		delete(f.uri, allocator)
		delete(f.name, allocator)
	}
	delete(folders, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Life cycle

@(private = "file")
set_state :: proc(c: ^Client, state: Client_State) {
	if c.state == state do return
	c.state = state
	base.fire(&c.on_did_change_state, state)
}

// Starts the server if it does not run; resets the count of crashes. While it stops, it starts again afterwards.
client_start :: proc(c: ^Client) {
	switch c.state {
	case .Starting, .Running: return
	case .Stopping: c.start_after_stop = true
	case .Stopped, .Failed, .Restarting:
		base.clear_timeout(c.timer)
		c.timer = 0
		clear(&c.crashes)
		launch(c)
	}
}

client_restart :: proc(c: ^Client) {
	client_stop(c)
	client_start(c)
}

// Asks the server to end (`shutdown`, then `exit`) and kills it if it takes too long. on_did_change_state tells when it is done.
client_stop :: proc(c: ^Client) {
	c.start_after_stop = false
	switch c.state {
	case .Stopped, .Failed, .Stopping:
	case .Restarting:
		base.clear_timeout(c.timer)
		c.timer = 0
		set_state(c, .Stopped)
	case .Starting:
		// The protocol allows no other request before the answer to `initialize`.
		client_log(c, .Client, .Info, "Stopped while starting")
		drop_server(c)
		set_state(c, .Stopped)
	case .Running:
		c.state = .Stopping
		c.timer = base.set_timeout(SHUTDOWN_TIMEOUT_MS + EXIT_TIMEOUT_MS, c, proc(data: rawptr) {
			client := cast(^Client)data
			client.timer = 0
			client_log(client, .Client, .Warning, "The server did not exit in time and was ended")
			finish_stop(client)
		})
		arena: runtime.Arena
		defer runtime.arena_destroy(&arena)
		connection_request_raw(c.connection, SHUTDOWN.method, nil, runtime.arena_allocator(&arena), {timeout_ms = SHUTDOWN_TIMEOUT_MS}, c, proc(data: rawptr, _: base.Js_Value, _: ^base.Promise(^Message), err: ^Response_Error) {
			client := cast(^Client)data
			if client.state != .Stopping || err != nil && err.code == ERROR_CONNECTION_CLOSED do return
			if err != nil do client_log(client, .Client, .Warning, err.message)
			connection_notify(client.connection, EXIT, struct {}{})
			process_close_input(client.transport.process)
		})
		base.fire(&c.on_did_change_state, Client_State.Stopping)
	}
}

@(private = "file")
finish_stop :: proc(c: ^Client) {
	drop_server(c)
	start_again := c.start_after_stop
	c.start_after_stop = false
	set_state(c, .Stopped)
	if start_again do client_start(c)
}

// Forgets the process and everything that depended on it.
@(private = "file")
drop_server :: proc(c: ^Client) {
	base.clear_timeout(c.timer)
	c.timer = 0
	connection_close(c.connection)
	capabilities_registry_reset(c.capabilities)
	text_document_synchronizer_stop(c.synchronizer)
	diagnostics_reset(c.diagnostics)
	for len(c.progress) > 0 do end_progress(c, c.progress[len(c.progress) - 1])
	transport_destroy(c.transport)
	c.transport = nil
	base.promise_release(c.server_message)
	c.server_message = nil
	c.server = nil
	if strings.builder_len(c.error_line) > 0 {
		client_log(c, .Error_Output, .Log, strings.to_string(c.error_line))
		strings.builder_reset(&c.error_line)
	}
}

@(private = "file")
launch :: proc(c: ^Client) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)

	options := Process_Options {
		command     = c.options.command,
		arguments   = c.options.arguments,
		environment = build_environment(c.options.environment, allocator),
	}
	if c.options.root.scheme == "file" do options.working_directory = base.uri_fs_path(c.options.root, allocator)
	client_log(c, .Client, .Info, fmt.tprintf("Starting %s %s", options.command, strings.join(options.arguments, " ", allocator)))

	err: Process_Error
	c.transport, err = transport_start(options, c, on_transport_event)
	if err != .None {
		reason: string
		switch err {
		case .None:
		case .Not_Found: reason = "the program does not exist"
		case .Working_Directory: reason = "the folder cannot be opened"
		case .Exec_Failed: reason = "the program cannot be executed"
		case .No_Pipe, .Thread_Failed: reason = "the system is out of resources"
		}
		fail(c, fmt.tprintf("The language server %s could not be started: %s.", c.options.name, reason))
		return
	}
	connection_reopen(c.connection)
	set_state(c, .Starting)
	if c.state == .Starting && c.transport != nil do initialize(c)
}

@(private = "file")
initialize :: proc(c: ^Client) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)

	params := Initialize_Params {
		process_id             = os.get_pid(),
		client_info            = Initialize_Params_Client_Info{name = "Hypercode"},
		locale                 = c.options.locale,
		capabilities           = capabilities_registry_get_client_capabilities(c.capabilities, allocator),
		initialization_options = c.options.initialization_options,
		trace                  = c.trace,
	}
	if info, ok := &params.client_info.?; ok && c.options.client_version != "" do info.version = c.options.client_version
	if c.options.root != {} {
		params.root_uri = base.uri_to_string(c.options.root, false, allocator)
		if c.options.root.scheme == "file" do params.root_path = base.uri_fs_path(c.options.root, allocator)
	}
	if len(c.workspace_folders) > 0 do params.workspace_folders = c.workspace_folders

	connection_request_raw(c.connection, INITIALIZE.method, INITIALIZE.params_to_js(&params, allocator), allocator, {timeout_ms = c.options.initialize_timeout_ms}, c, proc(data: rawptr, result: base.Js_Value, message: ^base.Promise(^Message), err: ^Response_Error) {
		client := cast(^Client)data
		if client.state != .Starting do return
		if err != nil {
			switch err.code {
			case ERROR_CONNECTION_CLOSED: // the exit of the process is handled below
			case ERROR_TIMEOUT: server_lost(client, "The server did not answer the initialize request in time")
			case:
				text := fmt.tprintf("The language server %s refused to start: %s", client.options.name, err.message)
				drop_server(client)
				fail(client, text)
			}
			return
		}

		decoder := Decoder{allocator = message_allocator(message.value)}
		server := new(Initialize_Result, decoder.allocator)
		if !INITIALIZE.result_from_js(&decoder, result, server) {
			text := fmt.tprintf("The language server %s sent a malformed answer to the initialize request.", client.options.name)
			drop_server(client)
			fail(client, text)
			return
		}
		encoding, known := position_encoding_from_kind(server.capabilities.position_encoding)
		if !known {
			text := fmt.tprintf("The language server %s insists on the position encoding %s.", client.options.name, server.capabilities.position_encoding.? or_else "")
			drop_server(client)
			fail(client, text)
			return
		}
		client.server = server
		client.server_message = base.promise_retain(message)
		if info, ok := server.server_info.?; ok do client_log(client, .Client, .Info, fmt.tprintf("Connected to %s %s", info.name, info.version.? or_else ""))

		connection_notify(client.connection, INITIALIZED, Initialized_Params{})
		client.state = .Running
		if client.settings != nil do connection_notify(client.connection, WORKSPACE_DID_CHANGE_CONFIGURATION, Did_Change_Configuration_Params{client.settings})
		text_document_synchronizer_start(client.synchronizer, encoding)
		raw := result.(^base.Js_Object)
		capabilities_registry_set_server_capabilities(client.capabilities, base.js_object_get(raw, "capabilities").(^base.Js_Object))
		if client.state == .Running do base.fire(&client.on_did_change_state, Client_State.Running)
	})
}

// Gives up until somebody calls client_start. The text may be temporary.
@(private = "file")
fail :: proc(c: ^Client, text: string) {
	client_log(c, .Client, .Error, text)
	set_state(c, .Failed)
	if c.options.host.show_message != nil do c.options.host.show_message(c.options.host.data, c, .Error, text)
}

// The server crashed or hangs: starts another one, after a while.
@(private = "file")
server_lost :: proc(c: ^Client, reason: string) {
	client_log(c, .Client, .Error, reason)
	drop_server(c)
	now := time.tick_now()
	for len(c.crashes) > 0 && time.tick_diff(c.crashes[0], now) > CRASH_WINDOW do ordered_remove(&c.crashes, 0)
	append(&c.crashes, now)
	if len(c.crashes) >= MAX_CRASHES {
		fail(c, fmt.tprintf("The language server %s crashed %d times in the last %d minutes. It will not be started again.", c.options.name, MAX_CRASHES, int(CRASH_WINDOW / time.Minute)))
		return
	}
	delay := f64(int(RESTART_DELAY_MS) << uint(len(c.crashes) - 1))
	client_log(c, .Client, .Info, fmt.tprintf("Restarting in %v s", delay / 1000))
	c.timer = base.set_timeout(delay, c, proc(data: rawptr) {
		client := cast(^Client)data
		client.timer = 0
		launch(client)
	})
	set_state(c, .Restarting)
}

@(private = "file")
on_transport_event :: proc(data: rawptr, event: Transport_Event) {
	c := cast(^Client)data
	switch e in event {
	case ^Message:
		connection_handle_message(c.connection, e) // takes over the message
		return
	case Error_Output:
		log_error_output(c, string(e))
	case Protocol_Problem:
		client_log(c, .Client, .Warning, string(e))
	case Process_Exit:
		if c.state == .Stopping {
			finish_stop(c)
		} else if e.signal != 0 {
			server_lost(c, fmt.tprintf("The server was ended by signal %d", e.signal))
		} else {
			server_lost(c, fmt.tprintf("The server exited with code %d", e.code))
		}
	}
	transport_event_destroy(event)
}

// ---------------------------------------------------------------------------------------------------------------------
// Documents and requests

// Sends the document to the server as soon as it runs and wants it. See Text_Source.
client_add_document :: proc(c: ^Client, source: Text_Source) -> ^Document {
	return text_document_synchronizer_add(c.synchronizer, source)
}

client_remove_document :: proc(c: ^Client, document: ^Document) {
	text_document_synchronizer_remove(c.synchronizer, document)
}

// The options that the server registered for a feature, for one document; nil if it does not offer the feature there. Borrowed until
// the registration ends.
client_get_options :: proc(c: ^Client, capability: Capability($T), document: ^Document) -> ^T {
	if !document.is_open do return nil
	return capabilities_registry_get_options_for_document(c.capabilities, capability, document.language_id, document.source.uri)
}

@(private = "file")
not_running :: proc($R: typeid) -> ^base.Promise(R) {
	return base.promise_rejected(R, base.error_create("The language server is not running", code = "-32002"))
}

// connection_request with the check that the server is ready.
client_request :: proc(c: ^Client, type: Request_Type($P, $R), params: P, options := Request_Options{}) -> ^base.Promise(R) {
	if c.state != .Running do return not_running(R)
	return connection_request(c.connection, type, params, options)
}

// Upstream uses it for inlay hints.
client_request_retrying :: proc(c: ^Client, type: Request_Type($P, $R), params: P, options := Request_Options{}) -> ^base.Promise(R) {
	if c.state != .Running do return not_running(R)
	return connection_request_retrying(c.connection, type, params, options)
}

client_notify :: proc(c: ^Client, type: Notification_Type($P), params: P) -> bool {
	return c.state == .Running && connection_notify(c.connection, type, params)
}

// Runs a command that command_policy_resolve gave as a command of the server; anything else is refused.
client_execute_command :: proc(c: ^Client, command: string, arguments: Maybe([]base.Js_Value), options := Request_Options{}) -> ^base.Promise(base.Js_Value) {
	if !command_policy_is_server_command(&c.commands, command) {
		return base.promise_rejected(base.Js_Value, base.error_create("The language server does not offer this command"))
	}
	return client_request(c, WORKSPACE_EXECUTE_COMMAND, Execute_Command_Params{command = command, arguments = arguments}, options)
}

// The items of a completion result with the defaults of the list filled in. The items come from `allocator` and borrow from `result`.
completion_result_items :: proc(result: Completion_Result, allocator := context.allocator) -> (items: []Completion_Item, is_incomplete: bool) {
	switch r in result {
	case []Completion_Item:
		items = make([]Completion_Item, len(r), allocator)
		copy(items, r)
	case Completion_List:
		is_incomplete = r.is_incomplete
		items = make([]Completion_Item, len(r.items), allocator)
		copy(items, r.items)
		defaults, has_defaults := r.item_defaults.?
		if !has_defaults do return
		for &item in items {
			if item.commit_characters == nil do item.commit_characters = defaults.commit_characters
			if item.insert_text_format == nil do item.insert_text_format = defaults.insert_text_format
			if item.insert_text_mode == nil do item.insert_text_mode = defaults.insert_text_mode
			if item.data == nil do item.data = defaults.data
			if item.text_edit != nil do continue
			text := item.text_edit_text.? or_else item.label
			switch range in defaults.edit_range {
			case Range: item.text_edit = Text_Edit{range, text}
			case Completion_List_Item_Defaults_Edit_Range_Options: item.text_edit = Insert_Replace_Edit{text, range.insert, range.replace}
			}
		}
	}
	return
}

// ---------------------------------------------------------------------------------------------------------------------
// Log

// `text` is copied.
client_log :: proc(c: ^Client, kind: Log_Kind, type: Message_Type, text: string) {
	if len(c.log) >= MAX_LOG_ENTRIES {
		// Drops a block of old entries, so that not every new one moves the array.
		DROPPED :: MAX_LOG_ENTRIES / 4
		for entry in c.log[:DROPPED] do delete(entry.text, c.allocator)
		remove_range(&c.log, 0, DROPPED)
	}
	entry := Log_Entry{kind, type, strings.clone(text, c.allocator)}
	append(&c.log, entry)
	base.fire(&c.on_did_log, entry)
}

@(private = "file")
log_error_output :: proc(c: ^Client, text: string) {
	MAX_LINE :: 16 << 10
	rest := text
	for {
		at := strings.index_byte(rest, '\n')
		if at < 0 do break
		strings.write_string(&c.error_line, rest[:at])
		client_log(c, .Error_Output, .Log, strings.trim_right(strings.to_string(c.error_line), "\r"))
		strings.builder_reset(&c.error_line)
		rest = rest[at + 1:]
	}
	strings.write_string(&c.error_line, rest)
	if strings.builder_len(c.error_line) > MAX_LINE {
		client_log(c, .Error_Output, .Log, strings.to_string(c.error_line))
		strings.builder_reset(&c.error_line)
	}
}

// Off, Messages (method names) or Verbose (whole messages); also told to the server.
client_set_trace :: proc(c: ^Client, value: Trace_Values) {
	c.trace = value
	update_trace(c)
	client_notify(c, SET_TRACE, Set_Trace_Params{value})
}

@(private = "file")
update_trace :: proc(c: ^Client) {
	c.connection.trace_data = c
	if c.trace == .Off {
		c.connection.trace = nil
		return
	}
	c.connection.trace = proc(data: rawptr, direction: Trace_Direction, value: base.Js_Value, json: string) {
		client := cast(^Client)data
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		out := strings.builder_make(context.temp_allocator)
		strings.write_string(&out, "Sent" if direction == .Sent else "Received")
		if o, ok := value.(^base.Js_Object); ok {
			method, has_method := base.js_object_get(o, "method").(string)
			fmt.sbprintf(&out, " %s", method if has_method else "error" if base.js_object_has(o, "error") else "result")
			if id := base.js_object_get(o, "id"); id != nil do fmt.sbprintf(&out, " (%s)", base.js_value_stringify(id, allocator = context.temp_allocator))
		}
		if client.trace == .Verbose {
			strings.write_string(&out, ": ")
			strings.write_string(&out, json if json != "" else base.js_value_stringify(value, allocator = context.temp_allocator))
		}
		client_log(client, .Trace, .Log, strings.to_string(out))
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Requests of the server

@(private = "file")
register_server_requests :: proc(c: ^Client) {
	Token :: base.Cancellation_Token
	on :: proc(c: ^Client, d: base.Disposable) {base.store_add(&c.subscriptions, d)}

	on(c, connection_on_notification(c.connection, WINDOW_SHOW_MESSAGE, c, proc(data: rawptr, params: ^Show_Message_Params) {
		client := cast(^Client)data
		client_log(client, .Log_Message, params.type, params.message)
		if host := client.options.host; host.show_message != nil do host.show_message(host.data, client, params.type, params.message)
	}))
	on(c, connection_on_notification(c.connection, WINDOW_LOG_MESSAGE, c, proc(data: rawptr, params: ^Log_Message_Params) {
		client_log(cast(^Client)data, .Log_Message, params.type, params.message)
	}))
	on(c, connection_on_notification(c.connection, LOG_TRACE, c, proc(data: rawptr, params: ^Log_Trace_Params) {
		client := cast(^Client)data
		client_log(client, .Log_Message, .Log, params.message)
		if verbose, ok := params.verbose.?; ok do client_log(client, .Log_Message, .Log, verbose)
	}))
	on(c, connection_on_notification(c.connection, TELEMETRY_EVENT, c, proc(data: rawptr, event: ^base.Js_Value) {
		client := cast(^Client)data
		if host := client.options.host; host.telemetry != nil do host.telemetry(host.data, client, event^)
	}))

	on(c, connection_on_request(c.connection, WINDOW_SHOW_MESSAGE_REQUEST, c, proc(data: rawptr, params: ^Show_Message_Request_Params, token: Token) -> ^base.Promise(Maybe(Message_Action_Item)) {
		client := cast(^Client)data
		client_log(client, .Log_Message, params.type, params.message)
		if host := client.options.host; host.show_message_request != nil do return host.show_message_request(host.data, client, params, token)
		return base.promise_resolved(Maybe(Message_Action_Item){})
	}))
	on(c, connection_on_request(c.connection, WINDOW_SHOW_DOCUMENT, c, proc(data: rawptr, params: ^Show_Document_Params, token: Token) -> ^base.Promise(Show_Document_Result) {
		client := cast(^Client)data
		if host := client.options.host; host.show_document != nil && !is_command_uri(params.uri) do return host.show_document(host.data, client, params, token)
		return base.promise_resolved(Show_Document_Result{success = false})
	}))
	on(c, connection_on_request(c.connection, WORKSPACE_APPLY_EDIT, c, proc(data: rawptr, params: ^Apply_Workspace_Edit_Params, token: Token) -> ^base.Promise(Apply_Workspace_Edit_Result) {
		client := cast(^Client)data
		if host := client.options.host; host.apply_workspace_edit != nil do return host.apply_workspace_edit(host.data, client, params, token)
		return base.promise_resolved(Apply_Workspace_Edit_Result{applied = false, failure_reason = "The editor cannot apply workspace edits"})
	}))
	on(c, connection_on_request(c.connection, WORKSPACE_WORKSPACE_FOLDERS, c, proc(data: rawptr, _: ^struct {}, _: Token) -> ^base.Promise(Maybe([]Workspace_Folder)) {
		client := cast(^Client)data
		if len(client.workspace_folders) == 0 do return base.promise_resolved(Maybe([]Workspace_Folder){})
		// A copy: the answer is sent in a later microtask.
		folders := Maybe([]Workspace_Folder)(clone_folders(client.workspace_folders, runtime.heap_allocator()))
		return base.promise_resolved(folders, proc(value: Maybe([]Workspace_Folder)) {
			delete_folders(value.? or_else nil, runtime.heap_allocator())
		})
	}))
	on(c, connection_on_request(c.connection, WORKSPACE_CONFIGURATION, c, proc(data: rawptr, params: ^Configuration_Params, _: Token) -> ^base.Promise([]base.Js_Value) {
		client := cast(^Client)data
		heap := runtime.heap_allocator()
		values := make([]base.Js_Value, len(params.items), heap)
		for item, i in params.items do values[i] = get_configuration(client, item, heap)
		return base.promise_resolved(values, proc(values: []base.Js_Value) {
			for value in values do base.js_value_destroy(value, runtime.heap_allocator())
			delete(values, runtime.heap_allocator())
		})
	}))

	on(c, connection_on_request(c.connection, WINDOW_WORK_DONE_PROGRESS_CREATE, c, proc(data: rawptr, params: ^Work_Done_Progress_Create_Params, _: Token) -> ^base.Promise(struct {}) {
		client := cast(^Client)data
		for p in client.progress do if p.token == params.token do return base.promise_resolved(struct {}{})
		p := new(Server_Progress, client.allocator)
		p.client = client
		p.token = params.token
		if s, ok := params.token.(string); ok do p.token = strings.clone(s, client.allocator)
		p.subscription = connection_on_progress(client.connection, p.token, p, on_server_progress)
		append(&client.progress, p)
		return base.promise_resolved(struct {}{})
	}))

	add_refresh :: proc(c: ^Client, type: Request_Type(struct {}, struct {}), $KIND: Refresh_Kind) {
		on(c, connection_on_request(c.connection, type, c, proc(data: rawptr, _: ^struct {}, _: Token) -> ^base.Promise(struct {}) {
			client := cast(^Client)data
			if KIND == .Diagnostics do diagnostics_refresh(client.diagnostics)
			base.fire(&client.on_did_refresh, KIND)
			return base.promise_resolved(struct {}{})
		}))
	}
	add_refresh(c, WORKSPACE_SEMANTIC_TOKENS_REFRESH, .Semantic_Tokens)
	add_refresh(c, WORKSPACE_INLAY_HINT_REFRESH, .Inlay_Hints)
	add_refresh(c, WORKSPACE_CODE_LENS_REFRESH, .Code_Lenses)
	add_refresh(c, WORKSPACE_FOLDING_RANGE_REFRESH, .Folding_Ranges)
	add_refresh(c, WORKSPACE_INLINE_VALUE_REFRESH, .Inline_Values)
	add_refresh(c, WORKSPACE_DIAGNOSTIC_REFRESH, .Diagnostics)
}

@(private = "file")
on_server_progress :: proc(data: rawptr, value: base.Js_Value) {
	p := cast(^Server_Progress)data
	c := p.client
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	decoder := Decoder{allocator = runtime.arena_allocator(&arena)}
	progress: Work_Done_Progress
	if !work_done_progress_from_js(&decoder, value, &progress) {
		connection_report(c.connection, "The language server reported malformed progress")
		return
	}
	base.fire(&c.on_did_progress, Progress_Event{p.token, progress})
	if _, ended := progress.(Work_Done_Progress_End); !ended do return
	for other in c.progress do if other == p { // a listener may have stopped the server
		end_progress(c, p)
		return
	}
}

@(private = "file")
end_progress :: proc(c: ^Client, p: ^Server_Progress) {
	for other, i in c.progress do if other == p {
		ordered_remove(&c.progress, i)
		break
	}
	base.dispose(&p.subscription)
	if s, ok := p.token.(string); ok do delete(s, c.allocator)
	free(p, c.allocator)
}

// The user does not want to wait for some work of the server; only for progress that is `cancellable`.
client_cancel_progress :: proc(c: ^Client, token: Int_Or_String) {
	client_notify(c, WINDOW_WORK_DONE_PROGRESS_CANCEL, Work_Done_Progress_Cancel_Params{token})
}

// ---------------------------------------------------------------------------------------------------------------------
// Settings and folders

// `settings` is an object like the settings file: the section `python.analysis` is found as {"python": {"analysis": ...}} or as
// {"python.analysis": ...}. The value is copied, and the server is told.
client_set_settings :: proc(c: ^Client, settings: base.Js_Value) {
	copied := base.js_value_clone(settings, c.allocator)
	base.js_value_destroy(c.settings, c.allocator)
	c.settings = copied
	client_notify(c, WORKSPACE_DID_CHANGE_CONFIGURATION, Did_Change_Configuration_Params{c.settings})
}

@(private = "file")
get_configuration :: proc(c: ^Client, item: Configuration_Item, allocator: runtime.Allocator) -> base.Js_Value {
	if host := c.options.host; host.get_configuration != nil {
		if value, ok := host.get_configuration(host.data, c, item, allocator); ok do return value
	}
	section := item.section.? or_else ""
	value := base.js_value_clone(find_section(c.settings, section), allocator)
	return value if value != nil else base.Js_Null{}
}

// Borrowed from `settings`.
@(private = "file")
find_section :: proc(settings: base.Js_Value, section: string) -> base.Js_Value {
	if section == "" do return settings
	o, ok := settings.(^base.Js_Object)
	if !ok do return nil
	if value := base.js_object_get(o, section); value != nil do return value
	for at in 0 ..< len(section) do if section[at] == '.' {
		if value := find_section(base.js_object_get(o, section[:at]), section[at + 1:]); value != nil do return value
	}
	return nil
}

// `folders` are copied. A server that does not listen to this change needs client_restart.
client_set_workspace_folders :: proc(c: ^Client, folders: []Workspace_Folder) -> (server_knows: bool) {
	contains :: proc(list: []Workspace_Folder, folder: Workspace_Folder) -> bool {
		for f in list do if f == folder do return true
		return false
	}
	added := make([dynamic]Workspace_Folder, context.allocator)
	defer delete(added)
	removed := make([dynamic]Workspace_Folder, context.allocator)
	defer delete(removed)
	for f in folders do if !contains(c.workspace_folders, f) do append(&added, f)
	for f in c.workspace_folders do if !contains(folders, f) do append(&removed, f)

	server_knows = c.state != .Running || len(added) == 0 && len(removed) == 0
	if !server_knows && capabilities_registry_has(c.capabilities, WORKSPACE_DID_CHANGE_WORKSPACE_FOLDERS.method) {
		server_knows = client_notify(c, WORKSPACE_DID_CHANGE_WORKSPACE_FOLDERS, Did_Change_Workspace_Folders_Params{event = {added[:], removed[:]}})
	}
	previous := c.workspace_folders
	c.workspace_folders = clone_folders(folders, c.allocator)
	delete_folders(previous, c.allocator)
	return
}
