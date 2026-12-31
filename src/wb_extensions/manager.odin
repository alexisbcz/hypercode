// The installed extensions of the application, and everything that is done with them: installing, updating, switching on and off, removing.
// One for all windows. Behaviour follows vscode/src/vs/workbench/contrib/extensions/browser/extensionsWorkbenchService.ts (MIT);
// written for Hypercode.
package wb_extensions

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "hc:base"
import "hc:extensions"
import "hc:platform"
import wb "hc:workbench"

// ---- The extension host, joined by `app`

Host_State :: enum u8 {
	Missing, // this application has no extension host: the code of extensions never runs
	No_Node, // there is no Node to run it
	Restricted, // the folder of the window is not trusted
	Inactive, // it starts when it is needed
	Starting,
	Running,
	Failed,
}

Host_Status :: struct {
	state:   Host_State,
	message: string, // more about it, for people; may be "". Borrowed until the next call
}

Host_Hooks :: struct {
	data:          rawptr,
	status:        proc(data: rawptr, w: ^wb.Workbench, id: string) -> Host_Status, // of one extension with code
	has_command:   proc(data: rawptr, extension, command: string) -> bool, // optional: whether the host runs this command, or can start for it
	needs_restart: proc(data: rawptr, w: ^wb.Workbench) -> bool, // optional: it runs with other extensions than those that are enabled now
	on_did_change: ^base.Emitter(struct{}), // optional: any answer may be another one
}

@(private = "file")
host: Host_Hooks

// Before or after register_extensions. Without it, extensions with code say that they need the extension host.
set_host_hooks :: proc(hooks: Host_Hooks) {
	host = hooks
	base.dispose(&manager.on_host)
	if hooks.on_did_change != nil do manager.on_host = base.subscribe(hooks.on_did_change, nil, proc(_: rawptr, _: struct{}) {
		if manager.current != nil do keybindings_apply(manager.current.list)
		changed()
	})
	if manager.current != nil do keybindings_apply(manager.current.list)
	changed()
}

@(private)
host_status :: proc(w: ^wb.Workbench, id: string) -> Host_Status {
	return host.status(host.data, w, id) if host.status != nil else {}
}

@(private)
host_needs_restart :: proc(w: ^wb.Workbench) -> bool {return host.needs_restart != nil && host.needs_restart(host.data, w)}

@(private)
host_has_command :: proc(e: ^extensions.Extension, command: string) -> bool {
	return e.problem == "" && extensions.manifest_has_code(&e.manifest) && host.has_command != nil && host.has_command(host.data, e.id, command)
}

// Fires after extensions were installed, updated, removed, or switched on or off.
on_did_change_enabled: base.Emitter(struct{})

// The absolute folders of all extensions that are enabled, for the extension host, which itself keeps code out of windows whose folder is
// not trusted. In `allocator`.
enabled_extension_folders :: proc(allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	if manager.current != nil do for e in manager.current.list.items {
		if !e.enabled || e.problem != "" do continue
		append(&out, strings.clone(e.folder, allocator))
	}
	return out[:]
}

// ---- State

@(private)
Work_Kind :: enum u8 {
	Installing,
	Updating,
	Uninstalling,
}

// What happens to one extension at the moment.
@(private)
Work :: struct {
	id:   string, // owned
	kind: Work_Kind,
	task: ^Task, // nil for uninstalling
}

// The newest version on Open VSX of an installed extension.
@(private)
Newest :: struct {
	id:      string, // owned
	promise: ^base.Promise(^extensions.Gallery_Page), // a reference: owns the page
	item:    ^extensions.Gallery_Extension,
}

@(private)
Manager :: struct {
	kept:          [dynamic]^Contributed, // all, until the process ends
	current:       ^Contributed,
	folder:        string, // of the extensions, borrowed from the application
	generation:    int,
	work:          [dynamic]Work,
	newest:        [dynamic]Newest,
	checking:      bool,
	stopped:       bool, // the application ends: what still arrives is dropped
	on_did_change: base.Emitter(struct{}), // the lists, the work or the host
	on_host:       base.Disposable,
	disk:          sync.Mutex, // for workers: one changes the folder at a time
	timer:         base.Timer,
}

@(private)
manager: Manager

// Reads the folder and hands everything on, before the settings are read and the first window opens. Blocks for a moment.
@(private)
manager_start :: proc() {
	m := &manager
	m.stopped = false
	m.kept.allocator, m.work.allocator, m.newest.allocator = heap(), heap(), heap()
	m.folder = wb.application().paths.extensions
	take(extensions.extension_list_read(m.folder))
}

