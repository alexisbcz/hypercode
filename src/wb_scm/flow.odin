// Written for Hypercode; behaviour follows vscode/extensions/git/src/{repository,operation}.ts (MIT)
// A flow is one thing that the user (or a refresh) asked for: a procedure that runs from top to bottom on a thread of its own. It
// may call git and ask the user something and simply waits for the answer. Around it are the lanes of its repository: reads run
// next to each other, writes one after the other, and so does everything that uses the network.
//
// `run` is on the thread: it may only use the flow, its arguments and what flow_sync does for it on the main thread. `context` there
// allocates from the flow, so nothing needs to be freed. `done` is on the main thread and always runs, also for a cancelled flow;
// f.scm is nil when the window has gone.
package wb_scm

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "hc:base"
import "hc:platform"
import pui "hc:platform_ui"
import wb "hc:workbench"

@(private)
Lane :: enum u8 {
	Read, // does not take git's optional locks
	Status, // a read that waits for the writes: their half-done state is of no interest
	Write,
	Network,
}

MAX_READERS :: 6

// Shared by all repositories and windows on the same git folder.
@(private)
Lanes :: struct {
	refs:    int, // main thread
	key:     string,
	mutex:   sync.Mutex,
	changed: sync.Cond,
	running: [Lane]int,
	waiting: [Lane][dynamic]^Flow, // in order
}

@(private = "file")
all_lanes: [dynamic]^Lanes

@(private)
lanes_retain :: proc(git_directory: string) -> ^Lanes {
	if all_lanes.allocator.procedure == nil do all_lanes.allocator = wb.sh_heap()
	for l in all_lanes do if l.key == git_directory {
		l.refs += 1
		return l
	}
	l := wb.sh_new(Lanes)
	l.refs = 1
	l.key = wb.sh_clone(git_directory)
	for &w in l.waiting do w.allocator = wb.sh_heap()
	append(&all_lanes, l)
	return l
}

@(private)
lanes_release :: proc(l: ^Lanes) {
	if l == nil do return
	l.refs -= 1
	if l.refs > 0 do return
	for other, i in all_lanes do if other == l {
		unordered_remove(&all_lanes, i)
		break
	}
	for &w in l.waiting do delete(w)
	wb.sh_drop(l.key)
	free(l, wb.sh_heap())
}

@(private = "file")
lane_is_free :: proc(l: ^Lanes, lane: Lane) -> bool {
	switch lane {
	case .Read: return l.running[.Read] < MAX_READERS
	case .Status: return l.running[.Write] == 0 && len(l.waiting[.Write]) == 0 && l.running[.Status] == 0
	case .Write: return l.running[.Write] == 0
	case .Network: return l.running[.Network] == 0
	}
	return true
}

// Waits for the turn of the flow; false when it was cancelled meanwhile. A flow holds one lane at a time.
@(private)
flow_hold :: proc(f: ^Flow, lane: Lane) -> bool {
	l := f.lanes
	if l == nil || f.held != nil do return !flow_is_cancelled(f)
	sync.mutex_guard(&l.mutex)
	append(&l.waiting[lane], f)
	for !flow_is_cancelled(f) {
		if l.waiting[lane][0] == f && lane_is_free(l, lane) do break
		sync.cond_wait_with_timeout(&l.changed, &l.mutex, 200 * time.Millisecond)
	}
	for other, i in l.waiting[lane] do if other == f {
		ordered_remove(&l.waiting[lane], i)
		break
	}
	defer sync.cond_broadcast(&l.changed)
	if flow_is_cancelled(f) do return false
	l.running[lane] += 1
	f.held = lane
	return true
}

@(private)
flow_let_go :: proc(f: ^Flow) {
	lane, holds := f.held.?
	if !holds do return
	f.held = nil
	sync.mutex_guard(&f.lanes.mutex)
	f.lanes.running[lane] -= 1
	sync.cond_broadcast(&f.lanes.changed)
}

