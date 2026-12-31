// Written for Hypercode; takes the place of vscode/src/vs/base/parts/ipc/node/ipc.net.ts (MIT)
// A named pipe that only this user can open, not from other machines, and the thread that serves it. There is one instance; whoever connects
// and is not the expected process is put out again, and after the right one nobody else fits in.
package ext_host

import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "hc:base"

foreign import socket_kernel32 "system:Kernel32.lib"
@(private = "file", default_calling_convention = "system")
foreign socket_kernel32 {
	@(link_name = "ConnectNamedPipe")
	connect_named_pipe :: proc(pipe: win.HANDLE, overlapped: ^win.OVERLAPPED) -> win.BOOL ---
	@(link_name = "DisconnectNamedPipe")
	disconnect_named_pipe :: proc(pipe: win.HANDLE) -> win.BOOL ---
	GetNamedPipeClientProcessId :: proc(pipe: win.HANDLE, pid: ^u32) -> win.BOOL ---
}

@(private)
Os_Socket :: struct {
	pipe:      win.HANDLE,
	connected: bool, // the expected process is there
	wake:      win.HANDLE, // event
}

@(private)
os_socket_listen :: proc(s: ^Connection) -> bool {
	BUFFER :: 256 * 1024
	s.wake = win.CreateEventW(nil, false, false, nil)
	if s.wake == nil do return false
	name := base.win_pipe_name()
	pipe, error := base.win_pipe_create(name, true, true, BUFFER)
	if error != 0 do return false
	s.pipe = pipe
	s.path = strings.clone(name, heap())
	return true
}

@(private)
os_socket_start :: proc(s: ^Connection) -> bool {
	return thread.create_and_start_with_data(s, io_thread, self_cleanup = true, name = "extension host io") != nil
}

@(private)
os_socket_wake :: proc(s: ^Connection) {
	win.SetEvent(s.wake)
}

@(private)
os_socket_destroy :: proc(s: ^Connection) {
	if s.pipe != nil do win.CloseHandle(s.pipe)
	if s.wake != nil do win.CloseHandle(s.wake)
	s.pipe, s.wake = nil, nil
}

// Waits for the host. false: the owner does not want it any more, or the system refuses.
@(private = "file")
accept_host :: proc(s: ^Connection) -> bool {
	PIPE_CONNECTED :: 535
	NO_DATA :: 232 // it came and went
	event := win.CreateEventW(nil, true, false, nil)
	if event == nil do return false
	defer win.CloseHandle(event)
	for {
		overlapped := win.OVERLAPPED{hEvent = event}
		win.ResetEvent(event)
		pending, here := false, false
		if !connect_named_pipe(s.pipe, &overlapped) {
			switch win.GetLastError() {
			case base.WIN_IO_PENDING: pending = true
			case PIPE_CONNECTED: here = true
			case NO_DATA:
			case: return false
			}
		} else {
			here = true
		}
		for pending {
			base.win_wait_any(-1, event, s.wake)
			sync.mutex_lock(&s.mutex)
			quit := s.quit
			sync.mutex_unlock(&s.mutex)
			n: u32
			if quit {
				win.CancelIoEx(s.pipe, &overlapped)
				win.GetOverlappedResult(s.pipe, &overlapped, &n, true) // the system uses `overlapped` until then
				return false
			}
			if !base.win_is_signalled(event) do continue
			here = bool(win.GetOverlappedResult(s.pipe, &overlapped, &n, false))
			pending = false
		}
		pid: u32
		if here && GetNamedPipeClientProcessId(s.pipe, &pid) && int(pid) == s.expected_pid {
			s.connected = true
			return true
		}
		disconnect_named_pipe(s.pipe)
		time.sleep(time.Millisecond) // a process that comes again and again does not take the whole processor
	}
}

// False = the connection is gone.
@(private = "file")
send_output :: proc(s: ^Connection, writer: ^base.Win_Writer) -> bool {
	sync.mutex_guard(&s.mutex)
	if s.output_start == len(s.output) do return true
	taken, open := base.win_writer_begin(writer, s.output[s.output_start:])
	s.output_start += taken
	if s.output_start < len(s.output) do return open
	if cap(s.output) > 4 * 1024 * 1024 {
		delete(s.output)
		s.output = make([dynamic]u8, heap())
	} else {
		clear(&s.output)
	}
	s.output_start = 0
	return open
}

@(private = "file")
io_thread :: proc(data: rawptr) {
	s := (^Connection)(data)
	defer connection_release(s)
	if accept_host(s) do serve(s)
	connection_closed(s)
}

@(private = "file")
serve :: proc(s: ^Connection) {
	reader: base.Win_Reader
	writer: base.Win_Writer
	defer base.win_reader_destroy(&reader)
	defer base.win_writer_destroy(&writer)
	if !base.win_reader_init(&reader, s.pipe, shared = true) || !base.win_writer_init(&writer, s.pipe, shared = true) do return
	quit_at: time.Tick
	quitting := false
	for {
		if !base.win_writer_finish(&writer) do return
		wait := connection_acknowledge(s)
		sync.mutex_lock(&s.mutex)
		has_output := s.output_start < len(s.output) && !s.paused
		quit := s.quit
		sync.mutex_unlock(&s.mutex)
		if quit {
			if !has_output && !writer.pending do return
			// The last words may take a second; a host in an endless loop does not read them
			if !quitting do quitting, quit_at = true, time.tick_add(time.tick_now(), time.Second)
			if time.tick_diff(time.tick_now(), quit_at) <= 0 do return
			wait = 50
		}
		if has_output && !writer.pending && !send_output(s, &writer) do return
		if !base.win_reader_begin(&reader) do return
		base.win_wait_any(wait, reader.event, s.wake, writer.event if writer.pending else nil)
		if base.win_is_signalled(reader.event) {
			bytes, open := base.win_reader_finish(&reader)
			if len(bytes) > 0 && !connection_accept_bytes(s, bytes) do return
			if !open do return
		}
	}
}
