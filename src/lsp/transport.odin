// Written for Hypercode; takes the place of the transports in monaco-editor/monaco-lsp-client (MIT), which has no processes
// JSON-RPC messages over the stdio of a server process, framed with Content-Length headers. Framing and JSON parsing happen on
// the I/O thread of the process; the results are delivered on the main thread.
package lsp

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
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

Error_Output :: distinct string // from stderr, in arbitrary pieces; owned by the event
Protocol_Problem :: distinct string // something that is not a message arrived; owned by the event

Transport_Event :: union {
	^Message,
	Error_Output,
	Protocol_Problem,
	Process_Exit, // always the last event
}

transport_event_destroy :: proc(event: Transport_Event) {
	switch e in event {
	case ^Message: message_destroy(e)
	case Error_Output: delete(string(e), runtime.heap_allocator())
	case Protocol_Problem: delete(string(e), runtime.heap_allocator())
	case Process_Exit:
	}
}

// The I/O thread waits while the main thread is this far behind.
@(private = "file")
INBOX_LIMIT :: 64 << 20

Transport :: struct {
	process:     ^Process,
	refs:        int, // owner, process callbacks, posted delivery; atomic
	data:        rawptr,
	on_event:    proc(data: rawptr, event: Transport_Event), // main thread; takes over the event
	reader:      Frame_Reader, // I/O thread only

	// Guarded by `mutex`.
	mutex:       sync.Mutex,
	drained:     sync.Cond,
	inbox:       [dynamic]Transport_Event,
	inbox_bytes: int,
	closed:      bool,
}

// Starts the process; its callbacks in `options` are ignored. Owned by the caller. Main thread only.
transport_start :: proc(options: Process_Options, data: rawptr, on_event: proc(data: rawptr, event: Transport_Event)) -> (t: ^Transport, err: Process_Error) {
	heap := runtime.heap_allocator()
	t = new(Transport, heap)
	t.refs = 2
	t.data = data
	t.on_event = on_event
	t.inbox.allocator = heap
	frame_reader_init(&t.reader, heap)

	o := options
	o.data = t
	o.on_output = on_output
	o.on_error_output = proc(data: rawptr, bytes: []u8) {
		text := strings.clone(string(bytes), runtime.heap_allocator())
		transport_post(cast(^Transport)data, Error_Output(text), len(text))
	}
	o.on_exit = proc(data: rawptr, status: Process_Exit) {
		self := cast(^Transport)data
		transport_post(self, status, 0)
		transport_release(self)
	}
	t.process, err = process_spawn(o, heap)
	if err != .None {
		transport_release(t)
		transport_release(t)
		return nil, err
	}
	return
}

// Ends the process and drops everything that was not delivered. May be called from on_event. nil is allowed.
transport_destroy :: proc(t: ^Transport) {
	if t == nil do return
	sync.mutex_lock(&t.mutex)
	t.closed = true
	sync.cond_broadcast(&t.drained)
	sync.mutex_unlock(&t.mutex)
	t.on_event = nil
	process_destroy(t.process)
	t.process = nil
	transport_release(t)
}

// Queues a message. False once the server cannot receive any more.
transport_send :: proc(t: ^Transport, json: string) -> bool {
	header_buffer: [64]u8
	header := fmt.bprintf(header_buffer[:], "Content-Length: %d\r\n\r\n", len(json))
	return process_write(t.process, transmute([]u8)header, transmute([]u8)json)
}

@(private = "file")
transport_release :: proc(t: ^Transport) {
	if sync.atomic_sub(&t.refs, 1) != 1 do return
	for event in t.inbox do transport_event_destroy(event)
	delete(t.inbox)
	frame_reader_destroy(&t.reader)
	free(t, runtime.heap_allocator())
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
			if self.on_event != nil do self.on_event(self.data, event)
			else do transport_event_destroy(event)
		}
	})
}
