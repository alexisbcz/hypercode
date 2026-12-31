// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/debug/common/{debug,debugModel,debugViewModel}.ts (MIT).
// What the package knows about a window: its sessions with their threads, stack frames and variables, the breakpoints, the watch
// expressions, and what has the focus. Objects die whenever the program runs on, so everything that waits holds a Handle, which ends
// with its object.
package wb_debug

import "base:runtime"
import "core:fmt"
import "core:strings"
import "hc:base"
import "hc:dap"
import ec "hc:editor_common"
import "hc:platform"
import wb "hc:workbench"

@(private)
Handle :: distinct uintptr // never used twice; 0 = none

@(private)
Object :: union {
	^Debug,
	^Session,
	^Thread,
	^Frame,
	^Expression,
}

@(private = "file")
objects: map[Handle]Object
@(private = "file")
last_handle: Handle

@(private)
handle_add :: proc(o: Object) -> Handle {
	if objects.allocator.procedure == nil do objects.allocator = heap()
	last_handle += 1
	objects[last_handle] = o
	return last_handle
}

@(private)
handle_remove :: proc(h: Handle) {delete_key(&objects, h)}

@(private)
get_debug :: proc(h: Handle) -> ^Debug {return objects[h].(^Debug) or_else nil}
@(private)
get_session :: proc(h: Handle) -> ^Session {return objects[h].(^Session) or_else nil}
@(private)
get_thread :: proc(h: Handle) -> ^Thread {return objects[h].(^Thread) or_else nil}
@(private)
get_frame :: proc(h: Handle) -> ^Frame {return objects[h].(^Frame) or_else nil}
@(private)
get_expression :: proc(h: Handle) -> ^Expression {return objects[h].(^Expression) or_else nil}

@(private)
to_data :: proc(h: Handle) -> rawptr {return rawptr(h)}
@(private)
to_handle :: proc(data: rawptr) -> Handle {return Handle(uintptr(data))}

// ---- The window

State :: enum u8 {
	Inactive,
	Initializing,
	Stopped,
	Running,
}

@(private)
Change_Kind :: enum u8 {
	State, // of a session or of the window
	Focus, // of a session, thread or stack frame
	Sessions, // started, ended or renamed
	Call_Stack,
	Breakpoints,
	Watches, // added, removed, renamed
	Variables, // values or loaded children
	Console,
	Launches, // launch configurations or the chosen one
	Sources, // loaded scripts
	Memory,
}

@(private)
Change :: struct {
	kinds:   bit_set[Change_Kind],
	session: Handle, // 0 = none in particular
}

@(private)
Debug :: struct {
	handle:        Handle,
	w:             ^wb.Workbench,
	store:         base.Disposable_Store,
	on_did_change: base.Emitter(Change),
	keys:          Keys,

	environment:   []string, // of the login shell; owned
	sessions:      [dynamic]^Session, // also those that ended, until one with the same name starts
	session:       Handle, // focused
	thread:        Handle,
	frame:         Handle,
	explicit:      bool, // the user chose the frame
	starting:      int, // configurations that are on their way to a session
	start_token:   int, // stopping while a session starts makes the starts before it void
	had_session:   bool,
	closing:       bool, // the window closes: nothing starts any more
	had_debugged:  bool,

	breakpoints:   [dynamic]^Breakpoint, // of all kinds; those of sources are sorted by place
	activated:     bool,
	modes:         [dynamic]Breakpoint_Mode,
	send_on_save:  map[string]struct{}, // uris whose breakpoints moved with the text; owned
	watches:       [dynamic]^Expression,

	launches:      [dynamic]^Launch,
	selected:      int, // index of a launch, -1 = none
	selected_name: string, // owned
	selected_type: string, // owned; with a configuration that is in no file
	launch_watch:  base.Disposable_Store,

	run_to:        string, // id of the temporary breakpoint of "Run to Cursor"; owned
	format_hex:    bool,
	target:        Handle, // what the open context menu belongs to: an expression, session, thread or frame
	target_breakpoint: string, // the same in the view of the breakpoints; owned
	replaced_breakpoint: string, // by the one whose address the user writes; owned
	data_info:     Data_Info, // for the data breakpoints of the menu
	epoch:         int, // grows when values may have changed without a step
	views:         Views,
	editors:       [dynamic]^Editor_Debug,
	toolbar:       ^Toolbar,
	status:        ^Status,
	progress:      [dynamic]^Progress,
}

@(private)
changed :: proc(d: ^Debug, kinds: bit_set[Change_Kind], session: ^Session = nil) {
	base.fire(&d.on_did_change, Change{kinds, session.handle if session != nil else 0})
}

@(private)
FEATURE :: "workbench.contrib.debug"

@(private)
debug_of :: proc(w: ^wb.Workbench) -> ^Debug {
	return (^Debug)(wb.feature_instance(w, FEATURE)) if w != nil else nil
}

