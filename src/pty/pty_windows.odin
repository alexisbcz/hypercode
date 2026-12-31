// Ported from vscode/src/vs/platform/terminal/node/terminalProcess.ts and windowsShellHelper.ts (MIT)
// The pseudo-terminal of Windows 10 1809 and later: ConPTY.
//
// The two pipes to the pseudo-console only work synchronously, so there is one thread that reads and one that writes. A third one waits for
// the shell. The pseudo-console outlives its programs: when the shell has ended and its output has dried up, that thread closes it, and
// then the reader sees the end.
package pty

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "hc:base"

foreign import console_kernel32 "system:Kernel32.lib"
@(private = "file", default_calling_convention = "system")
foreign console_kernel32 {
	CreatePseudoConsole :: proc(size: Coordinates, input, output: win.HANDLE, flags: u32, console: ^rawptr) -> i32 ---
	ResizePseudoConsole :: proc(console: rawptr, size: Coordinates) -> i32 ---
	ClosePseudoConsole :: proc(console: rawptr) ---
	IsProcessInJob :: proc(process, job: win.HANDLE, result: ^win.BOOL) -> win.BOOL ---
	@(link_name = "QueryFullProcessImageNameW")
	query_image_name :: proc(process: win.HANDLE, flags: u32, name: [^]u16, size: ^u32) -> win.BOOL ---
}

@(private = "file")
Coordinates :: struct { // COORD
	x, y: i16,
}
#assert(size_of(Coordinates) == 4)
#assert(size_of(win.PROCESSENTRY32W) == 568)

@(private = "file") READ_CHUNK :: 64 * 1024
// Output may still be on its way when the exit is seen; this much silence ends it (terminalProcess.ts DataFlushTimeout).
@(private = "file") DATA_FLUSH_DELAY :: 250 * time.Millisecond
@(private = "file") KILL_DELAY :: 5 * time.Second

@(private)
Os_State :: struct {
	console:         rawptr, // guarded by `mutex`; nil once somebody closes it
	input_pipe:      win.HANDLE, // of the writing thread
	output_pipe:     win.HANDLE, // of the reading thread
	process, job:    win.HANDLE,
	pid:             u32,
	read_wake:       win.HANDLE, // events that reset themselves
	write_wake:      win.HANDLE,
	hang_up:         win.HANDLE, // event: close the terminal
	last_output:     time.Tick, // guarded by `mutex`
}

@(private)
os_destroy :: proc(p: ^Pty) {
	if p.console != nil do ClosePseudoConsole(p.console) // only when the threads never ran
	for handle in ([]^win.HANDLE{&p.input_pipe, &p.output_pipe, &p.process, &p.job, &p.read_wake, &p.write_wake, &p.hang_up}) {
		if handle^ != nil do win.CloseHandle(handle^)
		handle^ = nil
	}
}

@(private)
os_wake :: proc(p: ^Pty) {
	win.SetEvent(p.read_wake)
	win.SetEvent(p.write_wake)
}

@(private = "file")
coordinates :: proc(size: Size) -> Coordinates {
	return {i16(clamp(size.cols, 1, 32767)), i16(clamp(size.rows, 1, 32767))}
}

