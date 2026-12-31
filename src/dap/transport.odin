// Written for Hypercode after src/lsp/transport.odin; behaviour follows vscode/src/vs/workbench/contrib/debug/node/debugAdapter.ts (MIT)
// Messages between the editor and a debug adapter, framed with Content-Length headers: over the stdio of a process, or over a TCP or
// Unix socket of a server that may be started first. Framing and JSON parsing happen on an I/O thread; the results are delivered on
// the main thread.
package dap

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "hc:base"

// One parsed JSON text. Everything decoded from it may live in its arena.
Message :: struct {
	arena: runtime.Arena,
	root:  base.Js_Value,
	size:  int, // bytes of JSON
}

message_destroy :: proc(m: ^Message) {
	if m == nil do return
	runtime.arena_destroy(&m.arena)
	free(m, runtime.heap_allocator())
}

message_allocator :: proc(m: ^Message) -> runtime.Allocator {
	return runtime.arena_allocator(&m.arena)
}

// Strict JSON. Returns nil for malformed text. Callable from any thread; the caller owns the message.
message_parse :: proc(text: string) -> ^Message {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	context.allocator = runtime.heap_allocator()
	m := new(Message)
	m.arena.backing_allocator = runtime.heap_allocator()
	m.arena.minimum_block_size = uint(clamp(2 * len(text), 4 << 10, 4 << 20))
	m.size = len(text)
	errors: [dynamic]base.Json_Parse_Error
	defer delete(errors)
	m.root = base.json_parse(text, &errors, base.Json_Parse_Options{disallow_comments = true}, message_allocator(m))
	if len(errors) > 0 || m.root == nil {
		message_destroy(m)
		return nil
	}
	return m
}

// ---------------------------------------------------------------------------------------------------------------------

@(private)
MAX_HEADER :: 64 << 10
@(private)
MAX_CONTENT :: 1 << 30

// Splits a byte stream into the contents of the messages.
Frame_Reader :: struct {
	buffer:         [dynamic]u8,
	start:          int, // buffer[start:] is not consumed yet
	scanned:        int, // no line feed in buffer[start:scanned]
	content_length: int, // of the headers read so far, -1 = no such header
	in_content:     bool,
}

frame_reader_init :: proc(r: ^Frame_Reader, allocator := context.allocator) {
	r^ = {content_length = -1}
	r.buffer.allocator = allocator
}

frame_reader_destroy :: proc(r: ^Frame_Reader) {
	delete(r.buffer)
}

frame_reader_push :: proc(r: ^Frame_Reader, bytes: []u8) {
	if r.start > 0 {
		remaining := copy(r.buffer[:], r.buffer[r.start:])
		resize(&r.buffer, remaining)
		r.scanned -= r.start
		r.start = 0
	}
	append(&r.buffer, ..bytes)
}

Frame :: struct {
	content: string, // of a message
	garbage: string, // a line that is not a header, for example a log message printed to stdout by mistake
}

// The strings are borrowed until the next frame_reader_push. Call again until ok is false.
frame_reader_next :: proc(r: ^Frame_Reader) -> (frame: Frame, ok: bool) {
	for {
		if r.in_content {
			if len(r.buffer) - r.start < r.content_length do return
			frame.content = string(r.buffer[r.start:][:r.content_length])
			r.start += r.content_length
			r.scanned = r.start
			r.in_content = false
			r.content_length = -1
			return frame, true
		}

		end := max(r.scanned, r.start)
		for end < len(r.buffer) && r.buffer[end] != '\n' do end += 1
		r.scanned = end
		if end == len(r.buffer) {
			if end - r.start <= MAX_HEADER do return
			end -= 1 // cut the endless line here
		}
		raw := string(r.buffer[r.start:end + 1])
		r.start = end + 1
		r.scanned = r.start

		line := strings.trim_right(raw, "\r\n")
		if line == "" {
			r.in_content = r.content_length >= 0 // otherwise a stray empty line
			continue
		}
		colon := strings.index_byte(line, ':')
		name := strings.trim_space(line[:max(colon, 0)])
		switch {
		case strings.equal_fold(name, "Content-Length"):
			if length, is_number := strconv.parse_int(strings.trim_space(line[colon + 1:]), 10); is_number && length >= 0 && length <= MAX_CONTENT {
				r.content_length = length
				continue
			}
		case strings.equal_fold(name, "Content-Type"):
			continue // the only legal charset is UTF-8
		}
		return Frame{garbage = line}, true
	}
}

