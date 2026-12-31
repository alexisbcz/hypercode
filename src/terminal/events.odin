// Ported from ghostty/include/ghostty/vt/terminal.h (MIT)
// What a session reports to its owner. Programs trigger these from inside the parser, where the terminal must not be changed,
// so they are queued and delivered after the write that caused them.
package hc_terminal

import "hc:base"
import "hc:ghostty"

Bell :: struct {}
Title_Changed :: struct {}           // see session_title
Cwd_Changed :: struct {}             // see s.cwd
Process_Changed :: struct {}         // see s.process_name
Frame_Needed :: struct {}            // something visible changed; sent once until the next frame_begin
Size_Changed :: struct {}            // columns or rows
Selection_Changed :: struct {}
Search_Changed :: struct {}          // matches, the selected match, or the state of the search
Links_Checked :: struct {}           // paths were looked up: ask again for links that were pending
Reset :: struct {}                   // the program did a full reset (RIS)
Exited :: struct {status: int, signal: int} // the process ended and all its output was processed
Resize_Requested :: struct {cols, rows: int} // CSI 8 t and DECCOLM; ignore or resize
Notification :: struct {title, body: string} // OSC 9, OSC 777
Progress :: struct {state: ghostty.Terminal_Progress_State, value: Maybe(int)} // OSC 9;4
Program_Status_Changed :: struct {}  // see s.program_status
Unknown_Sequence :: struct {is_apc: bool, content: string, truncated: bool}

Integration_Status_Changed :: struct {status: Shell_Integration_Status}
Command_Started :: struct {command: ^Command}  // the prompt accepts input
Command_Executed :: struct {command: ^Command}
Command_Finished :: struct {command: ^Command}
Commands_Invalidated :: struct {commands: []^Command} // left the scrollback or were cleared
Current_Command_Invalidated :: struct {}
Rich_Command_Detection_Changed :: struct {value: bool}
Prompt_Input_Started :: struct {}
Prompt_Input_Changed :: struct {}
Prompt_Input_Finished :: struct {interrupted: bool}
Prompt_Type_Changed :: struct {}
Mark_Added :: struct {index: int}
Environment_Changed :: struct {}

// Strings, slices and commands are borrowed for the duration of the call.
Event :: union {
	Bell, Title_Changed, Cwd_Changed, Process_Changed, Frame_Needed, Size_Changed, Selection_Changed, Search_Changed, Links_Checked, Reset,
	Exited, Resize_Requested, Notification, Progress, Program_Status_Changed, Unknown_Sequence,
	Integration_Status_Changed, Command_Started, Command_Executed, Command_Finished, Commands_Invalidated,
	Current_Command_Invalidated, Rich_Command_Detection_Changed, Prompt_Input_Started, Prompt_Input_Changed,
	Prompt_Input_Finished, Prompt_Type_Changed, Mark_Added, Environment_Changed,
}

Clipboard_Item :: struct {
	mime: string,
	data: []u8,
}

Clipboard_Request :: struct {
	location:       ghostty.Clipboard_Location,
	program:        string, // name that the program gave itself, "" = none
	is_remembered:  bool,   // the user allowed this program before
	can_remember:   bool,
}

Clipboard_Answer :: struct {
	allowed:  bool,
	remember: bool,
	items:    []Clipboard_Item, // reads: one item for each requested type that exists
	types:    []string,         // reads: all types on the clipboard, when `list` was set
}

// Questions that programs ask and that need an answer at once. They are called from inside the parser: the procs must not
// call into the session. Every member is optional; a missing clipboard proc denies the request.
Host :: struct {
	data:             rawptr,
	clipboard_write:  proc(data: rawptr, request: Clipboard_Request, items: []Clipboard_Item) -> Clipboard_Answer,
	// The answer may use `allocator`, which lives until the answer was sent.
	clipboard_read:   proc(data: rawptr, request: Clipboard_Request, mimes: []string, list: bool) -> Clipboard_Answer,
	// Input for the program when the session has no process (options.no_process).
	write:            proc(data: rawptr, bytes: []u8),
}

// Records of OSC 7501, by which programs (coding agents, builds) show their state in the tab.
Program_Status :: struct {
	id, app, title, message: string,
	state:                   ghostty.Program_Status_State,
	kind:                    ghostty.Program_Status_Kind,
	progress:                Maybe(int),
}

