// Ported from vscode/src/vs/workbench/contrib/terminal/browser/terminalInstance.ts and terminalProcessManager.ts (MIT)
// A terminal session: a libghostty terminal joined to a process in a pseudo-terminal. Everything here runs on the main
// thread, except for the process I/O of package pty and for jobs on copied data (search.odin, links.odin).
package hc_terminal

import "base:runtime"
import "core:math"
import "core:strings"
import "core:sync"
import "hc:base"
import "hc:ghostty"
import "hc:gfx"
import "hc:pty"

// Where the grid is in the window and how large its cells are.
Metrics :: struct {
	origin:      gfx.Vec2, // top-left corner of the first cell, in window points
	scale:       f32,      // device pixels per point
	cell_width:  int,      // device pixels
	cell_height: int,
}

Options :: struct {
	// Process
	no_process:                  bool,     // the owner feeds output (session_feed) and gets input through host.write
	shell:                       string,   // "" = login shell of the user
	args:                        []string,
	login:                       bool,     // start as a login shell (the default profile on macOS)
	cwd:                         string,   // "" = home directory
	env:                         []pty.Env_Var,
	version:                     string,   // of the application, for TERM_PROGRAM_VERSION and XTVERSION
	disable_shell_integration:   bool,
	report_environment:          bool,     // the shell integration sends PATH and friends with each prompt
	path_prefix:                 string,   // put in front of PATH again after the profile ran (environment collections)

	// Emulation
	cols, rows:                  int,      // 0 = 80 x 24
	metrics:                     Metrics,
	scrollback_lines:            int,      // 0 = 1000, as terminal.integrated.scrollback; negative = none
	theme:                       Theme,    // zero = default_theme(true)
	settings:                    Settings, // zero = default_settings()
	snapshot:                    []u8,     // state from session_snapshot to start with

	host:                        Host,
	on_event_data:               rawptr,   // a first listener, so that no early event is missed
	on_event:                    proc(data: rawptr, event: Event),
}

// Behaviour that can change while the session runs (session_set_settings).
Settings :: struct {
	option_as_meta:              ghostty.Option_As_Alt, // terminal.integrated.macOptionIsMeta
	word_separators:             string, // owned by the caller for the life of the session
	scroll_sensitivity:          f32,    // terminal.integrated.mouseWheelScrollSensitivity
	fast_scroll_sensitivity:     f32,    // while alt is held
	scroll_on_input:             bool,
	alt_click_moves_cursor:      bool,
	cursor_style:                ghostty.Cursor_Style,
	cursor_blink:                bool,
	bold_is_bright:              bool,   // terminal.integrated.drawBoldTextInBrightColors
	minimum_contrast:            f32,    // 1 = off
	enable_images:               bool,
	title_reports:               bool,   // CSI 21 t; lets programs read back a title they set, so it is off
}

default_settings :: proc() -> Settings {
	return {
		word_separators         = " ()[]{}',\"`─‘’“”|",
		scroll_sensitivity      = 1,
		fast_scroll_sensitivity = 5,
		scroll_on_input         = true,
		alt_click_moves_cursor  = true,
		cursor_style            = .Block,
		bold_is_bright          = true,
		minimum_contrast        = 4.5,
		enable_images           = true,
	}
}

// The fields below the line are private to this package; read them through the procs.
Session :: struct {
	on_event:            base.Emitter(Event),

	// Readable state
	cols, rows:          int,
	metrics:             Metrics,
	theme:               Theme,
	settings:            Settings,
	cwd:                 Cwd_Detection,
	commands:            Command_Detection,
	prompt:              Prompt_Input,
	marks:               [dynamic]Mark,
	environment:         Shell_Environment, // variables that the shell reported
	integration_status:  Shell_Integration_Status,
	integration_failure: Injection_Failure, // why the shell got no integration script
	shell_type:          Shell_Type,
	prompt_type:         string,
	program_status:      [dynamic]Program_Status, // oldest first
	process_name:        string, // of the foreground process
	shell_path:          string,
	initial_cwd:         string,
	exited:              bool,
	exit_status:         pty.Exit_Status,
	search:              Search,

	// ---
	vt:                  ghostty.Terminal,
	process:             ^pty.Pty,
	host:                Host,
	ctx:                 runtime.Context, // for callbacks from C
	allocator:           runtime.Allocator,
	nonce:               string,
	xtversion:           string,
	wake:                ^Wake,
	read_buffer:         []u8,
	events:              [dynamic]Event,
	parsing:             bool,
	dispatching:         bool,
	closed:              bool,
	frame_requested:     bool,
	render_held:         bool,
	hold_timer:          base.Timer,
	seen_sequences:      map[string]struct{},
	pending_environment: Maybe(Shell_Environment),
	process_check:       base.Run_Once_Scheduler,
	compressor:          Compressor,
	input:               Input,
	selection:           Selection_State,
	frame:               Frame,
	images:              Images,
	links:               Link_Cache,
}

