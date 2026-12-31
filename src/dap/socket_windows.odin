// Written for Hypercode; behaviour follows the network adapters in vscode/src/vs/workbench/contrib/debug/node/debugAdapter.ts (MIT)
// Windows side of socket.odin: Winsock with overlapped reading and writing. The path of a Unix_Endpoint is the name of a pipe here, as in
// Node.
package dap

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "hc:base"

foreign import socket_ws2 "system:Ws2_32.lib"
@(private = "file", default_calling_convention = "system")
foreign socket_ws2 {
	GetAddrInfoW :: proc(host, service: win.wstring, hints: ^Address_Info, list: ^^Address_Info) -> i32 ---
	FreeAddrInfoW :: proc(list: ^Address_Info) ---
	@(link_name = "WSAEnumNetworkEvents")
	enum_network_events :: proc(socket: win.SOCKET, event: win.HANDLE, events: ^Network_Events) -> i32 ---
}

@(private = "file")
Address_Info :: struct { // ADDRINFOW
	flags, family, kind, protocol: i32,
	address_length:                uint,
	canonical_name:                win.wstring,
	address:                       rawptr,
	next:                          ^Address_Info,
}
#assert(size_of(Address_Info) == 48)

@(private = "file")
Network_Events :: struct { // WSANETWORKEVENTS
	events: i32,
	errors: [10]i32,
}
#assert(size_of(Network_Events) == 44)

@(private = "file")
RETRY_DELAY :: 50 * time.Millisecond

@(private)
Os_Socket :: struct {
	wake: win.HANDLE, // event
}

@(private)
os_socket_start :: proc(s: ^Socket) -> bool {
	s.wake = win.CreateEventW(nil, false, false, nil)
	if s.wake == nil do return false
	return thread.create_and_start_with_data(s, socket_thread, self_cleanup = true, name = "dap socket") != nil
}

@(private)
os_socket_wake :: proc(s: ^Socket) {
	win.SetEvent(s.wake)
}

@(private)
os_socket_destroy :: proc(s: ^Socket) {
	if s.wake != nil do win.CloseHandle(s.wake)
	s.wake = nil
}

@(private = "file")
Wanted :: struct {
	port:                        int,
	stop, has_output, finishing: bool,
}

@(private = "file")
state_of :: proc(s: ^Socket) -> Wanted {
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	return {s.port, s.abandoned, s.output_start < len(s.output), s.finishing}
}

@(private = "file")
milliseconds :: proc(d: time.Duration) -> int {return int(d / time.Millisecond) + 1}

// The connection; one of the two is set.
@(private = "file")
Link :: struct {
	socket: win.SOCKET,
	pipe:   win.HANDLE,
}

@(private = "file")
NO_SOCKET :: ~win.SOCKET(0)

@(private = "file")
socket_thread :: proc(data: rawptr) {
	s := cast(^Socket)data
	defer socket_release(s)
	library: win.WSADATA
	library_ok := win.WSAStartup(0x0202, &library) == 0
	defer if library_ok do win.WSACleanup()
	link := Link{socket = NO_SOCKET}
	connected := library_ok && connect(s, &link)
	if connected {
		s.options.on_connected(s.options.data)
		transfer(s, link)
	}
	sync.mutex_lock(&s.mutex)
	s.closed = true
	sync.mutex_unlock(&s.mutex)
	if link.socket != NO_SOCKET do win.closesocket(link.socket)
	if link.pipe != nil do win.CloseHandle(link.pipe)
	s.options.on_closed(s.options.data, !connected)
}

@(private = "file")
connect :: proc(s: ^Socket, link: ^Link) -> bool {
	deadline := time.tick_add(time.tick_now(), s.options.time_limit)
	for {
		now := state_of(s)
		remaining := time.tick_diff(time.tick_now(), deadline)
		if now.stop || now.finishing || remaining <= 0 do return false
		_, is_tcp := s.options.endpoint.(Tcp_Endpoint)
		if is_tcp && now.port == 0 {
			base.win_wait_any(milliseconds(remaining), s.wake)
			continue
		}
		if (connect_tcp(s, link, now.port, deadline) if is_tcp else connect_pipe(s, link)) do return true
		// Nobody listens yet.
		base.win_wait_any(milliseconds(min(RETRY_DELAY, remaining)), s.wake)
	}
}