@(private)
focused_session :: proc(d: ^Debug) -> ^Session {return get_session(d.session)}
@(private)
focused_thread :: proc(d: ^Debug) -> ^Thread {return get_thread(d.thread)}
@(private)
focused_frame :: proc(d: ^Debug) -> ^Frame {return get_frame(d.frame)}

@(private)
debug_state :: proc(d: ^Debug) -> State {
	if s := focused_session(d); s != nil do return session_state(s)
	return .Initializing if d.starting > 0 else .Inactive
}

@(private)
STATE_NAMES := [State]string {
	.Inactive     = "inactive",
	.Initializing = "initializing",
	.Stopped      = "stopped",
	.Running      = "running",
}

// The live sessions, in the temp allocator.
@(private)
live_sessions :: proc(d: ^Debug) -> []^Session {
	out := make([dynamic]^Session, context.temp_allocator)
	for s in d.sessions do if session_state(s) != .Inactive do append(&out, s)
	return out[:]
}

@(private)
session_by_id :: proc(d: ^Debug, id: string) -> ^Session {
	for s in d.sessions do if s.id == id do return s
	return nil
}

// ---- Sessions

// Ends the other sessions of a compound when one is stopped.
@(private)
Compound :: struct {
	refs:     int,
	stop_all: bool,
	stopped:  bool,
}

@(private)
compound_release :: proc(c: ^Compound) {
	if c == nil do return
	c.refs -= 1
	if c.refs == 0 do free(c, heap())
}

@(private)
Session :: struct {
	handle:        Handle,
	d:             ^Debug,
	id:            string, // owned
	name:          string, // owned; unique
	type:          string, // owned
	config:        ^base.Js_Object, // resolved; owned
	original:      ^base.Js_Object, // as it is in the file; owned, nil when it comes from an adapter
	folder:        string, // uri of the workspace folder; owned, "" = none
	launch_name:   string, // of the configuration; owned
	parent:        Handle,
	compound:      ^Compound,
	console:       ^Console, // shared with the parent when `own_console` is false
	own_console:   bool,
	compact:       bool, // the call stack shows it in the row of its parent
	managed:       bool, // starts and ends with its parent
	no_debug:      bool,
	is_attach:     bool,
	hide_toolbar, hide_status, hide_view: bool,

	transport:     ^dap.Transport,
	connection:    ^dap.Connection,
	adapter:       ^Adapter_Definition, // nil for `debugServer` of an unknown type
	caps_json:     ^base.Js_Object, // owned
	caps:          dap.Capabilities, // in caps_arena
	caps_arena:    runtime.Arena,
	initialized:   bool, // or failed to
	ready:         bool, // takes breakpoints
	ended:         bool, // on_end ran
	stopping:      bool,
	terminated:    bool, // `terminate` was sent
	error_tail:    strings.Builder, // the last output of the adapter to stderr
	system_pid:    int,
	exit_code:     Maybe(int),

	threads:       [dynamic]^Thread,
	stops:         [dynamic]Stop, // that still hold
	clock:         int, // counts stops and runs
	run_all:       int, // when all threads ran on last
	run_of:        map[int]int, // the same of single threads
	triggers:      int, // requests that a step waits for
	waiting:       [dynamic]Step,
	disconnecting: bool,
	relaunch:      ^Start_Request, // what to start when it has ended
	threads_timer: base.Timer,
	trigger_timer: base.Timer,
	sources:       map[string]^Source, // by uri; the keys are those of the values
	loaded:        [dynamic]^Source, // reported by the adapter
	last_values:   map[string]string, // by the id of the variable; owned
	focus_timer:   base.Timer,
}

// A source of an adapter.
@(private)
Source :: struct {
	key:       string, // the uri
	uri:       base.Uri,
	arena:     runtime.Arena,
	raw:       dap.Source, // in the arena
	available: bool,
	hint:      dap.Source_Presentation_Hint,
}

@(private)
source_name :: proc(s: ^Source) -> string {return s.raw.name if s.raw.name != "" else base_name(s.uri)}

// ---- Threads and stack frames

@(private)
Stopped :: struct {
	reason, description, text: string, // owned
	hit_breakpoints:           []int, // owned
	total_frames:              Maybe(int),
	frames_error:              string, // owned
	serial:                    int,
}

@(private)
Thread :: struct {
	handle:           Handle,
	session:          ^Session,
	id:               int,
	name:             string, // owned
	stopped:          bool,
	details:          Stopped,
	frames:           [dynamic]^Frame,
	reached_end:      bool,
	loading:          bool, // frames
	last_granularity: Maybe(dap.Stepping_Granularity),
	exception:        ^Exception_Info,
}

@(private)
Exception_Info :: struct {
	id, description, break_mode, stack: string, // owned
	type_name:                          string, // owned
	loading:                            bool,
}

