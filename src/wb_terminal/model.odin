// Written for Hypercode; behaviour follows vscode/src/vs/workbench/contrib/terminal/browser/terminalService.ts (MIT)
// The types of the integrated terminal. One Terminals per window; it owns instances (one shell or task each) and groups (the tabs of
// the panel, each with one or more instances side by side). An instance is in a group, or in an editor, or for a moment in neither.
package wb_terminal

import "core:mem"
import "hc:base"
import "hc:base_ui"
import "hc:dom"
import "hc:platform"
import "hc:pty"
import "hc:terminal"
import tui "hc:terminal_ui"
import wb "hc:workbench"

FEATURE_ID :: "terminal"
VIEW_ID :: "terminal"

Terminals :: struct {
	w:                 ^wb.Workbench,
	instances:         [dynamic]^Instance, // in order of creation
	groups:            [dynamic]^Group,
	active_group:      ^Group,
	active:            ^Instance, // the last one that had the focus or was brought to the front, also in an editor
	last_editor:       ^Instance,
	next_id:           int,
	panel:             ^Panel, // nil until the view showed
	keys:              Keys,
	settings:          Settings,
	settings_arena:    mem.Dynamic_Arena, // sessions and views borrow strings of old settings, so it ends with the window
	link_options:      terminal.Link_Options,
	environment:       []string, // of the login shell, owned
	environment_ready: bool,
	dying:             [dynamic]^Instance,
	dying_timer:       base.Timer,
	history:           ^History,
	search_link:       ^Pending_Search,
	tasks:             ^Tasks,
	restore_pending:   bool, // the layout of the last session was not brought back yet
	restoring:         bool,
	closing:           bool,
	on_did_change:     base.Emitter(struct{}), // instances, groups or the active one
	on_did_dispose:    base.Emitter(int), // an instance ended: its id
	store:             base.Disposable_Store,
}

Instance_Kind :: enum u8 {
	Shell,
	Task,
	Program, // of the debugger
}

// What happens when the process of a terminal ends.
Wait_On_Exit :: enum u8 {
	No, // the terminal closes
	Key, // "Press any key to close the terminal."
	Reuse, // the same, and tasks may run in it again
	Silent, // the same without a message
}

// How to start a terminal. Copied by whoever keeps it.
Launch :: struct {
	name:                 string, // a fixed title; "" = by the settings
	shell:                string, // "" = login shell of the user
	args:                 []string,
	login:                bool,
	cwd:                  string, // "" = by the settings
	env:                  []pty.Env_Var, // on top of everything else
	icon:                 string, // id of a codicon
	color:                string, // id of a theme colour
	profile:              string, // name of the profile
	kind:                 Instance_Kind,
	no_shell_integration: bool,
	transient:            bool, // not brought back in the next session
	wait_on_exit:         Wait_On_Exit,
	initial_text:         string, // printed before the process starts
	hook:                 Output_Hook, // with on_output, this package reads the process itself and shows the hook what it prints
}

// Learns about a process, and with on_output sees its raw output. Called on the main thread; the bytes are borrowed.
Output_Hook :: struct {
	data:       rawptr,
	on_start:   proc(data: rawptr, i: ^Instance, pid: int),
	on_output:  proc(data: rawptr, i: ^Instance, bytes: []u8),
	on_exit:    proc(data: rawptr, i: ^Instance, code, signal: int),
	on_failure: proc(data: rawptr, i: ^Instance, message: string), // could not start
	on_dispose: proc(data: rawptr, i: ^Instance), // the terminal is gone
}

Status_Severity :: enum u8 {
	None,
	Info,
	Warning,
	Error,
}

// An icon at the end of a tab. `id` and `icon` are constants.
Status :: struct {
	id:       string,
	icon:     base.Theme_Icon,
	severity: Status_Severity,
	tooltip:  string, // owned
	timer:    base.Timer,
}

