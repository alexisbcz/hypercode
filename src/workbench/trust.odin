// Workspace trust. A folder that the user does not trust can be read and edited, but nothing from its settings, tasks or tools runs:
// its restricted settings are ignored, commands with `requires_trust` ask first, and features check workspace_is_trusted.
// Behaviour follows vscode/src/vs/workbench/services/workspaces/common/workspaceTrust.ts and contrib/workspace (MIT).
package workbench

import "core:strings"
import "hc:base"
import "hc:platform"

@(private = "file")
TRUSTED_FOLDERS_KEY :: "content.trust.model.key"
@(private = "file")
PROMPT_SHOWN_KEY :: "workspace.trust.startupPrompt.shown"
@(private = "file")
FILES_DECISION_KEY :: "workspace.trust.untrustedFiles"

Trust :: struct {
	w:            ^Workbench,
	management:   platform.Workspace_Trust_Management_Service,
	enablement:   platform.Workspace_Trust_Enablement_Service,
	requests:     platform.Workspace_Trust_Request_Service,
	trusted:      bool,
	restricted:   bool, // the window was opened to stay restricted
	participants: [dynamic]Participant,
	next_id:      int,
	asking:       ^base.Promise(Maybe(bool)), // the dialog is open
	key:          platform.Context_Key,
	entry:        ^Status_Bar_Item,
	store:        base.Disposable_Store,
}

@(private)
Participant :: struct {
	id:   int,
	call: platform.Workspace_Trust_Transition_Participant,
}

// ---------------------------------------------------------------------------------------------------------------------
// Questions

// Whether programs of the open folder may run: language servers from it, tasks, git hooks, tools from node_modules.
// w.trust.management.on_did_change_trust tells about changes.
workspace_is_trusted :: proc(w: ^Workbench) -> bool {return w.trust != nil && w.trust.trusted}

// Asks the user unless the folder is trusted already. `message` says what needs the trust.
workspace_request_trust :: proc(w: ^Workbench, message := "") -> ^base.Promise(bool) {
	p := request(w.trust, message)
	defer base.promise_release(p)
	return base.promise_map(p, nil, proc(_: rawptr, value: Maybe(bool)) -> (bool, base.Error) {return value.? or_else false, nil})
}

workspace_set_trusted :: proc(w: ^Workbench, trusted: bool) {
	t := w.trust
	t.restricted = false
	paths := make([dynamic]string, context.temp_allocator)
	for path in own_paths(w) do append(&paths, path)
	change_trusted(w.app, paths[:], trusted)
}

@(private = "file")
enabled :: proc(w: ^Workbench) -> bool {return sh_bool(w, "security.workspace.trust.enabled", true)}

// ---------------------------------------------------------------------------------------------------------------------
// The list of trusted folders, for all windows

@(private = "file")
trusted_paths :: proc(app: ^Application) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	if list, ok := platform.storage_service_get_object(app.services.storage, TRUSTED_FOLDERS_KEY, .Application, context.temp_allocator).(^base.Js_Array); ok {
		for v in list.items do if path := sh_text(v); path != "" do append(&out, path)
	}
	return out[:]
}

@(private = "file")
path_is_trusted :: proc(app: ^Application, path: string) -> bool {
	for x in trusted_paths(app) do if x == path || x == "/" || strings.has_prefix(path, x) && len(path) > len(x) && path[len(x)] == '/' do return true
	return false
}

// Those of the paths that a trusted window would have to ask about. In the temp allocator.
@(private)
trust_unknown :: proc(w: ^Workbench, paths: []string) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	if enabled(w) do for path in paths do if !path_is_trusted(w.app, path) do append(&out, path)
	return out[:]
}

@(private)
trust_add :: proc(app: ^Application, paths: []string) {change_trusted(app, paths, true)}

// The next window with this storage does not ask by itself.
@(private)
trust_mark_asked :: proc(storage: ^platform.Storage_Service) {
	platform.storage_service_store(storage, PROMPT_SHOWN_KEY, true, .Workspace, .Machine)
}