// Lets the I/O thread reach a session that may be gone by the time the main thread runs. Heap allocated, reference counted.
@(private)
Wake :: struct {
	session: ^Session, // main thread only; nil after session_destroy
	refs:    int,      // atomic
}

@(private)
wake_retain :: proc(w: ^Wake) -> ^Wake {
	sync.atomic_add(&w.refs, 1)
	return w
}

@(private)
wake_release :: proc(w: ^Wake) {
	if sync.atomic_sub(&w.refs, 1) == 1 do free(w, runtime.heap_allocator())
}

Create_Error :: union #shared_nil {
	ghostty.Result,
	pty.Error,
}

// Starts a shell, or restores a snapshot without a process. The session is owned by the caller.
session_create :: proc(options: Options, allocator := context.allocator) -> (session: ^Session, err: Create_Error) {
	global_init()
	s := new(Session, allocator)
	s.allocator = allocator
	s.ctx = context
	s.ctx.allocator = allocator
	context.allocator = allocator
	s.host = options.host
	s.cols = options.cols if options.cols > 0 else 80
	s.rows = options.rows if options.rows > 0 else 24
	s.metrics = options.metrics
	if s.metrics.scale == 0 do s.metrics.scale = 1
	s.settings = options.settings if options.settings != {} else default_settings()
	s.events.allocator = allocator
	s.program_status.allocator = allocator
	s.nonce = base.generate_uuid(allocator)
	s.xtversion = strings.concatenate({PROGRAM_NAME, " ", options.version} if options.version != "" else {PROGRAM_NAME}, allocator)
	s.wake = new(Wake, runtime.heap_allocator())
	s.wake^ = {s, 1}
	commands_init(s)
	prompt_input_init(s)
	integration_init(s)
	search_init(s)
	base.run_once_scheduler_init(&s.process_check, s, proc(data: rawptr) {check_process(cast(^Session)data)}, 200)
	if options.on_event != nil do base.subscribe(&s.on_event, options.on_event_data, options.on_event)

	result := ghostty.Result.Success
	if len(options.snapshot) > 0 do result = snapshot_decode(options.snapshot, IMAGE_STORAGE_LIMIT, &s.vt)
	if s.vt == nil do result = ghostty.terminal_new(nil, &s.vt, u16(s.cols), u16(s.rows))
	if result == .Success do result = configure_terminal(s, options.scrollback_lines)
	if result == .Success do result = input_init(s)
	if result == .Success do result = selection_init(s)
	if result == .Success do result = frame_init(s)
	if result != .Success {
		session_destroy(s)
		return nil, result
	}
	session_set_theme(s, options.theme if options.theme != {} else default_theme(true))
	session_set_settings(s, s.settings)

	if !options.no_process {
		if spawn_err := spawn_process(s, options); spawn_err != .None {
			session_destroy(s)
			return nil, spawn_err
		}
	}
	return s, nil
}

PROGRAM_NAME :: "hypercode"

@(private)
IMAGE_STORAGE_LIMIT :: 320 * 1000 * 1000 // bytes for each screen, as in ghostty

