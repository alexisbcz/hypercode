// Written for Hypercode. How all packages start programs on Windows: no shell in between, arguments quoted by the rules of the program that
// reads them, only the handles that are meant for the child, and a job that everything the child starts belongs to.
package base

import "base:runtime"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import win "core:sys/windows"

foreign import process_kernel32 "system:Kernel32.lib"
@(private = "file", default_calling_convention = "system")
foreign process_kernel32 {
	CreateJobObjectW :: proc(attributes: ^win.SECURITY_ATTRIBUTES, name: win.wstring) -> win.HANDLE ---
	SetInformationJobObject :: proc(job: win.HANDLE, class: i32, information: rawptr, size: u32) -> win.BOOL ---
	QueryInformationJobObject :: proc(job: win.HANDLE, class: i32, information: rawptr, size: u32, returned: ^u32) -> win.BOOL ---
	TerminateJobObject :: proc(job: win.HANDLE, exit_code: u32) -> win.BOOL ---
	InitializeProcThreadAttributeList :: proc(list: rawptr, count, flags: u32, size: ^uint) -> win.BOOL ---
	UpdateProcThreadAttribute :: proc(list: rawptr, flags: u32, attribute: uintptr, value: rawptr, size: uint, previous: rawptr, returned: ^uint) -> win.BOOL ---
	DeleteProcThreadAttributeList :: proc(list: rawptr) ---
}

@(private = "file")
Io_Counters :: struct {
	read_operations, write_operations, other_operations, read_bytes, write_bytes, other_bytes: u64,
}
@(private = "file")
Job_Basic_Limits :: struct {
	process_time, job_time:       i64,
	flags:                        u32,
	min_working_set, max_working_set: uint,
	active_processes:             u32,
	affinity:                     uintptr,
	priority_class, scheduling_class: u32,
}
@(private = "file")
Job_Extended_Limits :: struct {
	basic:                        Job_Basic_Limits,
	io:                           Io_Counters,
	process_memory, job_memory, peak_process_memory, peak_job_memory: uint,
}
@(private = "file")
Startup_Info_Ex :: struct {
	info:       win.STARTUPINFOW,
	attributes: rawptr,
}
#assert(size_of(uintptr) == 8, "only 64-bit Windows")
#assert(size_of(Job_Basic_Limits) == 64)
#assert(size_of(Job_Extended_Limits) == 144)
#assert(size_of(win.STARTUPINFOW) == 104)
#assert(size_of(Startup_Info_Ex) == 112)
#assert(size_of(win.PROCESS_INFORMATION) == 24)
#assert(size_of(win.OVERLAPPED) == 32)

// ---------------------------------------------------------------------------------------------------------------------
// Command lines

// Appends one argument so that programs that split their command line as the C library and CommandLineToArgvW do get it back unchanged.
@(private = "file")
append_argument :: proc(line: ^strings.Builder, argument: string) {
	if strings.builder_len(line^) > 0 do strings.write_byte(line, ' ')
	if argument != "" && !strings.contains_any(argument, " \t\n\v\"") {
		strings.write_string(line, argument)
		return
	}
	strings.write_byte(line, '"')
	backslashes := 0
	for c in transmute([]u8)argument {
		if c == '\\' {
			backslashes += 1
			continue
		}
		// Backslashes only count in front of a quote: twice as many, and one for the quote itself
		for _ in 0 ..< (2 * backslashes + 1 if c == '"' else backslashes) do strings.write_byte(line, '\\')
		backslashes = 0
		strings.write_byte(line, c)
	}
	for _ in 0 ..< 2 * backslashes do strings.write_byte(line, '\\')
	strings.write_byte(line, '"')
}

// Appends one argument for a .bat or .cmd file. cmd.exe reads the line first: signs such as & and | are harmless inside of quotes, a quote is
// doubled, and %cd:~,% , which gives nothing, keeps the percent sign from starting a variable. The program behind the batch file then reads
// the rest like append_argument writes it. false: a line break, which cannot be escaped.
@(private = "file")
append_batch_argument :: proc(line: ^strings.Builder, argument: string) -> bool {
	strings.write_byte(line, ' ')
	quoted := argument == "" || strings.has_suffix(argument, "\\")
	for r in argument {
		switch r {
		case '\r', '\n': return false
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '#', '$', '*', '+', '-', '.', '/', ':', '?', '@', '\\', '_':
		case: if r < 0xA0 do quoted = true
		}
	}
	if quoted do strings.write_byte(line, '"')
	backslashes := 0
	for c in transmute([]u8)argument {
		switch c {
		case '\\': backslashes += 1
		case '"':
			for _ in 0 ..< backslashes do strings.write_byte(line, '\\')
			strings.write_byte(line, '"')
			backslashes = 0
		case '%':
			strings.write_string(line, "%%cd:~,")
			backslashes = 0
		case: backslashes = 0
		}
		strings.write_byte(line, c)
	}
	if quoted {
		for _ in 0 ..< backslashes do strings.write_byte(line, '\\')
		strings.write_byte(line, '"')
	}
	return true
}

