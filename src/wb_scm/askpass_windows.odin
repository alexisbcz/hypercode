// Written for Hypercode; behaviour follows vscode/extensions/git/src/askpass.ts (MIT)
// git and ssh ask for user names, passwords and passphrases by running a program. On Windows a script would need a shell that shows a
// window, so the program is Hypercode itself: with the variable below it hands the question to the running editor through a named pipe that
// only this user can open, prints the answer and ends. An answer is only ever in memory and in the pipe: it is not stored, not logged and
// not an argument of a process. What should be remembered is up to git's credential helpers and the ssh agent.
package wb_scm

import "base:runtime"
import "core:mem"
import "core:os"
import "core:strings"
import win "core:sys/windows"
import "core:time"
import "hc:base"

foreign import askpass_kernel32 "system:Kernel32.lib"
@(private = "file", default_calling_convention = "system")
foreign askpass_kernel32 {
	@(link_name = "ConnectNamedPipe")
	connect_named_pipe :: proc(pipe: win.HANDLE, overlapped: ^win.OVERLAPPED) -> win.BOOL ---
	@(link_name = "DisconnectNamedPipe")
	disconnect_named_pipe :: proc(pipe: win.HANDLE) -> win.BOOL ---
	@(link_name = "WaitNamedPipeW")
	wait_named_pipe :: proc(name: win.wstring, milliseconds: u32) -> win.BOOL ---
}

@(private = "file")
PIPE_VARIABLE :: "HYPERCODE_ASKPASS_PIPE"
@(private = "file")
NOBODY :: "-" // instead of the name of a pipe: fail at once

@(private = "file")
State :: enum u8 {
	Broken,
	Listening,
	Reading,
	Answered, // waits until the other side has read it and closes
}

// One per git process that may ask. Must stay where it is.
@(private)
Askpass :: struct {
	flow:       ^Flow,
	name:       string,
	pipe:       win.HANDLE,
	state:      State,
	connect:    win.OVERLAPPED,
	connecting: bool,
	event:      win.HANDLE,
	reader:     base.Win_Reader,
	writer:     base.Win_Writer,
	pending:    [dynamic]u8,
}

// nil when the pipe cannot be made; then git runs without a way to ask. End it with askpass_destroy.
@(private)
askpass_create :: proc(f: ^Flow) -> ^Askpass {
	name := base.win_pipe_name(f.allocator)
	pipe, error := base.win_pipe_create(name, true, true, 4096)
	if error != 0 do return nil
	a := new(Askpass, f.allocator)
	a.flow, a.name, a.pipe = f, name, pipe
	a.pending.allocator = f.allocator
	a.event = win.CreateEventW(nil, true, false, nil)
	reader_ok := base.win_reader_init(&a.reader, pipe, shared = true)
	writer_ok := base.win_writer_init(&a.writer, pipe, shared = true)
	if a.event != nil && reader_ok && writer_ok do listen(a)
	if a.state == .Broken {
		askpass_destroy(a)
		return nil
	}
	return a
}

@(private)
askpass_destroy :: proc(a: ^Askpass) {
	if a == nil do return
	if a.connecting {
		n: u32
		win.CancelIoEx(a.pipe, &a.connect)
		win.GetOverlappedResult(a.pipe, &a.connect, &n, true) // the system uses the struct until then
		a.connecting = false
	}
	base.win_reader_destroy(&a.reader)
	base.win_writer_destroy(&a.writer)
	if a.event != nil do win.CloseHandle(a.event)
	if a.pipe != nil do win.CloseHandle(a.pipe)
	a.event, a.pipe = nil, nil
}

// The variables that make git and ssh ask us, appended to `environment`.
@(private)
askpass_environment :: proc(a: ^Askpass, environment: ^[dynamic]string) {
	allocator := environment.allocator
	buffer: [32768]u16
	n := win.GetModuleFileNameW(nil, win.LPWSTR(raw_data(buffer[:])), len(buffer))
	program := base.win_from_wide(buffer[:n], allocator) if n > 0 && int(n) < len(buffer) else ""
	append(
		environment,
		strings.concatenate({"GIT_ASKPASS=", program}, allocator),
		strings.concatenate({"SSH_ASKPASS=", program}, allocator),
		"SSH_ASKPASS_REQUIRE=force",
		strings.concatenate({PIPE_VARIABLE, "=", a.name if a != nil else NOBODY}, allocator),
	)
}

@(private = "file")
listen :: proc(a: ^Askpass) {
	PIPE_CONNECTED :: 535
	a.connect = {hEvent = a.event}
	win.ResetEvent(a.event)
	a.state = .Listening
	if connect_named_pipe(a.pipe, &a.connect) do return // the event is set
	switch win.GetLastError() {
	case base.WIN_IO_PENDING: a.connecting = true
	case PIPE_CONNECTED: win.SetEvent(a.event)
	case: a.state = .Broken
	}
}

@(private = "file")
hang_up :: proc(a: ^Askpass) {
	base.win_reader_close(&a.reader)
	base.win_writer_close(&a.writer)
	clear(&a.pending)
	disconnect_named_pipe(a.pipe)
	listen(a)
}

// What to wait for before the next askpass_poll; may be nil.
@(private)
askpass_event :: proc(a: ^Askpass) -> win.HANDLE {
	if a == nil do return nil
	switch a.state {
	case .Listening: return a.event
	case .Reading: return a.reader.event if a.reader.pending else nil
	case .Answered: return a.writer.event if a.writer.pending else a.reader.event if a.reader.pending else nil
	case .Broken:
	}
	return nil
}