@(private = "file")
change_trusted :: proc(app: ^Application, paths: []string, trusted: bool) {
	list := base.js_array_create(context.temp_allocator)
	add :: proc(list: ^base.Js_Array, path: string) {
		for v in list.items do if sh_text(v) == path do return
		append(&list.items, path)
	}
	if trusted {
		for x in trusted_paths(app) do add(list, x)
		for x in paths do add(list, x)
	} else {
		// A parent that made it trusted has to go as well
		for x in trusted_paths(app) {
			covers := false
			for p in paths do if x == p || x == "/" || strings.has_prefix(p, joined(x, "/")) do covers = true
			if !covers do add(list, x)
		}
	}
	platform.storage_service_store(app.services.storage, TRUSTED_FOLDERS_KEY, list, .Application, .Machine)
	for w in app.windows do if w.trust != nil {
		base.fire(&w.trust.management.on_did_change_trusted_folders, struct{}{})
		trust_update(w)
	}
}

// The folders of the window, and its workspace file, which holds settings too. We have written an untitled one ourselves.
@(private = "file")
own_paths :: proc(w: ^Workbench) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for f in w.workspace.folders do append(&out, base.uri_fs_path(f.uri, allocator = context.temp_allocator))
	if file, ok := w.workspace.configuration.?; ok {
		path := base.uri_fs_path(file, allocator = context.temp_allocator)
		if !path_is_untitled_workspace(w.app, path) do append(&out, path)
	}
	return out[:]
}

@(private = "file")
compute :: proc(w: ^Workbench) -> bool {
	if !enabled(w) do return true
	if w.trust.restricted do return false
	paths := own_paths(w)
	if len(paths) == 0 do return sh_bool(w, "security.workspace.trust.emptyWindow", true)
	for path in paths do if !path_is_trusted(w.app, path) do return false
	return true
}

// ---------------------------------------------------------------------------------------------------------------------
// Life

// Before the settings of the folders are read.
@(private)
trust_create :: proc(w: ^Workbench, restricted: bool) -> ^Trust {
	t := sh_new(Trust)
	w.trust = t
	t.w, t.restricted = w, restricted
	t.participants.allocator = sh_heap()
	t.trusted = compute(w)
	t.key = platform.context_key_service_create_key(w.services.context_keys, "isWorkspaceTrusted", t.trusted)
	platform.context_key_service_create_key(w.services.context_keys, "isWorkspaceTrustEnabled", enabled(w))
	fill_services(t)
	w.services.workspace_trust, w.services.trust_enablement, w.services.trust_requests = &t.management, &t.enablement, &t.requests
	base.store_add(&t.store, base.subscribe(&w.services.configuration.on_did_change_configuration, t, proc(data: rawptr, e: ^platform.Configuration_Change_Event) {
		if sh_affects(e, "security.workspace.trust.enabled", "security.workspace.trust.emptyWindow") do trust_update((^Trust)(data).w)
	}))
	return t
}

@(private)
trust_destroy :: proc(t: ^Trust) {
	if t == nil do return
	w := t.w
	base.store_destroy(&t.store)
	base.promise_release(t.management.workspace_resolved)
	base.promise_release(t.management.workspace_trust_initialized)
	base.emitter_destroy(&t.management.on_did_change_trust)
	base.emitter_destroy(&t.management.on_did_change_trusted_folders)
	base.emitter_destroy(&t.requests.on_did_initiate_open_files_trust_request)
	base.emitter_destroy(&t.requests.on_did_initiate_workspace_trust_request)
	base.emitter_destroy(&t.requests.on_did_initiate_workspace_trust_request_on_startup)
	base.emitter_destroy(&t.requests.on_did_initiate_resources_trust_request)
	delete(t.participants)
	w.services.workspace_trust, w.services.trust_enablement, w.services.trust_requests = nil, nil, nil
	w.trust = nil
	sh_free_later(t)
}

// Computes the trust again, and tells everybody when it changed.
@(private)
trust_update :: proc(w: ^Workbench) {
	t := w.trust
	if t == nil || w.closing do return
	trusted := compute(w)
	if trusted == t.trusted do return
	t.trusted = trusted
	platform.context_key_set(t.key, trusted)
	if w.workspace_info != nil do workspace_info_reparse(w.workspace_info)
	for p in t.participants do if promise := p.call.participate(p.call.data, trusted); promise != nil do base.promise_release(promise)
	base.fire(&t.management.on_did_change_trust, trusted)
	update_entry(t)
}

// The window is on the screen: shows the entry in the status bar, and asks once per folder.
@(private)
trust_connect :: proc(w: ^Workbench) {
	t := w.trust
	update_entry(t)
	if t.trusted || t.restricted || workbench_state(w) == .Empty do return
	when_ := sh_string(w, "security.workspace.trust.startupPrompt", "once")
	if when_ == "never" do return
	if when_ == "once" && platform.storage_service_get_boolean(w.services.storage, PROMPT_SHOWN_KEY, .Workspace) do return
	platform.storage_service_store(w.services.storage, PROMPT_SHOWN_KEY, true, .Workspace, .Machine)
	base.fire(&t.requests.on_did_initiate_workspace_trust_request_on_startup, struct{}{})
	base.promise_release(request(t, ""))
}

