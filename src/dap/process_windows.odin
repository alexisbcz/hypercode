// Written for Hypercode; a copy of src/lsp/process_windows.odin, because packages at this level only import `base`
// Windows side of process.odin: overlapped pipes, one thread, and a job that ends with the process.
package dap

import "base:runtime"
import "core:sync"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "hc:base"

@(private)
Os_Process :: struct {
	child: base.Win_Child, // of the I/O thread once it runs, except `job` and `pid`
	wake:  win.HANDLE, // event
}

@(private)
os_process_destroy :: proc(p: ^Process) {
	base.win_child_destroy(&p.child) // the last handle of the job: whatever is left in it ends
	if p.wake != nil do win.CloseHandle(p.wake)
	p.wake = nil
}

@(private)
os_process_wake :: proc(p: ^Process) {
	win.SetEvent(p.wake)
}

@(private)
os_process_id :: proc(p: ^Process) -> int {
	return int(p.child.pid)
}

// The caller holds `mutex` and has checked `exited`. There is no SIGTERM: the end of its input asks an adapter to leave, and what
// does not is killed by the I/O thread later.
@(private)
os_process_signal :: proc(p: ^Process, force: bool) {
	if force do base.win_job_terminate(p.child.job)
	else do p.close_input = true
}

@(private)
os_is_executable :: proc(path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return base.win_is_program(path)
}

@(private)
os_process_spawn :: proc(p: ^Process, options: Process_Options) -> Process_Error {
	p.wake = win.CreateEventW(nil, false, false, nil)
	if p.wake == nil do return .No_Pipe
	error := base.win_child_start(&p.child, {
		executable  = options.command,
		arguments   = options.arguments,
		environment = options.environment,
		directory   = options.working_directory,
	}, true)
	switch {
	case error == base.WIN_DIRECTORY: return .Working_Directory
	case base.win_is_missing(error): return .Not_Found
	case error != 0: return .Exec_Failed
	}

	// The thread gets the default context: the owner's may hold allocators that belong to its thread.
	process_retain(p)
	if thread.create_and_start_with_data(p, io_thread, self_cleanup = true, name = "dap io") == nil {
		process_release(p)
		base.win_job_terminate(p.child.job)
		return .Thread_Failed
	}
	return .None
}

@(private = "file")
io_thread :: proc(data: rawptr) {
	p := cast(^Process)data
	defer process_release(p)
	c := &p.child

	// Hands over what has arrived. Returns false at the end of the stream.
	forward :: proc(p: ^Process, r: ^base.Win_Reader, call: proc(data: rawptr, bytes: []u8)) -> bool {
		bytes, open := base.win_reader_finish(r)
		if len(bytes) > 0 && call != nil do call(p.options.data, bytes)
		return open
	}

	exited := false
	status: Process_Exit
	last_output: time.Tick
	for {
		if !exited && base.win_is_signalled(c.process) {
			status = {base.win_exit_code(c.process), 0}
			exited = true
			last_output = time.tick_now()
			sync.mutex_lock(&p.mutex)
			base.win_job_terminate(c.job) // helpers that the adapter left behind
			p.status = status
			p.exited = true
			sync.mutex_unlock(&p.mutex)
		}

		sync.mutex_lock(&p.mutex)
		terminating, kill_at := p.terminating, p.kill_at
		if !base.win_writer_finish(&c.stdin) || exited {
			base.win_writer_close(&c.stdin) // the adapter closed its end
		} else if p.input_start < len(p.input) {
			taken, _ := base.win_writer_begin(&c.stdin, p.input[p.input_start:])
			p.input_start += taken
		}
		if c.stdin.handle == nil || p.input_start == len(p.input) {
			clear(&p.input)
			p.input_start = 0
			if p.close_input && !c.stdin.pending do base.win_writer_close(&c.stdin)
		}
		if c.stdin.handle == nil do p.input_closed = true
		sync.mutex_unlock(&p.mutex)

		if c.stdout.handle != nil && !base.win_reader_begin(&c.stdout) do output_closed(p)
		base.win_reader_begin(&c.stderr)
		if exited && c.stdout.handle == nil && c.stderr.handle == nil do break

		timeout := -1
		if exited {
			remaining := PROCESS_FLUSH_DELAY - time.tick_since(last_output)
			if remaining <= 0 do break // its output has dried up
			timeout = int(remaining / time.Millisecond) + 1
		} else if terminating {
			remaining := time.tick_diff(time.tick_now(), kill_at)
			if remaining <= 0 {
				sync.mutex_lock(&p.mutex)
				os_process_signal(p, force = true)
				sync.mutex_unlock(&p.mutex)
				timeout = 100
			} else {
				timeout = int(remaining / time.Millisecond) + 1
			}
		}
		base.win_wait_any(
			timeout,
			p.wake,
			c.process if !exited else nil,
			c.stdout.event if c.stdout.pending else nil,
			c.stderr.event if c.stderr.pending else nil,
			c.stdin.event if c.stdin.pending else nil,
		)
		if c.stderr.pending && base.win_is_signalled(c.stderr.event) {
			last_output = time.tick_now()
			forward(p, &c.stderr, p.options.on_error_output)
		}
		if c.stdout.pending && base.win_is_signalled(c.stdout.event) {
			last_output = time.tick_now()
			if !forward(p, &c.stdout, p.options.on_output) do output_closed(p)
		}
	}
	if p.options.on_exit != nil do p.options.on_exit(p.options.data, status)
}

@(private = "file")
output_closed :: proc(p: ^Process) {
	if !p.options.keep_without_output do process_terminate(p) // an adapter that cannot answer any more is useless
}