@(private = "file")
configure_terminal :: proc(s: ^Session, scrollback_lines: int) -> ghostty.Result {
	install_callbacks(s)
	lines := uint(max(scrollback_lines, 0)) if scrollback_lines != 0 else 1000
	// The line limit is the one that counts. The byte limit only has to leave room for it: up to 32 bytes per cell.
	bytes := lines * uint(max(s.cols, 200)) * 32
	ghostty.terminal_set(s.vt, .Scrollback_Max_Bytes, &bytes) or_return
	ghostty.terminal_set(s.vt, .Scrollback_Max_Lines, &lines) or_return
	continuation := uint(1 << 20) // needed for snapshots in the middle of a sequence
	ghostty.terminal_set(s.vt, .Continuation_Max_Bytes, &continuation) or_return
	name := ghostty.to_string("xterm-256color")
	ghostty.terminal_set(s.vt, .Terminfo_Name, &name) or_return
	return ghostty.terminal_resize(s.vt, u16(s.cols), u16(s.rows), u32(s.metrics.cell_width), u32(s.metrics.cell_height))
}

@(private = "file")
spawn_process :: proc(s: ^Session, options: Options) -> pty.Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = s.allocator == context.temp_allocator)
	shell := options.shell if options.shell != "" else pty.default_shell(context.temp_allocator)
	s.shell_path = clone_string(shell, s.allocator)
	s.shell_type = shell_type_from_path(shell)
	s.initial_cwd = clone_string(options.cwd, s.allocator) if options.cwd != "" else pty.home_directory(s.allocator)

	args := options.args
	env := make([dynamic]pty.Env_Var, context.temp_allocator)
	login := options.login
	if !options.disable_shell_integration {
		injection, failure := shell_integration_injection(s, options)
		s.integration_failure = failure
		if failure == .None {
			args = injection.args
			append(&env, ..injection.env)
			login = false // the scripts get it through their arguments
		}
	} else {
		s.integration_failure = .Disabled
	}
	append(&env, ..options.env)

	s.read_buffer = make([]u8, 64 * 1024, s.allocator)
	process, err := pty.spawn(
		{
			shell       = shell,
			args        = args,
			login       = login,
			cwd         = s.initial_cwd,
			env         = env[:],
			size        = pty_size(s),
			program     = PROGRAM_NAME,
			version     = options.version,
			notify_data = s.wake,
			notify      = proc(data: rawptr) {
				// On the I/O thread.
				wake := cast(^Wake)data
				sync.atomic_add(&wake.refs, 1)
				base.main_queue_post(wake, proc(posted: rawptr) {
					w := cast(^Wake)posted
					if w.session != nil do drain(w.session)
					wake_release(w)
				})
			},
		},
		runtime.heap_allocator(), // used from other threads
	)
	if err != .None do return err
	s.process = process
	base.run_once_scheduler_schedule(&s.process_check)
	return .None
}

@(private = "file")
pty_size :: proc(s: ^Session) -> pty.Size {
	pixels :: proc(cells, size: int) -> u16 {return u16(min(cells * size, int(max(u16))))}
	return {u16(s.cols), u16(s.rows), pixels(s.cols, s.metrics.cell_width), pixels(s.rows, s.metrics.cell_height)}
}

// Ends the process (SIGHUP, then SIGKILL) and frees everything. Allowed inside an event listener.
session_destroy :: proc(s: ^Session) {
	if s == nil || s.closed do return
	s.closed = true
	if !s.dispatching do session_free(s)
}