@(private)
Flow :: struct {
	scm:       ^Scm, // main thread; nil once the window has gone
	repo:      ^Repository, // main thread; a reference, or nil
	run:       proc(f: ^Flow),
	done:      proc(f: ^Flow),
	data:      rawptr, // for `done`; or the arguments, from flow_args
	title:     string, // shown while it runs, "" for work in the background
	is_write:  bool, // it may have changed the repository: refresh afterwards
	is_quiet:  bool, // no questions and no messages
	control:   Process_Control,
	arena:     runtime.Arena,
	allocator: runtime.Allocator,
	lanes:     ^Lanes,
	held:      Maybe(Lane),

	// Copies that the thread can read
	client:    Git_Client,
	root:      string,
	git_dir:   string,
	head:      Head,
	settings:  Git_Settings,

	// A question on the screen
	mutex:     sync.Mutex,
	answered:  sync.Cond,
	is_open:   bool,
	slot:      rawptr, // what is asked and the answer, on the stack of the thread
	pending:   base.Disposable, // main thread
	token:     ^base.Cancellation_Token_Source, // main thread
	failed:    bool,
	progress:  ^Flow_Progress,
}

// Fill `data`, `title` and so on, then call flow_start. Main thread.
@(private)
flow_create :: proc(s: ^Scm, repo: ^Repository, run: proc(f: ^Flow), done: proc(f: ^Flow) = nil) -> ^Flow {
	f := wb.sh_new(Flow)
	f.arena.backing_allocator = wb.sh_heap()
	f.allocator = runtime.arena_allocator(&f.arena)
	f.scm, f.run, f.done = s, run, done
	f.client = git_client_copy(&s.client, f.allocator)
	f.settings = git_settings_read(s.w, f.allocator)
	if repo != nil {
		f.repo = repository_retain(repo)
		f.lanes = repo.lanes
		f.lanes.refs += 1
		f.root = strings.clone(repo.root, f.allocator)
		f.git_dir = strings.clone(repo.git_dir, f.allocator)
		if repo.status != nil do f.head = head_copy(repo.status.head, f.allocator)
	}
	return f
}

// Zeroed arguments that live as long as the flow.
@(private)
flow_args :: proc(f: ^Flow, $T: typeid) -> ^T {
	args := new(T, f.allocator)
	f.data = args
	return args
}

@(private)
flow_text :: proc(f: ^Flow, s: string) -> string {return strings.clone(s, f.allocator)}

@(private)
flow_texts :: proc(f: ^Flow, list: []string) -> []string {
	result := make([]string, len(list), f.allocator)
	for s, i in list do result[i] = strings.clone(s, f.allocator)
	return result
}

@(private)
flow_start :: proc(f: ^Flow) -> ^Flow {
	append(&f.scm.flows, f)
	if f.title != "" do scm_busy_changed(f.scm, f.repo)
	if thread.create_and_start_with_data(f, flow_thread, self_cleanup = true, name = "git") == nil {
		f.failed = true
		base.main_queue_post(f, flow_finish)
	}
	return f
}

// The flow ends as soon as its current step has noticed. Main thread.
@(private)
flow_cancel :: proc(f: ^Flow) {
	process_cancel(&f.control)
	if f.token != nil do base.cancellation_token_source_cancel(f.token)
	base.dispose(&f.pending) // calls flow_answer
}

@(private)
flow_is_cancelled :: proc(f: ^Flow) -> bool {return process_is_cancelled(&f.control)}

@(private = "file")
flow_thread :: proc(data: rawptr) {
	f := cast(^Flow)data
	context.allocator = f.allocator
	context.temp_allocator = f.allocator
	if !flow_is_cancelled(f) do f.run(f)
	flow_let_go(f)
	base.main_queue_post(f, flow_finish)
}

@(private = "file")
flow_finish :: proc(data: rawptr) {
	f := cast(^Flow)data
	s := f.scm
	if s != nil {
		for other, i in s.flows do if other == f {
			ordered_remove(&s.flows, i)
			break
		}
	}
	if f.done != nil do f.done(f)
	if f.scm != nil { // `done` may have closed the window
		if f.title != "" do scm_busy_changed(f.scm, f.repo)
		if f.is_write && f.repo != nil do repository_refresh_soon(f.repo, 0)
	}
	if f.token != nil do base.cancellation_token_source_destroy(f.token)
	repository_release(f.repo)
	lanes_release(f.lanes)
	runtime.arena_destroy(&f.arena)
	free(f, wb.sh_heap())
}

// ---------------------------------------------------------------------------------------------------------------------
// The way to the main thread

@(private = "file")
Sync :: struct {
	f:     ^Flow,
	call:  proc(f: ^Flow, data: rawptr),
	data:  rawptr,
	mutex: sync.Mutex,
	cond:  sync.Cond,
	ran:   bool,
	over:  bool,
}