win_is_batch_file :: proc(path: string) -> bool {
	name := strings.trim_right(path, ". ") // the system does not see these at the end
	if len(name) < 4 do return false
	extension := name[len(name) - 4:]
	return strings.equal_fold(extension, ".bat") || strings.equal_fold(extension, ".cmd")
}

// The program and the command line that start `executable`, an absolute path. For cmd.exe everything after /c or /k is one command in its own
// language, as after `sh -c`: it is passed on as it is. In the allocator. error: ERROR_FILE_NOT_FOUND for a relative path, which would be
// searched in the current folder; ERROR_INVALID_PARAMETER for arguments that cannot be passed on.
win_command_line :: proc(executable: string, arguments: []string, allocator := context.temp_allocator) -> (program, line: string, error: Win_Error) {
	if !win_is_full_path(executable) || strings.contains_rune(executable, '"') do return "", "", WIN_FILE_NOT_FOUND
	for a in arguments do if strings.index_byte(a, 0) >= 0 do return "", "", WIN_INVALID_PARAMETER
	program = win_native_path(executable, allocator)
	b := strings.builder_make(allocator)
	if win_is_batch_file(executable) {
		CMD_MAX :: 8191
		cmd := win_native_path(strings.concatenate({win_system_folder(), "/cmd.exe"}, context.temp_allocator), allocator)
		// Extensions on, delayed expansion off, no commands from the registry; the outer quotes are removed
		strings.write_string(&b, `cmd.exe /e:ON /v:OFF /d /s /c ""`)
		if strings.contains_rune(program, '%') do return "", "", WIN_INVALID_NAME
		strings.write_string(&b, program)
		strings.write_byte(&b, '"')
		for a in arguments do if !append_batch_argument(&b, a) do return "", "", WIN_INVALID_PARAMETER
		strings.write_byte(&b, '"')
		line = strings.to_string(b)
		if utf16_length(line) > CMD_MAX do return "", "", WIN_NAME_TOO_LONG // it would cut the line
		return cmd, line, 0
	}
	strings.write_byte(&b, '"')
	strings.write_string(&b, program)
	strings.write_byte(&b, '"')
	is_cmd := strings.equal_fold(win32_basename(program), "cmd.exe")
	for a, i in arguments {
		if is_cmd && (strings.equal_fold(a, "/c") || strings.equal_fold(a, "/k")) {
			strings.write_string(&b, " /s ")
			strings.write_string(&b, a)
			strings.write_string(&b, ` "`)
			strings.write_string(&b, strings.join(arguments[i + 1:], " ", context.temp_allocator))
			strings.write_byte(&b, '"')
			break
		}
		append_argument(&b, a)
	}
	line = strings.to_string(b)
	if utf16_length(line) >= 32767 do return "", "", WIN_NAME_TOO_LONG
	return program, line, 0
}

// With a drive or a share, unlike "\folder", which depends on the current drive.
win_is_full_path :: proc(path: string) -> bool {
	if len(path) >= 3 && has_drive_letter(path) do return is_path_separator(int(path[2]))
	return len(path) >= 3 && is_path_separator(int(path[0])) && is_path_separator(int(path[1])) && !is_path_separator(int(path[2]))
}

