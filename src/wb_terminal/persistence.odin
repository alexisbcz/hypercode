// Written for Hypercode; behaviour follows
// vscode/src/vs/workbench/contrib/terminal/browser/{terminalService,terminalGroupService}.ts and vscode/src/vs/platform/terminal/node/ptyService.ts
// (reviveTerminalProcesses) (MIT)
// Terminals after a restart: their layout is in the storage of the workspace, their text in files that only the user can read. The
// processes start anew.
package wb_terminal

import "core:os"
import "core:slice"
import "core:strings"
import "hc:base"
import "hc:platform"
import "hc:terminal"
import wb "hc:workbench"

@(private = "file")
LAYOUT_KEY :: "terminal.integrated.layoutInfo"

@(private)
persistence_enabled :: proc(t: ^Terminals) -> bool {
	return wb.sh_bool(t.w, PREFIX + "enablePersistentSessions", true) && wb.sh_string(t.w, PREFIX + "persistentSessionReviveProcess", "onExit") != "never"
}

// The folder with the texts of this workspace, "" when the window has none.
@(private = "file")
text_folder :: proc(t: ^Terminals, allocator := context.temp_allocator) -> string {
	id := t.w.services.storage.workspace_id
	if id == "" do return ""
	return base.posix_join(wb.application().paths.user_data, "terminals", id, allocator = allocator)
}

@(private = "file")
text_path :: proc(folder: string, id: int, allocator := context.temp_allocator) -> string {
	return base.posix_join(folder, wb.sh_int(id), allocator = allocator)
}

@(private)
has_saved_layout :: proc(t: ^Terminals) -> bool {
	if !persistence_enabled(t) do return false
	o, ok := platform.storage_service_get_object(t.w.services.storage, LAYOUT_KEY, .Workspace, context.temp_allocator).(^base.Js_Object)
	return ok && len(js_items(o, "tabs")) > 0
}

@(private)
saved_last_id :: proc(t: ^Terminals) -> int {
	o, ok := platform.storage_service_get_object(t.w.services.storage, LAYOUT_KEY, .Workspace, context.temp_allocator).(^base.Js_Object)
	id := js_int(o, "lastId") if ok else 0
	return id if id >= 0 && id < 1 << 30 else 0
}

// ---------------------------------------------------------------------------------------------------------------------
// One terminal

// Everything but environment variables, which may be secrets: those of a profile come from the settings again.
@(private)
instance_to_json :: proc(i: ^Instance, allocator := context.allocator) -> ^base.Js_Object {
	o := base.js_object_create(allocator)
	base.js_object_set(o, "id", f64(i.persistent_id))
	put :: proc(o: ^base.Js_Object, key, value: string, allocator := context.allocator) {if value != "" do js_put_text(o, key, value, allocator)}
	put(o, "title", i.static_title, allocator)
	put(o, "icon", i.icon, allocator)
	put(o, "color", i.color, allocator)
	put(o, "name", i.launch.name, allocator)
	put(o, "shell", i.launch.shell, allocator)
	put(o, "profile", i.launch.profile, allocator)
	put(o, "launchIcon", i.launch.icon, allocator)
	put(o, "launchColor", i.launch.color, allocator)
	cwd := i.launch.cwd
	if i.session != nil {
		if now := terminal.session_current_directory(i.session, context.temp_allocator); now != "" do cwd = now
	}
	put(o, "cwd", cwd, allocator)
	if i.launch.login do base.js_object_set(o, "login", true)
	if i.launch.no_shell_integration do base.js_object_set(o, "noShellIntegration", true)
	if len(i.launch.args) > 0 {
		args := base.js_array_create(allocator)
		for a in i.launch.args do append(&args.items, base.js_string(a, allocator))
		base.js_object_set(o, "args", args)
	}
	return o
}

