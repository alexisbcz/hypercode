// Ported from vscode/src/vs/workbench/contrib/debug/common/abstractDebugAdapter.ts and browser/rawDebugSession.ts (MIT)
// The Debug Adapter Protocol for a client: requests, answers, events and requests of the adapter. Main thread only.
// Callbacks may close the connection but must not destroy it.
package dap

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"

// Error codes in base.Error_Info.code. Errors of the adapter have the number of its message, e.g. "2004", or "".
ERROR_CONNECTION_CLOSED :: "ConnectionClosed"
ERROR_TIMEOUT :: "Timeout"
ERROR_MALFORMED :: "MalformedAnswer"
ERROR_NOT_STOPPED :: "notStopped" // the answer `notStopped`: the thread runs
ERROR_HIDDEN :: "Hidden" // the adapter does not want the user to see it (showUser = false)

Request_Options :: struct {
	token:      base.Cancellation_Token, // nil = none
	timeout_ms: f64, // 0 = the default of the connection, < 0 = wait forever
}

@(private = "file")
Pending_Request :: struct {
	connection: ^Connection,
	seq:        int,
	command:    string, // static
	data:       rawptr,
	done:       Raw_Callback,
	done_data:  rawptr,
	typed:      rawptr,
	from_js:    rawptr,
	timer:      base.Timer,
	on_cancel:  base.Disposable,
	cancelled:  bool, // the adapter was told; its answer still counts
}

@(private = "file")
Raw_Callback :: proc(r: ^Pending_Request, body: base.Js_Value, message: ^Message, err: base.Error)

@(private = "file")
Handler :: struct {
	id:      u64,
	name:    string, // of the event or command
	data:    rawptr,
	call:    rawptr, // the typed procedure
	from_js: rawptr,
	to_js:   rawptr,
	invoke:  proc(h: ^Handler, c: ^Connection, message: ^Message, body: base.Js_Value, seq: int),
}

Trace_Direction :: enum u8 {
	Sent,
	Received,
}

Connection :: struct {
	send_data:          rawptr,
	send:               proc(data: rawptr, json: string) -> bool, // false = the adapter is gone
	default_timeout_ms: f64, // of requests; 0 = wait forever
	supports_cancel:    bool, // set it from Capabilities.supports_cancel_request

	// Reports protocol violations. Borrowed text.
	report_data:        rawptr,
	report:             proc(data: rawptr, text: string),
	// Optional; sees every message. `json` is borrowed and "" for received messages.
	trace_data:         rawptr,
	trace:              proc(data: rawptr, direction: Trace_Direction, value: base.Js_Value, json: string),

	allocator:          runtime.Allocator,
	closed:             bool,
	seq:                int,
	last_handler_id:    u64,
	pending:            map[int]^Pending_Request,
	events:             [dynamic]^Handler,
	requests:           [dynamic]^Handler,
	answers:            [dynamic]^Answer_Header, // to requests of the adapter that are being worked on
}

@(private)
Answer_Header :: struct {
	connection: ^Connection, // nil once the connection is gone
	seq:        int,
	command:    string, // owned
}

// Owned by the caller. `send` queues one message.
connection_create :: proc(send_data: rawptr, send: proc(data: rawptr, json: string) -> bool, allocator := context.allocator) -> ^Connection {
	c := new(Connection, allocator)
	c.allocator = allocator
	c.send_data = send_data
	c.send = send
	c.pending.allocator = allocator
	c.events.allocator = allocator
	c.requests.allocator = allocator
	c.answers.allocator = allocator
	return c
}

// Fails all requests that wait for an answer.
connection_destroy :: proc(c: ^Connection) {
	if c == nil do return
	connection_close(c)
	for h in c.events do free(h, c.allocator)
	for h in c.requests do free(h, c.allocator)
	delete(c.events)
	delete(c.requests)
	delete(c.pending)
	delete(c.answers)
	free(c, c.allocator)
}

// The adapter is gone: every pending request fails, and answers to its own requests are dropped.
connection_close :: proc(c: ^Connection) {
	c.closed = true
	for a in c.answers do a.connection = nil
	clear(&c.answers)
	for len(c.pending) > 0 {
		lowest := max(int)
		for seq in c.pending do lowest = min(lowest, seq)
		finish_request(c.pending[lowest], nil, nil, base.error_create("The debug adapter has ended", code = ERROR_CONNECTION_CLOSED))
	}
}

