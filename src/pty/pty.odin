// Ported from vscode/src/vs/platform/terminal/node/terminalProcess.ts (MIT)
// A process running in a pseudo-terminal. This file is OS-neutral; each pty_<os>.odin provides the procs with an os_ prefix.
//
// One I/O thread per process moves bytes between the terminal device and two buffers, and one thread waits for the exit.
// The consumer owns the Pty and calls every proc here from a single thread (the main thread in Hypercode); no call blocks.
// Back-pressure: when the consumer falls behind by HIGH_WATER bytes the I/O thread stops reading, so the kernel buffer fills
// up and the program blocks in write(). Reading resumes below LOW_WATER.
package pty

import "base:runtime"
@(require) import "core:strings"
import "core:sync"

HIGH_WATER :: 1 << 20
LOW_WATER :: 1 << 18

Size :: struct {
	cols, rows:         u16,
	width_px, height_px: u16, // whole grid in device pixels, 0 = unknown
}

Env_Var :: struct {
	name:  string,
	value: Maybe(string), // nil removes the variable
}

Error :: enum {
	None,
	Out_Of_Memory,
	No_Device,           // no pseudo-terminal available
	Thread_Failed,
	Fork_Failed,
	Shell_Not_Found,
	Working_Directory,   // cwd does not exist or cannot be entered
	Exec_Failed,         // the shell exists but cannot be executed
}

Signal :: enum {
	Hangup,
	Interrupt,
	Quit,
	Terminate,
	Kill,
	Continue,
	User_1,
	User_2,
}

// All strings are only read during `spawn`.
Options :: struct {
	shell:       string,    // path or a name to look up in PATH; "" = the user's login shell
	args:        []string,  // without argv[0]
	login:       bool,      // start argv[0] with '-', which makes every common shell a login shell
	cwd:         string,    // "" = the home directory
	env:         []Env_Var, // applied last, on top of the inherited environment and the terminal variables
	size:        Size,
	term:        string,    // TERM; "" = "xterm-256color"
	program:     string,    // TERM_PROGRAM; "" removes it
	version:     string,    // TERM_PROGRAM_VERSION; "" removes it
	locale:      string,    // LANG when the environment has no locale (apps started from Finder); "" = "en_US.UTF-8"

	// Runs on a background thread, or on the consumer's thread, whenever `read` or `exit_status` may have news. It may only
	// schedule work for the consumer's thread; calling anything in this package from it deadlocks. Not called after `destroy`.
	notify_data: rawptr,
	notify:      proc(data: rawptr),
}

Exit_Status :: struct {
	code:   int, // exit code, or 128 + signal
	signal: int, // 0 = exited normally
}

Pty :: struct {
	using _os:     Os_State,
	allocator:     runtime.Allocator,
	notify_data:   rawptr,
	notify:        proc(data: rawptr),
	refs:          int, // consumer, I/O thread, wait thread; atomic

	// Guarded by `mutex`.
	mutex:         sync.Mutex,
	output:        [dynamic]u8, // from the process; output[output_start:] is unread
	output_start:  int,
	input:         [dynamic]u8, // to the process; input[input_start:] is unsent
	input_start:   int,
	paused:        bool, // back-pressure is active
	notified:      bool, // `notify` ran and the consumer has not looked since
	closing:       bool, // `destroy` was called
	exited:        bool, // the process was reaped; its pid must not be used any more
	output_closed: bool, // the I/O thread read everything
	status:        Exit_Status,
	size:          Size,
}

// Starts the shell. The Pty is owned by the caller; `allocator` must be usable from any thread.
spawn :: proc(options: Options, allocator := context.allocator) -> (p: ^Pty, err: Error) {
	context.allocator = allocator
	new_pty, alloc_err := new(Pty, allocator)
	if alloc_err != nil do return nil, .Out_Of_Memory
	new_pty.allocator = allocator
	new_pty.notify_data = options.notify_data
	new_pty.notify = options.notify
	new_pty.output.allocator = allocator
	new_pty.input.allocator = allocator
	new_pty.refs = 1
	new_pty.size = options.size
	if new_pty.size.cols == 0 do new_pty.size.cols = 80
	if new_pty.size.rows == 0 do new_pty.size.rows = 24
	if err = os_spawn(new_pty, options); err != .None {
		release(new_pty)
		return nil, err
	}
	return new_pty, .None
}

// Hangs up the terminal and forgets it. The process group gets SIGHUP and, if it ignores that, is killed a few seconds later
// by a background thread, which also frees the memory. The handle is invalid afterwards.
destroy :: proc(p: ^Pty) {
	if p == nil do return
	sync.mutex_lock(&p.mutex)
	p.closing = true
	p.notify = nil
	if !p.exited do os_signal(p, .Hangup)
	sync.mutex_unlock(&p.mutex)
	os_wake(p)
	release(p)
}

// Copies unread output into `buf`. 0 means that nothing is waiting; see `exit_status` for the end.
read :: proc(p: ^Pty, buf: []u8) -> int {
	sync.mutex_lock(&p.mutex)
	p.notified = false
	n := copy(buf, p.output[p.output_start:])
	p.output_start += n
	unread := len(p.output) - p.output_start
	if unread == 0 {
		clear(&p.output)
		p.output_start = 0
	}
	resume := p.paused && unread < LOW_WATER
	if resume do p.paused = false
	sync.mutex_unlock(&p.mutex)
	if resume do os_wake(p)
	return n
}

unread_length :: proc(p: ^Pty) -> int {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	return len(p.output) - p.output_start
}