@(private)
session_free :: proc(s: ^Session) {
	if s.process != nil do pty.destroy(s.process)
	s.wake.session = nil
	wake_release(s.wake)
	base.clear_timeout(s.hold_timer)
	base.run_once_scheduler_destroy(&s.process_check)
	compressor_destroy(s)
	search_destroy(s)
	links_destroy(s)
	images_destroy(s)
	frame_destroy(s)
	selection_destroy(s)
	input_destroy(s)
	commands_destroy(s)
	prompt_input_destroy(s)
	integration_destroy(s)
	program_status_destroy(s)
	theme_destroy(s)
	for event in s.events do event_destroy(s, event)
	delete(s.events)
	if s.vt != nil do ghostty.terminal_free(s.vt)
	for text in ([]string{s.nonce, s.xtversion, s.process_name, s.shell_path, s.initial_cwd}) do delete(text, s.allocator)
	delete(s.read_buffer, s.allocator)
	base.emitter_destroy(&s.on_event)
	free(s, s.allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Data

// Moves output from the process into the terminal. Bounded, so that a flood of output cannot starve the UI.
@(private = "file")
drain :: proc(s: ^Session) {
	if s.process == nil || s.closed do return
	BUDGET :: 1 << 20
	total := 0
	for total < BUDGET {
		n := pty.read(s.process, s.read_buffer)
		if n == 0 do break
		total += n
		parse(s, s.read_buffer[:n])
	}
	if total > 0 do after_output(s)
	if pty.unread_length(s.process) > 0 {
		sync.atomic_add(&s.wake.refs, 1)
		base.main_queue_post(s.wake, proc(posted: rawptr) {
			w := cast(^Wake)posted
			if w.session != nil do drain(w.session)
			wake_release(w)
		})
	} else if status, ok := pty.exit_status(s.process); ok && !s.exited {
		s.exited = true
		s.exit_status = status
		program_status_drop_transient(s)
		emit(s, Exited{status.code, status.signal})
	}
	dispatch_events(s)
}

@(private = "file")
parse :: proc(s: ^Session, data: []u8) {
	s.parsing = true
	ghostty.terminal_vt_write(s.vt, raw_data(data), len(data))
	s.parsing = false
}

@(private = "file")
after_output :: proc(s: ^Session) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = s.allocator == context.temp_allocator)
	prompt_input_sync(s)
	if s.commands.enabled do base.run_once_scheduler_schedule(&s.commands.cursor_check)
	if s.process != nil && !base.run_once_scheduler_is_scheduled(&s.process_check) do base.run_once_scheduler_schedule(&s.process_check)
	search_handle_output(s)
	links_invalidate(s)
	compressor_schedule(s)
	request_frame(s)
}

// Processes output as if the process had written it: the only source in sessions without a process, and the way to print
// messages such as "[Process completed]" in others. Inside an event listener the bytes are processed at once.
session_feed :: proc(s: ^Session, data: []u8) {
	assert(!s.parsing, "session_feed called from a Host callback")
	if len(data) == 0 || s.closed do return
	parse(s, data)
	after_output(s)
	dispatch_events(s)
}

// Sends bytes to the program, unmodified.
@(private)
write_raw :: proc(s: ^Session, data: []u8) {
	if s.process != nil do pty.write(s.process, data)
	else if s.host.write != nil do s.host.write(s.host.data, data)
}

// Sends what the user typed (already encoded): scrolls to the bottom and drops the selection.
session_send_input :: proc(s: ^Session, data: string) {
	if data == "" || s.closed do return
	prompt_input_handle_user_input(s, data)
	if s.settings.scroll_on_input do scroll_to_bottom(s)
	write_raw(s, transmute([]u8)data)
	dispatch_events(s)
}

// Sends a line of text, optionally followed by enter (terminal.sendText). Text with several lines is bracketed when the
// program supports it and `bracketed` is set.
session_send_text :: proc(s: ^Session, text: string, execute: bool, bracketed := false) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = s.allocator == context.temp_allocator)
	normalized, _ := strings.replace_all(text, "\r\n", "\r", context.temp_allocator)
	normalized, _ = strings.replace_all(normalized, "\n", "\r", context.temp_allocator)
	if bracketed && mode_is_set(s, ghostty.MODE_BRACKETED_PASTE) {
		normalized = strings.concatenate({"\x1b[200~", normalized, "\x1b[201~"}, context.temp_allocator)
	}
	if execute && !strings.has_suffix(normalized, "\r") do normalized = strings.concatenate({normalized, "\r"}, context.temp_allocator)
	session_send_input(s, normalized)
}

@(private)
mode_is_set :: proc(s: ^Session, mode: ghostty.Mode) -> bool {
	config := ghostty.Terminal_Mode_Config{mode = mode}
	ghostty.terminal_get(s.vt, .Mode, &config)
	return config.value
}

@(private)
request_frame :: proc(s: ^Session) {
	if !s.render_held do emit(s, Frame_Needed{})
}

