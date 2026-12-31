// Ported from vscode/src/vs/workbench/services/extensions/common/rpcProtocol.ts (MIT)
// Calls in both directions between the actors of the editor (Main_*) and those of the extension host (Ext_*).
//
// Main thread only. A method of an actor gets a ^Call, whose arguments are valid until it returns. It answers with reply_*, or takes
// `call_defer` and answers later with the Reply it got. A method that does neither answers `undefined`. A call to an actor or a method
// that does not exist is answered with an error, so the extension never waits for nothing.
package ext_host

import "core:fmt"
import "core:strings"
import "core:time"
import "hc:base"

Method :: struct {
	name: string, // "$registerCommand"
	run:  proc(data: rawptr, call: ^Call),
}

Call :: struct {
	args:          []Rpc_Value, // borrowed; use call_arg, which allows for missing ones
	token:         base.Cancellation_Token, // nil when the caller cannot cancel; valid until the answer
	actor:         Actor,
	method:        string,
	reply:         Reply, // private: use call_defer
	answered:      bool,
}

// A pending answer. It stays harmless when the host is gone or when it is used twice.
Reply :: distinct u64

Responsive_State :: enum u8 {
	Responsive,
	Unresponsive,
}

Rpc :: struct {
	connection:             ^Connection, // borrowed; nil once disposed
	actors:                 [Actor]Registered,
	last_id:                u32,
	replies:                map[u32]^Pending_Reply, // calls from here that have no answer
	incoming:               map[u32]Reply, // calls from the host that have no answer
	state:                  Responsive_State,
	unacknowledged:         int,
	unresponsive_at:        time.Tick,
	check:                  base.Timer,
	on_did_change_state:    base.Emitter(Responsive_State),
	log:                    proc(data: rawptr, text: string), // problems of the protocol and failed notifications; optional
	log_data:               rawptr,
	trace:                  bool, // log every message
}

@(private)
Registered :: struct {
	data:    rawptr,
	methods: []Method,
}

@(private)
Pending_Reply :: struct {
	rpc:      ^Rpc,
	id:       u32,
	promise:  ^base.Promise(Rpc_Value), // nil: only failures matter
	what:     string, // owned; for the message of a failed notification
	listener: base.Disposable,
}

@(private = "file")
Open_Call :: struct {
	rpc:    ^Rpc,
	id:     u32,
	source: ^base.Cancellation_Token_Source,
	what:   string, // owned
}

@(private = "file")
open_calls: map[Reply]Open_Call
@(private = "file")
last_reply: Reply

@(private = "file")
UNRESPONSIVE_TIME :: 3 * time.Second

@(private)
rpc_create :: proc(connection: ^Connection) -> ^Rpc {
	r := new(Rpc, heap())
	r.connection = connection
	r.replies.allocator, r.incoming.allocator = heap(), heap()
	if open_calls.allocator.procedure == nil do open_calls.allocator = heap()
	return r
}

// Rejects what is pending with a cancellation and cancels the tokens of running calls.
@(private)
rpc_destroy :: proc(r: ^Rpc) {
	if r == nil do return
	r.connection = nil
	base.clear_timeout(r.check)
	replies, incoming := r.replies, r.incoming
	r.replies, r.incoming = {}, {}
	for _, p in replies {
		if p.promise != nil do base.promise_reject(p.promise, base.cancellation_error())
		pending_free(p)
	}
	delete(replies)
	for _, reply in incoming {
		open, ok := open_calls[reply]
		if !ok do continue
		delete_key(&open_calls, reply)
		base.cancellation_token_source_destroy(open.source, cancel = true)
		delete(open.what, heap())
	}
	delete(incoming)
	base.emitter_destroy(&r.on_did_change_state)
	free(r, heap())
}

// `methods` must live as long as the connection: a constant or a file-level variable.
rpc_set :: proc(r: ^Rpc, actor: Actor, data: rawptr, methods: []Method) {
	r.actors[actor] = {data, methods}
}

@(private = "file")
report :: proc(r: ^Rpc, format: string, args: ..any) {
	if r.log != nil do r.log(r.log_data, fmt.tprintf(format, ..args))
}