// ---------------------------------------------------------------------------------------------------------------------
// Sending

@(private = "file")
send_message :: proc(c: ^Connection, type: string, root: ^base.Js_Object, allocator: runtime.Allocator) -> (seq: int, ok: bool) {
	if c.closed do return
	c.seq += 1
	base.js_object_set(root, "seq", base.Js_Value(f64(c.seq)))
	base.js_object_set(root, "type", base.Js_Value(type))
	json := base.js_value_stringify(root, allocator = allocator)
	if c.trace != nil do c.trace(c.trace_data, .Sent, root, json)
	return c.seq, c.send(c.send_data, json)
}

// Sends a request. `done` is called exactly once and never before this returns: with the body of the answer, or with nil and an
// error. Both are borrowed for the call. Returns the number of the request, for connection_cancel_request.
//
// Cancelling: an adapter that supports it gets a `cancel` request and may still answer, maybe with a partial result. Otherwise the
// request fails at once and a late answer is ignored.
connection_request_call :: proc(c: ^Connection, type: Request_Type($A, $R), arguments: A, data: rawptr, done: proc(data: rawptr, body: ^R, err: base.Error), options := Request_Options{}) -> int {
	arguments := arguments
	arena: runtime.Arena
	arena.backing_allocator = runtime.heap_allocator()
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)

	r := new(Pending_Request, c.allocator)
	r.connection, r.command = c, type.command
	r.done_data = data
	r.typed = rawptr(done)
	r.from_js = rawptr(type.body_from_js)
	r.done = proc(r: ^Pending_Request, value: base.Js_Value, message: ^Message, err: base.Error) {
		call := cast(proc(data: rawptr, body: ^R, err: base.Error))r.typed
		if err != nil {
			call(r.done_data, nil, err)
			return
		}
		from_js := cast(proc(d: ^Decoder, v: base.Js_Value, out: ^R) -> bool)r.from_js
		decoder := Decoder{allocator = message_allocator(message)}
		body: R
		// A missing body is that of an adapter with nothing to say.
		empty := base.js_object_create(message_allocator(message))
		if !from_js(&decoder, value if !is_null_or_absent(value) else empty, &body) {
			text := fmt.tprintf("The debug adapter sent a malformed answer to '%s' (expected %s)", r.command, decoder.problem)
			connection_report(r.connection, text)
			call(r.done_data, nil, base.error_create(text, code = ERROR_MALFORMED))
			return
		}
		report_dropped(r.connection, r.command, &decoder)
		call(r.done_data, &body, nil)
	}
	start_request(c, r, type.arguments_to_js(&arguments, allocator), allocator, options)
	return r.seq
}

// The same with a promise. Its value, with everything it points to, is borrowed from the promise. promise_cancel cancels the
// request. The caller owns one reference (base.promise_release).
connection_request :: proc(c: ^Connection, type: Request_Type($A, $R), arguments: A, options := Request_Options{}) -> ^base.Promise(R) {
	State :: struct {
		promise:    ^base.Promise(R),
		connection: ^Connection,
		seq:        int,
		to_js:      proc(v: ^R, allocator: runtime.Allocator) -> base.Js_Value,
		from_js:    proc(d: ^Decoder, v: base.Js_Value, out: ^R) -> bool,
	}
	s := new(State, runtime.heap_allocator())
	s.promise = base.promise_create(R)
	s.connection, s.to_js, s.from_js = c, type.body_to_js, type.body_from_js
	s.promise.cancel_data = s
	s.promise.cancel = proc(data: rawptr) {
		state := cast(^State)data
		connection_cancel_request(state.connection, state.seq)
	}
	out := base.promise_retain(s.promise)
	s.seq = connection_request_call(c, type, arguments, s, proc(data: rawptr, body: ^R, err: base.Error) {
		state := cast(^State)data
		state.promise.cancel = nil
		if err != nil {
			base.promise_reject(state.promise, err)
		} else {
			// The message ends with this call, so the promise gets a copy.
			holder := new(Message, runtime.heap_allocator())
			holder.arena.backing_allocator = runtime.heap_allocator()
			owner := base.promise_resolved(holder, message_destroy)
			append(&state.promise.sources, cast(^base.Promise_Header)owner)
			base.promise_resolve(state.promise, clone(body^, state.to_js, state.from_js, message_allocator(holder)))
		}
		base.promise_release(state.promise)
		free(state, runtime.heap_allocator())
	}, options)
	return out
}