// Runs `call` on the main thread and waits for it; false when the window has gone.
@(private)
flow_sync :: proc(f: ^Flow, data: rawptr, call: proc(f: ^Flow, data: rawptr)) -> bool {
	s := Sync{f = f, call = call, data = data}
	base.main_queue_post(&s, proc(data: rawptr) {
		s := cast(^Sync)data
		if s.f.scm != nil {
			s.call(s.f, s.data)
			s.ran = true
		}
		sync.mutex_guard(&s.mutex)
		s.over = true
		sync.cond_signal(&s.cond)
	})
	sync.mutex_guard(&s.mutex)
	for !s.over do sync.cond_wait(&s.cond, &s.mutex)
	return s.ran
}

// Shows something with `open` and waits until flow_answer is called. `slot` is for both sides.
@(private)
flow_wait :: proc(f: ^Flow, slot: rawptr, open: proc(f: ^Flow, slot: rawptr)) -> bool {
	if flow_is_cancelled(f) || f.is_quiet do return false
	f.slot = slot
	f.is_open = true
	if !flow_sync(f, slot, open) do return false
	sync.mutex_guard(&f.mutex)
	for f.is_open do sync.cond_wait(&f.answered, &f.mutex)
	return !flow_is_cancelled(f)
}

// Main thread. After this the thread goes on, so do not touch the slot any more.
@(private)
flow_answer :: proc(data: rawptr) {
	f := cast(^Flow)data
	sync.mutex_guard(&f.mutex)
	f.is_open = false
	sync.cond_signal(&f.answered)
}

@(private = "file")
flow_token :: proc(f: ^Flow) -> base.Cancellation_Token {
	if f.token == nil do f.token = base.cancellation_token_source_create()
	return base.cancellation_token_source_token(f.token)
}

// ---------------------------------------------------------------------------------------------------------------------
// Questions

@(private)
Question :: struct {
	severity: platform.Dialog_Type,
	message:  string,
	detail:   string,
	buttons:  []string,
	answer:   int,
}

// The index of the button, or -1 for Cancel.
@(private)
flow_choose :: proc(f: ^Flow, message, detail: string, buttons: ..string, severity := platform.Dialog_Type.Warning) -> int {
	q := Question{severity, message, detail, buttons, -1}
	flow_wait(f, &q, proc(f: ^Flow, slot: rawptr) {
		q := cast(^Question)slot
		buttons := make([]platform.Prompt_Button, len(q.buttons), context.temp_allocator)
		for label, i in q.buttons {
			buttons[i] = {label, rawptr(uintptr(i)), proc(data: rawptr, _: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
				return base.promise_resolved(base.Js_Value(f64(uintptr(data))))
			}}
		}
		dialog := f.scm.w.services.dialog
		p := dialog.prompt(dialog.data, {
			base_options  = {type = q.severity, message = q.message, detail = q.detail if q.detail != "" else nil, token = flow_token(f)},
			buttons       = buttons,
			cancel_button = true,
		})
		defer base.promise_release(p)
		f.pending = base.promise_then(p, f, proc(data: rawptr, value: platform.Prompt_Result, err: base.Error) {
			f := cast(^Flow)data
			if index, ok := value.result.(f64); ok && err == nil do (cast(^Question)f.slot).answer = int(index)
			flow_answer(f)
		}, flow_answer)
	})
	return -1 if flow_is_cancelled(f) else q.answer
}

@(private)
flow_confirm :: proc(f: ^Flow, message, detail, button: string) -> bool {
	return flow_choose(f, message, detail, button) == 0
}

@(private)
Text_Question :: struct {
	title, prompt, placeholder, value: string,
	password:  bool,
	data:      rawptr, // for `validate`, from the flow
	validate:  proc(data: rawptr, value: string) -> string, // the problem, in the temp allocator, or ""; main thread
	answer:    string,
	secret:    []u8, // the answer of a password, on the heap
	ok:        bool,
}

@(private)
flow_input :: proc(f: ^Flow, question: Text_Question) -> (answer: string, ok: bool) {
	q := question
	flow_wait(f, &q, open_text_question)
	return q.answer, q.ok && !flow_is_cancelled(f)
}