@(private)
MAX_PROGRAM_STATUS :: 256

// Strings and slices in `event` are copied until the event was delivered.
@(private)
emit :: proc(s: ^Session, event: Event) {
	if s.closed do return
	queued := event
	#partial switch &e in queued {
	case Notification:
		e.title = clone_string(e.title, s.allocator)
		e.body = clone_string(e.body, s.allocator)
	case Unknown_Sequence:
		e.content = clone_string(e.content, s.allocator)
	case Frame_Needed:
		if s.frame_requested do return
		s.frame_requested = true
	}
	append(&s.events, queued)
}

@(private)
event_destroy :: proc(s: ^Session, event: Event) {
	#partial switch e in event {
	case Notification:
		delete(e.title, s.allocator)
		delete(e.body, s.allocator)
	case Unknown_Sequence:
		delete(e.content, s.allocator)
	case Commands_Invalidated:
		delete(e.commands, s.allocator)
	}
}

// Delivers queued events unless the parser is running or another delivery is. Listeners may call every proc of the session,
// session_destroy included.
@(private)
dispatch_events :: proc(s: ^Session) {
	if s.parsing || s.dispatching do return
	s.dispatching = true
	for i := 0; i < len(s.events) && !s.closed; i += 1 {
		base.fire(&s.on_event, s.events[i])
	}
	s.dispatching = false
	if s.closed {
		session_free(s)
		return
	}
	for event in s.events do event_destroy(s, event)
	clear(&s.events)
	commands_free_removed(s)
}

// ---------------------------------------------------------------------------------------------------------------------
// Callbacks from libghostty

