// Ported from monaco-editor/monaco-lsp-client/src/adapters/LspConnection.ts (MIT)
// JSON-RPC 2.0 for a client: takes the place of TypedChannel from @hediet/json-rpc. Main thread only.
// Callbacks may close the connection but must not destroy it.
package lsp

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "hc:base"

Response_Error :: struct {
	code:    int,
	message: string,
	data:    base.Js_Value,
}

// Errors that arise on this side of the connection.
ERROR_CONNECTION_CLOSED :: -32097
ERROR_TIMEOUT :: -32095

// How promises carry a Response_Error: `code` holds the number as text. The result owns its strings.
response_error_to_error :: proc(err: Response_Error, allocator := context.allocator) -> base.Error {
	kind := base.Error_Kind.Error
	if err.code == int(Lsp_Error_Codes.Request_Cancelled) do kind = .Cancellation
	if err.code == int(Error_Codes.Method_Not_Found) do kind = .Not_Supported
	return base.Error_Info {
		kind      = kind,
		message   = strings.clone(err.message, allocator),
		code      = fmt.aprintf("%d", err.code, allocator = allocator),
		allocator = allocator,
	}
}

// The JSON-RPC code of an error made by response_error_to_error; 0 for other errors.
error_code :: proc(err: base.Error) -> int {
	info, ok := err.?
	if !ok do return 0
	return strconv.parse_int(info.code, 10) or_else 0
}

// The document changed while the server computed the answer: ask again.
is_content_modified :: proc(err: base.Error) -> bool {
	info, ok := err.?
	return ok && (error_code(err) == int(Lsp_Error_Codes.Content_Modified) || info.message == "content modified")
}

// ---------------------------------------------------------------------------------------------------------------------

Request_Options :: struct {
	token:      base.Cancellation_Token, // nil = none
	timeout_ms: f64, // 0 = the default of the connection
}

// Exactly one of `err` and `message` is set. `result` lives as long as `message`, which the promise in the argument owns:
// retain it to keep the values.
Response_Callback :: proc(data: rawptr, result: base.Js_Value, message: ^base.Promise(^Message), err: ^Response_Error)

@(private = "file")
Pending_Request :: struct {
	connection: ^Connection,
	id:         int,
	method:     string, // static or owned by the caller's constant
	data:       rawptr,
	done:       Response_Callback,
	timer:      base.Timer,
	on_cancel:  base.Disposable,
}

@(private = "file")
Incoming_Request :: struct {
	id:       Int_Or_String, // the string lives in the message
	source:   ^base.Cancellation_Token_Source,
	orphaned: bool, // the server that asked is gone, and maybe the connection too
}

@(private = "file")
Handler :: struct {
	id:     u64,
	method: string,
	data:   rawptr,
	call:   rawptr, // the typed procedure
	types:  Handler_Types,
	invoke: proc(h: ^Handler, c: ^Connection, message: ^base.Promise(^Message), params: base.Js_Value, id: Int_Or_String),
}

@(private = "file")
Handler_Types :: struct {
	params_from_js, result_to_js: rawptr,
}

@(private = "file")
Progress_Handler :: struct {
	id:    int,
	token: Int_Or_String,
	data:  rawptr,
	call:  proc(data: rawptr, value: base.Js_Value),
}

Trace_Direction :: enum u8 {
	Sent,
	Received,
}

Connection :: struct {
	send_data:          rawptr,
	send:               proc(data: rawptr, json: string) -> bool, // false = the server is gone
	default_timeout_ms: f64, // of requests; 0 = wait forever

	// Reports protocol violations and errors that no request can receive. Borrowed text.
	report_data:        rawptr,
	report:             proc(data: rawptr, text: string),
	// Optional; sees every message. `json` is borrowed and "" for received messages.
	trace_data:         rawptr,
	trace:              proc(data: rawptr, direction: Trace_Direction, value: base.Js_Value, json: string),

	allocator:          runtime.Allocator,
	closed:             bool,
	last_id:            int,
	last_handler_id:    u64,
	pending:            map[int]^Pending_Request,
	incoming:           [dynamic]^Incoming_Request,
	handlers:           map[string][dynamic]^Handler,
	progress:           [dynamic]Progress_Handler,
	last_progress:      int,
}