@(private = "file")
update_entry :: proc(t: ^Trust) {
	if t.w.status_bar == nil do return
	if t.trusted {
		if t.entry != nil do status_bar_remove_entry(t.entry)
		t.entry = nil
		return
	}
	if t.entry != nil do return
	t.entry = status_bar_add_entry(t.w, {
		name = "Restricted Mode", text = "$(shield) Restricted Mode", kind = .Prominent, command = "workbench.trust.manage",
		aria_label = "Restricted Mode: programs of this folder do not run",
		tooltip = "Running in Restricted Mode. Settings, tasks and tools of this folder that could run code are disabled.",
	}, "status.workspaceTrust", .Left, 1e6)
}

// ---------------------------------------------------------------------------------------------------------------------
// The dialog

@(private = "file")
request :: proc(t: ^Trust, message: string) -> ^base.Promise(Maybe(bool)) {
	w := t.w
	if t.trusted do return base.promise_resolved(Maybe(bool)(true))
	if t.asking != nil do return base.promise_retain(t.asking)
	t.asking = base.promise_create(Maybe(bool))
	out := base.promise_retain(t.asking)
	paths := own_paths(w)
	a := context.temp_allocator
	what := "this window"
	checkbox: Maybe(platform.Dialog_Checkbox)
	if len(paths) > 0 {
		what = "the files in this folder" if len(w.workspace.folders) <= 1 else "the files in this workspace"
		if len(w.workspace.folders) == 1 && w.workspace.configuration == nil {
			parent := base.resources_dirname(w.workspace.folders[0].uri, a)
			if len(parent.path) > 1 do checkbox = platform.Dialog_Checkbox{label = joined("Trust the authors of all files in the parent folder '", base.resources_basename(parent), "'")}
		}
	}
	b := strings.builder_make(a)
	if message != "" {
		strings.write_string(&b, message)
		strings.write_string(&b, "\n\n")
	}
	strings.write_string(&b, "Hypercode can run programs from this folder: tasks, language servers and tools that its settings name. ")
	strings.write_string(&b, "If you don't trust the authors, stay in Restricted Mode, where none of them runs.")
	for path in paths {
		strings.write_string(&b, "\n\n")
		strings.write_string(&b, platform.label_service_get_uri_label(w.services.labels, base.uri_file(path, allocator = a), {no_prefix = false}, a))
	}
	p := w.services.dialog.confirm(w.services.dialog.data, {
		base_options = {type = .Warning, message = joined("Do you trust the authors of ", what, "?"), detail = strings.to_string(b), checkbox = checkbox},
		primary_button = "&&Yes, I Trust the Authors",
		cancel_button = "&&No, Restricted Mode",
	})
	defer base.promise_release(p)
	Wait :: struct {window: int}
	wait := sh_new(Wait)
	wait.window = w.id
	_ = sh_then(p, wait, proc(data: rawptr, r: platform.Confirmation_Result, err: base.Error) {
		w := application_get_window((^Wait)(data).window)
		if w == nil || w.trust == nil do return
		if err == nil && r.confirmed {
			if (r.checkbox_checked.? or_else false) && len(w.workspace.folders) == 1 {
				w.trust.restricted = false
				parent := base.resources_dirname(w.workspace.folders[0].uri, context.temp_allocator)
				change_trusted(w.app, {base.uri_fs_path(parent, allocator = context.temp_allocator)}, true)
			} else if workbench_state(w) == .Empty {
				// Nothing to remember: the setting decides about the next empty window
				w.trust.restricted = false
				setting_update(w, "security.workspace.trust.emptyWindow", true)
			} else do workspace_set_trusted(w, true)
		}
		settle(w.trust, err == nil && r.confirmed)
	}, proc(data: rawptr) {free(data, sh_heap())})
	return out
}

@(private = "file")
settle :: proc(t: ^Trust, result: Maybe(bool)) {
	p := t.asking
	if p == nil do return
	t.asking = nil
	base.promise_resolve(p, result)
	base.promise_release(p)
}

