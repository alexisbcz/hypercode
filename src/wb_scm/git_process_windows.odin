// Written for Hypercode; behaviour follows vscode/extensions/git/src/git.ts (MIT)
// Runs one git process and waits for it, on the thread of a flow (see flow.odin). The process gets a hidden console of its own: git, ssh
// and hooks cannot talk to anybody there, and everything they start can be interrupted together. The Windows counterpart of
// git_process_posix.odin.
package wb_scm

import "base:runtime"
import "core:sync"
import "core:time"
import "hc:base"

// How long a cancelled process may take to clean up its lock files.
@(private = "file")
KILL_DELAY :: 3 * time.Second
// Helpers such as the daemon that remembers credentials keep the pipes open after git has ended.
@(private = "file")
DRAIN_DELAY :: 200 * time.Millisecond

// Lets other threads end the process.
@(private)
Process_Control :: struct {
	mutex:     sync.Mutex,
	pid:       u32, // 0 = not running. The process cannot be replaced by another one with its number while `mutex` is held
	cancelled: bool,
	kill_at:   time.Tick,
}

@(private)
Process_Options :: struct {
	executable:  string, // absolute
	arguments:   []string,
	environment: []string,
	directory:   string,
	stdin:       []u8,
	max_output:  int, // the process ends when it writes more
	data:        rawptr,
	on_stderr:   proc(data: rawptr, bytes: []u8), // on this thread
	askpass:     ^Askpass, // or nil
}

@(private)
Process_Failure :: enum u8 {
	None,
	Not_Found,
	No_Directory,
	Cannot_Start,
	Too_Much_Output,
	Cancelled,
}

@(private)
Process_Result :: struct {
	stdout, stderr: []u8,
	exit_code:      int,
	failure:        Process_Failure,
}

@(private)
process_cancel :: proc(p: ^Process_Control) {
	sync.mutex_guard(&p.mutex)
	if p.cancelled do return
	p.cancelled = true
	p.kill_at = time.tick_add(time.tick_now(), KILL_DELAY)
	if p.pid > 0 && !base.win_interrupt(p.pid) do p.kill_at = time.tick_now()
}

@(private)
process_is_cancelled :: proc(p: ^Process_Control) -> bool {
	sync.mutex_guard(&p.mutex)
	return p.cancelled
}

// Pointers in the result come from `allocator`.
@(private)
process_run :: proc(control: ^Process_Control, options: Process_Options, allocator: runtime.Allocator) -> (result: Process_Result) {
	heap := runtime.heap_allocator()
	environment := make([dynamic]string, 0, len(options.environment) + 1, heap)
	defer delete(environment)
	append(&environment, ..options.environment)
	// Else cmd.exe and others look for programs in the current folder, the repository, first
	append(&environment, "NoDefaultCurrentDirectoryInExePath=1")

	child: base.Win_Child
	defer base.win_child_destroy(&child)
	{
		sync.mutex_guard(&control.mutex)
		if control.cancelled {
			result.failure = .Cancelled
			return
		}
		// Not killed with the job: git leaves daemons behind on purpose
		error := base.win_child_start(&child, {executable = options.executable, arguments = options.arguments, environment = environment[:], directory = options.directory}, false)
		if error != 0 {
			result.failure = .No_Directory if error == base.WIN_DIRECTORY else .Not_Found if base.win_is_missing(error) else .Cannot_Start
			return
		}
		control.pid = child.pid
	}

	stdout := make([dynamic]u8, heap)
	defer delete(stdout)
	stderr := make([dynamic]u8, heap)
	defer delete(stderr)
	input := options.stdin
	max_output := options.max_output if options.max_output > 0 else 512 * 1024 * 1024
	exited := false
	drain_until, kill_at: time.Tick
	stopping := false

	for {
		if !exited {
			sync.mutex_guard(&control.mutex)
			if base.win_is_signalled(child.process) {
				exited = true
				control.pid = 0
				drain_until = time.tick_add(time.tick_now(), DRAIN_DELAY)
			} else if control.cancelled && time.tick_diff(time.tick_now(), control.kill_at) <= 0 || stopping && time.tick_diff(time.tick_now(), kill_at) <= 0 {
				base.win_job_terminate(child.job)
			}
		}

		if base.win_writer_finish(&child.stdin) && !child.stdin.pending {
			if len(input) == 0 || exited {
				base.win_writer_close(&child.stdin)
			} else {
				taken, _ := base.win_writer_begin(&child.stdin, input)
				input = input[taken:]
			}
		}
		base.win_reader_begin(&child.stdout)
		base.win_reader_begin(&child.stderr)
		open := child.stdout.handle != nil || child.stderr.handle != nil
		if exited && (!open || time.tick_diff(time.tick_now(), drain_until) <= 0) do break

		base.win_wait_any(
			20 if exited else 50,
			child.process if !exited else nil,
			child.stdout.event if child.stdout.pending else nil,
			child.stderr.event if child.stderr.pending else nil,
			child.stdin.event if child.stdin.pending else nil,
			askpass_event(options.askpass),
		)
		if child.stdout.pending && base.win_is_signalled(child.stdout.event) {
			bytes, _ := base.win_reader_finish(&child.stdout)
			append(&stdout, ..bytes)
			if len(stdout) > max_output && result.failure == .None {
				result.failure = .Too_Much_Output
				sync.mutex_guard(&control.mutex)
				stopping, kill_at = true, time.tick_add(time.tick_now(), KILL_DELAY)
				if control.pid > 0 && !base.win_interrupt(control.pid) do kill_at = time.tick_now()
				base.win_reader_close(&child.stdout)
			}
		}
		if child.stderr.pending && base.win_is_signalled(child.stderr.event) {
			bytes, _ := base.win_reader_finish(&child.stderr)
			if len(stderr) < 4 * 1024 * 1024 do append(&stderr, ..bytes)
			if len(bytes) > 0 && options.on_stderr != nil do options.on_stderr(options.data, bytes)
		}
		if options.askpass != nil && !exited do askpass_poll(options.askpass, control)
	}

	result.exit_code = base.win_exit_code(child.process)
	result.stdout = make([]u8, len(stdout), allocator)
	copy(result.stdout, stdout[:])
	result.stderr = make([]u8, len(stderr), allocator)
	copy(result.stderr, stderr[:])
	if process_is_cancelled(control) do result.failure = .Cancelled
	return
}

@(private)
path_is_executable :: proc(path: string) -> bool {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	return base.win_is_program(path)
}