@(private = "file")
open_text_question :: proc(f: ^Flow, slot: rawptr) {
	q := cast(^Text_Question)slot
	options := pui.Quick_Input_Options{title = q.title, value = q.value, placeholder = q.placeholder, prompt = q.prompt, password = q.password, ignore_focus_lost = true, data = f}
	if q.validate != nil do options.validate = proc(data: rawptr, value: string) -> ^base.Promise(pui.Quick_Input_Validation) {
		f := cast(^Flow)data
		if !f.is_open do return nil
		q := cast(^Text_Question)f.slot
		problem := q.validate(q.data, value)
		return base.promise_resolved(pui.Quick_Input_Validation{strings.clone(problem, f.allocator) if problem != "" else "", .Error})
	}
	p := pui.quick_input_service_input(f.scm.w.ui.quick_input, options, flow_token(f))
	defer base.promise_release(p)
	f.pending = base.promise_then(p, f, proc(data: rawptr, value: Maybe(string), err: base.Error) {
		f := cast(^Flow)data
		q := cast(^Text_Question)f.slot
		if text, ok := value.?; ok && err == nil {
			q.ok = true
			if q.password {
				q.secret = make([]u8, len(text), wb.sh_heap())
				copy(q.secret, text)
			} else {
				q.answer = strings.clone(text, f.allocator)
			}
		}
		flow_answer(f)
	}, flow_answer)
}

@(private)
Pick :: struct {
	label, description, detail, icon: string, // icon: a class name such as "codicon codicon-git-branch"
	is_separator:                     bool,
	is_picked:                        bool,
	always_show:                      bool,
}

@(private)
Pick_Question :: struct {
	title, placeholder: string,
	items:              []Pick,
	many:               bool,
	answers:            []int,
	ok:                 bool,
	promise:            ^base.Promise([]^pui.Quick_Pick_Item), // main thread
}

@(private)
flow_pick_many :: proc(f: ^Flow, title, placeholder: string, items: []Pick, many := true) -> (indices: []int, ok: bool) {
	q := Pick_Question{title = title, placeholder = placeholder, items = items, many = many}
	flow_wait(f, &q, proc(f: ^Flow, slot: rawptr) {
		q := cast(^Pick_Question)slot
		h := wb.sh_heap()
		items := make([]^pui.Quick_Pick_Item, len(q.items), h)
		for e, i in q.items {
			item := wb.sh_new(pui.Quick_Pick_Item)
			item.type = .Separator if e.is_separator else .Item
			item.label = base.string_to_utf16(e.label, h)
			item.description = base.string_to_utf16(e.description, h)
			item.detail = base.string_to_utf16(e.detail, h)
			item.icon_class = wb.sh_clone(e.icon)
			item.ignore_icons = true
			item.picked = e.is_picked
			item.always_show = e.always_show
			item.data = rawptr(uintptr(i))
			items[i] = item
		}
		picks := base.promise_create([]^pui.Quick_Pick_Item, proc(items: []^pui.Quick_Pick_Item) {
			h := wb.sh_heap()
			for item in items {
				base.text_delete_utf16(item.label, h)
				base.text_delete_utf16(item.description, h)
				base.text_delete_utf16(item.detail, h)
				wb.sh_drop(item.icon_class)
				free(item, h)
			}
			delete(items, h)
		})
		base.promise_resolve(picks, items)
		q.promise = picks
		options := pui.Quick_Pick_Options{title = q.title, placeholder = q.placeholder, can_pick_many = q.many, match_on_description = true, match_on_detail = true, sort_by_label = false}
		p := pui.quick_input_service_pick(f.scm.w.ui.quick_input, picks, options, flow_token(f))
		defer base.promise_release(p)
		f.pending = base.promise_then(p, f, proc(data: rawptr, r: pui.Quick_Pick_Result, err: base.Error) {
			f := cast(^Flow)data
			q := cast(^Pick_Question)f.slot
			if err == nil && r.accepted {
				q.ok = true
				q.answers = make([]int, len(r.items), f.allocator)
				for item, i in r.items do q.answers[i] = int(uintptr(item.data))
			}
			base.promise_release(q.promise)
			flow_answer(f)
		}, proc(data: rawptr) {
			f := cast(^Flow)data
			base.promise_release((cast(^Pick_Question)f.slot).promise)
			flow_answer(f)
		})
	})
	return q.answers, q.ok && !flow_is_cancelled(f)
}

// The index of the item, or -1.
@(private)
flow_pick :: proc(f: ^Flow, title, placeholder: string, items: []Pick) -> int {
	indices, ok := flow_pick_many(f, title, placeholder, items, false)
	return indices[0] if ok && len(indices) > 0 else -1
}

@(private = "file")
Folder_Question :: struct {
	title, label, answer: string,
}

