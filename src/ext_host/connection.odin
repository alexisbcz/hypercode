// Ported from vscode/src/vs/base/parts/ipc/common/ipc.net.ts (MIT)
// The editor's end of the socket to the extension host: frames, acknowledgements, and one I/O thread. The listening socket is made
// before Node starts; Node connects to it. Every message arrives on the main thread, in order.
//
// A frame is: type (u8), id (u32), acknowledged id (u32), length (u32), all big endian, then the data. The host keeps every message
// until it is acknowledged, so this side must acknowledge even though nothing is ever sent twice over a local socket.
package ext_host

import "base:runtime"
import "core:encoding/endian"
import "core:sync"
import "core:time"
import "hc:base"

@(private)
Frame_Type :: enum u8 {
	None = 0,
	Regular = 1,
	Control = 2,
	Ack = 3,
	Disconnect = 5,
	Replay_Request = 6,
	Pause = 7,
	Resume = 8,
	Keep_Alive = 9,
}

@(private)
FRAME_HEADER :: 13
@(private)
ACKNOWLEDGE_TIME :: 2 * time.Second
@(private)
MAX_FRAME :: 1 << 30
// How long messages may keep the main thread before input and drawing get their turn.
@(private)
DELIVERY_BUDGET :: 8 * time.Millisecond

// Everything that crosses threads comes from this one.
@(private)
heap :: proc() -> runtime.Allocator {
	return runtime.heap_allocator()
}

Connection :: struct {
	using _os:    Os_Socket,
	path:         string, // of the socket, for the environment of the host
	refs:         int, // owner, I/O thread, posted delivery; atomic

	// Main thread. nil after connection_destroy.
	data:         rawptr,
	on_message:   proc(data: rawptr, message: []u8), // borrowed
	on_close:     proc(data: rawptr), // once; the host closed its end or sent nonsense
	close_told:   bool,

	// Guarded by `mutex`.
	mutex:        sync.Mutex,
	output:       [dynamic]u8, // output[output_start:] is not sent yet
	output_start: int,
	inbox:        [dynamic][]u8,
	posted:       bool,
	paused:       bool,
	quit:         bool,
	closed:       bool,
	expected_pid: int, // only this process may connect
	last_out:     u32,
	last_in:      u32,
	last_ack:     u32, // the newest id that the host knows we have
	ack_since:    time.Tick, // when the oldest message without an answer came

	// I/O thread.
	partial:      [dynamic]u8,
}

// Makes the socket and listens. nil = it could not be made.
@(private)
connection_create :: proc(data: rawptr, on_message: proc(data: rawptr, message: []u8), on_close: proc(data: rawptr)) -> ^Connection {
	c := new(Connection, heap())
	c.refs = 1
	c.data, c.on_message, c.on_close = data, on_message, on_close
	c.output.allocator, c.inbox.allocator, c.partial.allocator = heap(), heap(), heap()
	if !os_socket_listen(c) {
		connection_release(c)
		return nil
	}
	return c
}

// `pid` is the process that may connect.
@(private)
connection_start :: proc(c: ^Connection, pid: int) -> bool {
	c.expected_pid = pid
	sync.atomic_add(&c.refs, 1)
	if os_socket_start(c) do return true
	connection_release(c)
	return false
}

// Queued messages are still sent. No callback comes after this. nil is allowed.
@(private)
connection_destroy :: proc(c: ^Connection) {
	if c == nil do return
	c.data, c.on_message, c.on_close = nil, nil, nil
	sync.mutex_lock(&c.mutex)
	c.quit = true
	sync.mutex_unlock(&c.mutex)
	os_socket_wake(c)
	connection_release(c)
}

@(private)
connection_release :: proc(c: ^Connection) {
	if sync.atomic_sub(&c.refs, 1) != 1 do return
	os_socket_destroy(c)
	delete(c.output)
	for message in c.inbox do delete(message, heap())
	delete(c.inbox)
	delete(c.partial)
	delete(c.path, heap())
	free(c, heap())
}

@(private = "file")
write_header :: proc(c: ^Connection, type: Frame_Type, id: u32, length: int) {
	header: [FRAME_HEADER]u8
	header[0] = u8(type)
	endian.put_u32(header[1:], .Big, id)
	endian.put_u32(header[5:], .Big, c.last_in)
	endian.put_u32(header[9:], .Big, u32(length))
	append(&c.output, ..header[:])
	c.last_ack = c.last_in
}