@(private)
os_spawn :: proc(p: ^Pty, options: Options) -> Error {
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	scratch := runtime.arena_allocator(&arena)

	cwd := options.cwd if options.cwd != "" else os_home_directory(scratch)
	if st, error := base.win_stat(cwd, true); error != 0 || !base.win_is_folder(st) || !base.win_is_full_path(cwd) do return .Working_Directory

	inherited, environment_error := os.environ(scratch)
	if environment_error != nil do return .Out_Of_Memory
	environment := build_environment(inherited, options, cwd, scratch)
	shell := options.shell if options.shell != "" else os_default_shell(scratch)
	path := find_executable(shell, environment, cwd, scratch)
	if path == "" do return .Shell_Not_Found

	p.read_wake = win.CreateEventW(nil, false, false, nil)
	p.write_wake = win.CreateEventW(nil, false, false, nil)
	p.hang_up = win.CreateEventW(nil, true, false, nil)
	p.job = base.win_job_create(false) // programs with a window that are started from the terminal may stay
	if p.read_wake == nil || p.write_wake == nil || p.hang_up == nil || p.job == nil do return .No_Device

	console_input, console_output: win.HANDLE
	if !win.CreatePipe(&console_input, &p.input_pipe, nil, 0) do return .No_Device
	defer win.CloseHandle(console_input) // the pseudo-console has copies
	if !win.CreatePipe(&p.output_pipe, &console_output, nil, 0) do return .No_Device
	defer win.CloseHandle(console_output)
	if CreatePseudoConsole(coordinates(p.size), console_input, console_output, 0, &p.console) != 0 {
		p.console = nil
		return .No_Device
	}

	// The reader comes first: closing the pseudo-console waits until its output is taken. The threads get the default context: the
	// consumer's may hold allocators that belong to its thread.
	retain(p)
	if thread.create_and_start_with_data(p, read_thread, self_cleanup = true, name = "pty output") == nil {
		release(p)
		// Nobody reads: without its other end the console gives up at once
		win.CloseHandle(p.output_pipe)
		p.output_pipe = nil
		return .Thread_Failed
	}
	process, pid, error := base.win_spawn({
		executable     = path,
		arguments      = options.args,
		environment    = environment,
		directory      = cwd,
		pseudo_console = p.console,
		job            = p.job,
	})
	result := Error.None
	switch {
	case error == base.WIN_DIRECTORY: result = .Working_Directory
	case base.win_is_missing(error): result = .Shell_Not_Found
	case error != 0: result = .Exec_Failed
	}
	if result == .None {
		p.process, p.pid = process, pid
		retain(p)
		if thread.create_and_start_with_data(p, write_thread, self_cleanup = true, name = "pty input") == nil {
			release(p)
			result = .Thread_Failed
		}
	}
	if result == .None {
		retain(p)
		if thread.create_and_start_with_data(p, wait_thread, self_cleanup = true, name = "pty wait") == nil {
			release(p)
			result = .Thread_Failed
		}
	}
	if result != .None {
		if p.process != nil do base.win_job_terminate(p.job)
		sync.mutex_lock(&p.mutex)
		p.closing, p.exited = true, true
		p.notify = nil
		console := p.console
		p.console = nil
		sync.mutex_unlock(&p.mutex)
		os_wake(p)
		ClosePseudoConsole(console)
	}
	return result
}