@(private)
flow_folder :: proc(f: ^Flow, title, label: string) -> (path: string, ok: bool) {
	q := Folder_Question{title = title, label = label}
	flow_wait(f, &q, proc(f: ^Flow, slot: rawptr) {
		q := cast(^Folder_Question)slot
		dialogs := f.scm.w.services.file_dialog
		p := dialogs.show_open_dialog(dialogs.data, {title = q.title, open_label = {q.label, q.label}, can_select_folders = true})
		defer base.promise_release(p)
		f.pending = base.promise_then(p, f, proc(data: rawptr, uris: []base.Uri, err: base.Error) {
			f := cast(^Flow)data
			if err == nil && len(uris) > 0 do (cast(^Folder_Question)f.slot).answer = base.uri_fs_path(uris[0], f.allocator)
			flow_answer(f)
		}, flow_answer)
	})
	return q.answer, q.answer != "" && !flow_is_cancelled(f)
}

// Asks for what git or ssh want to know. `hint` is ssh's SSH_ASKPASS_PROMPT. The answer is on the heap; the caller wipes it.
@(private)
flow_ask_secret :: proc(f: ^Flow, hint, prompt: string) -> (answer: []u8, ok: bool) {
	question := strings.trim_space(prompt)
	switch hint {
	case "none":
		// A security key that waits to be touched; ssh ends the script by itself
		flow_notify(f, .Info, question)
		return nil, true
	case "confirm":
		return nil, flow_choose(f, "Git asks for a confirmation", question, "&&Allow") == 0
	}
	lower := strings.to_lower(question)
	if strings.contains(lower, "(yes/no") {
		// An unknown host: the text has its fingerprint
		if flow_choose(f, "The authenticity of the host cannot be established", question, "&&Connect") != 0 do return nil, false
		return clone_bytes("yes"), true
	}
	if strings.has_prefix(lower, "username") {
		text, given := flow_input(f, {title = "Git", prompt = question, placeholder = "Username"})
		return clone_bytes(text) if given else nil, given
	}
	q := Text_Question{title = "Git", prompt = question, placeholder = "Passphrase" if strings.contains(lower, "passphrase") else "Password", password = true}
	flow_wait(f, &q, open_text_question)
	return q.secret, q.ok
}

@(private = "file")
clone_bytes :: proc(s: string) -> []u8 {
	bytes := make([]u8, len(s), wb.sh_heap())
	copy(bytes, s)
	return bytes
}

@(private = "file")
Message :: struct {
	severity: base.Severity,
	text:     string,
}