// "NAME=value" strings as the system wants them: sorted, each name once (the last one counts, whatever its case), two zeros at the end.
@(private = "file")
environment_block :: proc(environment: []string, allocator: runtime.Allocator) -> []u16 {
	Entry :: struct {
		key, text: string,
	}
	entries := make([dynamic]Entry, 0, len(environment), allocator)
	outer: for i := len(environment) - 1; i >= 0; i -= 1 {
		text := environment[i]
		if len(text) < 2 || strings.index_byte(text, 0) >= 0 do continue
		equals := strings.index_byte(text[1:], '=') + 1 // "=C:=C:\folder" is a name that starts with it
		if equals <= 0 do continue
		key := strings.to_upper(text[:equals], allocator)
		for e in entries do if e.key == key do continue outer
		append(&entries, Entry{key, text})
	}
	has_root := false
	for e in entries do has_root ||= e.key == "SYSTEMROOT"
	if !has_root { // without it, sockets and more do not work
		if root := win_environment("SystemRoot", allocator); root != "" do append(&entries, Entry{"SYSTEMROOT", strings.concatenate({"SystemRoot=", root}, allocator)})
	}
	slice.sort_by(entries[:], proc(a, b: Entry) -> bool {return a.key < b.key})
	out := make([dynamic]u16, allocator)
	for e in entries {
		append(&out, ..win.utf8_to_utf16(e.text, allocator))
		append(&out, 0)
	}
	append(&out, 0, 0)
	return out[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// Jobs

// `kill_on_close`: everything in the job ends when the last handle is closed, also when the editor crashes. nil when it cannot be made.
win_job_create :: proc(kill_on_close: bool) -> win.HANDLE {
	EXTENDED_LIMIT_INFORMATION :: 9
	KILL_ON_JOB_CLOSE :: 0x2000
	job := CreateJobObjectW(nil, nil)
	if job == nil do return nil
	limits: Job_Extended_Limits
	if kill_on_close do limits.basic.flags = KILL_ON_JOB_CLOSE
	if kill_on_close && !SetInformationJobObject(job, EXTENDED_LIMIT_INFORMATION, &limits, size_of(limits)) {
		win.CloseHandle(job)
		return nil
	}
	return job
}

win_job_terminate :: proc(job: win.HANDLE) {
	if job != nil do TerminateJobObject(job, 1)
}

// The processes that are in the job now, in the allocator.
win_job_processes :: proc(job: win.HANDLE, allocator := context.temp_allocator) -> []u32 {
	BASIC_PROCESS_ID_LIST :: 3
	Id_List :: struct {
		assigned, listed: u32,
		ids:              [1024]uintptr,
	}
	#assert(offset_of(Id_List, ids) == 8)
	list := new(Id_List, context.temp_allocator)
	// More processes than there is room for are an error, but the list is filled then
	if !QueryInformationJobObject(job, BASIC_PROCESS_ID_LIST, list, size_of(Id_List), nil) && win.GetLastError() != 234 /* more data */ do return nil
	out := make([]u32, min(int(list.listed), len(list.ids)), allocator)
	for &id, i in out do id = u32(list.ids[i])
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Starting

Win_Spawn :: struct {
	executable:     string, // absolute
	arguments:      []string,
	environment:    []string, // complete, as "NAME=value"
	directory:      string, // "" = that of the editor
	handles:        [3]win.HANDLE, // stdin, stdout, stderr; nothing else is inherited. Not used with a pseudo-console
	pseudo_console: rawptr,
	new_console:    bool, // a window with a console; else the console is hidden
	job:            win.HANDLE, // the process is born in it
}

// A process that is started while another thread holds this must not get the state of the console that the thread changes.
@(private = "file")
console_mutex: sync.Mutex

// The caller closes `process`. ERROR_DIRECTORY: the working directory is not one.
win_spawn :: proc(o: Win_Spawn) -> (process: win.HANDLE, pid: u32, error: Win_Error) {
	EXTENDED_STARTUPINFO_PRESENT :: 0x00080000
	CREATE_UNICODE_ENVIRONMENT :: 0x00000400
	CREATE_NO_WINDOW :: 0x08000000
	CREATE_NEW_CONSOLE :: 0x00000010
	USE_STD_HANDLES :: 0x100
	ATTRIBUTE_HANDLE_LIST :: 0x00020002
	ATTRIBUTE_JOB_LIST :: 0x0002000D
	ATTRIBUTE_PSEUDO_CONSOLE :: 0x00020016
	HANDLE_INHERIT :: 1

	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	context.temp_allocator = runtime.arena_allocator(&arena)

	directory: win.wstring
	if o.directory != "" {
		st, stat_error := win_stat(o.directory, true)
		is_drive := len(o.directory) == 2 && has_drive_letter(o.directory) // "c:", which win_path takes for its root
		if stat_error != 0 || !win_is_folder(st) || !is_drive && !win_is_full_path(o.directory) do return nil, 0, WIN_DIRECTORY
		directory = win_path(o.directory, prefix = false)
	}
	program, line, line_error := win_command_line(o.executable, o.arguments)
	if line_error != 0 do return nil, 0, line_error
	if st, _ := win_stat_or_link(program); !st.is_disk || win_is_folder(st) do return nil, 0, WIN_FILE_NOT_FOUND

	environment := make([dynamic]string, 0, len(o.environment) + 1, context.temp_allocator)
	append(&environment, ..o.environment)
	// cmd.exe would look for programs in the current folder, the opened project, first
	if win_is_batch_file(o.executable) do append(&environment, "NoDefaultCurrentDirectoryInExePath=1")
	block := environment_block(environment[:], context.temp_allocator)

	inherited := make([dynamic]win.HANDLE, context.temp_allocator)
	if o.pseudo_console == nil {
		for h in o.handles do if h != nil && !slice.contains(inherited[:], h) {
			append(&inherited, h)
			if !win.SetHandleInformation(h, HANDLE_INHERIT, HANDLE_INHERIT) do return nil, 0, win.GetLastError()
		}
	}
	defer for h in inherited do win.SetHandleInformation(h, HANDLE_INHERIT, 0)

	size: uint
	InitializeProcThreadAttributeList(nil, 3, 0, &size)
	list := raw_data(make([]uintptr, int(size) / size_of(uintptr) + 1, context.temp_allocator))
	if !InitializeProcThreadAttributeList(list, 3, 0, &size) do return nil, 0, win.GetLastError()
	defer DeleteProcThreadAttributeList(list)
	job := o.job
	if job != nil && !UpdateProcThreadAttribute(list, 0, ATTRIBUTE_JOB_LIST, &job, size_of(job), nil, nil) do return nil, 0, win.GetLastError()
	if o.pseudo_console != nil {
		// This attribute is the handle itself, not a pointer to it
		if !UpdateProcThreadAttribute(list, 0, ATTRIBUTE_PSEUDO_CONSOLE, o.pseudo_console, size_of(rawptr), nil, nil) do return nil, 0, win.GetLastError()
	} else if len(inherited) > 0 {
		if !UpdateProcThreadAttribute(list, 0, ATTRIBUTE_HANDLE_LIST, raw_data(inherited), uint(len(inherited) * size_of(win.HANDLE)), nil, nil) do return nil, 0, win.GetLastError()
	}

	startup := Startup_Info_Ex{attributes = list}
	startup.info.cb = size_of(startup)
	if !o.new_console {
		// Also with a pseudo-console, but empty: else the child would get the files that the editor writes to
		startup.info.dwFlags = USE_STD_HANDLES
		if o.pseudo_console == nil do startup.info.hStdInput, startup.info.hStdOutput, startup.info.hStdError = o.handles[0], o.handles[1], o.handles[2]
	}
	flags := win.DWORD(EXTENDED_STARTUPINFO_PRESENT | CREATE_UNICODE_ENVIRONMENT)
	if o.new_console do flags |= CREATE_NEW_CONSOLE
	else if o.pseudo_console == nil do flags |= CREATE_NO_WINDOW

	sync.mutex_lock(&console_mutex)
	defer sync.mutex_unlock(&console_mutex)
	// Ctrl+C must work in the program, also when the editor was started by one that ignores it, which is inherited
	win.SetConsoleCtrlHandler(nil, false)
	info: win.PROCESS_INFORMATION
	if !win.CreateProcessW(win_path(program, prefix = len(program) >= 260), win.utf8_to_wstring(line, context.temp_allocator), nil, nil, win.BOOL(len(inherited) > 0), flags, raw_data(block), directory, &startup.info, &info) {
		return nil, 0, win.GetLastError()
	}
	win.CloseHandle(info.hThread)
	return info.hProcess, info.dwProcessId, 0
}

// Sends Ctrl+C to everything on the hidden console of a process, which is how a program can clean up before it ends. false when that is not
// possible, for example because the editor has a console of its own.
win_interrupt :: proc(pid: u32) -> bool {
	sync.mutex_guard(&console_mutex)
	// The editor is on that console too for a moment. The handler stays: the event may come late.
	ignore :: proc "system" (_: win.DWORD) -> win.BOOL {return true}
	if !win.AttachConsole(pid) do return false
	CTRL_C_EVENT :: 0
	ok := win.SetConsoleCtrlHandler(ignore, true)
	if ok do ok = win.GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0)
	time.sleep(10 * time.Millisecond) // the event is on its way to every process of the console, this one too
	win.FreeConsole()
	return bool(ok)
}

win_exit_code :: proc(process: win.HANDLE) -> int {
	code: u32
	if !win.GetExitCodeProcess(process, &code) do return 1
	return int(code)
}

// ---------------------------------------------------------------------------------------------------------------------
// Overlapped reading and writing. The structs must stay where they are while something is pending.

WIN_IO_CHUNK :: 64 * 1024

Win_Reader :: struct {
	handle:      win.HANDLE, // nil = closed
	event:       win.HANDLE, // signalled when win_reader_finish has something; to wait for
	overlapped:  win.OVERLAPPED,
	buffer:      []u8, // heap
	pending:     bool,
	shared:      bool, // somebody else closes the handle
	zero_is_end: bool, // for sockets; in a pipe it is an empty message
}

Win_Writer :: struct {
	handle:     win.HANDLE,
	event:      win.HANDLE,
	overlapped: win.OVERLAPPED,
	buffer:     []u8,
	length:     int, // of what is in `buffer` and not written yet
	pending:    bool,
	shared:     bool,
}

win_reader_init :: proc(r: ^Win_Reader, handle: win.HANDLE, shared := false, zero_is_end := false) -> bool {
	r^ = {handle = handle, shared = shared, zero_is_end = zero_is_end}
	r.event = win.CreateEventW(nil, true, false, nil)
	r.buffer = make([]u8, WIN_IO_CHUNK, runtime.heap_allocator())
	return r.event != nil && r.buffer != nil
}

win_writer_init :: proc(w: ^Win_Writer, handle: win.HANDLE, shared := false) -> bool {
	w^ = {handle = handle, shared = shared}
	w.event = win.CreateEventW(nil, true, false, nil)
	w.buffer = make([]u8, WIN_IO_CHUNK, runtime.heap_allocator())
	return w.event != nil && w.buffer != nil
}

// Asks for bytes, unless that has been done. false: the other side has closed its end.
win_reader_begin :: proc(r: ^Win_Reader) -> bool {
	if r.handle == nil do return false
	if r.pending do return true
	r.overlapped = {hEvent = r.event}
	win.ResetEvent(r.event)
	// When it succeeds at once, the event is signalled as well
	if !win.ReadFile(r.handle, raw_data(r.buffer), u32(len(r.buffer)), nil, &r.overlapped) && win.GetLastError() != WIN_IO_PENDING {
		win_reader_close(r)
		return false
	}
	r.pending = true
	return true
}

// The bytes that have arrived, valid until the next win_reader_begin. Does not wait. open = false: that was the end.
win_reader_finish :: proc(r: ^Win_Reader) -> (bytes: []u8, open: bool) {
	if r.handle == nil do return nil, false
	if !r.pending do return nil, true
	n: u32
	if !win.GetOverlappedResult(r.handle, &r.overlapped, &n, false) {
		if win.GetLastError() == WIN_IO_INCOMPLETE do return nil, true
		r.pending = false
		win_reader_close(r)
		return nil, false
	}
	r.pending = false
	if n == 0 && r.zero_is_end {
		win_reader_close(r)
		return nil, false
	}
	return r.buffer[:n], true
}

// Keeps the buffer, whose bytes may still be in use.
win_reader_close :: proc(r: ^Win_Reader) {
	if r.handle == nil do return
	if r.pending {
		n: u32
		win.CancelIoEx(r.handle, &r.overlapped)
		win.GetOverlappedResult(r.handle, &r.overlapped, &n, true) // the system still owns the buffer until then
		r.pending = false
	}
	if !r.shared do win.CloseHandle(r.handle)
	r.handle = nil
}

win_reader_destroy :: proc(r: ^Win_Reader) {
	win_reader_close(r)
	if r.event != nil do win.CloseHandle(r.event)
	delete(r.buffer, runtime.heap_allocator())
	r^ = {}
}

// Takes the start of `bytes` when nothing is under way, else 0. closed: nobody reads any more.
win_writer_begin :: proc(w: ^Win_Writer, bytes: []u8) -> (taken: int, open: bool) {
	if w.handle == nil do return 0, false
	if w.pending || len(bytes) == 0 do return 0, true
	taken = copy(w.buffer, bytes)
	w.length = taken
	return taken, writer_start(w)
}

@(private = "file")
writer_start :: proc(w: ^Win_Writer) -> bool {
	w.overlapped = {hEvent = w.event}
	win.ResetEvent(w.event)
	if !win.WriteFile(w.handle, raw_data(w.buffer), u32(w.length), nil, &w.overlapped) && win.GetLastError() != WIN_IO_PENDING {
		win_writer_close(w)
		return false
	}
	w.pending = true
	return true
}

// Looks whether the last piece is written. Does not wait.
win_writer_finish :: proc(w: ^Win_Writer) -> (open: bool) {
	if w.handle == nil do return false
	if !w.pending do return true
	n: u32
	if !win.GetOverlappedResult(w.handle, &w.overlapped, &n, false) {
		if win.GetLastError() == WIN_IO_INCOMPLETE do return true
		w.pending = false
		win_writer_close(w)
		return false
	}
	w.pending = false
	w.length -= int(n)
	if w.length <= 0 do return true
	copy(w.buffer, w.buffer[n:]) // a socket may take less
	return writer_start(w)
}

win_writer_close :: proc(w: ^Win_Writer) {
	if w.handle == nil do return
	if w.pending {
		n: u32
		win.CancelIoEx(w.handle, &w.overlapped)
		win.GetOverlappedResult(w.handle, &w.overlapped, &n, true)
		w.pending = false
	}
	if !w.shared do win.CloseHandle(w.handle)
	w.handle = nil
}

win_writer_destroy :: proc(w: ^Win_Writer) {
	win_writer_close(w)
	if w.event != nil do win.CloseHandle(w.event)
	if w.buffer != nil do mem.zero_explicit(raw_data(w.buffer), len(w.buffer)) // it may have been a secret
	delete(w.buffer, runtime.heap_allocator())
	w^ = {}
}

// ---------------------------------------------------------------------------------------------------------------------
// Pipes

PIPE_PREFIX :: `\\.\pipe\`

// The server side of a pipe with a new name, or with `name`, for one client on this machine that belongs to this user. Overlapped.
win_pipe_create :: proc(name: string, readable, writable: bool, buffer := u32(WIN_IO_CHUNK)) -> (handle: win.HANDLE, error: Win_Error) {
	ACCESS_INBOUND :: 1
	ACCESS_OUTBOUND :: 2
	OVERLAPPED_IO :: 0x40000000
	FIRST_INSTANCE :: 0x00080000 // fails when somebody else has made the name
	REJECT_REMOTE :: 0x8 // and bytes, blocking
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	p: Win_Private
	if !win_private_init(&p) do return nil, WIN_ACCESS_DENIED
	defer win_private_destroy(&p)
	mode := u32(OVERLAPPED_IO | FIRST_INSTANCE) | (ACCESS_INBOUND if readable else 0) | (ACCESS_OUTBOUND if writable else 0)
	h := win.CreateNamedPipeW(win_path(name), mode, REJECT_REMOTE, 1, buffer, buffer, 0, &p.attributes)
	if h == win.INVALID_HANDLE_VALUE do return nil, win.GetLastError()
	return h, 0
}

win_pipe_name :: proc(allocator := context.temp_allocator) -> string {
	return strings.concatenate({PIPE_PREFIX, "hypercode-", generate_uuid(context.temp_allocator)}, allocator)
}

// A pipe between the editor, which uses its end overlapped, and a child, which gets an ordinary handle.
@(private = "file")
child_pipe :: proc(child_reads: bool) -> (ours, child: win.HANDLE, error: Win_Error) {
	name := win_pipe_name()
	ours, error = win_pipe_create(name, !child_reads, child_reads)
	if error != 0 do return
	// The attributes are what the library of Node needs to ask for the kind of the pipe
	access := win.GENERIC_READ | win.FILE_WRITE_ATTRIBUTES if child_reads else win.GENERIC_WRITE | win.FILE_READ_ATTRIBUTES
	child = win.CreateFileW(win_path(name), access, 0, nil, win.OPEN_EXISTING, 0, nil)
	if child == win.INVALID_HANDLE_VALUE {
		error = win.GetLastError()
		win.CloseHandle(ours)
		return nil, nil, error
	}
	return ours, child, 0
}

// A program with pipes for stdin, stdout and stderr. The struct must stay where it is.
Win_Child :: struct {
	process, job:   win.HANDLE,
	pid:            u32,
	stdin:          Win_Writer,
	stdout, stderr: Win_Reader,
}

// Free with win_child_destroy, also after an error. `o` needs no handles and no job.
win_child_start :: proc(c: ^Win_Child, o: Win_Spawn, kill_on_close: bool) -> Win_Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	o := o
	defer for h in o.handles do if h != nil do win.CloseHandle(h)
	ours: [3]win.HANDLE
	error: Win_Error
	for i in 0 ..< 3 {
		ours[i], o.handles[i], error = child_pipe(i == 0)
		if error != 0 {
			for h in ours[:i] do win.CloseHandle(h)
			return error
		}
	}
	ok := win_writer_init(&c.stdin, ours[0])
	ok = win_reader_init(&c.stdout, ours[1]) && ok
	ok = win_reader_init(&c.stderr, ours[2]) && ok
	c.job = win_job_create(kill_on_close)
	if !ok || c.job == nil do return win.GetLastError()
	o.job = c.job
	c.process, c.pid, error = win_spawn(o)
	return error
}

win_child_destroy :: proc(c: ^Win_Child) {
	win_writer_destroy(&c.stdin)
	win_reader_destroy(&c.stdout)
	win_reader_destroy(&c.stderr)
	if c.process != nil do win.CloseHandle(c.process)
	if c.job != nil do win.CloseHandle(c.job)
	c^ = {}
}

win_is_signalled :: proc(handle: win.HANDLE) -> bool {
	return handle != nil && win.WaitForSingleObject(handle, 0) == 0
}

// Waits until one of the handles that are not nil is signalled. A negative time is for ever.
win_wait_any :: proc(milliseconds: int, handles: ..win.HANDLE) {
	list: [16]win.HANDLE
	n := 0
	for h in handles do if h != nil {
		list[n] = h
		n += 1
	}
	time_limit := win.INFINITE if milliseconds < 0 else u32(milliseconds)
	if n == 0 {
		time.sleep(time.Duration(min(milliseconds, 20) if milliseconds >= 0 else 20) * time.Millisecond)
		return
	}
	if win.WaitForMultipleObjects(u32(n), &list[0], false, time_limit) == win.WAIT_FAILED do time.sleep(10 * time.Millisecond)
}

// ---------------------------------------------------------------------------------------------------------------------
// Looking for programs

WIN_EXECUTABLE_EXTENSIONS :: [4]string{".exe", ".com", ".cmd", ".bat"} // an .exe is best: it needs no cmd.exe

// Looks a name up in the folders of a PATH; only in absolute ones, so never in the current folder. A name with an extension that can run is
// only looked up as it is. "" when there is none.
win_find_program :: proc(name, search_path: string, allocator := context.temp_allocator) -> string {
	if name == "" || strings.contains_any(name, "/\\:") do return ""
	has_extension := false
	for e in WIN_EXECUTABLE_EXTENSIONS do if len(name) > len(e) && strings.equal_fold(name[len(name) - len(e):], e) do has_extension = true
	rest := search_path
	for part in strings.split_iterator(&rest, ";") {
		folder := strings.trim_right(strings.trim(strings.trim_space(part), `"`), "/\\")
		if !win_is_full_path(strings.concatenate({folder, "/"}, context.temp_allocator)) do continue
		if has_extension {
			path := strings.concatenate({folder, "/", name}, context.temp_allocator)
			if win_is_program(path) do return win_editor_path(path, allocator)
			continue
		}
		for e in WIN_EXECUTABLE_EXTENSIONS {
			path := strings.concatenate({folder, "/", name, e}, context.temp_allocator)
			if win_is_program(path) do return win_editor_path(path, allocator)
		}
	}
	return ""
}

// A file that can be started. The links that the Store makes for its programs cannot be opened, but they can be started.
win_is_program :: proc(path: string) -> bool {
	known := false
	for e in WIN_EXECUTABLE_EXTENSIONS do if len(path) > len(e) && strings.equal_fold(path[len(path) - len(e):], e) do known = true
	if !known || !win_is_full_path(path) do return false
	st, error := win_stat_or_link(path)
	return error == 0 && !win_is_folder(st)
}

@(private = "file")
win_stat_or_link :: proc(path: string) -> (st: Win_Stat, error: Win_Error) {
	st, error = win_stat(path, true)
	if error != 0 do st, error = win_stat(path, false)
	return
}