@(private)
install_callbacks :: proc(s: ^Session) {
	set :: proc(s: ^Session, option: ghostty.Terminal_Option, callback: rawptr) {
		ghostty.terminal_set(s.vt, option, callback)
	}
	set(s, .Userdata, s)
	write_pty: ghostty.Terminal_Write_Pty_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, data: [^]u8, length: uint) {
		s := cast(^Session)userdata
		context = s.ctx
		write_raw(s, data[:length])
	}
	bell: ghostty.Terminal_Bell_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr) {
		s := cast(^Session)userdata
		context = s.ctx
		emit(s, Bell{})
	}
	title: ghostty.Terminal_Title_Changed_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr) {
		s := cast(^Session)userdata
		context = s.ctx
		emit(s, Title_Changed{})
	}
	pwd: ghostty.Terminal_Pwd_Changed_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr) {
		s := cast(^Session)userdata
		context = s.ctx
		integration_handle_pwd(s)
	}
	xtversion: ghostty.Terminal_Xtversion_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr) -> ghostty.String {
		return ghostty.to_string((cast(^Session)userdata).xtversion)
	}
	size: ghostty.Terminal_Size_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, out: ^ghostty.Size_Report_Size) -> bool {
		s := cast(^Session)userdata
		out^ = {u16(s.rows), u16(s.cols), u32(s.metrics.cell_width), u32(s.metrics.cell_height)}
		return s.metrics.cell_width > 0 && s.metrics.cell_height > 0
	}
	scheme: ghostty.Terminal_Color_Scheme_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, out: ^ghostty.Color_Scheme) -> bool {
		out^ = .Dark if (cast(^Session)userdata).theme.dark else .Light
		return true
	}
	notification: ghostty.Terminal_Desktop_Notification_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, n: ^ghostty.Terminal_Desktop_Notification) {
		s := cast(^Session)userdata
		context = s.ctx
		emit(s, Notification{ghostty.from_string(n.title), ghostty.from_string(n.body)})
	}
	progress: ghostty.Terminal_Progress_Report_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, report: ^ghostty.Terminal_Progress_Report) {
		s := cast(^Session)userdata
		context = s.ctx
		emit(s, Progress{report.state, optional_percentage(report.progress)})
	}
	status: ghostty.Terminal_Program_Status_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, report: ^ghostty.Terminal_Program_Status) {
		s := cast(^Session)userdata
		context = s.ctx
		program_status_apply(s, report)
	}
	semantic: ghostty.Terminal_Semantic_Prompt_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, event: ^ghostty.Terminal_Semantic_Prompt) {
		s := cast(^Session)userdata
		context = s.ctx
		if event.kind == .Prompt_Start do program_status_drop_transient(s)
		integration_handle_semantic_prompt(s, event)
	}
	reset: ghostty.Terminal_Reset_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr) {
		s := cast(^Session)userdata
		context = s.ctx
		emit(s, Reset{})
	}
	resize: ghostty.Terminal_Resize_Window_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, request: ^ghostty.Terminal_Resize_Window) {
		s := cast(^Session)userdata
		context = s.ctx
		if request.tag != .Grid do return
		emit(s, Resize_Requested{int(request.value.grid.columns), int(request.value.grid.rows)})
	}
	hold: ghostty.Terminal_Render_Hold_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, held: bool) {
		s := cast(^Session)userdata
		context = s.ctx
		render_hold_changed(s, held)
	}
	unknown: ghostty.Terminal_Unknown_Sequence_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, sequence: ^ghostty.Terminal_Unknown_Sequence) {
		s := cast(^Session)userdata
		context = s.ctx
		switch sequence.tag {
		case .Osc:
			osc := sequence.value.osc
			content := ghostty.from_string(osc.content)
			if !osc.truncated && integration_handle_osc(s, content) {
				if content == "633;A" do program_status_drop_transient(s)
				return
			}
			emit(s, Unknown_Sequence{false, content, osc.truncated})
		case .Apc:
			emit(s, Unknown_Sequence{true, ghostty.from_string(sequence.value.apc.content), sequence.value.apc.truncated})
		}
	}
	clipboard_write: ghostty.Terminal_Clipboard_Write_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, request: ^ghostty.Clipboard_Write) {
		s := cast(^Session)userdata
		context = s.ctx
		handle_clipboard_write(s, request)
	}
	clipboard_read: ghostty.Terminal_Clipboard_Read_Fn = proc "c" (t: ghostty.Terminal, userdata: rawptr, request: ^ghostty.Clipboard_Read) {
		s := cast(^Session)userdata
		context = s.ctx
		handle_clipboard_read(s, request)
	}
	set(s, .Write_Pty, rawptr(write_pty))
	set(s, .Bell, rawptr(bell))
	set(s, .Title_Changed, rawptr(title))
	set(s, .Pwd_Changed, rawptr(pwd))
	set(s, .Xtversion, rawptr(xtversion))
	set(s, .Size, rawptr(size))
	set(s, .Color_Scheme, rawptr(scheme))
	set(s, .Desktop_Notification, rawptr(notification))
	set(s, .Progress_Report, rawptr(progress))
	set(s, .Program_Status, rawptr(status))
	set(s, .Semantic_Prompt, rawptr(semantic))
	set(s, .Reset, rawptr(reset))
	set(s, .Resize_Window, rawptr(resize))
	set(s, .Render_Hold, rawptr(hold))
	set(s, .Unknown_Sequence, rawptr(unknown))
	if s.host.clipboard_write != nil do set(s, .Clipboard_Write, rawptr(clipboard_write))
	if s.host.clipboard_read != nil do set(s, .Clipboard_Read, rawptr(clipboard_read))
	unknown_max := uint(256 * 1024) // OSC 633;EnvJson carries the whole environment
	ghostty.terminal_set(s.vt, .Unknown_Max_Bytes, &unknown_max)
}

@(private = "file")
optional_percentage :: proc(value: i8) -> Maybe(int) {
	if value < 0 do return nil
	return int(value)
}

@(private = "file")
handle_clipboard_write :: proc(s: ^Session, request: ^ghostty.Clipboard_Write) {
	items := make([]Clipboard_Item, int(request.contents_len), context.temp_allocator)
	for &item, i in items {
		content := request.contents[i]
		item = {ghostty.from_string(content.mime), content.data.ptr[:content.data.len]}
	}
	answer := s.host.clipboard_write(
		s.host.data,
		{request.location, ghostty.from_string(request.name), request.granted, request.can_remember},
		items,
	)
	reply := ghostty.sized(ghostty.Clipboard_Write_Reply)
	reply.result = .Success if answer.allowed else .Denied
	reply.remember = answer.remember
	request.reply(request, &reply)
}