// Queues `data` for the process. The bytes are copied. False once the process is gone.
write :: proc(p: ^Pty, data: []u8) -> bool {
	if len(data) == 0 do return true
	sync.mutex_lock(&p.mutex)
	if p.exited || p.output_closed || p.closing {
		sync.mutex_unlock(&p.mutex)
		return false
	}
	_, append_err := append(&p.input, ..data)
	sync.mutex_unlock(&p.mutex)
	if append_err != nil do return false
	os_wake(p)
	return true
}

// Bytes that the process has not accepted yet.
unsent_length :: proc(p: ^Pty) -> int {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	return len(p.input) - p.input_start
}

// The foreground process group gets SIGWINCH.
resize :: proc(p: ^Pty, size: Size) -> bool {
	if size.cols == 0 || size.rows == 0 do return false
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	if p.size == size do return true
	if p.output_closed || !os_resize(p, size) do return false
	p.size = size
	return true
}

// Signals the shell's process group and the foreground process group.
signal :: proc(p: ^Pty, sig: Signal) -> bool {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	return !p.exited && os_signal(p, sig)
}

// ok is true once the process has exited AND `read` returned all its output.
exit_status :: proc(p: ^Pty) -> (status: Exit_Status, ok: bool) {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	return p.status, p.exited && p.output_closed && p.output_start == len(p.output)
}

// The shell's process id, 0 after it exited.
shell_pid :: proc(p: ^Pty) -> int {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	return 0 if p.exited else os_shell_pid(p)
}

// Leader of the process group that owns the terminal: the running command, or the shell at its prompt. 0 = unknown.
foreground_pid :: proc(p: ^Pty) -> int {
	sync.mutex_lock(&p.mutex)
	defer sync.mutex_unlock(&p.mutex)
	return 0 if p.exited || p.output_closed else os_foreground_pid(p)
}

// A command is running in the foreground, so closing would interrupt it.
is_busy :: proc(p: ^Pty) -> bool {
	pid := foreground_pid(p)
	return pid != 0 && pid != shell_pid(p)
}

// Name of the foreground program for tab titles, e.g. "zsh" or "vim". "" = unknown. The caller owns the string.
foreground_process_name :: proc(p: ^Pty, allocator := context.allocator) -> string {
	pid := foreground_pid(p)
	if pid == 0 do return ""
	return os_process_name(pid, allocator)
}

// Current directory of the shell, for terminals without shell integration. "" = unknown. The caller owns the string.
current_directory :: proc(p: ^Pty, allocator := context.allocator) -> string {
	pid := shell_pid(p)
	if pid == 0 do return ""
	return os_process_directory(pid, allocator)
}

// Path of the user's login shell. The caller owns the string.
default_shell :: proc(allocator := context.allocator) -> string {
	return os_default_shell(allocator)
}

// Path of the user's home directory. The caller owns the string.
home_directory :: proc(allocator := context.allocator) -> string {
	return os_home_directory(allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// For the OS files

// Call with `mutex` held after new output or an exit.
@(private)
notify_locked :: proc(p: ^Pty) {
	if p.notified || p.notify == nil do return
	p.notified = true
	p.notify(p.notify_data)
}

@(private)
retain :: proc(p: ^Pty) {
	sync.atomic_add(&p.refs, 1)
}

@(private)
release :: proc(p: ^Pty) {
	if sync.atomic_sub(&p.refs, 1) != 1 do return
	os_destroy(p)
	delete(p.output)
	delete(p.input)
	free(p, p.allocator)
}

// `list` is the inherited environment as "NAME=value" strings. Returns the environment of the shell, all in `allocator`.
@(private)
build_environment :: proc(list: []string, options: Options, cwd: string, allocator: runtime.Allocator) -> []string {
	vars := make([dynamic]string, 0, len(list) + len(options.env) + 8, allocator)
	for entry in list do append(&vars, entry)

	same_name :: proc(a, b: string) -> bool {
		return strings.equal_fold(a, b) when ODIN_OS == .Windows else a == b
	}
	set :: proc(vars: ^[dynamic]string, name: string, value: Maybe(string), allocator: runtime.Allocator) {
		for i := 0; i < len(vars); {
			entry := vars[i]
			if len(entry) > len(name) && entry[len(name)] == '=' && same_name(entry[:len(name)], name) do unordered_remove(vars, i)
			else do i += 1
		}
		text, has_value := value.?
		if !has_value do return
		joined := make([]u8, len(name) + 1 + len(text), allocator)
		copy(joined, name)
		joined[len(name)] = '='
		copy(joined[len(name) + 1:], text)
		append(vars, string(joined))
	}
	has :: proc(vars: []string, name: string) -> bool {
		for entry in vars {
			if len(entry) > len(name) + 1 && entry[len(name)] == '=' && same_name(entry[:len(name)], name) do return true
		}
		return false
	}
	optional :: proc(s: string) -> Maybe(string) {
		if s == "" do return nil
		return s
	}

	// Values that describe the terminal Hypercode itself was started from.
	for name in ([]string{"COLUMNS", "LINES", "TERMCAP", "TERMINFO", "TERM_SESSION_ID", "WINDOWID", "SHLVL", "OLDPWD"}) {
		set(&vars, name, nil, allocator)
	}
	set(&vars, "TERM", options.term if options.term != "" else "xterm-256color", allocator)
	set(&vars, "COLORTERM", "truecolor", allocator)
	set(&vars, "TERM_PROGRAM", optional(options.program), allocator)
	set(&vars, "TERM_PROGRAM_VERSION", optional(options.version), allocator)
	when ODIN_OS != .Windows do set(&vars, "PWD", cwd, allocator)
	if !has(vars[:], "LANG") && !has(vars[:], "LC_ALL") && !has(vars[:], "LC_CTYPE") {
		set(&vars, "LANG", options.locale if options.locale != "" else "en_US.UTF-8", allocator)
	}
	for v in options.env do set(&vars, v.name, v.value, allocator)
	return vars[:]
}
