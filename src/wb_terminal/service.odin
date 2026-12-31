// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/terminal/browser/{terminalService,terminalView}.ts (MIT)
// Making, showing, moving and ending terminals.
package wb_terminal

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:platform_ui"
import "hc:terminal"
import tui "hc:terminal_ui"
import "hc:theming"
import wb "hc:workbench"

// Where a new terminal goes.
Terminal_Location :: enum u8 {
	Default, // terminal.integrated.defaultLocation
	Panel, // a tab of its own
	Split, // beside the active one
	Editor,
	Editor_Side,
}

@(private)
fire_change :: proc(t: ^Terminals) {
	if t.closing do return
	base.fire(&t.on_did_change, struct{}{})
	if t.panel != nil do panel_update(t.panel)
}

// Makes a terminal and starts it. The launch is copied. Does not take the focus; see terminal_show. `parent` is for .Split.
terminal_create :: proc(w: ^wb.Workbench, launch: Launch, location := Terminal_Location.Default, parent: ^Instance = nil) -> ^Instance {
	t := terminals_of(w)
	if t == nil || t.closing do return nil
	restore_layout(t)
	where_ := location
	if where_ == .Default do where_ = .Editor if wb.sh_string(w, PREFIX + "defaultLocation") == "editor" else .Panel
	i := instance_create(t, launch)
	place(i, where_, parent if parent != nil else t.active)
	// The view must have its size before the process asks for it
	instance_start_soon(i)
	fire_change(t)
	return i
}

// Puts an instance that is nowhere to its place.
@(private)
place :: proc(i: ^Instance, location: Terminal_Location, parent: ^Instance, preserve_focus := false) {
	t := i.t
	switch location {
	case .Editor: editor_open(i, .Active_Group, preserve_focus)
	case .Editor_Side: editor_open(i, .Side_Group, preserve_focus)
	case .Split:
		if parent != nil && parent.editor != nil {
			editor_open(i, .Side_Group, preserve_focus)
			return
		}
		g := parent.group if parent != nil && parent.group != nil else t.active_group
		if g == nil do g = group_create(t)
		index, found := slice.linear_search(g.instances[:], parent)
		group_add(g, i, index + 1 if found else -1)
		g.active = i
		groups_mark(t)
		if t.active_group == nil do group_activate(g)
	case .Default, .Panel:
		g := group_create(t)
		group_add(g, i)
		if t.active_group == nil do group_activate(g)
	}
}

@(private)
instance_start_soon :: proc(i: ^Instance) {
	base.set_timeout(0, instance_ref(i), proc(data: rawptr) {
		defer free_ref(data)
		if instance := instance_resolve((^Instance_Ref)(data)); instance != nil do instance_start(instance)
	})
}

// Brings a terminal to the front.
instance_show :: proc(i: ^Instance, focus := true) {
	t := i.t
	w := t.w
	if i.editor != nil {
		base.promise_release(w.editors.open_input(w.editors.data, &i.editor.input, {preserve_focus = !focus, reveal_if_opened = true}, .Active_Group))
		if focus do tui.view_focus(i.view)
		return
	}
	if i.group == nil do return
	set_active(i)
	group_activate(i.group)
	wb.views_open_view(w, VIEW_ID, false)
	if focus do tui.view_focus(i.view)
}

terminal_show :: proc(w: ^wb.Workbench, id: int, focus := true) -> bool {
	i := instance_from_id(terminals_of(w), id)
	if i == nil do return false
	instance_show(i, focus)
	return true
}

// Ends a terminal without asking.
terminal_close :: proc(w: ^wb.Workbench, id: int) {
	if i := instance_from_id(terminals_of(w), id); i != nil do instance_dispose(i)
}

// Types text into a terminal, once its shell reads.
terminal_send_text :: proc(w: ^wb.Workbench, id: int, text: string, execute := true) -> bool {
	i := instance_from_id(terminals_of(w), id)
	if i == nil do return false
	instance_send_text(i, text, execute)
	return true
}

// The active terminal; without one a new one, which shows. nil when the window has no terminals.
@(private)
active_or_new :: proc(t: ^Terminals) -> ^Instance {
	restore_layout(t)
	if i := t.active; i != nil && i.launch.kind == .Shell && !i.exited do return i
	for g in t.groups do for i in g.instances do if i.launch.kind == .Shell && !i.exited do return i
	return terminal_create(t.w, default_launch(t), .Panel)
}

// The launch of a split: the same profile in the directory that splitCwd says.
@(private)
launch_for_split :: proc(parent: ^Instance) -> Launch {
	t := parent.t
	l := default_launch(t)
	if parent.launch.kind == .Shell {
		l = parent.launch
		l.initial_text, l.hook, l.wait_on_exit = "", {}, .No
		if l.profile != "" do l.name = parent.launch.name
	}
	l.cwd = split_directory(parent)
	return l
}