// Owned by the caller. `send` queues one message.
connection_create :: proc(send_data: rawptr, send: proc(data: rawptr, json: string) -> bool, allocator := context.allocator) -> ^Connection {
	c := new(Connection, allocator)
	c.allocator = allocator
	c.send_data = send_data
	c.send = send
	c.pending.allocator = allocator
	c.incoming.allocator = allocator
	c.handlers.allocator = allocator
	c.progress.allocator = allocator
	return c
}

// Rejects all requests that wait for an answer.
connection_destroy :: proc(c: ^Connection) {
	if c == nil do return
	connection_close(c)
	for _, list in c.handlers {
		for h in list do free(h, c.allocator)
		delete(list)
	}
	delete(c.handlers)
	delete(c.pending)
	delete(c.incoming)
	for p in c.progress do delete_token(p.token, c.allocator)
	delete(c.progress)
	free(c, c.allocator)
}

// The server is gone: every pending request fails and every running handler is cancelled. Handlers stay registered, and
// connection_reopen starts over with a new process.
connection_close :: proc(c: ^Connection) {
	c.closed = true
	for len(c.pending) > 0 {
		lowest := max(int)
		for id in c.pending do lowest = min(lowest, id)
		finish_request(c.pending[lowest], nil, nil, &Response_Error{ERROR_CONNECTION_CLOSED, "The connection to the language server was closed", nil})
	}
	orphans := c.incoming
	c.incoming = {}
	c.incoming.allocator = c.allocator
	for request in orphans do request.orphaned = true
	for request in orphans do base.cancellation_token_source_cancel(request.source)
	delete(orphans)
}

connection_reopen :: proc(c: ^Connection) {
	c.closed = false
}

// ---------------------------------------------------------------------------------------------------------------------
// Sending

@(private = "file")
send_message :: proc(c: ^Connection, root: ^base.Js_Object, allocator: runtime.Allocator) -> bool {
	if c.closed do return false
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	json := base.js_value_stringify(root, allocator = allocator)
	if c.trace != nil do c.trace(c.trace_data, .Sent, root, json)
	return c.send(c.send_data, json)
}

@(private = "file")
envelope :: proc(allocator: runtime.Allocator) -> ^base.Js_Object {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "jsonrpc", base.Js_Value("2.0"))
	return o
}

connection_notify :: proc(c: ^Connection, type: Notification_Type($P), params: P) -> bool {
	params := params
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	return connection_notify_raw(c, type.method, type.params_to_js(&params, allocator), allocator)
}

// `params` may be nil. `allocator` is an arena for the message.
connection_notify_raw :: proc(c: ^Connection, method: string, params: base.Js_Value, allocator: runtime.Allocator) -> bool {
	root := envelope(allocator)
	base.js_object_set(root, "method", base.Js_Value(method))
	if params != nil do base.js_object_set(root, "params", params)
	return send_message(c, root, allocator)
}