// Makes the terminal and reads its text. Call instance_start afterwards, it waits for the text.
@(private)
instance_from_json :: proc(t: ^Terminals, o: ^base.Js_Object) -> ^Instance {
	l := Launch {
		name = js_text(o, "name"), shell = js_text(o, "shell"), profile = js_text(o, "profile"), icon = js_text(o, "launchIcon"), color = js_text(o, "launchColor"),
		cwd = js_text(o, "cwd"), login = js_flag(o, "login"), no_shell_integration = js_flag(o, "noShellIntegration"), args = js_strings(base.js_object_get(o, "args")),
	}
	if l.profile != "" do for p in profiles_list(t) do if p.name == l.profile && p.path == l.shell do l.env = p.env
	i := instance_create(t, l)
	i.restored_cwd = true
	id := js_int(o, "id")
	wb.sh_assign(&i.static_title, js_text(o, "title"))
	wb.sh_assign(&i.icon, js_text(o, "icon"))
	wb.sh_assign(&i.color, js_text(o, "color"))
	instance_update_title(i)
	folder := text_folder(t)
	if id <= 0 || folder == "" do return i
	i.loading = true
	p := base.promise_from_job(rawptr(raw_data(cstring_clone(text_path(folder, id)))), proc(data: rawptr, _: ^base.Job) -> (string, base.Error) {
		path := string(cstring(data))
		bytes, err := os.read_entire_file(path, wb.sh_heap())
		if err != nil do return "", nil
		os.remove(path)
		return string(bytes), nil
	}, free_ref, nil, proc(text: string) {wb.sh_drop(text)})
	defer base.promise_release(p)
	_ = wb.sh_then(p, instance_ref(i), proc(data: rawptr, text: string, _: base.Error) {
		instance := instance_resolve((^Instance_Ref)(data))
		if instance == nil do return
		instance.loading = false
		wb.sh_assign(&instance.restored_text, text)
		if instance.starting do instance_start(instance)
	}, free_ref)
	return i
}