// A path, or a name that is looked up in the PATH that the shell will get. Never in the current folder. "" when there is none.
@(private = "file")
find_executable :: proc(name: string, environment: []string, cwd: string, allocator: runtime.Allocator) -> string {
	context.temp_allocator = allocator
	if strings.contains_any(name, "/\\") {
		path := base.path_resolve(cwd, name, allocator = allocator)
		if base.win_is_program(path) do return path
		for extension in base.WIN_EXECUTABLE_EXTENSIONS {
			longer := strings.concatenate({path, extension}, allocator)
			if base.win_is_program(longer) do return longer
		}
		return ""
	}
	search := ""
	for entry in environment do if len(entry) > 5 && strings.equal_fold(entry[:5], "PATH=") do search = entry[5:]
	return base.win_find_program(name, search, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Threads

@(private = "file")
read_thread :: proc(data: rawptr) {
	p := cast(^Pty)data
	defer release(p)
	chunk := make([]u8, READ_CHUNK, runtime.heap_allocator())
	defer delete(chunk, runtime.heap_allocator())
	for {
		sync.mutex_lock(&p.mutex)
		wait := p.paused && !p.closing
		sync.mutex_unlock(&p.mutex)
		if wait {
			win.WaitForSingleObject(p.read_wake, win.INFINITE)
			continue
		}
		n: u32
		if !win.ReadFile(p.output_pipe, raw_data(chunk), READ_CHUNK, &n, nil) do break // the pseudo-console is closed
		if n == 0 do continue
		sync.mutex_lock(&p.mutex)
		p.last_output = time.tick_now()
		if !p.closing { // else it is thrown away: closing waits for this
			append(&p.output, ..chunk[:n])
			if len(p.output) - p.output_start >= HIGH_WATER do p.paused = true
			notify_locked(p)
		}
		sync.mutex_unlock(&p.mutex)
	}
	sync.mutex_lock(&p.mutex)
	p.output_closed = true
	clear(&p.input)
	p.input_start = 0
	if p.exited do notify_locked(p)
	sync.mutex_unlock(&p.mutex)
	win.SetEvent(p.write_wake)
	win.SetEvent(p.hang_up)
}

@(private = "file")
write_thread :: proc(data: rawptr) {
	p := cast(^Pty)data
	defer release(p)
	chunk := make([]u8, 16 * 1024, runtime.heap_allocator())
	defer delete(chunk, runtime.heap_allocator())
	for {
		sync.mutex_lock(&p.mutex)
		done := p.output_closed || p.exited || p.closing
		// Bytes stay in the buffer until they are written, for unsent_length
		length := copy(chunk, p.input[p.input_start:])
		sync.mutex_unlock(&p.mutex)
		if done do return
		if length == 0 {
			win.WaitForSingleObject(p.write_wake, win.INFINITE)
			continue
		}
		n: u32
		if !win.WriteFile(p.input_pipe, raw_data(chunk), u32(length), &n, nil) do return
		sync.mutex_lock(&p.mutex)
		p.input_start = min(p.input_start + int(n), len(p.input)) // the reader may have cleared it meanwhile
		if p.input_start == len(p.input) {
			clear(&p.input)
			p.input_start = 0
		}
		sync.mutex_unlock(&p.mutex)
	}
}

@(private = "file")
wait_thread :: proc(data: rawptr) {
	p := cast(^Pty)data
	defer release(p)
	base.win_wait_any(-1, p.process, p.hang_up)
	if base.win_is_signalled(p.process) {
		note_exit(p)
		for {
			sync.mutex_lock(&p.mutex)
			// While the consumer is behind, there may be more
			quiet := time.tick_since(p.last_output) if !p.paused else 0
			done := p.closing || p.output_closed
			sync.mutex_unlock(&p.mutex)
			if done || quiet >= DATA_FLUSH_DELAY do break
			base.win_wait_any(int((DATA_FLUSH_DELAY - quiet) / time.Millisecond) + 1, p.hang_up)
		}
	}

	// Every program on the console is told, as by the button that closes a window, and has some seconds to end. ClosePseudoConsole waits
	// for that, hence the thread.
	sync.mutex_lock(&p.mutex)
	console := p.console
	p.console = nil
	sync.mutex_unlock(&p.mutex)
	closer := thread.create_and_start_with_data(console, proc(console: rawptr) {ClosePseudoConsole(console)}, name = "pty close") if console != nil else nil
	start := time.tick_now()
	for time.tick_since(start) < KILL_DELAY {
		if (closer == nil || thread.is_done(closer)) && base.win_is_signalled(p.process) do break
		base.win_wait_any(50, nil if base.win_is_signalled(p.process) else p.process)
		if base.win_is_signalled(p.process) do time.sleep(10 * time.Millisecond)
	}
	if !base.win_is_signalled(p.process) do win.TerminateProcess(p.process, 1)
	kill_console_programs(p)
	if closer != nil {
		thread.join(closer)
		thread.destroy(closer)
	} else if console != nil {
		ClosePseudoConsole(console)
	}
	win.WaitForSingleObject(p.process, win.INFINITE)
	note_exit(p)
}

@(private = "file")
note_exit :: proc(p: ^Pty) {
	sync.mutex_lock(&p.mutex)
	if !p.exited {
		p.status = {int(i32(base.win_exit_code(p.process))), 0}
		p.exited = true
		p.last_output = time.tick_now()
		if p.output_closed do notify_locked(p)
	}
	sync.mutex_unlock(&p.mutex)
	win.SetEvent(p.write_wake)
}

// What is still there after the console was closed. Programs with a window, such as an editor that was started from the shell, stay.
@(private = "file")
kill_console_programs :: proc(p: ^Pty) {
	QUERY_LIMITED_TERMINATE :: 0x1000 | 0x1
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for pid in base.win_job_processes(p.job) {
		process := win.OpenProcess(QUERY_LIMITED_TERMINATE, false, pid)
		if process == nil do continue
		defer win.CloseHandle(process)
		// The number could belong to another program by now
		inside: win.BOOL
		if !IsProcessInJob(process, p.job, &inside) || !inside do continue
		if !has_window_subsystem(image_path(process)) do win.TerminateProcess(process, 1)
	}
}

// Reads the header of the program file.
@(private = "file")
has_window_subsystem :: proc(path: string) -> bool {
	WINDOWS_GUI :: 2
	if path == "" do return false
	handle := win.CreateFileW(base.win_path(path), win.GENERIC_READ, base.WIN_SHARE_ALL, nil, win.OPEN_EXISTING, 0, nil)
	if handle == win.INVALID_HANDLE_VALUE do return false
	defer win.CloseHandle(handle)
	header: [4096]u8
	n: u32
	if !win.ReadFile(handle, &header[0], len(header), &n, nil) || n < 0x40 do return false
	at := int(header[0x3C]) | int(header[0x3D]) << 8 | int(header[0x3E]) << 16 | int(header[0x3F]) << 24
	SUBSYSTEM :: 4 + 20 + 68 // signature, file header, and the place in the optional header
	if at < 0 || at + SUBSYSTEM + 2 > int(n) || string(header[at:at + 4]) != "PE\x00\x00" do return false
	return int(header[at + SUBSYSTEM]) | int(header[at + SUBSYSTEM + 1]) << 8 == WINDOWS_GUI
}

// ---------------------------------------------------------------------------------------------------------------------
// Control. The callers hold `mutex`.

@(private)
os_resize :: proc(p: ^Pty, size: Size) -> bool {
	return p.console != nil && ResizePseudoConsole(p.console, coordinates(size)) == 0
}

// There are no signals. An interrupt is typed, as the user would do it; a hang-up closes the console.
@(private)
os_signal :: proc(p: ^Pty, sig: Signal) -> bool {
	switch sig {
	case .Hangup:
		win.SetEvent(p.hang_up)
		return true
	case .Interrupt:
		append(&p.input, 0x03)
		win.SetEvent(p.write_wake)
		return true
	case .Terminate, .Kill:
		kill_console_programs(p)
		win.TerminateProcess(p.process, 1)
		return true
	case .Quit, .Continue, .User_1, .User_2:
	}
	return false
}

@(private)
os_shell_pid :: proc(p: ^Pty) -> int {
	return int(p.pid)
}

@(rodata, private = "file")
SHELL_EXECUTABLES := [?]string{"cmd.exe", "powershell.exe", "pwsh.exe", "bash.exe", "git-cmd.exe", "wsl.exe", "ubuntu.exe", "ubuntu1804.exe", "kali.exe", "debian.exe", "opensuse-42.exe", "sles-12.exe", "julia.exe", "nu.exe", "node.exe"}

// Windows does not know a foreground: it is the newest program that the shell, or a shell in it, has started.
@(private)
os_foreground_pid :: proc(p: ^Pty) -> int {
	SNAPSHOT_PROCESSES :: 0x2
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	inside := base.win_job_processes(p.job)
	if len(inside) <= 1 do return int(p.pid)
	snapshot := win.CreateToolhelp32Snapshot(SNAPSHOT_PROCESSES, 0)
	if snapshot == win.INVALID_HANDLE_VALUE do return int(p.pid)
	defer win.CloseHandle(snapshot)
	Item :: struct {
		pid, parent: u32,
		is_shell:    bool,
	}
	items := make([dynamic]Item, context.temp_allocator)
	entry: win.PROCESSENTRY32W
	entry.dwSize = size_of(entry)
	for ok := win.Process32FirstW(snapshot, &entry); ok; ok = win.Process32NextW(snapshot, &entry) {
		if !slice.contains(inside, entry.th32ProcessID) do continue
		length := 0
		for length < len(entry.szExeFile) && entry.szExeFile[length] != 0 do length += 1
		name, _ := win.utf16_to_utf8(entry.szExeFile[:length], context.temp_allocator)
		if strings.equal_fold(name, "conhost.exe") || strings.equal_fold(name, "OpenConsole.exe") do continue
		item := Item{pid = entry.th32ProcessID, parent = entry.th32ParentProcessID}
		for shell in SHELL_EXECUTABLES do item.is_shell |= strings.equal_fold(name, shell)
		append(&items, item)
	}
	current := p.pid
	for _ in 0 ..< len(items) {
		next: Item
		for item in items do if item.parent == current && item.pid != current do next = item // the list is in the order of their start
		if next.pid == 0 do break
		current = next.pid
		if !next.is_shell do break
	}
	return int(current)
}

// ---------------------------------------------------------------------------------------------------------------------
// Process and user information

@(private = "file")
image_path :: proc(process: win.HANDLE) -> string {
	buffer := make([]u16, 32768, context.temp_allocator)
	size := u32(len(buffer))
	if !query_image_name(process, 0, raw_data(buffer), &size) do return ""
	return base.win_from_wide(buffer[:size])
}

@(private)
os_process_name :: proc(pid: int, allocator: runtime.Allocator) -> string {
	QUERY_LIMITED :: 0x1000
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator.data == context.temp_allocator.data)
	process := win.OpenProcess(QUERY_LIMITED, false, u32(pid))
	if process == nil do return ""
	defer win.CloseHandle(process)
	name := base.path_basename(image_path(process))
	if len(name) > 4 && strings.equal_fold(name[len(name) - 4:], ".exe") do name = name[:len(name) - 4]
	return strings.clone(name, allocator)
}

// Windows does not tell the folder of another process.
@(private)
os_process_directory :: proc(pid: int, allocator: runtime.Allocator) -> string {return ""}

// PowerShell 7 when it is installed, else the PowerShell of the system.
@(private)
os_default_shell :: proc(allocator: runtime.Allocator) -> string {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator.data == context.temp_allocator.data)
	if folder := base.win_environment("ProgramFiles"); folder != "" {
		path := strings.concatenate({base.win_editor_path(folder), "/PowerShell/7/pwsh.exe"}, context.temp_allocator)
		if base.win_is_program(path) do return strings.clone(path, allocator)
	}
	path := strings.concatenate({base.win_system_folder(), "/WindowsPowerShell/v1.0/powershell.exe"}, context.temp_allocator)
	if base.win_is_program(path) do return strings.clone(path, allocator)
	return strings.concatenate({base.win_system_folder(), "/cmd.exe"}, allocator)
}

@(private)
os_home_directory :: proc(allocator: runtime.Allocator) -> string {
	if home := base.home_folder(allocator); home != "" do return home
	return strings.clone(base.win_system_folder()[:3], allocator)
}