@(private)
split_directory :: proc(parent: ^Instance) -> string {
	switch wb.sh_string(parent.t.w, PREFIX + "splitCwd", "inherited") {
	case "initial":
		if parent.session != nil do return parent.session.initial_cwd
	case "inherited":
		if parent.session != nil {
			if cwd := terminal.session_current_directory(parent.session, context.temp_allocator); cwd != "" do return cwd
			return parent.session.initial_cwd
		}
	}
	return ""
}

@(private = "file")
New_Terminal :: struct {
	launch:   Launch, // owned
	location: Terminal_Location,
	parent:   int,
}

// Makes a terminal for the user and focuses it. In a workspace with several folders the user picks the folder, unless a directory is
// given or set.
@(private)
new_terminal :: proc(t: ^Terminals, launch: Launch, location := Terminal_Location.Default, parent: ^Instance = nil, ask_folder := true) {
	folders := t.w.workspace.folders
	if launch.cwd != "" || !ask_folder || len(folders) < 2 {
		if i := terminal_create(t.w, launch, location, parent); i != nil do instance_show(i)
		return
	}
	n := wb.sh_new(New_Terminal)
	n^ = {launch_clone(launch), location, parent.id if parent != nil else 0}
	l := pick_list_create()
	for f in folders do pick_list_add(l, base.uri_to_string(f.uri, allocator = context.temp_allocator), f.name, initial_directory(t, f))
	pick_show(t.w, l, {placeholder = "Select current working directory for new terminal", match_on_description = true}, n, proc(data: rawptr, w: ^wb.Workbench, item: ^platform_ui.Quick_Pick_Item) {
		n := (^New_Terminal)(data)
		terminals := terminals_of(w)
		if item == nil || terminals == nil do return
		for f in w.workspace.folders do if base.uri_to_string(f.uri, allocator = context.temp_allocator) == item.id {
			chosen := n.launch
			chosen.cwd = initial_directory(terminals, f)
			if i := terminal_create(w, chosen, n.location, instance_from_id(terminals, n.parent)); i != nil do instance_show(i)
			return
		}
	}, proc(data: rawptr) {
		n := (^New_Terminal)(data)
		launch_free(&n.launch)
		free(n, wb.sh_heap())
	})
}

@(private)
split_terminal :: proc(parent: ^Instance, launch: ^Launch = nil) {
	l := launch_for_split(parent) if launch == nil else launch^
	if l.cwd == "" do l.cwd = split_directory(parent)
	new_terminal(parent.t, l, .Split, parent, ask_folder = l.cwd == "" && wb.sh_string(parent.t.w, PREFIX + "splitCwd") == "workspaceRoot")
}

// ---------------------------------------------------------------------------------------------------------------------
// Ending

@(private = "file")
Kill :: struct {
	window: int,
	ids:    []int,
}

// Asks before running programs end, when the settings want it. nil: nothing to ask.
@(private)
confirm_kill :: proc(t: ^Terminals, list: []^Instance) -> ^base.Promise(bool) {
	mode := wb.sh_string(t.w, PREFIX + "confirmOnKill", "always")
	busy := 0
	for i in list {
		if mode == "never" || mode == "editor" && i.editor == nil || mode == "panel" && i.editor != nil do continue
		if instance_is_busy(i) do busy += 1
	}
	if busy == 0 do return nil
	dialog := t.w.services.dialog
	p := dialog.confirm(dialog.data, {
		type = .Warning, message = "Do you want to terminate running processes?" if len(list) > 1 else "Do you want to terminate the running process?",
		detail = "Closing will kill the processes running in the terminals." if len(list) > 1 else "Closing will kill the process running in the terminal.",
		primary_button = "Terminate",
	})
	defer base.promise_release(p)
	return base.promise_map(p, nil, proc(data: rawptr, answer: platform.Confirmation_Result) -> (bool, base.Error) {return answer.confirmed, nil})
}

// Ends terminals after asking, when programs run in them and the settings want it.
@(private)
kill_terminals :: proc(t: ^Terminals, list: []^Instance) {
	if len(list) == 0 do return
	p := confirm_kill(t, list)
	if p == nil {
		for i in slice.clone(list, context.temp_allocator) do instance_dispose(i)
		return
	}
	k := wb.sh_new(Kill)
	k.window = t.w.id
	k.ids = make([]int, len(list), wb.sh_heap())
	for i, index in list do k.ids[index] = i.id
	defer base.promise_release(p)
	_ = wb.sh_then(p, k, proc(data: rawptr, ok: bool, err: base.Error) {
		k := (^Kill)(data)
		w := wb.application_get_window(k.window)
		if err != nil || !ok || w == nil do return
		for id in k.ids do terminal_close(w, id)
	}, proc(data: rawptr) {
		k := (^Kill)(data)
		delete(k.ids, wb.sh_heap())
		free(k, wb.sh_heap())
	})
}