Instance :: struct {
	id:              int, // of the window, from 1
	persistent_id:   int, // the name of its files, the same in the next session
	t:               ^Terminals,
	launch:          Launch, // owned
	group:           ^Group,
	editor:          ^Terminal_Editor_Input, // it holds this instance
	element:         ^dom.Element, // .terminal-wrapper, retained
	host:            ^dom.Element, // .terminal-host, holds the view
	view:            ^tui.Terminal_View,
	session:         ^terminal.Session, // nil until the process starts
	process:         ^Piped_Process, // when `launch.hook` is set
	title:           string, // owned
	description:     string, // owned
	static_title:    string, // from the user; owned
	icon, color:     string, // chosen by the user; owned, "" = of the launch
	progress:        Maybe(terminal.Progress),
	statuses:        [dynamic]Status,
	starting:        bool, // waits for the environment or for trust
	started:         bool,
	loading:         bool, // the scrollback of the last session is being read
	exited:          bool, // the process ended; the terminal waits for a key
	exit_code:       int,
	shell_pid:       int,
	disposed:        bool,
	fixed_cols:      int, // 0 = as wide as the pane
	fixed_rows:      int,
	restored_text:   string, // owned; scrollback of the last session
	restored_cwd:    bool, // the directory is from the last session and may be gone
	queued:          [dynamic]Queued_Text, // sent once the shell reads
	ready_timer:     base.Timer,
	ready:           bool,
	last_context:    string, // folder of the workspace in which it started, owned path
	clipboard_asked: bool,
	clipboard_read:  bool, // the user let this terminal read the clipboard
	is_active_pane:  bool,
	listeners:       base.Disposable_Store,
	on_did_change_title: base.Emitter(struct{}),
}

Queued_Text :: struct {
	text:    string, // owned
	execute: bool,
}

// A tab of the panel.
Group :: struct {
	t:         ^Terminals,
	instances: [dynamic]^Instance,
	active:    ^Instance,
	element:   ^dom.Element, // .terminal-group, retained
	split:     ^base_ui.Split_View,
	vertical:  bool, // the panes are stacked, for a panel at the side
	sizes:     [dynamic]f64, // shares of the last session, used by the next layout
	width, height: f64,
}

// nil before the feature was created.
terminals_of :: proc(w: ^wb.Workbench) -> ^Terminals {return (^Terminals)(wb.feature_instance(w, FEATURE_ID))}

@(private)
launch_clone :: proc(l: Launch) -> Launch {
	out := l
	out.name, out.shell, out.cwd = wb.sh_clone(l.name), wb.sh_clone(l.shell), wb.sh_clone(l.cwd)
	out.icon, out.color, out.profile = wb.sh_clone(l.icon), wb.sh_clone(l.color), wb.sh_clone(l.profile)
	out.initial_text = wb.sh_clone(l.initial_text)
	out.args, out.env = list_clone(l.args), env_clone(l.env)
	return out
}

@(private)
launch_free :: proc(l: ^Launch) {
	for s in ([]string{l.name, l.shell, l.cwd, l.icon, l.color, l.profile, l.initial_text}) do wb.sh_drop(s)
	list_free(l.args)
	env_free(l.env)
	l^ = {}
}

@(private)
instance_from_id :: proc(t: ^Terminals, id: int) -> ^Instance {
	if t == nil do return nil
	for i in t.instances do if i.id == id do return i
	return nil
}

// Finds an instance again from a callback that ran later.
@(private)
Instance_Ref :: struct {
	window, id: int,
}

@(private)
instance_ref :: proc(i: ^Instance) -> ^Instance_Ref {
	r := wb.sh_new(Instance_Ref)
	r^ = {i.t.w.id, i.id}
	return r
}

@(private)
instance_resolve :: proc(r: ^Instance_Ref) -> ^Instance {
	w := wb.application_get_window(r.window)
	if w == nil do return nil
	return instance_from_id(terminals_of(w), r.id)
}

@(private)
free_ref :: proc(data: rawptr) {free(data, wb.sh_heap())}

@(private)
overrides_for :: proc(folder: ^platform.Workspace_Folder) -> platform.Configuration_Overrides {
	if folder == nil do return {}
	return {resource = folder.uri}
}