@(private = "file")
cstring_clone :: proc(s: string) -> []u8 {
	out := make([]u8, len(s) + 1, wb.sh_heap())
	copy(out, s)
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Layout

// Brings the tabs of the last session back. Does nothing the second time, or while the workspace is not trusted.
@(private)
restore_layout :: proc(t: ^Terminals) {
	if !t.restore_pending || t.restoring || !may_start(t) do return
	t.restore_pending, t.restoring = false, true
	defer t.restoring = false
	o, ok := platform.storage_service_get_object(t.w.services.storage, LAYOUT_KEY, .Workspace, context.temp_allocator).(^base.Js_Object)
	if !ok do return
	active_tab := js_int(o, "activeTab")
	active: ^Group
	for tab, index in js_items(o, "tabs") {
		tab_object := tab.(^base.Js_Object) or_continue
		items := js_items(tab_object, "terminals")
		g: ^Group
		for item in items {
			terminal_object := item.(^base.Js_Object) or_continue
			i := instance_from_json(t, terminal_object)
			if g == nil do g = group_create(t)
			group_add(g, i)
			append(&g.sizes, clamp(base.js_object_get(terminal_object, "size").(f64) or_else 0, 0, 1))
			instance_start_soon(i)
		}
		if g == nil do continue
		total := 0.0
		for share in g.sizes do total += share
		if total < 0.9 || total > 1.1 do clear(&g.sizes)
		if at := js_int(tab_object, "active"); at >= 0 && at < len(g.instances) do g.active = g.instances[at]
		if index == active_tab || active == nil do active = g
	}
	if active != nil do group_activate(active)
	groups_mark(t)
	fire_change(t)
}

// The last lines of the scrollback with the colours that were set before them.
@(private)
tail_with_style :: proc(text: string, lines: int, allocator := context.allocator) -> string {
	if lines <= 0 do return ""
	start := len(text)
	if strings.has_suffix(text, "\n") do start -= 1
	for count := 0; start > 0; start -= 1 {
		if text[start - 1] == '\n' {
			count += 1
			if count == lines do break
		}
	}
	styles := make([dynamic]string, context.temp_allocator)
	head := text[:start]
	for i := 0; i + 1 < len(head); i += 1 {
		if head[i] != 0x1b || head[i + 1] != '[' do continue
		end := i + 2
		for end < len(head) && (head[end] >= '0' && head[end] <= ';') do end += 1
		if end < len(head) && head[end] == 'm' {
			parameters := head[i + 2:end]
			if parameters == "" || parameters == "0" do clear(&styles)
			else {
				if strings.has_prefix(parameters, "0;") do clear(&styles)
				append(&styles, head[i:end + 1])
			}
		}
		i = end
	}
	if len(styles) > 64 do remove_range(&styles, 0, len(styles) - 64)
	append(&styles, text[start:])
	return strings.concatenate(styles[:], allocator)
}

@(private = "file")
Saved_Text :: struct {
	path, text: string, // owned
}

@(private = "file")
Save_Job :: struct {
	folder: string, // owned
	keep:   bool, // files of terminals that did not come back yet stay
	texts:  [dynamic]Saved_Text,
}

// Called while the window closes.
@(private)
save_layout :: proc(t: ^Terminals, reason: wb.Close_Reason) -> ^base.Promise(struct{}) {
	mode := wb.sh_string(t.w, PREFIX + "persistentSessionReviveProcess", "onExit")
	enabled := persistence_enabled(t) && (reason != .Close || mode == "onExitAndWindowClose")
	storage := t.w.services.storage
	h := wb.sh_heap()
	job := wb.sh_new(Save_Job)
	job.folder, job.texts.allocator = text_folder(t, h), h
	job.keep = enabled && t.restore_pending
	if enabled && !t.restore_pending {
		o := base.js_object_create(context.temp_allocator)
		tabs := base.js_array_create(context.temp_allocator)
		for g in t.groups {
			items := base.js_array_create(context.temp_allocator)
			active := 0
			shares := group_shares(g)
			for i, index in g.instances {
				if !is_restorable(i) do continue
				if i == g.active do active = len(items.items)
				entry := instance_to_json(i, context.temp_allocator)
				base.js_object_set(entry, "size", shares[index])
				append(&items.items, base.Js_Value(entry))
			}
			if len(items.items) == 0 do continue
			tab := base.js_object_create(context.temp_allocator)
			base.js_object_set(tab, "active", f64(active))
			base.js_object_set(tab, "terminals", items)
			if g == t.active_group do base.js_object_set(o, "activeTab", f64(len(tabs.items)))
			append(&tabs.items, base.Js_Value(tab))
		}
		base.js_object_set(o, "tabs", tabs)
		base.js_object_set(o, "lastId", f64(t.next_id))
		platform.storage_service_store(storage, LAYOUT_KEY, o, .Workspace, .Machine)
	} else if !enabled do platform.storage_service_remove(storage, LAYOUT_KEY, .Workspace)
	lines := int(wb.sh_number(t.w, PREFIX + "persistentSessionScrollback", 100))
	if enabled && lines > 0 && job.folder != "" do for i in t.instances {
		// A program in the alternate screen will not be there again
		if !is_restorable(i) || i.session == nil || terminal.grid_is_alternate(i.session) do continue
		text := terminal.session_text(i.session, .Vt, {}, context.temp_allocator)
		append(&job.texts, Saved_Text{text_path(job.folder, i.persistent_id, h), tail_with_style(text, lines, h)})
	}
	if job.folder == "" {
		save_free(job)
		return nil
	}
	return base.promise_from_job(job, proc(data: rawptr, _: ^base.Job) -> (struct{}, base.Error) {
		job := (^Save_Job)(data)
		if !job.keep do os.remove_all(job.folder)
		if len(job.texts) == 0 do return {}, nil
		if err := os.make_directory_all(job.folder, os.Permissions{.Read_User, .Write_User, .Execute_User}); err != nil && !os.is_dir(job.folder) do return {}, nil
		for s in job.texts do _ = os.write_entire_file(s.path, transmute([]u8)s.text, os.Permissions{.Read_User, .Write_User})
		return {}, nil
	}, save_free)
}

@(private = "file")
save_free :: proc(data: rawptr) {
	job := (^Save_Job)(data)
	for s in job.texts {
		wb.sh_drop(s.path)
		wb.sh_drop(s.text)
	}
	delete(job.texts)
	wb.sh_drop(job.folder)
	free(job, wb.sh_heap())
}

@(private = "file")
is_restorable :: proc(i: ^Instance) -> bool {
	return i.launch.kind == .Shell && !i.launch.transient && !i.exited && !i.disposed
}

@(private)
index_of :: proc(list: []$E, item: E) -> int {
	index, ok := slice.linear_search(list, item)
	return index if ok else -1
}