// Whether the user must agree before the window closes. The text says why.
@(private = "file")
close_question :: proc(t: ^Terminals, allocator := context.temp_allocator) -> string {
	mode := wb.sh_string(t.w, PREFIX + "confirmOnExit", "hasChildProcesses")
	tasks := tasks_running_count(t.tasks)
	count := 0
	for i in t.instances {
		if i.exited || !i.started || i.launch.kind == .Task do continue
		if mode == "always" || mode == "hasChildProcesses" && instance_is_busy(i) do count += 1
	}
	if mode == "never" do return ""
	if tasks > 0 do return fmt.aprintf("There %s running. Do you want to terminate %s?", "is a task" if tasks == 1 else "are tasks", "it" if tasks == 1 else "them", allocator = allocator)
	if count == 0 do return ""
	if mode == "always" do return "Do you want to terminate the active terminal session?" if count == 1 else fmt.aprintf("Do you want to terminate the %d active terminal sessions?", count, allocator = allocator)
	return "Do you want to terminate the process running in the terminal?" if count == 1 else fmt.aprintf("Do you want to terminate the processes running in %d terminals?", count, allocator = allocator)
}

@(private)
register_close :: proc() {
	wb.register_close_participant({
		id = "terminal",
		before_close = proc(w: ^wb.Workbench, reason: wb.Close_Reason) -> ^base.Promise(bool) {
			t := terminals_of(w)
			if t == nil do return nil
			question := close_question(t)
			if question == "" do return nil
			dialog := w.services.dialog
			p := dialog.confirm(dialog.data, {type = .Warning, message = question, primary_button = "Terminate"})
			defer base.promise_release(p)
			return base.promise_map(p, nil, proc(data: rawptr, answer: platform.Confirmation_Result) -> (bool, base.Error) {return !answer.confirmed, nil})
		},
		will_close = proc(w: ^wb.Workbench, reason: wb.Close_Reason) -> ^base.Promise(struct{}) {
			t := terminals_of(w)
			if t == nil do return nil
			saved := save_layout(t, reason)
			t.closing = true
			return saved
		},
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Moving

@(private = "file")
take_out :: proc(i: ^Instance) {
	if i.group != nil do group_remove(i.group, i)
	if e := i.editor; e != nil {
		i.editor = nil
		e.instance = nil
		if i.element.parent != nil do dom_remove(i)
		w := i.t.w
		base.promise_release(w.editors.close_input(w.editors.data, &e.input))
	}
	if i.element.parent != nil do dom_remove(i)
}

@(private)
move_to_editor :: proc(i: ^Instance, target := wb.Open_Editor_Target.Active_Group) {
	if i.editor != nil do return
	take_out(i)
	editor_open(i, target)
	fire_change(i.t)
}

@(private)
move_to_panel :: proc(i: ^Instance) {
	if i.group != nil do return
	take_out(i)
	place(i, .Panel, nil)
	instance_show(i)
	fire_change(i.t)
}

// Moves instances into a group, at the index.
@(private)
join_terminals :: proc(g: ^Group, list: []^Instance, at := -1) {
	index := at if at >= 0 else len(g.instances)
	t := g.t
	for i in list {
		if i.group == g {
			from, _ := slice.linear_search(g.instances[:], i)
			to := index - 1 if from < index else index
			to = clamp(to, 0, len(g.instances) - 1)
			if from != to {
				split_move(g, from, to)
				ordered_remove(&g.instances, from)
				inject_at(&g.instances, to, i)
			}
			index = to + 1
			continue
		}
		take_out(i)
		group_add(g, i, index)
		index += 1
	}
	if len(list) > 0 do set_active(list[0])
	fire_change(t)
}

// Gives every pane of the group its own tab.
@(private)
unsplit_group :: proc(g: ^Group) {
	t := g.t
	at := group_index(g)
	for len(g.instances) > 1 {
		i := g.instances[len(g.instances) - 1]
		group_remove(g, i)
		group_add(group_create(t, at + 1), i)
	}
	fire_change(t)
}

// Moves a group to another place in the list.
@(private)
group_move :: proc(g: ^Group, to: int) {
	from := group_index(g)
	if from < 0 do return
	t := g.t
	ordered_remove(&t.groups, from)
	target := to - 1 if from < to else to
	inject_at(&t.groups, clamp(target, 0, len(t.groups)), g)
	fire_change(t)
}

// ---------------------------------------------------------------------------------------------------------------------
// Life of the feature

@(private = "file")
feature_create :: proc(data: rawptr, w: ^wb.Workbench) -> rawptr {
	h := wb.sh_heap()
	t := wb.sh_new(Terminals)
	t.w = w
	t.instances.allocator, t.groups.allocator, t.dying.allocator, t.store.items.allocator = h, h, h, h
	mem.dynamic_arena_init(&t.settings_arena, h, h)
	settings_read(t)
	keys_read(t)
	update_link_options(t)
	t.history = history_create(w)
	t.restore_pending = has_saved_layout(t)
	// Windows without a folder number their terminals anew, so do not reuse names of files
	t.next_id = saved_last_id(t)

	base.store_add(&t.store, base.subscribe(&w.services.configuration.on_did_change_configuration, t, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		terminals := (^Terminals)(data)
		if wb.sh_affects(e, PREFIX + "enableFileLinks") do update_link_options(terminals)
		settings_changed(terminals, e)
	}))
	base.store_add(&t.store, base.subscribe(&wb.application().themes.on_did_change, t, proc(data: rawptr, _: ^theming.Theme) {
		for i in (^Terminals)(data).instances do instance_apply_theme(i)
	}))
	base.store_add(&t.store, base.subscribe(&w.workspace_info.service.on_did_change_workspace_folders, t, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
		terminals := (^Terminals)(data)
		update_link_options(terminals)
		for i in terminals.instances do instance_update_title(i)
	}))
	base.store_add(&t.store, base.subscribe(&w.trust.management.on_did_change_trust, t, proc(data: rawptr, trusted: bool) {
		terminals := (^Terminals)(data)
		if terminals.panel != nil do panel_trust_changed(terminals.panel)
		if trusted do for i in slice.clone(terminals.instances[:], context.temp_allocator) do if i.starting do instance_start(i)
	}))
	base.store_add(&t.store, base.subscribe(&w.on_did_change_phase, t, proc(data: rawptr, phase: wb.Lifecycle_Phase) {
		if phase == .Restored do on_ready((^Terminals)(data))
	}))
	context_keys_layout(t, false, true, true)
	environment_load(t)
	t.tasks = tasks_create(t)
	return t
}

@(private = "file")
on_ready :: proc(t: ^Terminals) {
	w := t.w
	base.store_add(&t.store, base.subscribe(&w.editors.on_did_close_editor, t, editor_closed))
	base.store_add(&t.store, base.subscribe(&w.editors.on_did_active_editor_change, t, proc(data: rawptr, _: struct{}) {
		context_keys_update((^Terminals)(data))
	}))
	switch wb.sh_string(w, PREFIX + "hideOnStartup", "never") {
	case "always": hide_view(t)
	case "whenEmpty": if !t.restore_pending do hide_view(t)
	}
	if t.panel != nil do panel_ensure_terminal(t.panel)
	context_keys_update(t)
}

@(private)
hide_view :: proc(t: ^Terminals) {
	if !wb.views_is_view_visible(t.w, VIEW_ID) do return
	view := wb.views_get_view(t.w, VIEW_ID)
	if view != nil && view.container != nil do wb.views_close_container(t.w, view.container.descriptor.id)
}

@(private = "file")
feature_destroy :: proc(instance: rawptr) {
	t := (^Terminals)(instance)
	t.closing = true
	base.store_destroy(&t.store)
	tasks_destroy(t.tasks)
	base.clear_timeout(t.dying_timer)
	for len(t.instances) > 0 do instance_dispose(t.instances[len(t.instances) - 1])
	instances_bury(t)
	delete(t.dying)
	for len(t.groups) > 0 do group_free(pop(&t.groups))
	delete(t.groups)
	delete(t.instances)
	search_link_drop(t)
	history_destroy(t.history)
	keys_free(t)
	list_free(t.environment)
	base.emitter_destroy(&t.on_did_change)
	base.emitter_destroy(&t.on_did_dispose)
	mem.dynamic_arena_destroy(&t.settings_arena)
	free(t, wb.sh_heap())
}

@(private)
register_service :: proc() {
	wb.register_feature({id = FEATURE_ID, phase = .Starting, create = feature_create, destroy = feature_destroy})
	register_close()
}

// The paths live as long as the sessions, which borrow them.
@(private = "file")
update_link_options :: proc(t: ^Terminals) {
	arena := mem.dynamic_arena_allocator(&t.settings_arena)
	folders := make([]string, len(t.w.workspace.folders), arena)
	for f, i in t.w.workspace.folders do folders[i] = base.uri_fs_path(f.uri, arena)
	t.link_options = {disable_file_links = wb.sh_string(t.w, PREFIX + "enableFileLinks", "on") == "off", workspace_folders = folders}
	for i in t.instances do if i.session != nil do terminal.session_set_link_options(i.session, t.link_options)
}

// Finds an instance by what a user or a program calls it.
@(private)
instance_by_name :: proc(t: ^Terminals, name: string) -> ^Instance {
	for i in t.instances do if strings.equal_fold(i.title, name) do return i
	return nil
}