// Sends a request. `done` is called exactly once and never before this returns: with the result, the error of the server, or an
// error of this side (cancelled, timed out, connection closed). `method` must stay valid until then. Returns the request id.
connection_request_raw :: proc(c: ^Connection, method: string, params: base.Js_Value, allocator: runtime.Allocator, options: Request_Options, data: rawptr, done: Response_Callback) -> int {
	c.last_id += 1
	r := new(Pending_Request, c.allocator)
	r^ = {connection = c, id = c.last_id, method = method, data = data, done = done}
	c.pending[r.id] = r

	fail_later :: proc(r: ^Pending_Request, call: proc(data: rawptr)) {
		r.timer = base.set_timeout(0, r, call)
	}
	if base.cancellation_token_is_cancellation_requested(options.token) {
		fail_later(r, proc(data: rawptr) {
			finish_request(cast(^Pending_Request)data, nil, nil, &Response_Error{int(Lsp_Error_Codes.Request_Cancelled), base.CANCELED_NAME, nil})
		})
		return r.id
	}

	root := envelope(allocator)
	base.js_object_set(root, "id", base.Js_Value(f64(r.id)))
	base.js_object_set(root, "method", base.Js_Value(method))
	if params != nil do base.js_object_set(root, "params", params)
	if !send_message(c, root, allocator) {
		fail_later(r, proc(data: rawptr) {
			finish_request(cast(^Pending_Request)data, nil, nil, &Response_Error{ERROR_CONNECTION_CLOSED, "The language server is not running", nil})
		})
		return r.id
	}

	r.on_cancel = base.cancellation_token_on_cancellation_requested(options.token, r, proc(data: rawptr, _: struct {}) {
		request := cast(^Pending_Request)data
		connection_cancel_request(request.connection, request.id)
	})
	timeout := options.timeout_ms if options.timeout_ms > 0 else c.default_timeout_ms
	if timeout > 0 do r.timer = base.set_timeout(timeout, r, proc(data: rawptr) {
		request := cast(^Pending_Request)data
		request.timer = 0
		send_cancel(request.connection, request.id)
		message := fmt.tprintf("The language server did not answer '%s' in time", request.method)
		finish_request(request, nil, nil, &Response_Error{ERROR_TIMEOUT, message, nil})
	})
	return r.id
}

// Tells the server that the answer is not needed any more. The request fails at once with a cancellation error, and an answer
// that still arrives is ignored. Finished requests are ignored.
connection_cancel_request :: proc(c: ^Connection, id: int) {
	request, ok := c.pending[id]
	if !ok do return
	send_cancel(c, id)
	finish_request(request, nil, nil, &Response_Error{int(Lsp_Error_Codes.Request_Cancelled), base.CANCELED_NAME, nil})
}

@(private = "file")
send_cancel :: proc(c: ^Connection, id: int) {
	connection_notify(c, CANCEL_REQUEST, Cancel_Params{id = id})
}

@(private = "file")
finish_request :: proc(r: ^Pending_Request, result: base.Js_Value, message: ^base.Promise(^Message), err: ^Response_Error) {
	request := r^
	c := r.connection
	delete_key(&c.pending, r.id)
	free(r, c.allocator)
	base.clear_timeout(request.timer)
	base.dispose(&request.on_cancel)
	request.done(request.data, result, message, err)
}

// Sends a typed request. The value of the promise, with everything it points to, is borrowed from the promise. promise_cancel
// and the token cancel the request. The caller owns one reference (base.promise_release).
connection_request :: proc(c: ^Connection, type: Request_Type($P, $R), params: P, options := Request_Options{}) -> ^base.Promise(R) {
	State :: struct {
		promise:    ^base.Promise(R),
		connection: ^Connection,
		id:         int,
		type:       Request_Type(P, R),
	}
	params := params
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)

	s := new(State, runtime.heap_allocator())
	s.promise = base.promise_create(R)
	s.connection = c
	s.type = type
	s.promise.cancel_data = s
	s.promise.cancel = proc(data: rawptr) {
		state := cast(^State)data
		connection_cancel_request(state.connection, state.id)
	}
	out := base.promise_retain(s.promise)
	s.id = connection_request_raw(c, type.method, type.params_to_js(&params, allocator), allocator, options, s, proc(data: rawptr, result: base.Js_Value, message: ^base.Promise(^Message), err: ^Response_Error) {
		state := cast(^State)data
		defer free(state, runtime.heap_allocator())
		defer base.promise_release(state.promise)
		state.promise.cancel = nil
		if err != nil {
			reject_with(state.promise, err^)
			return
		}
		decoder := Decoder{allocator = message_allocator(message.value)}
		value: R
		if !state.type.result_from_js(&decoder, result, &value) {
			text := fmt.tprintf("The language server sent a malformed answer to '%s' (expected %s)", state.type.method, decoder.problem)
			connection_report(state.connection, text)
			reject_with(state.promise, {int(Error_Codes.Parse_Error), text, nil})
			return
		}
		report_dropped(state.connection, state.type.method, &decoder)
		// The value borrows from the message: the promise keeps it alive, see base.Promise_Header.
		append(&state.promise.sources, cast(^base.Promise_Header)base.promise_retain(message))
		base.promise_resolve(state.promise, value)
	})
	return out
}