@(private)
manager_stop :: proc() {
	m := &manager
	wb.sh_clear_timer(&m.timer)
	for x in m.work do if x.task != nil do extensions.task_cancel(&x.task.state)
	for x in m.work do delete(x.id, heap())
	delete(m.work)
	for x in m.newest {
		base.promise_release(x.promise)
		delete(x.id, heap())
	}
	delete(m.newest)
	m.work, m.newest = nil, nil
	m.stopped = true
	base.dispose(&m.on_host)
	base.emitter_destroy(&m.on_did_change)
	base.emitter_destroy(&on_did_change_enabled)
}

@(private = "file")
take :: proc(list: ^extensions.Extension_List) {
	m := &manager
	c := contributions_apply(m.current, list)
	append(&m.kept, c)
	m.current = c
}

// Tells the views, once for everything that happens in one turn.
@(private)
changed :: proc() {
	m := &manager
	if m.timer != 0 do return
	m.timer = base.set_timeout(0, nil, proc(_: rawptr) {
		manager.timer = 0
		base.fire(&manager.on_did_change, struct{}{})
	})
}

@(private)
installed_find :: proc(id: string) -> ^extensions.Extension {
	return extensions.extension_list_find(manager.current.list, id) if manager.current != nil else nil
}

@(private)
installed_all :: proc() -> []^extensions.Extension {return manager.current.list.items if manager.current != nil else nil}

@(private)
work_find :: proc(id: string) -> ^Work {
	for &x in manager.work do if extensions.id_equal(x.id, id) do return &x
	return nil
}

@(private = "file")
work_add :: proc(id: string, kind: Work_Kind, task: ^Task) {
	append(&manager.work, Work{strings.clone(id, heap()), kind, task})
	changed()
}

@(private = "file")
work_remove :: proc(id: string) {
	for x, i in manager.work do if extensions.id_equal(x.id, id) {
		delete(x.id, heap())
		ordered_remove(&manager.work, i)
		break
	}
	changed()
}

// A newer version that Open VSX has; nil when there is none, or nobody has asked yet.
@(private)
update_of :: proc(e: ^extensions.Extension) -> ^extensions.Gallery_Extension {
	for x in manager.newest do if extensions.id_equal(x.id, e.id) && x.item.problem == "" && extensions.version_compare(e.version, x.item.version) < 0 do return x.item
	return nil
}

@(private)
updates_count :: proc() -> (n: int) {
	for e in installed_all() do if update_of(e) != nil do n += 1
	return
}

// Extensions that are enabled and name `id` in their dependencies.
@(private)
dependents_of :: proc(id: string, enabled_only: bool) -> []^extensions.Extension {
	out := make([dynamic]^extensions.Extension, context.temp_allocator)
	for e in installed_all() {
		if enabled_only && !e.enabled || extensions.id_equal(e.id, id) do continue
		for d in e.dependencies do if extensions.id_equal(d, id) {
			append(&out, e)
			break
		}
	}
	return out[:]
}

// ---- Reading the folder again

@(private = "file")
Reload :: struct {
	window: int,
	folder: string,
	offer:  []string, // ids whose themes are offered afterwards; owned
	generation: int,
}

// After the folder has changed. `offer` are ids of extensions that are new.
@(private)
reload :: proc(window: int, offer: []string = nil) {
	m := &manager
	m.generation += 1
	r := new_clone(Reload{window, m.folder, clone_strings(offer), m.generation}, heap())
	p := base.promise_from_job(r, proc(data: rawptr, _: ^base.Job) -> (^extensions.Extension_List, base.Error) {
		sync.guard(&manager.disk)
		return extensions.extension_list_read((^Reload)(data).folder), nil
	})
	defer base.promise_release(p)
	_ = wb.sh_then(p, r, proc(data: rawptr, list: ^extensions.Extension_List, _: base.Error) {
		if list == nil do return
		r := (^Reload)(data)
		if r.generation != manager.generation && len(r.offer) == 0 { // a newer one is on its way
			extensions.extension_list_destroy(list)
			return
		}
		had_themes, has_themes := has_themes_now(), false
		take(list)
		has_themes = has_themes_now()
		changed()
		base.fire(&on_did_change_enabled, struct{}{})
		if had_themes || has_themes {
			t := wb.application_reload_themes()
			defer base.promise_release(t)
			if len(r.offer) > 0 {
				_ = wb.sh_then(t, new_clone(Reload{window = r.window, offer = clone_strings(r.offer)}, heap()), proc(data: rawptr, _: struct{}, _: base.Error) {
					r := (^Reload)(data)
					if w := wb.application_get_window(r.window); w != nil do offer_themes(w, r.offer)
				}, reload_free)
			}
		}
		if w := wb.application_get_window(r.window); w != nil && host_needs_restart(w) do offer_reload(w)
	}, reload_free)
}