@(private = "file")
connect_pipe :: proc(s: ^Socket, link: ^Link) -> bool {
	OVERLAPPED_IO :: 0x40000000
	IDENTIFICATION_ONLY :: 0x00100000 | 0x00010000 // the server must not act in the name of the user
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	name := base.win_native_path(s.host_or_path)
	if !strings.has_prefix(name, `\\.\pipe\`) && !strings.has_prefix(name, `\\?\pipe\`) do return false
	pipe := win.CreateFileW(base.win_path(name), win.GENERIC_READ | win.GENERIC_WRITE, 0, nil, win.OPEN_EXISTING, OVERLAPPED_IO | IDENTIFICATION_ONLY, nil)
	if pipe == win.INVALID_HANDLE_VALUE do return false
	link.pipe = pipe
	return true
}

@(private = "file")
connect_tcp :: proc(s: ^Socket, link: ^Link, port: int, deadline: time.Tick) -> bool {
	STREAM :: 1
	OVERLAPPED_NOT_INHERITED :: 0x01 | 0x80
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	hints := Address_Info{kind = STREAM}
	list: ^Address_Info
	host := win.utf8_to_wstring(s.host_or_path, context.temp_allocator)
	service := win.utf8_to_wstring(fmt.tprintf("%d", port), context.temp_allocator)
	if GetAddrInfoW(host, service, &hints, &list) != 0 do return false
	defer FreeAddrInfoW(list)
	for info := list; info != nil; info = info.next {
		socket := win.WSASocketW(info.family, info.kind, info.protocol, nil, 0, OVERLAPPED_NOT_INHERITED)
		if socket == NO_SOCKET do continue
		if finish_connect(s, socket, info, deadline) {
			link.socket = socket
			return true
		}
		win.closesocket(socket)
	}
	return false
}

@(private = "file")
finish_connect :: proc(s: ^Socket, socket: win.SOCKET, info: ^Address_Info, deadline: time.Tick) -> bool {
	CONNECT :: 0x10
	CONNECT_INDEX :: 4
	WOULD_BLOCK :: 10035
	event := win.CreateEventW(nil, true, false, nil)
	if event == nil do return false
	defer win.CloseHandle(event)
	// This also makes the socket non-blocking
	if win.WSAEventSelect(socket, win.WSAEVENT(event), CONNECT) != 0 do return false
	if win.connect(socket, cast(^win.SOCKADDR_STORAGE_LH)info.address, i32(info.address_length)) != 0 && win.WSAGetLastError() != WOULD_BLOCK do return false
	for {
		remaining := time.tick_diff(time.tick_now(), deadline)
		if now := state_of(s); now.stop || now.finishing || remaining <= 0 do return false
		base.win_wait_any(milliseconds(remaining), event, s.wake)
		if !base.win_is_signalled(event) do continue
		events: Network_Events
		if enum_network_events(socket, event, &events) != 0 do return false
		if events.events & CONNECT == 0 do continue
		if events.errors[CONNECT_INDEX] != 0 do return false
		return win.WSAEventSelect(socket, nil, 0) == 0
	}
}

@(private = "file")
transfer :: proc(s: ^Socket, link: Link) {
	LAST_WORDS :: 200 * time.Millisecond
	handle := link.pipe if link.pipe != nil else win.HANDLE(uintptr(link.socket))
	reader: base.Win_Reader
	writer: base.Win_Writer
	defer base.win_reader_destroy(&reader)
	defer base.win_writer_destroy(&writer)
	if !base.win_reader_init(&reader, handle, shared = true, zero_is_end = link.pipe == nil) do return
	if !base.win_writer_init(&writer, handle, shared = true) do return
	stop_at: time.Tick
	stopping := false
	for {
		if !base.win_writer_finish(&writer) do return
		now := state_of(s)
		if (!now.finishing || now.stop) && !writer.pending && !send_output(s, &writer) do return
		if now.stop {
			// The last request, if the other side still takes it
			if !writer.pending do return
			if !stopping do stopping, stop_at = true, time.tick_add(time.tick_now(), LAST_WORDS)
			remaining := time.tick_diff(time.tick_now(), stop_at)
			if remaining <= 0 do return
			base.win_wait_any(milliseconds(remaining), writer.event)
			continue
		}
		if !base.win_reader_begin(&reader) do return
		base.win_wait_any(milliseconds(PROCESS_FLUSH_DELAY) if now.finishing else -1, reader.event, s.wake, writer.event if writer.pending else nil)
		if base.win_is_signalled(reader.event) {
			bytes, open := base.win_reader_finish(&reader)
			if len(bytes) > 0 do s.options.on_input(s.options.data, bytes)
			if !open do return
		} else if now.finishing {
			return // its output has dried up
		}
	}
}

// False when the other side has closed the connection.
@(private = "file")
send_output :: proc(s: ^Socket, writer: ^base.Win_Writer) -> bool {
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	if s.output_start == len(s.output) do return true
	taken, open := base.win_writer_begin(writer, s.output[s.output_start:])
	s.output_start += taken
	if s.output_start == len(s.output) {
		clear(&s.output)
		s.output_start = 0
	}
	return open
}