// ---------------------------------------------------------------------------------------------------------------------
// Calls to the host

// The answer. Values are borrowed from the promise: copy what must live longer. The caller releases the promise. Arguments are only
// read during this call. When the host is gone the promise is rejected with a cancellation.
rpc_call :: proc(r: ^Rpc, actor: Actor, method: string, args: ..Rpc_Value, token: base.Cancellation_Token = nil) -> ^base.Promise(Rpc_Value) {
	promise := base.promise_create(Rpc_Value, rpc_value_destroy)
	if r == nil || r.connection == nil || base.cancellation_token_is_cancellation_requested(token) {
		base.promise_reject(promise, base.cancellation_error())
		return promise
	}
	send_request(r, actor, method, args, token, base.promise_retain(promise))
	return promise
}

// A call whose answer nobody needs; a failure goes to the log.
rpc_notify :: proc(r: ^Rpc, actor: Actor, method: string, args: ..Rpc_Value) {
	if r == nil || r.connection == nil do return
	send_request(r, actor, method, args, nil, nil)
}

@(private = "file")
send_request :: proc(r: ^Rpc, actor: Actor, method: string, args: []Rpc_Value, token: base.Cancellation_Token, promise: ^base.Promise(Rpc_Value)) {
	assert(len(args) < 256 && len(method) < 256)
	r.last_id += 1
	p := new(Pending_Reply, heap())
	p^ = {rpc = r, id = r.last_id, promise = promise}
	p.what = strings.concatenate({actor_names[actor], ".", method}, heap())
	r.replies[p.id] = p
	if token != nil do p.listener = base.cancellation_token_on_cancellation_requested(token, p, proc(data: rawptr, _: struct{}) {
		p := (^Pending_Reply)(data)
		w := writer_start(.Cancel, p.id)
		send(p.rpc, &w)
	})

	mixed := false
	for arg in args do if arg.kind != .Json do mixed = true
	type: Message_Type = .Request_Mixed_Args if mixed else .Request_Json_Args
	if token != nil do type = Message_Type(u8(type) + 1)
	w := writer_start(type, p.id)
	write_u8(&w, u8(actor))
	write_u8(&w, u8(len(method)))
	append(&w.out, method)
	if mixed {
		write_args(&w, args)
	} else {
		all := base.js_array_create(context.temp_allocator)
		for arg in args do append(&all.items, arg.json)
		write_json(&w, all)
	}
	if r.trace do report(r, "-> %d %s.%s (%d bytes)", p.id, actor_names[actor], method, len(w.out))

	if r.unacknowledged == 0 do r.unresponsive_at = time.tick_add(time.tick_now(), UNRESPONSIVE_TIME)
	r.unacknowledged += 1
	if r.check == 0 do r.check = base.set_timeout(1000, r, check_unresponsive)
	send(r, &w)
}

@(private = "file")
pending_free :: proc(p: ^Pending_Reply) {
	base.dispose(&p.listener)
	if p.promise != nil do base.promise_release(p.promise)
	delete(p.what, heap())
	free(p, heap())
}

@(private = "file")
send :: proc(r: ^Rpc, w: ^Writer) {
	if r.connection != nil do connection_send(r.connection, w.out[:])
	delete(w.out)
}

@(private = "file")
check_unresponsive :: proc(data: rawptr) {
	r := (^Rpc)(data)
	r.check = 0
	if r.unacknowledged == 0 do return
	if time.tick_diff(time.tick_now(), r.unresponsive_at) <= 0 {
		set_state(r, .Unresponsive)
	} else {
		r.check = base.set_timeout(1000, r, check_unresponsive)
	}
}

@(private = "file")
set_state :: proc(r: ^Rpc, state: Responsive_State) {
	if r.state == state do return
	r.state = state
	base.fire(&r.on_did_change_state, state)
}

// ---------------------------------------------------------------------------------------------------------------------
// Answers

call_arg :: proc(call: ^Call, index: int) -> Rpc_Value {
	return call.args[index] if index < len(call.args) else {}
}

call_json :: proc(call: ^Call, index: int) -> base.Js_Value {
	return call_arg(call, index).json
}