@(private = "file")
start_request :: proc(c: ^Connection, r: ^Pending_Request, arguments: base.Js_Value, allocator: runtime.Allocator, options: Request_Options) {
	fail_later :: proc(c: ^Connection, r: ^Pending_Request, call: proc(data: rawptr)) {
		if r.seq == 0 {
			c.seq += 1
			r.seq = c.seq
		}
		c.pending[r.seq] = r
		r.timer = base.set_timeout(0, r, call)
	}
	if base.cancellation_token_is_cancellation_requested(options.token) {
		fail_later(c, r, proc(data: rawptr) {finish_request(cast(^Pending_Request)data, nil, nil, base.cancellation_error())})
		return
	}
	root := base.js_object_create(allocator)
	base.js_object_set(root, "command", base.Js_Value(r.command))
	if arguments != nil do base.js_object_set(root, "arguments", arguments)
	ok: bool
	if r.seq, ok = send_message(c, "request", root, allocator); !ok {
		fail_later(c, r, proc(data: rawptr) {
			finish_request(cast(^Pending_Request)data, nil, nil, base.error_create("The debug adapter is not running", code = ERROR_CONNECTION_CLOSED))
		})
		return
	}
	c.pending[r.seq] = r
	r.on_cancel = base.cancellation_token_on_cancellation_requested(options.token, r, proc(data: rawptr, _: struct {}) {
		request := cast(^Pending_Request)data
		connection_cancel_request(request.connection, request.seq)
	})
	timeout := options.timeout_ms if options.timeout_ms != 0 else c.default_timeout_ms
	if timeout > 0 do r.timer = base.set_timeout(timeout, r, proc(data: rawptr) {
		request := cast(^Pending_Request)data
		request.timer = 0
		send_cancel(request.connection, request.seq)
		message := fmt.tprintf("The debug adapter did not answer '%s' in time", request.command)
		finish_request(request, nil, nil, base.error_create(message, code = ERROR_TIMEOUT))
	})
}

// Finished requests are ignored.
connection_cancel_request :: proc(c: ^Connection, seq: int) {
	r, ok := c.pending[seq]
	if !ok || r.cancelled do return
	r.cancelled = true
	if c.supports_cancel {
		send_cancel(c, seq)
		return
	}
	finish_request(r, nil, nil, base.cancellation_error())
}

// Cancels something that the adapter reported with a progressStart event.
connection_cancel_progress :: proc(c: ^Connection, progress_id: string) {
	if c.supports_cancel do connection_request_call(c, CANCEL, Cancel_Arguments{progress_id = progress_id}, nil, proc(_: rawptr, _: ^struct {}, _: base.Error) {})
}

@(private = "file")
send_cancel :: proc(c: ^Connection, seq: int) {
	if c.supports_cancel do connection_request_call(c, CANCEL, Cancel_Arguments{request_id = seq}, nil, proc(_: rawptr, _: ^struct {}, _: base.Error) {})
}

@(private = "file")
finish_request :: proc(r: ^Pending_Request, body: base.Js_Value, message: ^Message, err: base.Error) {
	request := r^
	delete_key(&r.connection.pending, r.seq)
	free(r, r.connection.allocator)
	base.clear_timeout(request.timer)
	base.dispose(&request.on_cancel)
	request.done(&request, body, message, err)
}

// ---------------------------------------------------------------------------------------------------------------------
// Handlers

@(private = "file")
add_handler :: proc(c: ^Connection, list: ^[dynamic]^Handler, handler: Handler) -> base.Disposable {
	c.last_handler_id += 1
	h := new_clone(handler, c.allocator)
	h.id = c.last_handler_id
	append(list, h)
	return base.Disposable{c, h.id, proc(data: rawptr, id: u64) {
		connection := cast(^Connection)data
		for l in ([?]^[dynamic]^Handler{&connection.events, &connection.requests}) do for h, i in l do if h.id == id {
			ordered_remove(l, i)
			free(h, connection.allocator)
			return
		}
	}}
}