// ---------------------------------------------------------------------------------------------------------------------

// Where the adapter listens. Strings are copied.
Tcp_Endpoint :: struct {
	host: string, // "" = 127.0.0.1
	port: int, // 0 = the started program prints it, as in "DAP server listening at: 127.0.0.1:52731"
}
Unix_Endpoint :: struct {
	path: string,
}
Endpoint :: union { // nil = the stdio of the process
	Tcp_Endpoint,
	Unix_Endpoint,
}

Transport_Options :: struct {
	process:         Maybe(Process_Options), // nil = the server already runs. The callbacks are ignored
	endpoint:        Endpoint,
	connect_time_ms: f64, // how long to try to connect; 0 = 10 seconds
}

Error_Output :: distinct string // from stderr, in arbitrary pieces; owned by the event
Server_Output :: distinct string // from stdout of a process that talks through a socket; owned by the event
Protocol_Problem :: distinct string // something that is not a message arrived; owned by the event
Transport_Connected :: struct {} // only for sockets. Messages that were sent before are queued

Transport_Closed :: struct {
	has_process: bool,
	status:      Process_Exit, // of the process
	connect_failed: bool, // no connection within the time limit
}

Transport_Event :: union {
	^Message,
	Error_Output,
	Server_Output,
	Protocol_Problem,
	Transport_Connected,
	Transport_Closed, // always the last event
}

transport_event_destroy :: proc(event: Transport_Event) {
	switch e in event {
	case ^Message: message_destroy(e)
	case Error_Output: delete(string(e), runtime.heap_allocator())
	case Server_Output: delete(string(e), runtime.heap_allocator())
	case Protocol_Problem: delete(string(e), runtime.heap_allocator())
	case Transport_Connected, Transport_Closed:
	}
}

// The I/O thread waits while the main thread is this far behind.
@(private = "file")
INBOX_LIMIT :: 64 << 20
@(private)
MAX_PORT_LINE :: 4 << 10

Transport :: struct {
	process:     ^Process, // set and cleared on the main thread under `mutex`
	socket:      ^Socket, // the same
	refs:        int, // owner, process callbacks, socket callbacks, posted delivery; atomic
	data:        rawptr,
	on_event:    proc(data: rawptr, event: Transport_Event), // main thread; takes over the event
	reader:      Frame_Reader, // the I/O thread that receives messages
	line:        [dynamic]u8, // the I/O thread of the process: the start of a line that may name the port
	finds_port:  bool,

	// Guarded by `mutex`.
	mutex:       sync.Mutex,
	drained:     sync.Cond,
	inbox:       [dynamic]Transport_Event,
	inbox_bytes: int,
	closed:      bool,
	open_ends:   int, // the process and the socket, while they live
	final:       Transport_Closed,
	host:        string, // owned
	port:        int,
}