// Clears the screen and the scrollback but keeps the line of the prompt (workbench.action.terminal.clear).
session_clear :: proc(s: ^Session) {
	if grid_is_alternate(s) do return
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = s.allocator == context.temp_allocator)
	cursor := grid_cursor(s)
	first, _ := grid_logical_line(s, cursor.y)
	if line, ok := marker_line(s.commands.current.prompt_start); ok && line <= first do first = line
	above := max(first - grid_base_row(s), 0)
	b := strings.builder_make(context.temp_allocator)
	// Save the cursor column, scroll the rows above the prompt out, then erase the scrollback.
	if above > 0 {
		strings.write_string(&b, "\x1b7\x1b[")
		strings.write_int(&b, above)
		strings.write_string(&b, "S\x1b8\x1b[")
		strings.write_int(&b, above)
		strings.write_byte(&b, 'A')
	}
	strings.write_string(&b, "\x1b[3J")
	parse(s, b.buf[:])
	after_output(s)
	if len(s.commands.list) > 0 do commands_clear(s)
	else do dispatch_events(s)
}

// Full reset, as after `reset`.
session_reset :: proc(s: ^Session) {
	ghostty.terminal_reset(s.vt)
	after_output(s)
	dispatch_events(s)
}

// ---------------------------------------------------------------------------------------------------------------------
// Size and scrolling

// Columns and rows that fit into an area of the given size in points.
grid_size_for :: proc(metrics: Metrics, size: gfx.Vec2) -> (cols, rows: int) {
	if metrics.cell_width <= 0 || metrics.cell_height <= 0 do return 0, 0
	return max(2, int(math.floor(size.x * metrics.scale)) / metrics.cell_width), max(1, int(math.floor(size.y * metrics.scale)) / metrics.cell_height)
}

// Call when the columns, the rows, the font or the position of the grid change.
session_resize :: proc(s: ^Session, cols, rows: int, metrics: Metrics) {
	if cols <= 0 || rows <= 0 || s.closed do return
	old_cols, old_rows, old := s.cols, s.rows, s.metrics
	s.metrics = metrics
	if s.metrics.scale == 0 do s.metrics.scale = 1
	if old_cols == cols && old_rows == rows && old.cell_width == metrics.cell_width && old.cell_height == metrics.cell_height do return
	s.cols, s.rows = cols, rows
	if s.process != nil do pty.resize(s.process, pty_size(s))
	ghostty.terminal_resize(s.vt, u16(cols), u16(rows), u32(metrics.cell_width), u32(metrics.cell_height))
	links_invalidate(s)
	search_handle_resize(s)
	if old_cols != cols || old_rows != rows do emit(s, Size_Changed{})
	request_frame(s)
	dispatch_events(s)
}

Scroll_Position :: struct {
	total:  int, // rows
	offset: int, // first visible row
	rows:   int, // visible rows
}

session_scroll_position :: proc(s: ^Session) -> Scroll_Position {
	bar := get(s.vt, .Scrollbar, ghostty.Terminal_Scrollbar)
	return {int(bar.total), int(bar.offset), int(bar.len)}
}

@(private)
scroll :: proc(s: ^Session, behavior: ghostty.Terminal_Scroll_Viewport) {
	before := session_scroll_position(s)
	ghostty.terminal_scroll_viewport(s.vt, behavior)
	if session_scroll_position(s) != before do request_frame(s)
}

session_scroll_lines :: proc(s: ^Session, delta: int) {
	behavior := ghostty.Terminal_Scroll_Viewport{tag = .Delta}
	behavior.value.delta = delta
	scroll(s, behavior)
	dispatch_events(s)
}

session_scroll_pages :: proc(s: ^Session, delta: int) {session_scroll_lines(s, delta * max(1, s.rows - 1))}

session_scroll_to_row :: proc(s: ^Session, y: int) {
	behavior := ghostty.Terminal_Scroll_Viewport{tag = .Row}
	behavior.value.row = uint(max(y, 0))
	scroll(s, behavior)
	dispatch_events(s)
}

session_scroll_to_top :: proc(s: ^Session) {
	scroll(s, {tag = .Top})
	dispatch_events(s)
}