call_text :: proc(call: ^Call, index: int) -> string {
	return call_json(call, index).(string) or_else ""
}

call_int :: proc(call: ^Call, index: int) -> int {
	return js_int(call_json(call, index))
}

call_bool :: proc(call: ^Call, index: int) -> bool {
	return call_json(call, index).(bool) or_else false
}

// The answer comes later. Whoever takes it must use it in every case.
call_defer :: proc(call: ^Call) -> Reply {
	call.answered = true
	return call.reply
}

call_reply :: proc(call: ^Call, value: Rpc_Value) {
	call.answered = true
	reply_value(call.reply, value)
}

call_error :: proc(call: ^Call, message: string, name := "Error") {
	call.answered = true
	reply_error(call.reply, message, name)
}

@(private = "file")
close_call :: proc(reply: Reply) -> (open: Open_Call, ok: bool) {
	open = open_calls[reply] or_return
	delete_key(&open_calls, reply)
	delete_key(&open.rpc.incoming, open.id)
	return open, true
}

@(private = "file")
finish_call :: proc(open: Open_Call) {
	base.cancellation_token_source_destroy(open.source)
	delete(open.what, heap())
}

// The value is borrowed.
reply_value :: proc(reply: Reply, value: Rpc_Value) {
	open, ok := close_call(reply)
	if !ok do return
	defer finish_call(open)
	w: Writer
	switch value.kind {
	case .Undefined:
		w = writer_start(.Reply_Ok_Empty, open.id)
	case .Json:
		w = writer_start(.Reply_Ok_Json, open.id)
		write_json(&w, value.json)
	case .Bytes:
		w = writer_start(.Reply_Ok_Bytes, open.id)
		write_bytes(&w, value.bytes)
	case .Json_With_Buffers:
		w = writer_start(.Reply_Ok_Json_With_Buffers, open.id)
		write_u32(&w, u32(len(value.buffers)))
		write_json(&w, value.json)
		for b in value.buffers do write_bytes(&w, b)
	}
	send(open.rpc, &w)
}

// `name` is the class of the error in the extension; "Canceled" for a cancellation.
reply_error :: proc(reply: Reply, message: string, name := "Error") {
	open, ok := close_call(reply)
	if !ok do return
	defer finish_call(open)
	w := writer_start(.Reply_Err_Error, open.id)
	write_json(&w, js_object({"$isError", true}, {"name", name}, {"message", message}, {"stack", fmt.tprintf("%s: %s\n    at %s (Hypercode)", name, message, open.what)}))
	send(open.rpc, &w)
}

reply_failure :: proc(reply: Reply, err: base.Error) {
	if base.is_cancellation_error(err) do reply_error(reply, base.CANCELED_NAME, base.CANCELED_NAME)
	else do reply_error(reply, base.get_error_message(err))
}

// ---------------------------------------------------------------------------------------------------------------------
// Messages from the host