// Starts the process, if there is one, and connects in the background. Owned by the caller. Main thread only.
transport_start :: proc(options: Transport_Options, data: rawptr, on_event: proc(data: rawptr, event: Transport_Event)) -> (t: ^Transport, err: Process_Error) {
	heap := runtime.heap_allocator()
	process_options, has_process := options.process.?
	assert(has_process || options.endpoint != nil, "A transport needs a process or an endpoint")
	t = new(Transport, heap)
	t.refs = 1
	t.data = data
	t.on_event = on_event
	t.inbox.allocator = heap
	t.line.allocator = heap
	t.final.has_process = has_process
	frame_reader_init(&t.reader, heap)
	if tcp, is_tcp := options.endpoint.(Tcp_Endpoint); is_tcp {
		t.host = strings.clone(tcp.host if tcp.host != "" else "127.0.0.1", heap)
		t.port = tcp.port
		t.finds_port = tcp.port == 0
	}
	// Both ends are counted before a thread can report that one has finished.
	if has_process do t.open_ends += 1
	if options.endpoint != nil do t.open_ends += 1

	if has_process {
		o := process_options
		o.data = t
		o.keep_without_output = options.endpoint != nil
		o.on_output = on_output if options.endpoint == nil else on_server_output
		o.on_error_output = proc(data: rawptr, bytes: []u8) {
			t := cast(^Transport)data
			if t.finds_port do find_port(t, bytes)
			transport_post(t, Error_Output(strings.clone(string(bytes), runtime.heap_allocator())), len(bytes))
		}
		o.on_exit = proc(data: rawptr, status: Process_Exit) {
			self := cast(^Transport)data
			sync.mutex_lock(&self.mutex)
			self.final.status = status
			if self.socket != nil do socket_finish(self.socket)
			sync.mutex_unlock(&self.mutex)
			end_closed(self)
			transport_release(self)
		}
		sync.atomic_add(&t.refs, 1)
		sync.mutex_lock(&t.mutex)
		t.process, err = process_spawn(o, heap)
		sync.mutex_unlock(&t.mutex)
		if err != .None {
			sync.atomic_sub(&t.refs, 1)
			transport_release(t)
			return nil, err
		}
	}
	if options.endpoint != nil {
		sync.atomic_add(&t.refs, 1)
		s := Socket_Options {
			endpoint     = options.endpoint,
			time_limit   = time.Duration((options.connect_time_ms if options.connect_time_ms > 0 else 10_000) * f64(time.Millisecond)),
			data         = t,
			on_connected = proc(data: rawptr) {transport_post(cast(^Transport)data, Transport_Connected{}, 0)},
			on_input     = on_output,
			on_closed    = proc(data: rawptr, never_connected: bool) {
				self := cast(^Transport)data
				sync.mutex_lock(&self.mutex)
				self.final.connect_failed = never_connected
				// The server serves only this editor. It may need a moment to end what it debugs.
				if self.process != nil do process_terminate(self.process)
				sync.mutex_unlock(&self.mutex)
				end_closed(self)
				transport_release(self)
			},
		}
		if tcp, is_tcp := options.endpoint.(Tcp_Endpoint); is_tcp do s.endpoint = Tcp_Endpoint{t.host, tcp.port}
		sync.mutex_lock(&t.mutex)
		t.socket = socket_start(s, heap)
		// The program may have printed its port already.
		if tcp, is_tcp := options.endpoint.(Tcp_Endpoint); is_tcp && tcp.port == 0 && t.port != 0 && t.socket != nil do socket_set_port(t.socket, t.port)
		failed := t.socket == nil
		sync.mutex_unlock(&t.mutex)
		if failed {
			sync.atomic_sub(&t.refs, 1)
			transport_destroy(t)
			return nil, .Thread_Failed
		}
	}
	return
}

// Ends the process and the connection and drops everything that was not delivered. May be called from on_event. nil is allowed.
transport_destroy :: proc(t: ^Transport) {
	if t == nil do return
	sync.mutex_lock(&t.mutex)
	t.closed = true
	process, socket := t.process, t.socket
	t.process, t.socket = nil, nil
	sync.cond_broadcast(&t.drained)
	sync.mutex_unlock(&t.mutex)
	t.on_event = nil
	socket_destroy(socket)
	process_destroy(process)
	transport_release(t)
}

// Queues a message. False once the adapter cannot receive any more.
transport_send :: proc(t: ^Transport, json: string) -> bool {
	header_buffer: [64]u8
	header := transmute([]u8)fmt.bprintf(header_buffer[:], "Content-Length: %d\r\n\r\n", len(json))
	if t.socket != nil do return socket_write(t.socket, header, transmute([]u8)json)
	return t.process != nil && process_write(t.process, header, transmute([]u8)json)
}

// 0 = no process, or it has ended.
transport_process_id :: proc(t: ^Transport) -> int {return process_id(t.process) if t.process != nil else 0}

// Where other sessions can reach the same server; ok is false for stdio and while the port is unknown. The host is borrowed.
transport_tcp_endpoint :: proc(t: ^Transport) -> (endpoint: Tcp_Endpoint, ok: bool) {
	if t.host == "" do return
	sync.mutex_lock(&t.mutex)
	defer sync.mutex_unlock(&t.mutex)
	return {t.host, t.port}, t.port != 0
}