@(private)
Frame :: struct {
	handle:      Handle,
	thread:      ^Thread,
	id:          int,
	index:       int,
	name:        string, // owned
	source:      ^Source, // nil = unknown
	range:       ec.Range,
	hint:        dap.Stack_Frame_Presentation_Hint,
	can_restart: bool,
	instruction: string, // owned
	scopes:      ^Expression, // the root of the variables; made on demand
}

@(private)
frame_source_available :: proc(f: ^Frame) -> bool {return f.source != nil && f.source.available}

@(private)
frame_is_deemphasized :: proc(f: ^Frame) -> bool {
	return f.hint == .Subtle || f.hint == .Label || (f.source != nil && f.source.hint == .Deemphasize)
}

@(private)
frame_label :: proc(d: ^Debug, f: ^Frame) -> string {
	if f.source == nil do return f.name
	return fmt.tprintf("%s (%s:%d)", f.name, source_label(d, f.source), f.range.start_line_number)
}

@(private)
source_label :: proc(d: ^Debug, s: ^Source) -> string {
	if s.uri.scheme == "file" do return relative_label(d.w, s.uri)
	return source_name(s)
}

// The frame that a stop shows: the first with a source, unless the program was stopped at an instruction.
@(private)
thread_top_frame :: proc(t: ^Thread, prefer_disassembly := false) -> ^Frame {
	disassembles := t.session.caps.supports_disassemble_request
	if prefer_disassembly && disassembles {
		for f in t.frames do if f.instruction != "" do return f
	}
	reason := t.details.reason
	at_instruction := reason == "instruction breakpoint" || (reason == "step" && t.last_granularity == .Instruction)
	keep_subtle := reason == "breakpoint" || reason == "step" || reason == "function breakpoint"
	for f in t.frames {
		if at_instruction && f.instruction != "" do return f
		if frame_source_available(f) && (keep_subtle || !frame_is_deemphasized(f)) do return f
	}
	if disassembles do for f in t.frames do if f.instruction != "" do return f
	return nil
}

@(private)
thread_state_label :: proc(t: ^Thread) -> string {
	if !t.stopped do return "Running"
	if t.details.description != "" do return t.details.description
	if t.details.reason != "" do return fmt.tprintf("Paused on %s", t.details.reason)
	return "Paused"
}

@(private)
session_thread :: proc(s: ^Session, id: int) -> ^Thread {
	for t in s.threads do if t.id == id do return t
	return nil
}

@(private)
stopped_clear :: proc(v: ^Stopped) {
	h := heap()
	delete(v.reason, h)
	delete(v.description, h)
	delete(v.text, h)
	delete(v.frames_error, h)
	delete(v.hit_breakpoints, h)
	v^ = {}
}

@(private)
exception_destroy :: proc(e: ^Exception_Info) {
	if e == nil do return
	h := heap()
	delete(e.id, h)
	delete(e.description, h)
	delete(e.break_mode, h)
	delete(e.stack, h)
	delete(e.type_name, h)
	free(e, h)
}

@(private)
frame_destroy :: proc(f: ^Frame) {
	handle_remove(f.handle)
	expression_destroy(f.scopes)
	delete(f.name, heap())
	delete(f.instruction, heap())
	free(f, heap())
}

@(private)
thread_clear_frames :: proc(t: ^Thread) {
	for f in t.frames do frame_destroy(f)
	clear(&t.frames)
	t.reached_end = false
	t.loading = false
}

@(private)
thread_destroy :: proc(t: ^Thread) {
	handle_remove(t.handle)
	thread_clear_frames(t)
	delete(t.frames)
	stopped_clear(&t.details)
	exception_destroy(t.exception)
	delete(t.name, heap())
	free(t, heap())
}

// ---- Colors and texts from an adapter

// The first `limit` bytes of a text, cut between characters. An adapter decides how long its texts are, a row does not have to.
@(private)
clipped :: proc(text: string, limit: int) -> string {
	if len(text) <= limit do return text
	at := limit
	for at > 0 && text[at] & 0xc0 == 0x80 do at -= 1
	return fmt.tprintf("%s…", text[:at])
}

// The text without line breaks, for a row.
@(private)
one_line :: proc(text: string, limit := 1024) -> string {
	s := clipped(text, limit)
	if !strings.contains_any(s, "\n\r\t") do return s
	b := make([]u8, len(s), context.temp_allocator)
	copy(b, s)
	for &c in b do if c == '\n' || c == '\r' || c == '\t' do c = ' '
	return string(b)
}

@(private)
maybe_int :: proc(v: Maybe(int), default := 0) -> int {return v.? or_else default}

@(private)
folder_of_session :: proc(s: ^Session) -> ^platform.Workspace_Folder {
	for f in s.d.w.workspace.folders do if uri_key(f.uri) == s.folder do return f
	return nil
}