// Goes on as far as possible without waiting, except for the user, who answers a complete question.
@(private)
askpass_poll :: proc(a: ^Askpass, control: ^Process_Control) {
	MAX_QUESTION :: 64 * 1024
	for {
		switch a.state {
		case .Broken: return
		case .Listening:
			if !base.win_is_signalled(a.event) do return
			n: u32
			ok := !a.connecting || bool(win.GetOverlappedResult(a.pipe, &a.connect, &n, false))
			a.connecting = false
			if !ok {
				hang_up(a)
				if a.state == .Listening && !base.win_is_signalled(a.event) do return
				continue
			}
			a.reader.handle, a.writer.handle = a.pipe, a.pipe
			a.state = .Reading
		case .Reading:
			if !base.win_reader_begin(&a.reader) {
				hang_up(a)
				continue
			}
			if !base.win_is_signalled(a.reader.event) do return
			bytes, open := base.win_reader_finish(&a.reader)
			append(&a.pending, ..bytes)
			end := strings.index_byte(string(a.pending[:]), 0)
			if end >= 0 {
				answer(a, string(a.pending[:end]), control)
				a.state = .Answered
			} else if !open || len(a.pending) > MAX_QUESTION {
				hang_up(a)
			}
		case .Answered:
			open := base.win_writer_finish(&a.writer)
			if a.writer.pending do return
			mem.zero_explicit(raw_data(a.writer.buffer), len(a.writer.buffer))
			if open && base.win_reader_begin(&a.reader) {
				if !base.win_is_signalled(a.reader.event) do return
				if _, still_open := base.win_reader_finish(&a.reader); still_open do continue
			}
			hang_up(a)
		}
	}
}

@(private = "file")
answer :: proc(a: ^Askpass, text: string, control: ^Process_Control) {
	question := strings.clone(text, a.flow.allocator)
	hint, _, prompt := strings.partition(question, "\n")
	secret: []u8
	ok := false
	if !process_is_cancelled(control) {
		given, given_ok := flow_ask_secret(a.flow, hint, prompt)
		secret, ok = transmute([]u8)given, given_ok
	}
	defer if len(secret) > 0 {
		mem.zero_explicit(raw_data(secret), len(secret))
		delete(secret, runtime.heap_allocator())
	}
	// A line break would end the answer early
	if strings.index_any(string(secret), "\n\r\x00") >= 0 || len(secret) + 2 > len(a.writer.buffer) do ok = false
	if !ok {
		base.win_writer_begin(&a.writer, transmute([]u8)string("0\n"))
		return
	}
	reply := make([]u8, len(secret) + 2, runtime.heap_allocator())
	defer {
		mem.zero_explicit(raw_data(reply), len(reply))
		delete(reply, runtime.heap_allocator())
	}
	reply[0] = '1'
	copy(reply[1:], secret)
	reply[len(reply) - 1] = '\n'
	base.win_writer_begin(&a.writer, reply)
}

// ---------------------------------------------------------------------------------------------------------------------
// The other side

// For the start of the program, before anything else. When git or ssh has started this process to ask a question, that is done here;
// `is_helper` is true then, and the process must end with `exit_code`. The variable alone does not count: a program that git starts, such as
// a hook, may open a file in Hypercode.
askpass_run_as_helper :: proc() -> (is_helper: bool, exit_code: int) {
	name := base.win_environment(PIPE_VARIABLE)
	if name == "" || len(os.args) != 2 do return false, 0
	if base.win_exists(os.args[1]) do return false, 0
	return true, 0 if name != NOBODY && ask_editor(name, os.args[1]) else 1
}

@(private = "file")
ask_editor :: proc(name, prompt: string) -> bool {
	PIPE_BUSY :: 231
	IDENTIFICATION_ONLY :: 0x00100000 | 0x00010000
	if !strings.has_prefix(name, base.PIPE_PREFIX + "hypercode-") do return false
	pipe: win.HANDLE
	for {
		pipe = win.CreateFileW(base.win_path(name), win.GENERIC_READ | win.GENERIC_WRITE, 0, nil, win.OPEN_EXISTING, IDENTIFICATION_ONLY, nil)
		if pipe != win.INVALID_HANDLE_VALUE do break
		if win.GetLastError() != PIPE_BUSY do return false // the editor is gone
		if !wait_named_pipe(base.win_path(name), 1000) do time.sleep(50 * time.Millisecond) // another question is being answered
	}
	defer win.CloseHandle(pipe)
	question := strings.concatenate({base.win_environment("SSH_ASKPASS_PROMPT"), "\n", prompt, "\x00"}, context.temp_allocator)
	if base.win_write_all(pipe, transmute([]u8)question) != 0 do return false
	buffer: [base.WIN_IO_CHUNK]u8
	defer mem.zero_explicit(&buffer[0], len(buffer))
	length := 0
	for length < len(buffer) {
		n: u32
		if !win.ReadFile(pipe, &buffer[length], u32(len(buffer) - length), &n, nil) || n == 0 do return false
		length += int(n)
		if buffer[length - 1] == '\n' do break
	}
	if length < 2 || buffer[0] != '1' || buffer[length - 1] != '\n' do return false
	return base.win_write_all(win.GetStdHandle(win.STD_OUTPUT_HANDLE), buffer[1:length]) == 0
}