@(private = "file")
transport_release :: proc(t: ^Transport) {
	if sync.atomic_sub(&t.refs, 1) != 1 do return
	for event in t.inbox do transport_event_destroy(event)
	delete(t.inbox)
	delete(t.line)
	delete(t.host, runtime.heap_allocator())
	frame_reader_destroy(&t.reader)
	free(t, runtime.heap_allocator())
}

@(private = "file")
end_closed :: proc(t: ^Transport) {
	sync.mutex_lock(&t.mutex)
	t.open_ends -= 1
	last, final := t.open_ends == 0, t.final
	sync.mutex_unlock(&t.mutex)
	if last do transport_post(t, final, 0)
}

@(private = "file")
on_output :: proc(data: rawptr, bytes: []u8) {
	t := cast(^Transport)data
	frame_reader_push(&t.reader, bytes)
	for frame in frame_reader_next(&t.reader) {
		if frame.garbage != "" {
			transport_post(t, problem("Not a message header: ", frame.garbage), 0)
		} else if message := message_parse(frame.content); message != nil {
			transport_post(t, message, message.size)
		} else {
			transport_post(t, problem("Malformed JSON: ", frame.content), 0)
		}
	}

	problem :: proc(prefix, text: string) -> Protocol_Problem {
		EXCERPT :: 500
		return Protocol_Problem(strings.concatenate({prefix, text[:min(len(text), EXCERPT)]}, runtime.heap_allocator()))
	}
}

@(private = "file")
on_server_output :: proc(data: rawptr, bytes: []u8) {
	t := cast(^Transport)data
	if t.finds_port do find_port(t, bytes)
	transport_post(t, Server_Output(strings.clone(string(bytes), runtime.heap_allocator())), len(bytes))
}

// Looks for the first line like "Debug server listening at ::1:8123".
@(private = "file")
find_port :: proc(t: ^Transport, bytes: []u8) {
	for b in bytes {
		if b != '\n' {
			if len(t.line) < MAX_PORT_LINE do append(&t.line, b)
			continue
		}
		line := strings.trim_space(string(t.line[:]))
		clear(&t.line)
		if !strings.contains(line, "listening") do continue
		digits := len(line)
		for digits > 0 && line[digits - 1] >= '0' && line[digits - 1] <= '9' do digits -= 1
		if digits == 0 || line[digits - 1] != ':' && line[digits - 1] != ' ' do continue
		port := strconv.parse_int(line[digits:], 10) or_continue
		if port <= 0 || port > 65535 do continue
		t.finds_port = false
		sync.mutex_lock(&t.mutex)
		t.port = port
		if t.socket != nil do socket_set_port(t.socket, port)
		sync.mutex_unlock(&t.mutex)
		return
	}
}

// Any thread.
@(private = "file")
transport_post :: proc(t: ^Transport, event: Transport_Event, size: int) {
	sync.mutex_lock(&t.mutex)
	for t.inbox_bytes > INBOX_LIMIT && !t.closed do sync.cond_wait(&t.drained, &t.mutex)
	if t.closed {
		sync.mutex_unlock(&t.mutex)
		transport_event_destroy(event)
		return
	}
	first := len(t.inbox) == 0
	append(&t.inbox, event)
	t.inbox_bytes += size
	sync.mutex_unlock(&t.mutex)
	if !first do return // a delivery is already posted

	sync.atomic_add(&t.refs, 1)
	base.main_queue_post(t, proc(data: rawptr) {
		self := cast(^Transport)data
		defer transport_release(self)
		sync.mutex_lock(&self.mutex)
		events := self.inbox
		self.inbox = {}
		self.inbox.allocator = events.allocator
		self.inbox_bytes = 0
		sync.cond_broadcast(&self.drained)
		sync.mutex_unlock(&self.mutex)
		defer delete(events)
		for event in events {
			if self.on_event == nil {
				transport_event_destroy(event)
				continue
			}
			self.on_event(self.data, event)
			// Promise callbacks of this message come before the next message, as upstream guarantees.
			base.run_microtasks()
		}
	})
}
