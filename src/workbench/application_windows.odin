// The Windows side of application_files.odin.
package workbench

import "core:os"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "hc:base"
import "hc:pty"

foreign import application_kernel32 "system:Kernel32.lib"
@(private = "file", default_calling_convention = "system")
foreign application_kernel32 {
	@(link_name = "ConnectNamedPipe")
	connect_named_pipe :: proc(pipe: win.HANDLE, overlapped: ^win.OVERLAPPED) -> win.BOOL ---
	@(link_name = "DisconnectNamedPipe")
	disconnect_named_pipe :: proc(pipe: win.HANDLE) -> win.BOOL ---
	@(link_name = "GetNamedPipeServerProcessId")
	get_named_pipe_server_process_id :: proc(pipe: win.HANDLE, pid: ^u32) -> win.BOOL ---
}
foreign import application_user32 "system:User32.lib"
@(private = "file", default_calling_convention = "system")
foreign application_user32 {
	@(link_name = "AllowSetForegroundWindow")
	allow_set_foreground_window :: proc(pid: u32) -> win.BOOL ---
}

@(private)
os_home_directory :: proc(allocator := context.allocator) -> string {return pty.home_directory(allocator)}

// Also makes it, for this user only.
@(private)
os_user_data_directory :: proc(home: string, allocator := context.allocator) -> string {
	roaming := base.win_editor_path(base.win_environment("APPDATA"))
	if len(roaming) < 3 || roaming[1] != ':' do roaming = joined(home, "/AppData/Roaming")
	folder := strings.concatenate({strings.trim_right(roaming, "/"), "/", APPLICATION_NAME}, allocator)
	// It may be a link that the user has made to another drive; then the folder keeps the access that it has
	_ = base.win_private_folder(folder)
	return folder
}

// Programs get the whole environment of the user from the Explorer: there is no login shell to ask.
@(private)
os_shell_environment :: proc(allocator := context.allocator) -> (text: string, ok: bool) {return}

// ---------------------------------------------------------------------------------------------------------------------
// One instance: the first one holds a file open that nobody else can open then, which ends with the process whatever happens. It listens at a
// pipe with a name that cannot be guessed, and writes the name into a file that only this user can read.
//
// A message is its length in 4 bytes, little end first, and the text. The answer is "1".

@(private = "file")
Instance :: struct {
	lock:    win.HANDLE,
	pipe:    win.HANDLE,
	name:    string, // the file with the name of the pipe
	receive: proc(message: string),
	stopped: bool, // atomic
}

@(private = "file")
instance: ^Instance

@(private = "file")
MAX_MESSAGE :: 1 << 20
@(private = "file")
TIMEOUT :: 5000

// A new empty file for this user, open. `sharing`: what others may do meanwhile.
@(private = "file")
private_file :: proc(path: string, disposition, sharing: u32) -> win.HANDLE {
	p: base.Win_Private
	if !base.win_private_init(&p) do return win.INVALID_HANDLE_VALUE
	defer base.win_private_destroy(&p)
	return win.CreateFileW(base.win_path(path), win.GENERIC_READ | win.GENERIC_WRITE, sharing, &p.attributes, disposition, base.WIN_OPEN_LINK, nil)
}

@(private)
os_instance_claim :: proc(folder, message: string, receive: proc(message: string)) -> bool {
	name_path := joined(folder, "/main.pipe")
	lock := private_file(joined(folder, "/main.lock"), win.OPEN_ALWAYS, 0)
	if lock == win.INVALID_HANDLE_VALUE {
		if win.GetLastError() != u32(base.WIN_SHARING_VIOLATION) do return true // go on without this comfort
		// The first one may just be starting
		for _ in 0 ..< 50 {
			if send_message(name_path, message) do return false
			time.sleep(100 * time.Millisecond)
		}
		// It does not answer. Two instances would overwrite each other's state, so this one gives up
		return false
	}

	name := base.win_pipe_name()
	pipe, error := base.win_pipe_create(name, true, true)
	if error != 0 do return true // the handle of the lock stays open until the process ends
	file := private_file(name_path, win.CREATE_ALWAYS, 0)
	written := file != win.INVALID_HANDLE_VALUE && base.win_write_all(file, transmute([]u8)name) == 0
	if file != win.INVALID_HANDLE_VALUE do win.CloseHandle(file)
	if !written {
		win.CloseHandle(pipe)
		return true
	}
	instance = sh_new(Instance)
	instance^ = {lock = lock, pipe = pipe, name = sh_clone(name_path), receive = receive}
	_ = thread.create_and_start_with_poly_data(instance, listen_for_others, self_cleanup = true)
	return true
}

