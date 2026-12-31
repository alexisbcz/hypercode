// Written for Hypercode; a copy of src/lsp/process.odin, because packages at this level only import `base`
// A child process with pipes for stdin, stdout and stderr. This file is OS-neutral; process_<os>.odin provides the os_ procs.
//
// One I/O thread per process moves the bytes and one thread waits for the exit. The owner calls every proc from one thread; no
// call blocks. The callbacks run on the I/O thread.
package dap

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
@(require) import "hc:base"

Process_Error :: enum u8 {
	None,
	No_Pipe,
	Not_Found,
	Working_Directory, // does not exist or cannot be entered
	Exec_Failed, // the file exists but cannot be executed
	Thread_Failed,
}

Process_Exit :: struct {
	code:   int, // exit code, or 128 + signal
	signal: int, // 0 = exited normally
}

// All strings are only read during process_spawn.
Process_Options :: struct {
	command:           string, // absolute path; see find_executable
	arguments:         []string, // without argv[0]
	working_directory: string, // "" = that of the editor
	environment:       []string, // complete, as "NAME=value"; see build_environment

	keep_without_output: bool, // do not end the process when it closes stdout, because it talks through a socket

	data:              rawptr,
	on_output:         proc(data: rawptr, bytes: []u8), // stdout; the bytes are borrowed
	on_error_output:   proc(data: rawptr, bytes: []u8), // stderr
	// Runs exactly once after a successful process_spawn, also after process_destroy, and is the last callback.
	on_exit:           proc(data: rawptr, status: Process_Exit),
}

// How long a process may ignore SIGTERM before it is killed.
@(private)
PROCESS_KILL_DELAY :: 3 * time.Second
// A child of the adapter may keep the pipes open after the adapter is gone; this much silence ends the output.
@(private)
PROCESS_FLUSH_DELAY :: 250 * time.Millisecond

Process :: struct {
	using _os:    Os_Process,
	allocator:    runtime.Allocator,
	refs:         int, // owner, I/O thread, wait thread; atomic
	options:      Process_Options, // only the callbacks are valid

	// Guarded by `mutex`.
	mutex:        sync.Mutex,
	input:        [dynamic]u8, // input[input_start:] is not sent yet
	input_start:  int,
	close_input:  bool, // close stdin once everything is sent
	input_closed: bool,
	terminating:  bool,
	kill_at:      time.Tick,
	exited:       bool, // reaped: the pid must not be used any more
	status:       Process_Exit,
}

// The Process is owned by the caller; `allocator` must be usable from any thread.
process_spawn :: proc(options: Process_Options, allocator := context.allocator) -> (p: ^Process, err: Process_Error) {
	p = new(Process, allocator)
	p.allocator = allocator
	p.options = options
	p.options.command = ""
	p.options.arguments = nil
	p.options.working_directory = ""
	p.options.environment = nil
	p.input.allocator = allocator
	p.refs = 1
	if err = os_process_spawn(p, options); err != .None {
		process_release(p)
		return nil, err
	}
	return
}

// Terminates the process, if it still runs, and forgets it. The handle is invalid afterwards. nil is allowed.
process_destroy :: proc(p: ^Process) {
	if p == nil do return
	process_close_input(p)
	process_terminate(p)
	process_release(p)
}

// Queues bytes for stdin. They are copied. False once the process cannot read them any more.
process_write :: proc(p: ^Process, chunks: ..[]u8) -> bool {
	sync.mutex_lock(&p.mutex)
	ok := !p.exited && !p.close_input && !p.input_closed
	if ok do for chunk in chunks do append(&p.input, ..chunk)
	sync.mutex_unlock(&p.mutex)
	if ok do os_process_wake(p)
	return ok
}

// Closes stdin after the queued bytes are sent.
process_close_input :: proc(p: ^Process) {
	sync.mutex_lock(&p.mutex)
	p.close_input = true
	sync.mutex_unlock(&p.mutex)
	os_process_wake(p)
}

// Asks the process and its children to end and kills them after PROCESS_KILL_DELAY.
process_terminate :: proc(p: ^Process) {
	sync.mutex_lock(&p.mutex)
	if !p.exited && !p.terminating {
		p.terminating = true
		p.kill_at = time.tick_add(time.tick_now(), PROCESS_KILL_DELAY)
		os_process_signal(p, force = false)
	}
	sync.mutex_unlock(&p.mutex)
	os_process_wake(p)
}

// 0 after the exit.
process_id :: proc(p: ^Process) -> int {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	return 0 if p.exited else os_process_id(p)
}

@(private)
process_retain :: proc(p: ^Process) {
	sync.atomic_add(&p.refs, 1)
}

@(private)
process_release :: proc(p: ^Process) {
	if sync.atomic_sub(&p.refs, 1) != 1 do return
	os_process_destroy(p)
	delete(p.input)
	free(p, p.allocator)
}

// ---------------------------------------------------------------------------------------------------------------------

Env_Var :: struct {
	name:  string,
	value: Maybe(string), // nil removes the variable
}

// The environment of the editor with `changes` applied, in order. The array and its strings are owned by the caller; use an
// arena.
build_environment :: proc(changes: []Env_Var, allocator: runtime.Allocator) -> []string {
	inherited, _ := os.environ(allocator)
	out := make([dynamic]string, 0, len(inherited) + len(changes), allocator)
	for entry in inherited do append(&out, entry)
	for change in changes {
		for i := 0; i < len(out); {
			if environment_entry_is(out[i], change.name) do ordered_remove(&out, i)
			else do i += 1
		}
		if value, ok := change.value.?; ok do append(&out, strings.concatenate({change.name, "=", value}, allocator))
	}
	return out[:]
}

@(private = "file")
environment_entry_is :: proc(entry, name: string) -> bool {
	if len(entry) <= len(name) || entry[len(name)] != '=' do return false
	when ODIN_OS == .Windows do return strings.equal_fold(entry[:len(name)], name)
	else do return entry[:len(name)] == name
}

// Borrowed from `environment`; "" when the variable is missing.
environment_get :: proc(environment: []string, name: string) -> string {
	for entry in environment do if environment_entry_is(entry, name) do return entry[len(name) + 1:]
	return ""
}

// Looks `name` up in the directories of `search_path`, which has the form of PATH. An absolute path is only checked. Relative
// entries of the search path are skipped, so that a file in the opened project never runs by accident. The result is owned by
// the caller.
find_executable :: proc(name, search_path: string, allocator := context.allocator) -> (path: string, ok: bool) {
	if name == "" do return
	if os.is_absolute_path(name) {
		if !os_is_executable(name) do return
		return strings.clone(name, allocator), true
	}
	if strings.contains_any(name, "/\\") do return // relative to an unknown directory
	when ODIN_OS == .Windows {
		path = base.win_find_program(name, search_path, allocator)
		return path, path != ""
	} else {
		rest := search_path
		for directory in strings.split_iterator(&rest, ":") {
			if !os.is_absolute_path(directory) do continue
			for extension in OS_EXECUTABLE_EXTENSIONS {
				path = strings.concatenate({strings.trim_right(directory, "/\\"), "/", name, extension}, allocator)
				if os_is_executable(path) do return path, true
				delete(path, allocator)
			}
		}
		return "", false
	}
}