// One message made of several pieces, which are copied.
@(private)
connection_send :: proc(c: ^Connection, pieces: ..[]u8) {
	length := 0
	for piece in pieces do length += len(piece)
	sync.mutex_lock(&c.mutex)
	if !c.closed {
		c.last_out += 1
		write_header(c, .Regular, c.last_out, length)
		for piece in pieces do append(&c.output, ..piece)
	}
	sync.mutex_unlock(&c.mutex)
	os_socket_wake(c)
}

// ---------------------------------------------------------------------------------------------------------------------
// Called by the I/O thread

// Milliseconds until an acknowledgement is due, -1 = none. Writes the acknowledgement when it is.
@(private)
connection_acknowledge :: proc(c: ^Connection) -> int {
	sync.mutex_guard(&c.mutex)
	if c.last_in == c.last_ack do return -1
	remaining := ACKNOWLEDGE_TIME - time.tick_since(c.ack_since)
	if remaining > 0 do return int(remaining / time.Millisecond) + 1
	write_header(c, .Ack, 0, 0)
	return -1
}

// False = the peer does not speak the protocol.
@(private)
connection_accept_bytes :: proc(c: ^Connection, bytes: []u8) -> bool {
	append(&c.partial, ..bytes)
	rest := c.partial[:]
	post := false
	defer if post do base.main_queue_post(c, deliver)
	for len(rest) >= FRAME_HEADER {
		type := Frame_Type(rest[0])
		id, _ := endian.get_u32(rest[1:], .Big)
		size, _ := endian.get_u32(rest[9:], .Big)
		if size > MAX_FRAME do return false
		total := FRAME_HEADER + int(size)
		if len(rest) < total {
			reserve(&c.partial, total) // `rest` is not used after this
			break
		}
		body := rest[FRAME_HEADER:total]
		rest = rest[total:]
		#partial switch type {
		case .Regular:
			message := make([]u8, len(body), heap())
			copy(message, body)
			sync.mutex_lock(&c.mutex)
			if id != c.last_in + 1 {
				sync.mutex_unlock(&c.mutex)
				delete(message, heap())
				return false
			}
			if c.last_in == c.last_ack do c.ack_since = time.tick_now()
			c.last_in = id
			append(&c.inbox, message)
			if !c.posted {
				c.posted, post = true, true
				sync.atomic_add(&c.refs, 1)
			}
			sync.mutex_unlock(&c.mutex)
		case .Pause, .Resume:
			sync.mutex_lock(&c.mutex)
			c.paused = type == .Pause
			sync.mutex_unlock(&c.mutex)
		case .None, .Control, .Ack, .Disconnect, .Replay_Request, .Keep_Alive: // nothing to do on a local socket
		case:
			return false
		}
	}
	used := 0
	if len(rest) < len(c.partial) do used = len(c.partial) - len(rest)
	if used > 0 {
		copy(c.partial[:], c.partial[used:])
		resize(&c.partial, len(c.partial) - used)
	}
	return true
}

@(private)
connection_closed :: proc(c: ^Connection) {
	sync.mutex_lock(&c.mutex)
	c.closed = true
	post := !c.posted
	if post {
		c.posted = true
		sync.atomic_add(&c.refs, 1)
	}
	sync.mutex_unlock(&c.mutex)
	if post do base.main_queue_post(c, deliver)
}

// ---------------------------------------------------------------------------------------------------------------------

// Main thread. Owns the reference that was taken when it was posted.
@(private = "file")
deliver :: proc(data: rawptr) {
	c := (^Connection)(data)
	start := time.tick_now()
	for {
		sync.mutex_lock(&c.mutex)
		batch := c.inbox
		c.inbox = make([dynamic][]u8, heap())
		closed := c.closed
		if len(batch) == 0 do c.posted = false
		sync.mutex_unlock(&c.mutex)
		if len(batch) == 0 {
			delete(batch)
			if closed && !c.close_told && c.on_close != nil {
				c.close_told = true
				c.on_close(c.data)
			}
			connection_release(c)
			return
		}
		done := 0
		for message in batch {
			if c.on_message != nil do c.on_message(c.data, message)
			delete(message, heap())
			done += 1
			if time.tick_since(start) > DELIVERY_BUDGET do break
		}
		if done < len(batch) {
			// What is left goes back to the front
			sync.mutex_lock(&c.mutex)
			later := c.inbox
			c.inbox = make([dynamic][]u8, 0, len(batch) - done + len(later), heap())
			append(&c.inbox, ..batch[done:])
			append(&c.inbox, ..later[:])
			sync.mutex_unlock(&c.mutex)
			delete(later)
		}
		delete(batch)
		if time.tick_since(start) > DELIVERY_BUDGET {
			base.main_queue_post(c, deliver) // keeps `posted` and the reference
			return
		}
	}
}