@(private = "file")
reload_free :: proc(data: rawptr) {
	r := (^Reload)(data)
	free_strings(r.offer)
	free(r, heap())
}

@(private = "file")
has_themes_now :: proc() -> bool {return len(wb.application_extension_contributions().theme_folders) > 0}

@(private)
offer_reload :: proc(w: ^wb.Workbench) {
	choice := platform.Prompt_Choice{label = "Reload Window", data = rawptr(uintptr(w.id)), run = proc(data: rawptr) {
		if w := wb.application_get_window(int(uintptr(data))); w != nil do platform.command_service_run(w.services.commands, "workbench.action.reloadWindow")
	}}
	w.services.notification.prompt(w.services.notification.data, .Info, "Reload the window to use the extensions as they are now.", {choice}, {}, nil, nil)
}

// The themes of extensions that were just installed. Nothing when they have none.
@(private)
offer_themes :: proc(w: ^wb.Workbench, ids: []string, title := "The extension is installed") {
	Offer :: struct {
		name: string,
		kind: wb.Installed_Theme_Kind,
	}
	choices := make([dynamic]Choice, context.temp_allocator)
	offers := make([dynamic]Offer, heap())
	for kind in wb.Installed_Theme_Kind {
		has_title := false
		for t in wb.application_installed_themes() {
			if t.kind != kind || !t.from_extension do continue
			is_new := false
			for id in ids do if e := installed_find(id); e != nil && e.folder_name == t.folder do is_new = true
			if !is_new do continue
			if !has_title {
				has_title = true
				append(&choices, Choice{label = "Color Themes" if kind == .Color else "File Icon Themes", is_group = true})
				append(&offers, Offer{})
			}
			append(&choices, Choice{label = t.label, description = "light" if t.scheme == .Light else "dark" if t.scheme == .Dark else ""})
			append(&offers, Offer{strings.clone(t.name, heap()), kind})
		}
	}
	if len(choices) == 0 {
		delete(offers)
		return
	}
	kept := new_clone(offers, heap())
	choose(w, title, "Select the theme to use now, or press Escape to keep the current one", choices[:], kept, proc(data: rawptr, w: ^wb.Workbench, chosen: int) {
		offers := (^[dynamic]Offer)(data)
		if chosen >= 0 && offers[chosen].name != "" {
			o := offers[chosen]
			if o.kind == .Color do wb.theme_use(w, o.name)
			else do wb.setting_update(w, "workbench.iconTheme", o.name)
		}
		for o in offers do delete(o.name, heap())
		delete(offers^)
		free(offers, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Installing: find out what belongs to it, ask when there is code, then download and unpack one after the other

@(private = "file")
MAX_TOGETHER :: 60 // extensions of one installation, with all they need

@(private = "file")
Step :: struct {
	id:       string, // in the arena
	name:     string,
	publisher: string,
	page:     ^extensions.Gallery_Page, // owned; nil for a file
	has_code: bool,
	is_new_code: bool, // the installed version has none, or there is no installed version
	update:   bool,
	done:     bool,
}

// One wish of the user, with everything that comes along. Used by one thread at a time.
@(private)
Task :: struct {
	arena:    runtime.Arena,
	state:    extensions.Task_State, // progress, any thread
	window:   int,
	folder:   string,
	wanted:   []string, // ids
	is_update: bool,
	installed: []Known,
	steps:    [dynamic]Step,
	problems: [dynamic]string,
	vsix:     ^extensions.Vsix, // of a file instead
	path:     string,
	at:       int, // atomic: the step that runs
}

// What a worker may know about an installed extension.
@(private = "file")
Known :: struct {
	id, version: string,
	has_code:    bool,
}

@(private = "file")
task_create :: proc(window: int, ids: []string, is_update: bool) -> ^Task {
	t := new(Task, heap())
	t.arena.backing_allocator = heap()
	a := runtime.arena_allocator(&t.arena)
	t.window, t.folder, t.is_update = window, manager.folder, is_update
	t.steps.allocator, t.problems.allocator = a, a
	wanted := make([]string, len(ids), a)
	for id, i in ids do wanted[i] = strings.clone(id, a)
	t.wanted = wanted
	known := make([dynamic]Known, a)
	for e in installed_all() do append(&known, Known{strings.clone(e.id, a), strings.clone(e.version, a), extensions.manifest_has_code(&e.manifest)})
	t.installed = known[:]
	return t
}

@(private = "file")
task_free :: proc(t: ^Task) {
	for id in t.wanted do work_remove(id)
	for s in t.steps {
		if work_find(s.id) != nil && work_find(s.id).task == t do work_remove(s.id)
		extensions.gallery_page_destroy(s.page)
	}
	extensions.vsix_destroy(t.vsix)
	runtime.arena_destroy(&t.arena)
	free(t, heap())
}

// Runs one half of the task on a worker, then `done` on the main thread.
@(private = "file")
task_run :: proc(t: ^Task, work: proc(t: ^Task), $done: proc(t: ^Task)) {
	Part :: struct {
		t:    ^Task,
		work: proc(t: ^Task),
	}
	base.job_run(new_clone(Part{t, work}, heap()), proc(data: rawptr, _: ^base.Job) {
		p := (^Part)(data)
		p.work(p.t)
	}, proc(data: rawptr, _: bool) {
		t := (^Part)(data).t
		free(data, heap())
		if manager.stopped do return // the application ends
		done(t)
	})
}

@(private = "file")
known_find :: proc(t: ^Task, id: string) -> ^Known {
	for &k in t.installed do if extensions.id_equal(k.id, id) do return &k
	return nil
}

@(private = "file")
task_problem :: proc(t: ^Task, parts: ..string) {
	append(&t.problems, strings.concatenate(parts, runtime.arena_allocator(&t.arena)))
}

// Extensions from Open VSX, by id; `is_update` for installed ones. What is being worked on already is left out.
@(private)
install :: proc(w: ^wb.Workbench, ids: []string, is_update := false) {
	free_ids := make([dynamic]string, context.temp_allocator)
	for id in ids do if work_find(id) == nil && extensions.id_is_valid(id) do append(&free_ids, id)
	if len(free_ids) == 0 do return
	t := task_create(w.id, free_ids[:], is_update)
	for id in free_ids do work_add(id, .Updating if is_update else .Installing, t)
	task_run(t, plan, proc(t: ^Task) {confirm(t)})
}

// On a worker: the newest version of everything that is wanted or needed, with a look at each manifest.
@(private = "file")
plan :: proc(t: ^Task) {
	a := runtime.arena_allocator(&t.arena)
	for id in t.wanted do visit(t, id, true, a)
	visit :: proc(t: ^Task, id: string, wanted: bool, a: runtime.Allocator) {
		if extensions.task_is_cancelled(&t.state) || strings.has_prefix(id, "vscode.") do return // those come with VS Code itself
		for s in t.steps do if extensions.id_equal(s.id, id) do return
		known := known_find(t, id)
		if known != nil && !wanted do return
		if len(t.steps) >= MAX_TOGETHER {
			if len(t.problems) == 0 do task_problem(t, "The extension needs too many others.")
			return
		}
		page, problem := extensions.gallery_find_wait(id, &t.state)
		if problem == "" && page.items[0].problem != "" do problem = joined("'", page.items[0].display_name, "' ", page.items[0].version, " cannot run here. ", page.items[0].problem)
		manifest: extensions.Manifest
		if problem == "" do manifest, problem = extensions.gallery_manifest_wait(&page.items[0], &t.state, context.temp_allocator)
		if problem != "" {
			extensions.gallery_page_destroy(page)
			task_problem(t, problem if strings.contains(problem, id) || strings.has_prefix(problem, "'") else joined("'", id, "': ", problem))
			return
		}
		g := &page.items[0]
		if known != nil && extensions.version_compare(known.version, g.version) >= 0 && t.is_update {
			extensions.gallery_page_destroy(page)
			return
		}
		has_code := extensions.manifest_has_code(&manifest)
		index := len(t.steps)
		append(&t.steps, Step {
			id = g.id, name = g.display_name, publisher = g.publisher, page = page, has_code = has_code, is_new_code = has_code && (known == nil || !known.has_code), update = known != nil,
		})
		// The manifest knows better than the gallery what is needed
		for need in manifest.dependencies do visit(t, strings.clone(need, a), false, a)
		for need in manifest.pack do visit(t, strings.clone(need, a), false, a)
		// What it needs comes first
		for i := index; i + 1 < len(t.steps); i += 1 do t.steps[i], t.steps[i + 1] = t.steps[i + 1], t.steps[i]
	}
}

@(private = "file")
report :: proc(t: ^Task, title: string) {
	w := wb.application_get_window(t.window)
	if w == nil || extensions.task_is_cancelled(&t.state) do return
	if len(t.problems) > 0 do platform.notification_service_error(w.services.notification, joined(title, " ", strings.join(t.problems[:], " ", context.temp_allocator)))
}

// On the main thread, after `plan` or the opening of a file: the question about code.
@(private = "file")
confirm :: proc(t: ^Task) {
	w := wb.application_get_window(t.window)
	if w == nil || extensions.task_is_cancelled(&t.state) || len(t.steps) == 0 && t.vsix == nil {
		report(t, "Nothing was installed.")
		task_free(t)
		return
	}
	if len(t.problems) > 0 {
		report(t, "Nothing was installed.")
		task_free(t)
		return
	}
	for s in t.steps do if work_find(s.id) == nil do work_add(s.id, .Updating if s.update else .Installing, t)
	with_code := make([dynamic]string, context.temp_allocator)
	publishers := make([dynamic]string, context.temp_allocator)
	for s in t.steps do if s.is_new_code {
		append(&with_code, fmt.tprintf("%s (%s)", s.name, s.id))
		if !slice.contains(publishers[:], s.publisher) do append(&publishers, s.publisher)
	}
	if len(with_code) == 0 {
		task_run(t, fetch if t.vsix == nil else unpack_file, proc(t: ^Task) {finish(t)})
		return
	}
	one := len(publishers) == 1
	message := fmt.tprintf("Do you trust the publisher \"%s\"?", publishers[0]) if one else fmt.tprintf("Do you trust the publishers %s?", strings.join(publishers[:], ", ", context.temp_allocator))
	detail := fmt.tprintf(
		"%s code that can do everything you can do on this computer: read and change your files, start programs and use the network. Hypercode does not check it. Nothing runs during the installation.%s\n\n%s",
		"This extension brings" if len(with_code) == 1 else "These extensions bring",
		" The file does not come from a gallery." if t.vsix != nil else "",
		strings.join(with_code[:], "\n", context.temp_allocator),
	)
	ask(w, .Warning, message, detail, {"Trust Publisher & Install" if one else "Trust Publishers & Install"}, t, proc(data: rawptr, w: ^wb.Workbench, choice: int) {
		t := (^Task)(data)
		if w == nil || choice != 0 || extensions.task_is_cancelled(&t.state) {
			if !manager.stopped do task_free(t)
			return
		}
		task_run(t, fetch if t.vsix == nil else unpack_file, proc(t: ^Task) {finish(t)})
	})
}

// On a worker.
@(private = "file")
fetch :: proc(t: ^Task) {
	for &s, i in t.steps {
		sync.atomic_store(&t.at, i)
		if extensions.task_is_cancelled(&t.state) do return
		if problem := fetch_one(t, &s); problem != "" {
			if !extensions.task_is_cancelled(&t.state) do task_problem(t, "'", s.name, "': ", problem)
			return // the others need it, or were asked for together with it
		}
		s.done = true
	}
	fetch_one :: proc(t: ^Task, s: ^Step) -> (problem: string) {
		g := &s.page.items[0]
		bytes: []u8
		bytes, problem = extensions.gallery_download_wait(g, &t.state)
		if problem != "" do return
		v: ^extensions.Vsix
		v, problem = extensions.vsix_open(bytes)
		if problem != "" do return
		defer extensions.vsix_destroy(v)
		if !extensions.id_equal(v.manifest.id, g.id) || v.manifest.version != g.version do return "The gallery gave another extension than it had announced."
		if extensions.manifest_has_code(&v.manifest) && !s.has_code do return "It has code, but the gallery did not say so."
		sync.guard(&manager.disk)
		_, problem = extensions.vsix_install(v, t.folder, &t.state)
		return
	}
}

// On a worker.
@(private = "file")
unpack_file :: proc(t: ^Task) {
	sync.guard(&manager.disk)
	_, problem := extensions.vsix_install(t.vsix, t.folder, &t.state)
	if problem != "" do task_problem(t, problem)
	else do t.steps[0].done = true
}

@(private = "file")
finish :: proc(t: ^Task) {
	report(t, "The installation failed." if !t.is_update else "The update failed.")
	new_ids := make([dynamic]string, context.temp_allocator)
	count := 0
	for s in t.steps do if s.done {
		count += 1
		if !s.update do append(&new_ids, strings.clone(s.id, context.temp_allocator))
	}
	window := t.window
	missing := make([dynamic]string, context.temp_allocator)
	if t.vsix != nil && count > 0 {
		for ids in ([?][]string{t.vsix.manifest.dependencies, t.vsix.manifest.pack}) do for id in ids {
			if installed_find(id) == nil && !strings.has_prefix(id, "vscode.") do append(&missing, strings.clone(id, context.temp_allocator))
		}
	}
	task_free(t)
	if count == 0 do return
	reload(window, new_ids[:])
	if w := wb.application_get_window(window); w != nil && len(missing) > 0 do offer_missing(w, missing[:])
}

// A file that was installed names others.
@(private = "file")
offer_missing :: proc(w: ^wb.Workbench, ids: []string) {
	Missing :: struct {
		window: int,
		ids:    []string,
	}
	m := new_clone(Missing{w.id, clone_strings(ids)}, heap())
	choice := platform.Prompt_Choice{label = "Install from Open VSX", data = m, run = proc(data: rawptr) {
		m := (^Missing)(data)
		if w := wb.application_get_window(m.window); w != nil do install(w, m.ids)
	}}
	w.services.notification.prompt(w.services.notification.data, .Info, joined("The extension belongs together with others that are not installed: ", strings.join(ids, ", ", context.temp_allocator), "."), {choice}, {}, m, proc(data: rawptr) {
		m := (^Missing)(data)
		free_strings(m.ids)
		free(m, heap())
	})
}

// A .vsix file.
@(private)
install_file :: proc(w: ^wb.Workbench, path: string) {
	t := task_create(w.id, nil, false)
	t.path = strings.clone(path, runtime.arena_allocator(&t.arena))
	task_run(t, proc(t: ^Task) {
		v, problem := extensions.vsix_open_file(t.path)
		if problem != "" {
			task_problem(t, "'", base.path_basename(t.path), "': ", problem)
			return
		}
		t.vsix = v
		m := &v.manifest
		has_code := extensions.manifest_has_code(m)
		// Themes and the like work with every version
		if why := extensions.engine_problem(m.engine); why != "" && has_code do task_problem(t, "'", m.display_name, "' cannot run here. ", why)
		known := known_find(t, m.id)
		append(&t.steps, Step{id = m.id, name = m.display_name, publisher = m.publisher, has_code = has_code, is_new_code = has_code && (known == nil || !known.has_code), update = known != nil})
	}, proc(t: ^Task) {
		if len(t.steps) > 0 && work_find(t.steps[0].id) != nil {
			task_free(t) // it is being installed right now
			return
		}
		confirm(t)
	})
}

// Ends an installation. What is unpacked already stays.
@(private)
cancel_work :: proc(id: string) {
	if x := work_find(id); x != nil && x.task != nil do extensions.task_cancel(&x.task.state)
}

// "Installing 45%"
@(private)
work_text :: proc(x: ^Work) -> string {
	if x.kind == .Uninstalling do return "Uninstalling"
	name := "Installing" if x.kind == .Installing else "Updating"
	if x.task == nil do return name
	if extensions.task_is_cancelled(&x.task.state) do return "Cancelling"
	received, total := sync.atomic_load(&x.task.state.received), sync.atomic_load(&x.task.state.total)
	if total <= 0 || received <= 0 do return name
	return fmt.tprintf("%s %d%%", name, min(received * 100 / total, 100))
}

// ---------------------------------------------------------------------------------------------------------------------
// Switching on and off, removing

@(private = "file")
Disk_Change :: struct {
	window: int,
	folder: string,
	ids:    []string, // owned: those to remove, or all that are disabled
	remove: bool,
	problem: string, // owned
}

@(private = "file")
change_disk :: proc(window: int, ids: []string, remove: bool) {
	c := new_clone(Disk_Change{window = window, folder = manager.folder, ids = clone_strings(ids), remove = remove}, heap())
	if remove do for id in ids do work_add(id, .Uninstalling, nil)
	base.job_run(c, proc(data: rawptr, _: ^base.Job) {
		c := (^Disk_Change)(data)
		sync.guard(&manager.disk)
		problem := ""
		if c.remove do for id in c.ids {
			if why := extensions.extension_remove(c.folder, id); why != "" do problem = why
		} else do problem = extensions.state_write(c.folder, c.ids)
		c.problem = strings.clone(problem, heap())
	}, proc(data: rawptr, _: bool) {
		c := (^Disk_Change)(data)
		defer {
			free_strings(c.ids)
			delete(c.problem, heap())
			free(c, heap())
		}
		if manager.stopped do return
		if c.remove do for id in c.ids do work_remove(id)
		if w := wb.application_get_window(c.window); w != nil && c.problem != "" do platform.notification_service_error(w.services.notification, c.problem)
		reload(c.window)
	})
}

// The ids that are disabled, as the lists say it. Changed here at once, so that a second change before the file is written counts too.
@(private = "file")
write_disabled :: proc(window: int) {
	ids := make([dynamic]string, context.temp_allocator)
	for e in installed_all() do if !e.enabled do append(&ids, e.id)
	changed()
	change_disk(window, ids[:], false)
}

@(private = "file")
Many :: struct {
	ids: []string,
}

@(private)
set_enabled :: proc(w: ^wb.Workbench, ids: []string, enabled: bool) {
	if enabled {
		for id in ids do enable(id)
		enable :: proc(id: string) {
			e := installed_find(id)
			if e == nil || e.enabled do return
			e.enabled = true
			for need in e.dependencies do enable(need)
		}
		write_disabled(w.id)
		return
	}
	// Those that need them stop too
	all := make([dynamic]string, context.temp_allocator)
	for id in ids do if e := installed_find(id); e != nil && e.enabled do append(&all, e.id)
	if len(all) == 0 do return
	asked_for := len(all)
	names := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(all); i += 1 do for e in dependents_of(all[i], true) do if !slice.contains(all[:], e.id) {
		append(&all, e.id)
		append(&names, e.display_name)
	}
	disable :: proc(w: ^wb.Workbench, ids: []string) {
		for id in ids do if e := installed_find(id); e != nil do e.enabled = false
		write_disabled(w.id)
	}
	if len(all) == asked_for {
		disable(w, all[:])
		return
	}
	message := fmt.tprintf("Other extensions need %s.", joined("'", installed_find(all[0]).display_name, "'") if asked_for == 1 else "some of these extensions")
	ask(w, .Question, message, joined("They would be disabled too: ", strings.join(names[:], ", ", context.temp_allocator)), {"Disable All"}, new_clone(Many{clone_strings(all[:])}, heap()), proc(data: rawptr, w: ^wb.Workbench, choice: int) {
		m := (^Many)(data)
		if w != nil && choice == 0 do disable(w, m.ids)
		free_strings(m.ids)
		free(m, heap())
	})
}

@(private)
uninstall :: proc(w: ^wb.Workbench, id: string) {
	e := installed_find(id)
	if e == nil || work_find(id) != nil do return
	all, needed := make([dynamic]string, context.temp_allocator), make([dynamic]string, context.temp_allocator)
	append(&all, e.id)
	for i := 0; i < len(all); i += 1 do for x in dependents_of(all[i], false) do if !slice.contains(all[:], x.id) {
		append(&all, x.id)
		append(&needed, x.display_name)
	}
	// The members of a pack that nobody else needs
	pack := make([dynamic]string, context.temp_allocator)
	pack_names := make([dynamic]string, context.temp_allocator)
	if len(needed) == 0 do for member in e.pack {
		x := installed_find(member)
		if x == nil || extensions.id_equal(x.id, e.id) || work_find(x.id) != nil do continue
		others := 0
		for d in dependents_of(x.id, false) do if !extensions.id_equal(d.id, e.id) do others += 1
		if others > 0 do continue
		append(&pack, x.id)
		append(&pack_names, x.display_name)
	}
	if len(needed) == 0 && len(pack) == 0 {
		change_disk(w.id, all[:], true)
		return
	}
	Removal :: struct {
		one, all: []string,
	}
	free_removal :: proc(r: ^Removal) {
		free_strings(r.one)
		free_strings(r.all)
		free(r, heap())
	}
	if len(needed) > 0 {
		r := new_clone(Removal{nil, clone_strings(all[:])}, heap())
		ask(w, .Question, joined("Other extensions need '", e.display_name, "'."), joined("They would be uninstalled too: ", strings.join(needed[:], ", ", context.temp_allocator)), {"Uninstall All"}, r, proc(data: rawptr, w: ^wb.Workbench, choice: int) {
			r := (^Removal)(data)
			if w != nil && choice == 0 do change_disk(w.id, r.all, true)
			free_removal(r)
		})
		return
	}
	append(&pack, e.id)
	r := new_clone(Removal{clone_strings(all[:]), clone_strings(pack[:])}, heap())
	ask(w, .Question, joined("'", e.display_name, "' came with other extensions."), strings.join(pack_names[:], ", ", context.temp_allocator), {"Uninstall All", "Uninstall Only This One"}, r, proc(data: rawptr, w: ^wb.Workbench, choice: int) {
		r := (^Removal)(data)
		if w != nil && choice >= 0 do change_disk(w.id, r.all if choice == 0 else r.one, true)
		free_removal(r)
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// Updates

@(private = "file")
Check :: struct {
	window: int,
	told:   bool, // the user asked, so there is an answer in any case
	ids:    []string,
	update: bool,
	pages:  []^extensions.Gallery_Page,
	state:  extensions.Task_State,
	failed: string, // owned; the last problem that was no missing extension
}

// Asks Open VSX for the newest version of each installed extension. Only for a user who asks for it.
@(private)
check_updates :: proc(w: ^wb.Workbench, then_update := false) {
	if manager.checking do return
	ids := make([dynamic]string, context.temp_allocator)
	for e in installed_all() do append(&ids, e.id)
	if len(ids) == 0 {
		platform.notification_service_info(w.services.notification, "There are no extensions to update.")
		return
	}
	manager.checking = true
	changed()
	c := new_clone(Check{window = w.id, ids = clone_strings(ids[:]), update = then_update}, heap())
	c.pages = make([]^extensions.Gallery_Page, len(ids), heap())
	base.job_run(c, proc(data: rawptr, job: ^base.Job) {
		c := (^Check)(data)
		c.state.job = job
		for id, i in c.ids {
			problem: string
			c.pages[i], problem = extensions.gallery_find_wait(id, &c.state)
			// One that is not on Open VSX is no failure: it may be from a file
			if problem != "" && !strings.contains(problem, id) {
				c.failed = strings.clone(problem, heap())
				return
			}
		}
	}, proc(data: rawptr, _: bool) {
		c := (^Check)(data)
		defer {
			for page in c.pages do extensions.gallery_page_destroy(page)
			delete(c.pages, heap())
			free_strings(c.ids)
			delete(c.failed, heap())
			free(c, heap())
		}
		if manager.stopped do return
		manager.checking = false
		for &page in c.pages do if page != nil {
			newest_set(page)
			page = nil
		}
		changed()
		w := wb.application_get_window(c.window)
		if w == nil do return
		if c.failed != "" {
			platform.notification_service_error(w.services.notification, joined("The check for extension updates failed. ", c.failed))
			return
		}
		count := updates_count()
		switch {
		case count == 0: platform.notification_service_info(w.services.notification, "All extensions are up to date.")
		case c.update: update_all(w)
		case:
			choice := platform.Prompt_Choice{label = "Update All", data = rawptr(uintptr(w.id)), run = proc(data: rawptr) {
				if w := wb.application_get_window(int(uintptr(data))); w != nil do update_all(w)
			}}
			w.services.notification.prompt(w.services.notification.data, .Info, joined("There ", "is an update for " if count == 1 else "are updates for ", plural(count, "extension", "extensions"), "."), {choice}, {}, nil, nil)
		}
	})
}

// Takes the page over.
@(private)
newest_set :: proc(page: ^extensions.Gallery_Page) {
	item := &page.items[0]
	for x, i in manager.newest do if extensions.id_equal(x.id, item.id) {
		base.promise_release(x.promise)
		delete(x.id, heap())
		unordered_remove(&manager.newest, i)
		break
	}
	append(&manager.newest, Newest{strings.clone(item.id, heap()), base.promise_resolved(page, extensions.gallery_page_destroy), item})
}

@(private)
update_all :: proc(w: ^wb.Workbench) {
	ids := make([dynamic]string, context.temp_allocator)
	for e in installed_all() do if update_of(e) != nil do append(&ids, strings.clone(e.id, context.temp_allocator))
	// One task each: a broken one does not hold back the others
	for id in ids do install(w, {id}, true)
}