@(private = "file")
reject_with :: proc(p: ^base.Promise_Header, err: Response_Error) {
	e := response_error_to_error(err)
	base.promise_reject(p, e)
	base.error_destroy(e)
}

// Asks again, at most three more times, while the server answers that the content was modified.
connection_request_retrying :: proc(c: ^Connection, type: Request_Type($P, $R), params: P, options := Request_Options{}) -> ^base.Promise(R) {
	Retry :: struct {
		connection: ^Connection,
		type:       Request_Type(P, R),
		params:     P, // deep copy, see `message`
		message:    ^Message,
		options:    Request_Options,
		tries_left: int,
		current:    ^base.Promise(R),
		out:        ^base.Promise(R),
	}
	N_RETRIES :: 3

	release :: proc(r: ^Retry) {
		r.out.cancel = nil
		base.promise_release(r.current)
		base.promise_release(r.out)
		base.cancellation_token_release(r.options.token)
		message_destroy(r.message)
		free(r, runtime.heap_allocator())
	}
	start :: proc(r: ^Retry) {
		r.current = connection_request(r.connection, r.type, r.params, r.options)
		base.promise_then(r.current, r, proc(data: rawptr, value: R, err: base.Error) {
			self := cast(^Retry)data
			if is_content_modified(err) && self.tries_left > 0 {
				self.tries_left -= 1
				finished := self.current
				start(self)
				base.promise_release(finished)
				return
			}
			if err != nil {
				base.promise_reject(self.out, err)
			} else {
				append(&self.out.sources, cast(^base.Promise_Header)base.promise_retain(self.current))
				base.promise_resolve(self.out, value)
			}
			release(self)
		})
	}

	r := new(Retry, runtime.heap_allocator())
	r^ = {connection = c, type = type, options = options, tries_left = N_RETRIES, out = base.promise_create(R)}
	base.cancellation_token_retain(options.token)
	// The caller only lends the parameters for this call: copy them through their JSON form.
	r.message = new(Message, runtime.heap_allocator())
	r.message.arena.backing_allocator = runtime.heap_allocator()
	allocator := message_allocator(r.message)
	borrowed := params
	decoder := Decoder{allocator = allocator}
	type.params_from_js(&decoder, base.js_value_clone(type.params_to_js(&borrowed, allocator), allocator), &r.params)
	r.out.cancel_data = r
	r.out.cancel = proc(data: rawptr) {
		self := cast(^Retry)data
		self.tries_left = 0
		base.promise_cancel(self.current)
	}
	out := base.promise_retain(r.out)
	start(r)
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Handlers

@(private = "file")
add_handler :: proc(c: ^Connection, handler: Handler) -> base.Disposable {
	h := new(Handler, c.allocator)
	h^ = handler
	c.last_handler_id += 1
	h.id = c.last_handler_id
	list := c.handlers[h.method] or_else make([dynamic]^Handler, c.allocator)
	append(&list, h)
	c.handlers[h.method] = list
	return base.Disposable{c, h.id, proc(data: rawptr, id: u64) {
		connection := cast(^Connection)data
		for _, &handlers in connection.handlers do for other, i in handlers do if other.id == id {
			ordered_remove(&handlers, i)
			free(other, connection.allocator)
			return
		}
	}}
}

// The parameters are borrowed for the duration of the call. All handlers of a method are called. Dispose the result before the
// connection is destroyed.
connection_on_notification :: proc(c: ^Connection, type: Notification_Type($P), data: rawptr, call: proc(data: rawptr, params: ^P)) -> base.Disposable {
	return add_handler(c, Handler {
		method = type.method,
		data = data,
		call = rawptr(call),
		types = {params_from_js = rawptr(type.params_from_js)},
		invoke = proc(h: ^Handler, c: ^Connection, message: ^base.Promise(^Message), value: base.Js_Value, _: Int_Or_String) {
			from_js := cast(proc(d: ^Decoder, v: base.Js_Value, out: ^P) -> bool)h.types.params_from_js
			callback := cast(proc(data: rawptr, params: ^P))h.call
			decoder := Decoder{allocator = message_allocator(message.value)}
			params: P
			if !from_js(&decoder, value, &params) {
				connection_report(c, fmt.tprintf("The language server sent a malformed '%s' (expected %s)", h.method, decoder.problem))
				return
			}
			report_dropped(c, h.method, &decoder)
			callback(h.data, &params)
		},
	})
}

// Answers requests of the server. The handler returns a promise reference, which the connection releases after sending the
// answer; `params` stay valid until then. `token` is cancelled when the server does not need the answer any more. The first
// handler of a method wins. Dispose the result before the connection is destroyed.
connection_on_request :: proc(c: ^Connection, type: Request_Type($P, $R), data: rawptr, call: proc(data: rawptr, params: ^P, token: base.Cancellation_Token) -> ^base.Promise(R)) -> base.Disposable {
	return add_handler(c, Handler {
		method = type.method,
		data = data,
		call = rawptr(call),
		types = {rawptr(type.params_from_js), rawptr(type.result_to_js)},
		invoke = proc(h: ^Handler, c: ^Connection, message: ^base.Promise(^Message), value: base.Js_Value, id: Int_Or_String) {
			Answer :: struct {
				connection: ^Connection,
				request:    ^Incoming_Request,
				message:    ^base.Promise(^Message),
				result:     ^base.Promise(R),
				to_js:      proc(v: ^R, allocator: runtime.Allocator) -> base.Js_Value,
			}
			from_js := cast(proc(d: ^Decoder, v: base.Js_Value, out: ^P) -> bool)h.types.params_from_js
			callback := cast(proc(data: rawptr, params: ^P, token: base.Cancellation_Token) -> ^base.Promise(R))h.call
			allocator := message_allocator(message.value)
			decoder := Decoder{allocator = allocator}
			params := new(P, allocator)
			if !from_js(&decoder, value, params) {
				text := fmt.tprintf("Malformed parameters of '%s' (expected %s)", h.method, decoder.problem)
				connection_report(c, text)
				send_error(c, id, {int(Error_Codes.Invalid_Params), text, nil})
				return
			}
			report_dropped(c, h.method, &decoder)

			a := new(Answer, runtime.heap_allocator())
			a.connection = c
			a.request = new(Incoming_Request, runtime.heap_allocator())
			a.request^ = {id = id, source = base.cancellation_token_source_create()}
			a.message = base.promise_retain(message)
			a.to_js = cast(proc(v: ^R, allocator: runtime.Allocator) -> base.Js_Value)h.types.result_to_js
			append(&c.incoming, a.request)
			a.result = callback(h.data, params, base.cancellation_token_source_token(a.request.source))

			finish :: proc(a: ^Answer) {
				if !a.request.orphaned do for request, i in a.connection.incoming do if request == a.request {
					ordered_remove(&a.connection.incoming, i)
					break
				}
				base.cancellation_token_source_destroy(a.request.source)
				free(a.request, runtime.heap_allocator())
				base.promise_release(a.message)
				free(a, runtime.heap_allocator())
			}
			base.promise_then(a.result, a, proc(data: rawptr, value: R, err: base.Error) {
				answer := cast(^Answer)data
				defer finish(answer)
				if answer.request.orphaned do return
				if err != nil {
					code := error_code(err)
					if code == 0 do code = int(Lsp_Error_Codes.Request_Cancelled if base.is_cancellation_error(err) else Lsp_Error_Codes.Request_Failed)
					send_error(answer.connection, answer.request.id, {code, base.get_error_message(err), nil})
					return
				}
				result := value
				reply := message_allocator(answer.message.value)
				send_result(answer.connection, answer.request.id, answer.to_js(&result, reply), reply)
			}, proc(data: rawptr) {
				// The handler dropped its promise without settling it.
				answer := cast(^Answer)data
				if !answer.request.orphaned do send_error(answer.connection, answer.request.id, {int(Lsp_Error_Codes.Request_Failed), "No answer", nil})
				finish(answer)
			})
			base.promise_release(a.result)
		},
	})
}

@(private = "file")
send_result :: proc(c: ^Connection, id: Int_Or_String, result: base.Js_Value, allocator: runtime.Allocator) {
	root := envelope(allocator)
	id := id
	base.js_object_set(root, "id", int_or_string_to_js(&id, allocator))
	base.js_object_set(root, "result", result if result != nil else base.Js_Null{})
	send_message(c, root, allocator)
}

@(private = "file")
send_error :: proc(c: ^Connection, id: Int_Or_String, err: Response_Error) {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	allocator := runtime.arena_allocator(&arena)
	root := envelope(allocator)
	id := id
	base.js_object_set(root, "id", int_or_string_to_js(&id, allocator) if id != nil else base.Js_Null{})
	e := base.js_object_create(allocator)
	base.js_object_set(e, "code", base.Js_Value(f64(err.code)))
	base.js_object_set(e, "message", base.Js_Value(err.message))
	if err.data != nil do base.js_object_set(e, "data", err.data)
	base.js_object_set(root, "error", e)
	send_message(c, root, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Receiving

// Takes over the message.
connection_handle_message :: proc(c: ^Connection, message: ^Message) {
	holder := base.promise_resolved(message, message_destroy)
	defer base.promise_release(holder)
	if c.closed do return
	if c.trace != nil do c.trace(c.trace_data, .Received, message.root, "")
	if batch, is_batch := message.root.(^base.Js_Array); is_batch {
		for item in batch.items do dispatch(c, holder, item)
	} else {
		dispatch(c, holder, message.root)
	}
}

@(private = "file")
dispatch :: proc(c: ^Connection, message: ^base.Promise(^Message), value: base.Js_Value) {
	if c.closed do return
	root, is_object := value.(^base.Js_Object)
	if !is_object {
		connection_report(c, "The language server sent something that is not a JSON-RPC message")
		return
	}
	id: Int_Or_String
	decoder := Decoder{allocator = message_allocator(message.value)}
	id_value := base.js_object_get(root, "id")
	has_id := id_value != nil && int_or_string_from_js(&decoder, id_value, &id)

	method, is_call := base.js_object_get(root, "method").(string)
	if !is_call {
		handle_response(c, message, root, id)
		return
	}
	params := base.js_object_get(root, "params")
	if !has_id {
		switch method {
		case CANCEL_REQUEST.method: handle_cancel(c, &decoder, params)
		case PROGRESS.method: handle_progress(c, &decoder, params)
		case:
			// Copied, because a handler may add or remove handlers.
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			list := c.handlers[method]
			ids := make([]u64, len(list), context.temp_allocator)
			for h, i in list do ids[i] = h.id
			if len(ids) == 0 && !strings.has_prefix(method, "$/") {
				connection_report(c, fmt.tprintf("Unhandled notification '%s'", method))
			}
			for handler_id in ids {
				current := c.handlers[method] // an earlier handler may have changed the list
				for h in current do if h.id == handler_id {
					h.invoke(h, c, message, params, nil)
					break
				}
			}
		}
		return
	}
	if list := c.handlers[method]; len(list) > 0 {
		list[0].invoke(list[0], c, message, params, id)
	} else {
		send_error(c, id, {int(Error_Codes.Method_Not_Found), fmt.tprintf("Unhandled method %s", method), nil})
	}
}

@(private = "file")
handle_response :: proc(c: ^Connection, message: ^base.Promise(^Message), root: ^base.Js_Object, id: Int_Or_String) {
	err: Response_Error
	error_value, is_error := base.js_object_get(root, "error").(^base.Js_Object)
	if is_error {
		decoder := Decoder{allocator = message_allocator(message.value)}
		err.code = int(Error_Codes.Unknown_Error_Code)
		int_from_js(&decoder, base.js_object_get(error_value, "code"), &err.code)
		err.message = base.js_object_get(error_value, "message").(string) or_else "Unknown error"
		err.data = base.js_object_get(error_value, "data")
	}
	number, is_number := id.(int)
	request, is_pending := c.pending[number]
	switch {
	case !is_number:
		connection_report(c, fmt.tprintf("The language server reported an error: %s", err.message) if is_error else "The language server sent an answer without a valid id")
	case !is_pending:
		// Cancelled or timed out, unless the id was never used.
		if number <= 0 || number > c.last_id do connection_report(c, fmt.tprintf("The language server answered the unknown request %d", number))
	case is_error:
		finish_request(request, nil, nil, &err)
	case:
		result := base.js_object_get(root, "result")
		finish_request(request, result if result != nil else base.Js_Null{}, message, nil)
	}
}

@(private = "file")
handle_cancel :: proc(c: ^Connection, d: ^Decoder, value: base.Js_Value) {
	params: Cancel_Params
	if !CANCEL_REQUEST.params_from_js(d, value, &params) do return
	for request in c.incoming do if request.id == params.id {
		base.cancellation_token_source_cancel(request.source)
		return
	}
}

@(private)
connection_report :: proc(c: ^Connection, text: string) {
	if c.report != nil do c.report(c.report_data, text)
}

@(private = "file")
report_dropped :: proc(c: ^Connection, method: string, d: ^Decoder) {
	if d.problems > 0 do connection_report(c, fmt.tprintf("'%s': ignored %d malformed values (the first should be %s)", method, d.problems, d.problem))
}

// ---------------------------------------------------------------------------------------------------------------------
// Progress

@(private = "file")
delete_token :: proc(token: Int_Or_String, allocator: runtime.Allocator) {
	if s, ok := token.(string); ok do delete(s, allocator)
}

// A new token for the work_done_token or partial_result_token of a request. Borrowed until the subscription made with it is
// disposed or the connection is destroyed. The values of partial results have the type that the protocol names for the
// request; decode them with the `_from_js` procedures.
connection_create_progress :: proc(c: ^Connection, data: rawptr, call: proc(data: rawptr, value: base.Js_Value)) -> (token: Int_Or_String, subscription: base.Disposable) {
	c.last_progress += 1
	text := fmt.tprintf("hypercode-%d", c.last_progress)
	subscription = connection_on_progress(c, text, data, call)
	return c.progress[len(c.progress) - 1].token, subscription
}

// Listens to $/progress for a token that the server chose. The value is borrowed for the duration of the call. Dispose the
// result before the connection is destroyed.
connection_on_progress :: proc(c: ^Connection, token: Int_Or_String, data: rawptr, call: proc(data: rawptr, value: base.Js_Value)) -> base.Disposable {
	owned := token
	if s, ok := token.(string); ok do owned = strings.clone(s, c.allocator)
	c.last_handler_id += 1
	append(&c.progress, Progress_Handler{int(c.last_handler_id), owned, data, call})
	return base.Disposable{c, c.last_handler_id, proc(data: rawptr, id: u64) {
		connection := cast(^Connection)data
		for p, i in connection.progress do if p.id == int(id) {
			delete_token(p.token, connection.allocator)
			ordered_remove(&connection.progress, i)
			return
		}
	}}
}

@(private = "file")
handle_progress :: proc(c: ^Connection, d: ^Decoder, value: base.Js_Value) {
	params: Progress_Params
	if !PROGRESS.params_from_js(d, value, &params) do return
	for p in c.progress do if p.token == params.token {
		p.call(p.data, params.value)
		return
	}
}