@(private)
flow_notify :: proc(f: ^Flow, severity: base.Severity, format: string, args: ..any) {
	if f.is_quiet || flow_is_cancelled(f) do return
	m := Message{severity, fmt.aprintf(format, ..args, allocator = f.allocator) if len(args) > 0 else format}
	flow_sync(f, &m, proc(f: ^Flow, data: rawptr) {
		m := cast(^Message)data
		scm_notify(f.scm, m.severity, m.text)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Git

@(private)
Git_Options :: struct {
	lane:       Lane,
	stdin:      []u8,
	directory:  string, // default: the root of the repository
	may_ask:    bool, // it uses the network or signs: git may ask for a password
	paths:      []string, // relative to the directory; they follow after "--"
	max_output: int,
	on_stderr:  proc(data: rawptr, bytes: []u8), // `data` is the flow
	variables:  []string,
}

@(private)
Git_Result :: struct {
	using process: Process_Result,
	ok:            bool,
}

// The longest list of paths for one command. macOS allows a megabyte, together with the environment; Windows 32767 characters.
@(private)
MAX_PATHS_BYTES :: 20_000 when ODIN_OS == .Windows else 200_000

// Runs git once, or several times when there are many paths. Stops at the first failure. Without a lane that is held already it takes
// the one of the options for the time of the command.
@(private)
flow_git :: proc(f: ^Flow, options: Git_Options, arguments: ..string) -> (result: Git_Result) {
	holds := f.held != nil
	if !flow_hold(f, options.lane) {
		result.failure = .Cancelled
		return
	}
	defer if !holds do flow_let_go(f)
	lane := f.held.? or_else options.lane
	if lane == .Write || lane == .Network do f.is_write = true

	environment := make([dynamic]string, 0, len(f.client.environment) + 16)
	append(&environment, ..f.client.environment)
	append(&environment, "LC_ALL=en_US.UTF-8", "LANG=en_US.UTF-8", "GIT_PAGER=cat", "GIT_TERMINAL_PROMPT=0", "GIT_EDITOR=:", "GIT_SEQUENCE_EDITOR=:", "GCM_INTERACTIVE=auto")
	if lane == .Read || lane == .Status do append(&environment, "GIT_OPTIONAL_LOCKS=0")
	if options.paths != nil do append(&environment, "GIT_LITERAL_PATHSPECS=1")
	append(&environment, ..options.variables)
	askpass := askpass_create(f) if options.may_ask && !f.is_quiet else nil
	defer askpass_destroy(askpass)
	askpass_environment(askpass, &environment)

	rest := options.paths
	for {
		all := make([dynamic]string, 0, len(arguments) + len(rest) + 1)
		append(&all, ..arguments)
		if options.paths != nil {
			append(&all, "--")
			size := 0
			for len(rest) > 0 && size < MAX_PATHS_BYTES {
				append(&all, rest[0])
				size += len(rest[0]) + 1
				rest = rest[1:]
			}
		}
		result.process = process_run(&f.control, {
			executable  = f.client.executable,
			arguments   = all[:],
			environment = environment[:],
			directory   = options.directory if options.directory != "" else f.root,
			stdin       = options.stdin,
			max_output  = options.max_output,
			data        = f,
			on_stderr   = options.on_stderr,
			askpass     = askpass,
		}, f.allocator)
		result.ok = result.failure == .None && result.exit_code == 0
		if !result.ok || len(rest) == 0 do return
	}
}

// The standard output as text, or "" after a failure.
@(private)
flow_read :: proc(f: ^Flow, arguments: ..string) -> string {
	r := flow_git(f, {lane = .Read}, ..arguments)
	return string(r.stdout) if r.ok else ""
}

// The same without the line break at the end.
@(private)
flow_read_line :: proc(f: ^Flow, arguments: ..string) -> string {
	return strings.trim_right(flow_read(f, ..arguments), "\r\n")
}

// Tells the user about a failure; true when there was none.
@(private)
flow_check :: proc(f: ^Flow, r: Git_Result, what: string) -> bool {
	if r.ok do return true
	f.failed = true
	if r.failure == .Cancelled || flow_is_cancelled(f) do return false
	message := git_failure_message(r, what)
	flow_notify(f, .Error, "%s", message)
	return false
}

@(private)
flow_wipe :: proc(bytes: []u8) {
	if len(bytes) > 0 do mem.zero_explicit(raw_data(bytes), len(bytes))
}

// ---------------------------------------------------------------------------------------------------------------------
// A notification with progress and a button to cancel

@(private)
Flow_Progress :: struct {
	f:        ^Flow,
	title:    string,
	reporter: platform.Progress_Reporter,
	promise:  ^base.Promise(struct{}),
	message:  string,
}

@(private)
progress_open :: proc(f: ^Flow, title: string) -> ^Flow_Progress {
	p := new(Flow_Progress, f.allocator)
	p.f, p.title = f, title
	ran := flow_sync(f, p, proc(f: ^Flow, data: rawptr) {
		p := cast(^Flow_Progress)data
		p.promise = base.promise_create(struct{})
		service := f.scm.w.services.progress
		shown := service.with_progress(service.data, {location = .Notification, title = p.title, cancellable = true}, p, proc(data: rawptr, reporter: platform.Progress_Reporter) -> ^base.Promise(struct{}) {
			p := cast(^Flow_Progress)data
			p.reporter = reporter
			return base.promise_retain(p.promise)
		}, proc(data: rawptr, _: Maybe(int)) {flow_cancel((cast(^Flow_Progress)data).f)})
		base.promise_release(shown)
		f.progress = p
	})
	return p if ran else nil
}

@(private)
progress_report :: proc(f: ^Flow, message: string) {
	p := f.progress
	if p == nil || p.message == message do return
	p.message = strings.clone(message, f.allocator)
	flow_sync(f, p, proc(f: ^Flow, data: rawptr) {
		p := cast(^Flow_Progress)data
		platform.progress_reporter_report(p.reporter, {message = p.message})
	})
}

@(private)
progress_close :: proc(p: ^Flow_Progress) {
	if p == nil do return
	f := p.f
	flow_sync(f, p, proc(_: ^Flow, data: rawptr) {
		p := cast(^Flow_Progress)data
		base.promise_resolve(p.promise, struct{}{})
		base.promise_release(p.promise)
		p.promise = nil
	})
	f.progress = nil
}