// The command behind the entry of the status bar.
@(private)
trust_manage :: proc(w: ^Workbench) {
	if !w.trust.trusted {
		base.promise_release(request(w.trust, ""))
		return
	}
	if workbench_state(w) == .Empty || !enabled(w) {
		platform.notification_service_info(w.services.notification, "This window is trusted.")
		return
	}
	p := w.services.dialog.confirm(w.services.dialog.data, {
		base_options = {type = .Question, message = "You trust this folder.", detail = "In Restricted Mode nothing from its settings, tasks and tools runs. Programs that run already go on until you close the window."},
		primary_button = "&&Don't Trust",
	})
	defer base.promise_release(p)
	Wait :: struct {window: int}
	wait := sh_new(Wait)
	wait.window = w.id
	_ = sh_then(p, wait, proc(data: rawptr, r: platform.Confirmation_Result, err: base.Error) {
		w := application_get_window((^Wait)(data).window)
		if w != nil && err == nil && r.confirmed do workspace_set_trusted(w, false)
	}, proc(data: rawptr) {free(data, sh_heap())})
}

// ---------------------------------------------------------------------------------------------------------------------
// The interfaces of platform

@(private = "file")
done :: proc() -> ^base.Promise(struct{}) {return base.promise_resolved(struct{}{})}