@(private = "file")
handle_clipboard_read :: proc(s: ^Session, request: ^ghostty.Clipboard_Read) {
	mimes := make([]string, int(request.mimes_len), context.temp_allocator)
	for &mime, i in mimes do mime = ghostty.from_string(request.mimes[i])
	answer := s.host.clipboard_read(
		s.host.data,
		{request.location, ghostty.from_string(request.name), request.granted, request.can_remember},
		mimes,
		request.list,
	)
	contents := make([]ghostty.Clipboard_Content, len(answer.items), context.temp_allocator)
	for item, i in answer.items do contents[i] = {ghostty.to_string(item.mime), {raw_data(item.data), len(item.data)}}
	types := make([]ghostty.String, len(answer.types), context.temp_allocator)
	for type, i in answer.types do types[i] = ghostty.to_string(type)
	reply := ghostty.sized(ghostty.Clipboard_Read_Reply)
	reply.result = .Success if answer.allowed else .Denied
	reply.contents, reply.contents_len = raw_data(contents), len(contents)
	reply.available, reply.available_len = raw_data(types), len(types)
	reply.remember = answer.remember
	request.reply(request, &reply)
}

// Mode 2026. A program that dies while it holds the screen must not freeze it.
@(private = "file")
render_hold_changed :: proc(s: ^Session, held: bool) {
	s.render_held = held
	base.clear_timeout(s.hold_timer)
	s.hold_timer = 0
	if !held do return
	s.hold_timer = base.set_timeout(1000, s, proc(data: rawptr) {
		session := cast(^Session)data
		session.hold_timer = 0
		session.render_held = false
		config := ghostty.Terminal_Mode_Config{ghostty.MODE_SYNCHRONIZED_OUTPUT, false}
		ghostty.terminal_set(session.vt, .Mode, &config)
		request_frame(session)
		dispatch_events(session)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Program status (OSC 7501)

@(private = "file")
program_status_free :: proc(s: ^Session, index: int) {
	record := s.program_status[index]
	for text in ([]string{record.id, record.app, record.title, record.message}) do delete(text, s.allocator)
	ordered_remove(&s.program_status, index)
}

@(private)
program_status_destroy :: proc(s: ^Session) {
	for len(s.program_status) > 0 do program_status_free(s, len(s.program_status) - 1)
	delete(s.program_status)
}

// `parent` is an ancestor of `id`: ids are paths with '/' between the levels, and "" is the root.
@(private = "file")
is_ancestor :: proc(parent, id: string) -> bool {
	if parent == "" do return true
	return len(id) > len(parent) && id[:len(parent)] == parent && id[len(parent)] == '/'
}

@(private = "file")
program_status_apply :: proc(s: ^Session, report: ^ghostty.Terminal_Program_Status) {
	id := ghostty.from_string(report.id)
	if report.state == .Clear {
		#reverse for record, i in s.program_status {
			if record.id == id || is_ancestor(id, record.id) do program_status_free(s, i)
		}
		emit(s, Program_Status_Changed{})
		return
	}
	app := ghostty.from_string(report.app)
	if app == "" {
		nearest := -1
		for record in s.program_status {
			if record.id != id && !is_ancestor(record.id, id) || record.app == "" || len(record.id) <= nearest do continue
			nearest = len(record.id)
			app = record.app
		}
	}
	record := Program_Status {
		id       = clone_string(id, s.allocator),
		app      = clone_string(app, s.allocator),
		title    = clone_string(ghostty.from_string(report.title), s.allocator),
		message  = clone_string(ghostty.from_string(report.message), s.allocator),
		state    = report.state,
		kind     = report.kind,
		progress = optional_percentage(report.progress),
	}
	for old, i in s.program_status {
		if old.id != id do continue
		program_status_free(s, i)
		break
	}
	if len(s.program_status) >= MAX_PROGRAM_STATUS do program_status_free(s, 0)
	append(&s.program_status, record)
	emit(s, Program_Status_Changed{})
}

// A new prompt or the end of the process means that whoever reported "working" or "blocked" is gone.
@(private)
program_status_drop_transient :: proc(s: ^Session) {
	changed := false
	#reverse for record, i in s.program_status {
		if record.state != .Working && record.state != .Blocked do continue
		program_status_free(s, i)
		changed = true
	}
	if changed do emit(s, Program_Status_Changed{})
}