@(private)
scroll_to_bottom :: proc(s: ^Session) {scroll(s, {tag = .Bottom})}

session_scroll_to_bottom :: proc(s: ^Session) {
	scroll_to_bottom(s)
	dispatch_events(s)
}

// Scrolls to the previous (-1) or next (1) command and returns the row of its prompt (markNavigationAddon.ts).
// Marks that programs set count as commands.
session_scroll_to_command :: proc(s: ^Session, direction: int) -> (y: int, ok: bool) {
	if !s.commands.enabled && len(s.marks) == 0 {
		behavior := ghostty.Terminal_Scroll_Viewport{tag = .Delta_Prompt}
		behavior.value.delta_prompt = direction
		scroll(s, behavior)
		dispatch_events(s)
		return
	}
	top := session_scroll_position(s).offset
	consider :: proc(m: Marker, top, direction: int, best: ^int) {
		line := marker_line(m) or_else -1
		if line < 0 do return
		if direction < 0 && line < top && line > best^ do best^ = line
		if direction > 0 && line > top && (best^ < 0 || line < best^) do best^ = line
	}
	best := -1
	for c in s.commands.list do consider(c.prompt_start if c.prompt_start.ref != nil else c.start, top, direction, &best)
	consider(s.commands.current.prompt_start, top, direction, &best)
	for mark in s.marks do if !mark.hidden do consider(mark.marker, top, direction, &best)
	if best < 0 {
		if direction > 0 do session_scroll_to_bottom(s)
		return
	}
	session_scroll_to_row(s, best)
	return best, true
}

// ---------------------------------------------------------------------------------------------------------------------
// Process

session_signal :: proc(s: ^Session, signal: pty.Signal) -> bool {
	return s.process != nil && pty.signal(s.process, signal)
}

// A command is running, so closing the terminal should be confirmed.
session_is_busy :: proc(s: ^Session) -> bool {
	return s.process != nil && !s.exited && pty.is_busy(s.process)
}

@(private = "file")
check_process :: proc(s: ^Session) {
	if s.closed || s.process == nil || s.exited do return
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = s.allocator == context.temp_allocator)
	name := pty.foreground_process_name(s.process, context.temp_allocator)
	if name != "" && name != s.process_name {
		replace_string(&s.process_name, name, s.allocator)
		emit(s, Process_Changed{})
		dispatch_events(s)
	}
}

// Title set by the program, "" if none. Borrowed until the session changes.
session_title :: proc(s: ^Session) -> string {
	return get_string(s.vt, .Title)
}

// The shell's directory: from shell integration, else from the operating system. "" = unknown. The caller owns the string.
session_current_directory :: proc(s: ^Session, allocator := context.allocator) -> string {
	if s.cwd.cwd != "" do return clone_string(s.cwd.cwd, allocator)
	if s.process != nil && !s.exited {
		if path := pty.current_directory(s.process, allocator); path != "" do return path
	}
	return clone_string(s.initial_cwd, allocator)
}

// ---------------------------------------------------------------------------------------------------------------------
// Compression of the scrollback while the terminal is idle

@(private)
Compressor :: struct {
	timer:    base.Timer,
	activity: u64,
}

@(private = "file")
IDLE_MS :: 2000

@(private = "file")
compressor_schedule :: proc(s: ^Session) {
	if s.compressor.timer != 0 do return
	ghostty.terminal_compression_activity(s.vt, &s.compressor.activity)
	s.compressor.timer = base.set_timeout(IDLE_MS, s, compressor_run)
}

@(private = "file")
compressor_run :: proc(data: rawptr) {
	s := cast(^Session)data
	c := &s.compressor
	c.timer = 0
	activity: u64
	ghostty.terminal_compression_activity(s.vt, &activity)
	if activity != c.activity {
		compressor_schedule(s)
		return
	}
	result: ghostty.Terminal_Compression_Result
	if ghostty.terminal_compress(s.vt, .Incremental, &result) != .Success || result != .Pending do return
	c.timer = base.set_timeout(1, s, compressor_run)
}

@(private = "file")
compressor_destroy :: proc(s: ^Session) {
	base.clear_timeout(s.compressor.timer)
}