@(private = "file")
fill_services :: proc(t: ^Trust) {
	t.enablement = {data = t, is_workspace_trust_enabled = proc(data: rawptr) -> bool {return enabled((^Trust)(data).w)}}
	m := &t.management
	m.data = t
	m.workspace_resolved, m.workspace_trust_initialized = done(), done()
	m.is_workspace_trusted = proc(data: rawptr) -> bool {return (^Trust)(data).trusted}
	m.is_workspace_trust_forced = proc(data: rawptr) -> bool {return !enabled((^Trust)(data).w)}
	m.can_set_parent_folder_trust = proc(data: rawptr) -> bool {
		w := (^Trust)(data).w
		return workbench_state(w) == .Folder && !path_is_trusted(w.app, base.uri_fs_path(base.resources_dirname(w.workspace.folders[0].uri, context.temp_allocator), allocator = context.temp_allocator))
	}
	m.set_parent_folder_trust = proc(data: rawptr, trusted: bool) -> ^base.Promise(struct{}) {
		w := (^Trust)(data).w
		if workbench_state(w) == .Folder {
			parent := base.resources_dirname(w.workspace.folders[0].uri, context.temp_allocator)
			change_trusted(w.app, {base.uri_fs_path(parent, allocator = context.temp_allocator)}, trusted)
		}
		return done()
	}
	m.can_set_workspace_trust = proc(data: rawptr) -> bool {
		w := (^Trust)(data).w
		return enabled(w) && workbench_state(w) != .Empty
	}
	m.set_workspace_trust = proc(data: rawptr, trusted: bool) -> ^base.Promise(struct{}) {
		workspace_set_trusted((^Trust)(data).w, trusted)
		return done()
	}
	m.is_workspace_trust_source_resolved = proc(_: rawptr) -> bool {return true}
	m.resolve_workspace_trust = proc(_: rawptr) -> ^base.Promise(struct{}) {return done()}
	m.get_uri_trust_info = proc(data: rawptr, uri: base.Uri) -> ^base.Promise(platform.Workspace_Trust_Uri_Info) {
		w := (^Trust)(data).w
		trusted := !enabled(w) || path_is_trusted(w.app, base.uri_fs_path(uri, allocator = context.temp_allocator))
		return base.promise_resolved(platform.Workspace_Trust_Uri_Info{base.uri_clone(uri, sh_heap()), trusted}, proc(v: platform.Workspace_Trust_Uri_Info) {base.uri_destroy(v.uri, sh_heap())})
	}
	m.set_uris_trust = proc(data: rawptr, uris: []base.Uri, trusted: bool) -> ^base.Promise(struct{}) {
		paths := make([]string, len(uris), context.temp_allocator)
		for uri, i in uris do paths[i] = base.uri_fs_path(uri, allocator = context.temp_allocator)
		change_trusted((^Trust)(data).w.app, paths, trusted)
		return done()
	}
	// There are only local files, so no authority can ever match
	m.register_trusted_authority = proc(_: rawptr, _, _: string) -> base.Disposable {return {}}
	m.register_trust_authority_mapping = proc(_: rawptr, _: platform.Workspace_Trust_Authority_Mapping) -> base.Disposable {return {}}
	m.get_trusted_uris = proc(data: rawptr, allocator := context.allocator) -> []base.Uri {
		paths := trusted_paths((^Trust)(data).w.app)
		out := make([]base.Uri, len(paths), allocator)
		for path, i in paths do out[i] = base.uri_file(path, allocator = allocator)
		return out
	}
	m.set_trusted_uris = proc(data: rawptr, uris: []base.Uri) -> ^base.Promise(struct{}) {
		app := (^Trust)(data).w.app
		platform.storage_service_remove(app.services.storage, TRUSTED_FOLDERS_KEY, .Application)
		paths := make([]string, len(uris), context.temp_allocator)
		for uri, i in uris do paths[i] = base.uri_fs_path(uri, allocator = context.temp_allocator)
		change_trusted(app, paths, true)
		return done()
	}
	m.add_workspace_trust_transition_participant = proc(data: rawptr, participant: platform.Workspace_Trust_Transition_Participant) -> base.Disposable {
		t := (^Trust)(data)
		t.next_id += 1
		append(&t.participants, Participant{t.next_id, participant})
		Handle :: struct {
			trust: ^Trust,
			id:    int,
		}
		h := sh_new(Handle)
		h^ = {t, t.next_id}
		return base.to_disposable(h, proc(data: rawptr) {
			h := (^Handle)(data)
			for p, i in h.trust.participants do if p.id == h.id {
				ordered_remove(&h.trust.participants, i)
				break
			}
			free(h, sh_heap())
		})
	}

	r := &t.requests
	r.data = t
	r.request_workspace_trust = proc(data: rawptr, options: Maybe(platform.Workspace_Trust_Request_Options)) -> ^base.Promise(Maybe(bool)) {
		t := (^Trust)(data)
		base.fire(&t.requests.on_did_initiate_workspace_trust_request, options)
		o := options.? or_else {}
		return request(t, o.message)
	}
	r.request_workspace_trust_on_startup = proc(data: rawptr) {base.promise_release(request((^Trust)(data), ""))}
	r.cancel_workspace_trust_request = proc(data: rawptr) {settle((^Trust)(data), nil)}
	r.complete_workspace_trust_request = proc(data: rawptr, trusted: Maybe(bool)) -> ^base.Promise(struct{}) {
		t := (^Trust)(data)
		if yes, ok := trusted.?; ok && yes != t.trusted do workspace_set_trusted(t.w, yes)
		settle(t, trusted)
		return done()
	}
	r.request_open_files_trust = proc(data: rawptr, files: []base.Uri) -> ^base.Promise(platform.Workspace_Trust_Uri_Response) {
		return request_files((^Trust)(data), files)
	}
	r.complete_open_files_trust_request = proc(data: rawptr, result: platform.Workspace_Trust_Uri_Response, save: bool) -> ^base.Promise(struct{}) {
		if save && result != .Cancel do platform.storage_service_store((^Trust)(data).w.services.storage, FILES_DECISION_KEY, "open" if result == .Open else "newWindow", .Workspace, .Machine)
		return done()
	}
	// Only product code asks about single resources, one dialog at a time
	r.request_resources_trust = proc(data: rawptr, o: platform.Resource_Trust_Request_Options) -> ^base.Promise(Maybe(bool)) {
		t := (^Trust)(data)
		w := t.w
		base.fire(&t.requests.on_did_initiate_resources_trust_request, o)
		uris := make([dynamic]base.Uri, context.temp_allocator)
		if len(o.uris) > 0 do append(&uris, ..o.uris)
		else do append(&uris, o.uri)
		Wait :: struct {
			window: int,
			paths:  []string,
		}
		wait := sh_new(Wait)
		wait.window = w.id
		pending := make([dynamic]string, sh_heap())
		for uri in uris {
			path := base.uri_fs_path(uri, allocator = context.temp_allocator)
			if enabled(w) && !path_is_trusted(w.app, path) do append(&pending, sh_clone(path))
		}
		wait.paths = pending[:]
		drop :: proc(data: rawptr) {
			wait := (^Wait)(data)
			for p in wait.paths do sh_drop(p)
			delete(wait.paths, sh_heap())
			free(wait, sh_heap())
		}
		if len(pending) == 0 {
			drop(wait)
			return base.promise_resolved(Maybe(bool)(true))
		}
		detail := joined(o.plural_message if len(pending) > 1 && o.plural_message != "" else o.message, "\n\n", strings.join(pending[:], "\n", context.temp_allocator))
		p := w.services.dialog.confirm(w.services.dialog.data, {
			base_options = {type = .Warning, message = "Do you trust the authors of these files?", detail = detail},
			primary_button = "&&Trust",
		})
		out := base.promise_create(Maybe(bool))
		Join :: struct {
			wait: ^Wait,
			out:  ^base.Promise(Maybe(bool)),
		}
		j := sh_new(Join)
		j^ = {wait, base.promise_retain(out)}
		_ = sh_then(p, j, proc(data: rawptr, r: platform.Confirmation_Result, err: base.Error) {
			j := (^Join)(data)
			w := application_get_window(j.wait.window)
			if w != nil && err == nil && r.confirmed do change_trusted(w.app, j.wait.paths, true)
			base.promise_resolve(j.out, Maybe(bool)(err == nil && r.confirmed))
		}, proc(data: rawptr) {
			j := (^Join)(data)
			drop(j.wait)
			base.promise_release(j.out)
			free(j, sh_heap())
		})
		base.promise_release(p)
		return out
	}
	r.complete_resources_trust_request = proc(data: rawptr, uri: base.Uri, result: platform.Workspace_Trust_Uri_Response) -> ^base.Promise(struct{}) {
		if result == .Open do change_trusted((^Trust)(data).w.app, {base.uri_fs_path(uri, allocator = context.temp_allocator)}, true)
		return done()
	}
}