// `r` may be destroyed by a method that it calls; nothing is read from it afterwards.
@(private)
rpc_receive :: proc(r: ^Rpc, message: []u8) {
	reader := Reader{bytes = message}
	type := Message_Type(read_u8(&reader))
	id := read_u32(&reader)
	switch type {
	case .Request_Json_Args, .Request_Json_Args_With_Cancellation, .Request_Mixed_Args, .Request_Mixed_Args_With_Cancellation:
		receive_request(r, &reader, type, id)
		return
	case .Acknowledged:
		r.unresponsive_at = time.tick_add(time.tick_now(), UNRESPONSIVE_TIME)
		r.unacknowledged = max(0, r.unacknowledged - 1)
		if r.unacknowledged == 0 {
			base.clear_timeout(r.check)
			r.check = 0
		}
		set_state(r, .Responsive)
		return
	case .Cancel:
		if open, ok := open_calls[r.incoming[id]]; ok do base.cancellation_token_source_cancel(open.source)
		return
	case .Reply_Ok_Empty, .Reply_Ok_Bytes, .Reply_Ok_Json, .Reply_Ok_Json_With_Buffers, .Reply_Err_Error, .Reply_Err_Empty:
	case:
		report(r, "unknown message type %d from the extension host", int(type))
		return
	}

	p, found := r.replies[id]
	if !found do return
	delete_key(&r.replies, id)
	defer pending_free(p)
	#partial switch type {
	case .Reply_Err_Error, .Reply_Err_Empty:
		err: base.Js_Value
		if type == .Reply_Err_Error do err = read_json(&reader)
		defer base.js_value_destroy(err, heap())
		text := js_text(err, "message")
		if s, ok := err.(string); ok do text = s
		cancelled := js_text(err, "name") == base.CANCELED_NAME && text == base.CANCELED_NAME
		if text == "" do text = "Unknown error in the extension host"
		if p.promise != nil {
			base.promise_reject(p.promise, base.cancellation_error() if cancelled else base.error_create(text, code = js_text(err, "code")))
		} else if !cancelled {
			stack := js_text(err, "stack")
			report(r, "%s failed: %s", p.what, stack if stack != "" else text)
		}
		return
	}
	value: Rpc_Value
	#partial switch type {
	case .Reply_Ok_Bytes:
		value = rpc_bytes(clone_bytes(read_slice(&reader, int(read_u32(&reader))), heap()))
	case .Reply_Ok_Json:
		value = rpc_json(read_json(&reader))
	case .Reply_Ok_Json_With_Buffers:
		count := int(read_u32(&reader))
		value = {kind = .Json_With_Buffers, json = read_json(&reader)}
		value.buffers = read_buffers(&reader, count)
	}
	if reader.failed {
		rpc_value_destroy(value)
		report(r, "the answer to %s cannot be read", p.what)
		if p.promise != nil do base.promise_reject(p.promise, base.error_create("The answer of the extension host cannot be read"))
	} else if p.promise != nil {
		base.promise_resolve(p.promise, value)
	} else {
		rpc_value_destroy(value)
	}
}

@(private = "file")
receive_request :: proc(r: ^Rpc, reader: ^Reader, type: Message_Type, id: u32) {
	number := read_u8(reader)
	method := string(read_slice(reader, int(read_u8(reader))))
	args: []Rpc_Value
	all: base.Js_Value // owns the arguments of the JSON form
	mixed := type == .Request_Mixed_Args || type == .Request_Mixed_Args_With_Cancellation
	if mixed {
		args = make([]Rpc_Value, int(read_u8(reader)), heap())
		for &arg in args do arg = read_arg(reader)
	} else {
		all = read_json(reader)
		items := js_items(all)
		args = make([]Rpc_Value, len(items), heap())
		for item, i in items do args[i] = rpc_json(item)
	}
	defer {
		if mixed do for arg in args do rpc_value_destroy(arg)
		base.js_value_destroy(all, heap())
		delete(args, heap())
	}

	actor := Actor(number) if int(number) < len(Actor) else .None
	cancellable := type == .Request_Json_Args_With_Cancellation || type == .Request_Mixed_Args_With_Cancellation
	last_reply += 1
	open := Open_Call{rpc = r, id = id, what = strings.concatenate({actor_names[actor], ".", method}, heap())}
	if cancellable do open.source = base.cancellation_token_source_create()
	open_calls[last_reply] = open
	r.incoming[id] = last_reply

	if r.trace do report(r, "<- %d %s", id, open.what)
	w := writer_start(.Acknowledged, id)
	send(r, &w)

	call := Call{args = args, actor = actor, method = method, reply = last_reply}
	if cancellable do call.token = base.cancellation_token_source_token(open.source)
	if reader.failed {
		call_error(&call, "The arguments cannot be read")
		return
	}
	registered := r.actors[actor]
	if registered.methods == nil {
		call_error(&call, fmt.tprintf("Unknown actor %s. Hypercode does not support this part of the VS Code API yet (%s).", actor_names[actor], method))
		return
	}
	for m in registered.methods do if m.name == method {
		m.run(registered.data, &call)
		if !call.answered do reply_value(call.reply, {})
		return
	}
	call_error(&call, fmt.tprintf("Unknown method %s on actor %s. Hypercode does not support it yet.", method, actor_names[actor]))
}