// The body is borrowed for the call. Handlers end with the connection; the result only needs to be disposed to stop one earlier.
connection_on_event :: proc(c: ^Connection, type: Event_Type($B), data: rawptr, call: proc(data: rawptr, body: ^B)) -> base.Disposable {
	return add_handler(c, &c.events, Handler {
		name = type.event, data = data, call = rawptr(call), from_js = rawptr(type.body_from_js),
		invoke = proc(h: ^Handler, c: ^Connection, message: ^Message, value: base.Js_Value, _: int) {
			from_js := cast(proc(d: ^Decoder, v: base.Js_Value, out: ^B) -> bool)h.from_js
			callback := cast(proc(data: rawptr, body: ^B))h.call
			decoder := Decoder{allocator = message_allocator(message)}
			body: B
			empty := base.js_object_create(message_allocator(message))
			if !from_js(&decoder, value if !is_null_or_absent(value) else empty, &body) {
				connection_report(c, fmt.tprintf("The debug adapter sent a malformed event '%s' (expected %s)", h.name, decoder.problem))
				return
			}
			report_dropped(c, h.name, &decoder)
			callback(h.data, &body)
		},
	})
}

// Answers a request of the adapter exactly once, now or later: connection_respond or connection_respond_error. Safe after the
// connection is gone.
Responder :: struct($R: typeid) {
	header: ^Answer_Header,
	to_js:  proc(v: ^R, allocator: runtime.Allocator) -> base.Js_Value,
}

// The arguments are borrowed for the call. One handler per command: the first wins.
connection_on_request :: proc(c: ^Connection, type: Request_Type($A, $R), data: rawptr, call: proc(data: rawptr, arguments: ^A, responder: Responder(R))) -> base.Disposable {
	return add_handler(c, &c.requests, Handler {
		name = type.command, data = data, call = rawptr(call), from_js = rawptr(type.arguments_from_js), to_js = rawptr(type.body_to_js),
		invoke = proc(h: ^Handler, c: ^Connection, message: ^Message, value: base.Js_Value, seq: int) {
			from_js := cast(proc(d: ^Decoder, v: base.Js_Value, out: ^A) -> bool)h.from_js
			callback := cast(proc(data: rawptr, arguments: ^A, responder: Responder(R)))h.call
			decoder := Decoder{allocator = message_allocator(message)}
			arguments: A
			if !from_js(&decoder, value, &arguments) {
				text := fmt.tprintf("Malformed arguments of '%s' (expected %s)", h.name, decoder.problem)
				connection_report(c, text)
				send_response(c, seq, h.name, nil, text)
				return
			}
			header := new(Answer_Header, runtime.heap_allocator())
			header^ = {c, seq, strings.clone(h.name, runtime.heap_allocator())}
			append(&c.answers, header)
			callback(h.data, &arguments, Responder(R){header, cast(proc(v: ^R, allocator: runtime.Allocator) -> base.Js_Value)h.to_js})
		},
	})
}

connection_respond :: proc(r: Responder($R), body: R) {
	if c := r.header.connection; c != nil {
		body := body
		arena: runtime.Arena
		arena.backing_allocator = runtime.heap_allocator()
		defer runtime.arena_destroy(&arena)
		send_response(c, r.header.seq, r.header.command, r.to_js(&body, runtime.arena_allocator(&arena)), "")
	}
	answer_end(r.header)
}

connection_respond_error :: proc(r: Responder($R), message: string) {
	if c := r.header.connection; c != nil do send_response(c, r.header.seq, r.header.command, nil, message if message != "" else "Failed")
	answer_end(r.header)
}

@(private)
answer_end :: proc(a: ^Answer_Header) {
	if c := a.connection; c != nil do for other, i in c.answers do if other == a {
		unordered_remove(&c.answers, i)
		break
	}
	delete(a.command, runtime.heap_allocator())
	free(a, runtime.heap_allocator())
}