// Files from elsewhere in a trusted window: language servers would read them with its rights.
@(private = "file")
request_files :: proc(t: ^Trust, files: []base.Uri) -> ^base.Promise(platform.Workspace_Trust_Uri_Response) {
	Response :: platform.Workspace_Trust_Uri_Response
	w := t.w
	if !t.trusted || !enabled(w) || workbench_state(w) == .Empty do return base.promise_resolved(Response.Open)
	unknown := false
	for uri in files {
		if platform.workspace_get_folder(w.workspace, uri) != nil do continue
		if uri.scheme != base.SCHEMAS_FILE || path_is_trusted(w.app, base.uri_fs_path(uri, allocator = context.temp_allocator)) do continue
		unknown = true
	}
	if !unknown do return base.promise_resolved(Response.Open)
	decision := sh_string(w, "security.workspace.trust.untrustedFiles", "prompt")
	if decision == "prompt" do decision = platform.storage_service_get(w.services.storage, FILES_DECISION_KEY, .Workspace) or_else "prompt"
	switch decision {
	case "open": return base.promise_resolved(Response.Open)
	case "newWindow": return base.promise_resolved(Response.Open_In_New_Window)
	}
	base.fire(&t.requests.on_did_initiate_open_files_trust_request, struct{}{})
	out := base.promise_create(Response)
	Wait :: struct {
		out:    ^base.Promise(Response),
		window: int,
	}
	answer :: proc(data: rawptr, c: platform.Checkbox_Result, r: platform.Workspace_Trust_Uri_Response) -> ^base.Promise(base.Js_Value) {
		wait := (^Wait)(data)
		w := application_get_window(wait.window)
		if w != nil && w.trust != nil && (c.checkbox_checked.? or_else false) do base.promise_release(w.trust.requests.complete_open_files_trust_request(w.trust, r, true))
		base.promise_resolve(wait.out, r)
		return nil
	}
	wait := sh_new(Wait)
	wait^ = {base.promise_retain(out), w.id}
	buttons := [?]platform.Prompt_Button {
		{label = "&&Open", data = wait, run = proc(data: rawptr, c: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {return answer(data, c, .Open)}},
		{label = "Open in &&Restricted Mode", data = wait, run = proc(data: rawptr, c: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {return answer(data, c, .Open_In_New_Window)}},
	}
	p := w.services.dialog.prompt(w.services.dialog.data, {
		type = .Warning, message = "You are opening files from a folder that you have not trusted. Open them in this trusted window?" if len(files) > 1 else "You are opening a file from a folder that you have not trusted. Open it in this trusted window?",
		detail = "If you don't trust the authors of these files, open them in Restricted Mode in a new window.",
		checkbox = platform.Dialog_Checkbox{label = "Remember my decision for this folder"},
		buttons = buttons[:], cancel_button = true,
	})
	defer base.promise_release(p)
	_ = sh_finally(p, wait, proc(data: rawptr) {
		base.promise_resolve((^Wait)(data).out, Response.Cancel) // unless a button answered
	}, proc(data: rawptr) {
		base.promise_release((^Wait)(data).out)
		free(data, sh_heap())
	})
	return out
}