// Reads or writes up to len(bytes) and waits for it, but not longer than TIMEOUT. 0: the time is over or the other side has gone.
@(private = "file")
transfer :: proc(pipe, event: win.HANDLE, bytes: []u8, write: bool) -> int {
	overlapped := win.OVERLAPPED{hEvent = event}
	win.ResetEvent(event)
	ok := win.WriteFile(pipe, raw_data(bytes), u32(len(bytes)), nil, &overlapped) if write else win.ReadFile(pipe, raw_data(bytes), u32(len(bytes)), nil, &overlapped)
	if !ok && win.GetLastError() != u32(base.WIN_IO_PENDING) do return 0
	if win.WaitForSingleObject(event, TIMEOUT) != win.WAIT_OBJECT_0 do win.CancelIoEx(pipe, &overlapped)
	n: u32
	if !win.GetOverlappedResult(pipe, &overlapped, &n, true) do return 0 // it may have come to its end in spite of the cancelling
	return int(n)
}

@(private = "file")
transfer_all :: proc(pipe, event: win.HANDLE, bytes: []u8, write: bool) -> bool {
	done := 0
	for done < len(bytes) {
		n := transfer(pipe, event, bytes[done:], write)
		if n <= 0 do return false
		done += n
	}
	return true
}

@(private = "file")
send_message :: proc(name_path, message: string) -> bool {
	if len(message) >= MAX_MESSAGE do return false
	name_bytes, read_error := os.read_entire_file(name_path, context.temp_allocator)
	name := string(name_bytes)
	if read_error != nil || !strings.has_prefix(name, base.PIPE_PREFIX + "hypercode-") || len(name) > 100 do return false
	// The other side may know who this is, but not act as this user
	IDENTIFICATION_ONLY :: 0x00100000 | 0x00010000
	pipe := win.CreateFileW(base.win_path(name), win.GENERIC_READ | win.GENERIC_WRITE, 0, nil, win.OPEN_EXISTING, win.FILE_FLAG_OVERLAPPED | IDENTIFICATION_ONLY, nil)
	if pipe == win.INVALID_HANDLE_VALUE do return false // also while it talks to a third one
	defer win.CloseHandle(pipe)
	event := win.CreateEventW(nil, true, false, nil)
	if event == nil do return false
	defer win.CloseHandle(event)

	// This process was started by the user a moment ago, so it may put a window in front. The other one needs that right now
	pid: u32
	if get_named_pipe_server_process_id(pipe, &pid) do allow_set_foreground_window(pid)
	size := transmute([4]u8)u32le(len(message))
	if !transfer_all(pipe, event, size[:], true) || !transfer_all(pipe, event, transmute([]u8)message, true) do return false
	// The answer says that the message has arrived
	answer: [1]u8
	return transfer_all(pipe, event, answer[:], false) && answer[0] == '1'
}

@(private = "file")
listen_for_others :: proc(i: ^Instance) {
	PIPE_CONNECTED :: 535
	event := win.CreateEventW(nil, true, false, nil)
	if event == nil do return
	defer win.CloseHandle(event)
	for !sync.atomic_load(&i.stopped) {
		overlapped := win.OVERLAPPED{hEvent = event}
		win.ResetEvent(event)
		here := bool(connect_named_pipe(i.pipe, &overlapped))
		if !here do switch win.GetLastError() {
		case PIPE_CONNECTED:
			here = true
		case u32(base.WIN_IO_PENDING):
			n: u32
			here = bool(win.GetOverlappedResult(i.pipe, &overlapped, &n, true))
		}
		if sync.atomic_load(&i.stopped) do return
		if here do answer_other(i, event)
		else do time.sleep(100 * time.Millisecond)
		disconnect_named_pipe(i.pipe)
	}
}

@(private = "file")
answer_other :: proc(i: ^Instance, event: win.HANDLE) {
	size_bytes: [4]u8
	if !transfer_all(i.pipe, event, size_bytes[:], false) do return
	size := transmute(u32le)size_bytes
	if size >= MAX_MESSAGE do return
	text := make([]u8, int(size), sh_heap())
	defer delete(text, sh_heap())
	if !transfer_all(i.pipe, event, text, false) || sync.atomic_load(&i.stopped) do return
	i.receive(string(text))
	answer := [1]u8{'1'}
	if !transfer_all(i.pipe, event, answer[:], true) do return
	// Disconnecting throws away what was not read: wait until the other side has gone
	transfer(i.pipe, event, answer[:], false)
}

@(private)
os_instance_release :: proc() {
	if instance == nil do return
	sync.atomic_store(&instance.stopped, true)
	win.DeleteFileW(base.win_path(instance.name))
	win.CancelIoEx(instance.pipe, nil)
	win.CloseHandle(instance.lock)
	// The thread may still look at the struct and at the pipe: they go with the process
	instance = nil
}