// A non-empty `error` makes it a failure.
@(private)
send_response :: proc(c: ^Connection, request_seq: int, command: string, body: base.Js_Value, error: string) {
	arena: runtime.Arena
	arena.backing_allocator = runtime.heap_allocator()
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	root := base.js_object_create(allocator)
	base.js_object_set(root, "request_seq", base.Js_Value(f64(request_seq)))
	base.js_object_set(root, "command", base.Js_Value(command))
	base.js_object_set(root, "success", base.Js_Value(error == ""))
	if error != "" {
		base.js_object_set(root, "message", base.Js_Value(error))
		details := base.js_object_create(allocator)
		base.js_object_set(details, "id", base.Js_Value(f64(1)))
		base.js_object_set(details, "format", base.Js_Value(error))
		holder := base.js_object_create(allocator)
		base.js_object_set(holder, "error", details)
		base.js_object_set(root, "body", holder)
	} else if body != nil {
		base.js_object_set(root, "body", body)
	}
	send_message(c, "response", root, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Receiving

// Takes over the message.
connection_handle_message :: proc(c: ^Connection, message: ^Message) {
	defer message_destroy(message)
	if c.closed do return
	if c.trace != nil do c.trace(c.trace_data, .Received, message.root, "")
	root, is_object := message.root.(^base.Js_Object)
	if !is_object {
		connection_report(c, "The debug adapter sent something that is not a protocol message")
		return
	}
	decoder := Decoder{allocator = message_allocator(message)}
	switch base.js_object_get(root, "type").(string) or_else "" {
	case "event":
		name := base.js_object_get(root, "event").(string) or_else ""
		body := base.js_object_get(root, "body")
		// Copied, because a handler may add or remove handlers.
		ids := make([dynamic]u64, message_allocator(message))
		for h in c.events do if h.name == name do append(&ids, h.id)
		for id in ids do for h in c.events do if h.id == id {
			h.invoke(h, c, message, body, 0)
			break
		}
	case "response":
		seq: int
		int_from_js(&decoder, base.js_object_get(root, "request_seq"), &seq)
		// Unknown numbers belong to requests that timed out or were cancelled.
		if r, is_pending := c.pending[seq]; is_pending do handle_response(r, message, root)
	case "request":
		seq: int
		int_from_js(&decoder, base.js_object_get(root, "seq"), &seq)
		command := base.js_object_get(root, "command").(string) or_else ""
		for h in c.requests do if h.name == command {
			h.invoke(h, c, message, base.js_object_get(root, "arguments"), seq)
			return
		}
		send_response(c, seq, command, nil, fmt.tprintf("unknown request '%s'", command))
	case:
		connection_report(c, "The debug adapter sent a message of an unknown type")
	}
}

@(private = "file")
handle_response :: proc(r: ^Pending_Request, message: ^Message, root: ^base.Js_Object) {
	body := base.js_object_get(root, "body")
	if base.js_object_get(root, "success").(bool) or_else false {
		finish_request(r, body, message, nil)
		return
	}
	text := base.js_object_get(root, "message").(string) or_else ""
	if text == "cancelled" || r.cancelled {
		finish_request(r, nil, nil, base.cancellation_error())
		return
	}
	info := base.Error_Info{message = text}
	if text == "notStopped" do info.code = ERROR_NOT_STOPPED
	if o, is_object := body.(^base.Js_Object); is_object {
		decoder := Decoder{allocator = message_allocator(message)}
		details: Error_Message
		if error_message_from_js(&decoder, base.js_object_get(o, "error"), &details) {
			if details.format != "" do info.message = format_message(details, message_allocator(message))
			info.code = fmt.tprint(details.id)
			if show, has := details.show_user.?; has && !show do info.code = ERROR_HIDDEN
		}
	}
	if info.message == "" do info.message = fmt.tprintf("The debug adapter could not do '%s'", r.command)
	finish_request(r, nil, nil, info)
}

// Replaces {name} by the variable of that name.
format_message :: proc(m: Error_Message, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	rest := m.format
	for {
		start := strings.index_byte(rest, '{')
		if start < 0 do break
		length := strings.index_byte(rest[start:], '}')
		if length < 0 do break
		strings.write_string(&b, rest[:start])
		name := rest[start + 1:start + length]
		if value, ok := (base.js_object_get(m.variables, name) if m.variables != nil else nil).(string); ok do strings.write_string(&b, value)
		else do strings.write_string(&b, rest[start:start + length + 1])
		rest = rest[start + length + 1:]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}

@(private)
connection_report :: proc(c: ^Connection, text: string) {
	if c.report != nil do c.report(c.report_data, text)
}

@(private = "file")
report_dropped :: proc(c: ^Connection, name: string, d: ^Decoder) {
	if d.problems > 0 do connection_report(c, fmt.tprintf("'%s': ignored %d malformed values (the first should be %s)", name, d.problems, d.problem))
}
