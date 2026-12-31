// The folders of a window and their settings. A window has nothing, one folder, or the folders of a workspace file. Those can change
// (see workspace_edit.odin); anything else means another Workbench. Behaviour follows vscode/src/vs/workbench/services/configuration (MIT).
package workbench

import "core:strings"
import "hc:base"
import "hc:platform"

FOLDER_SETTINGS_PATH :: ".vscode/settings.json"

Workspace_Info :: struct {
	w:         ^Workbench,
	service:   platform.Workspace_Context_Service,
	target:    Workspace_Target, // owned
	files:     [dynamic]^Settings_File, // [0] is that of the workspace, others those of its folders
	ready:     ^base.Promise(struct{}), // the settings of the folders were read once
	pending:   int,
	count_key: platform.Context_Key,
	edits:     base.Sequencer, // of the workspace file
	store:     base.Disposable_Store,
	watches:   base.Disposable_Store, // of the settings files
}

// What a window opens. Both empty: an empty window.
Workspace_Target :: struct {
	folder: string, // an absolute path
	file:   string, // of a .code-workspace file
	empty_id: string, // of an empty window, so that its unsaved files come back; "" = a new one
}

@(private)
Settings_File :: struct {
	info:       ^Workspace_Info,
	resource:   base.Uri, // owned
	folder:     Maybe(base.Uri), // owned; nil = the settings count for the whole window
	parser:     platform.Configuration_Model_Parser,
	name:       string, // owned; for the parser
	generation: int, // of the newest read
	is_workspace_file: bool, // the settings are in "settings"
	dead:       bool,
	refs:       int,
}

@(private = "file")
Settings_Read :: struct {
	file:       ^Settings_File,
	generation: int,
	first:      bool,
}

// A stable id for a path: the name of the window's storage.
workspace_id_of :: proc(target: Workspace_Target, allocator := context.allocator) -> string {
	path := target.folder if target.folder != "" else target.file
	if path == "" do return strings.clone(target.empty_id if target.empty_id != "" else "empty-window", allocator)
	sha: base.String_SHA1
	base.string_sha1_init(&sha)
	base.string_sha1_update(&sha, path)
	return base.string_sha1_digest(&sha, allocator)
}

// Makes the workspace; its settings are read by workspace_info_load.
@(private)
workspace_info_create :: proc(w: ^Workbench, target: Workspace_Target) -> ^Workspace_Info {
	i := sh_new(Workspace_Info)
	w.workspace_info = i
	i.w = w
	i.files.allocator = sh_heap()
	i.target = {sh_clone(target.folder), sh_clone(target.file), sh_clone(target.empty_id)}
	i.ready = base.promise_create(struct{})
	a := context.temp_allocator
	id := workspace_id_of(target, a)
	switch {
	case target.folder != "":
		uri := base.uri_file(target.folder, allocator = a)
		folder := platform.to_workspace_folder(uri, a)
		w.workspace = platform.workspace_create(id, {folder}, uri = uri)
	case target.file != "":
		uri := base.uri_file(target.file, allocator = a)
		name := "Untitled" if path_is_untitled_workspace(w.app, target.file) else strings.trim_suffix(base.resources_basename(uri), platform.WORKSPACE_SUFFIX)
		w.workspace = platform.workspace_create(id, {}, configuration = uri, name = name, uri = uri)
	case:
		w.workspace = platform.workspace_create(id, {})
	}
	s := &i.service
	s.data = i
	s.get_complete_workspace = proc(data: rawptr) -> ^base.Promise(^platform.Workspace) {return base.promise_resolved((^Workspace_Info)(data).w.workspace)}
	s.get_workspace = proc(data: rawptr) -> ^platform.Workspace {return (^Workspace_Info)(data).w.workspace}
	s.get_workbench_state = proc(data: rawptr) -> platform.Workbench_State {return workbench_state((^Workspace_Info)(data).w)}
	s.is_current_workspace = proc(data: rawptr, x: platform.Workspace_Identifier) -> bool {return x.id == (^Workspace_Info)(data).w.workspace.id}
	s.is_inside_workspace = proc(data: rawptr, resource: base.Uri) -> bool {
		return platform.workspace_get_folder((^Workspace_Info)(data).w.workspace, resource) != nil
	}
	s.has_workspace_data = proc(data: rawptr) -> bool {return workbench_state((^Workspace_Info)(data).w) != .Empty}
	w.services.workspace = s
	platform.configuration_service_set_workspace(w.services.configuration, w.workspace)
	keys := w.services.context_keys
	platform.context_key_service_create_key(keys, "workbenchState", state_name(workbench_state(w)))
	i.count_key = platform.context_key_service_create_key(keys, "workspaceFolderCount", f64(len(w.workspace.folders)))
	return i
}

@(private)
workspace_info_destroy :: proc(i: ^Workspace_Info) {
	if i == nil do return
	w := i.w
	for f in i.files do settings_file_end(f)
	delete(i.files)
	base.sequencer_destroy(&i.edits)
	base.store_destroy(&i.watches)
	base.store_destroy(&i.store)
	base.promise_release(i.ready)
	platform.configuration_service_set_workspace(w.services.configuration, nil)
	platform.workspace_context_service_destroy_events(&i.service)
	w.services.workspace = nil
	platform.workspace_destroy(w.workspace)
	sh_drop(i.target.folder)
	sh_drop(i.target.file)
	sh_drop(i.target.empty_id)
	w.workspace, w.workspace_info = nil, nil
	free(i, sh_heap())
}

workbench_state :: proc(w: ^Workbench) -> platform.Workbench_State {
	if w.workspace.configuration != nil do return .Workspace
	return .Folder if len(w.workspace.folders) > 0 else .Empty
}

@(private = "file")
state_name :: proc(s: platform.Workbench_State) -> string {
	switch s {
	case .Empty: return "empty"
	case .Folder: return "folder"
	case .Workspace: return "workspace"
	}
	return "empty"
}

// The name in the title and the command centre; "" for an empty window.
workspace_label :: proc(w: ^Workbench, allocator := context.allocator) -> string {
	if w.workspace.configuration != nil do return joined_in(allocator, w.workspace.name, " (Workspace)")
	if len(w.workspace.folders) == 0 do return ""
	return strings.clone(w.workspace.folders[0].name, allocator)
}

@(private)
joined_in :: proc(allocator := context.allocator, parts: ..string) -> string {return strings.concatenate(parts, allocator)}

// ---------------------------------------------------------------------------------------------------------------------
// Settings of the folders

// Reads the settings and follows them. The trust must be known before. `ready` settles after the first read.
@(private)
workspace_info_load :: proc(i: ^Workspace_Info) {
	switch {
	case i.target.file != "": add_file(i, base.uri_file(i.target.file, allocator = context.temp_allocator), nil, true)
	case i.target.folder != "": add_folder(i, i.w.workspace.folders[0].uri, false)
	}
	base.store_add(&i.store, base.subscribe(&i.w.services.files.on_did_files_change, i, proc(data: rawptr, e: ^platform.File_Changes_Event) {
		i := (^Workspace_Info)(data)
		for f in i.files do if platform.file_changes_event_contains(e, f.resource) do read(f, false)
	}))
	if i.pending == 0 do base.promise_resolve(i.ready, struct{}{})
}

@(private = "file")
add_folder :: proc(i: ^Workspace_Info, folder: base.Uri, own_layer: bool) {
	resource := base.uri_join_path(folder, FOLDER_SETTINGS_PATH, allocator = context.temp_allocator)
	add_file(i, resource, folder if own_layer else nil, false)
}

@(private = "file")
add_file :: proc(i: ^Workspace_Info, resource: base.Uri, folder: Maybe(base.Uri), is_workspace_file: bool) {
	f := sh_new(Settings_File)
	f.info, f.refs, f.is_workspace_file = i, 1, is_workspace_file
	f.resource = base.uri_clone(resource, sh_heap())
	if uri, ok := folder.?; ok do f.folder = base.uri_clone(uri, sh_heap())
	f.name = base.uri_to_string(resource, allocator = sh_heap())
	platform.configuration_model_parser_init(&f.parser, f.name)
	append(&i.files, f)
	base.store_add(&i.watches, platform.file_service_watch(i.w.services.files, f.resource))
	read(f, true)
}

@(private = "file")
settings_file_end :: proc(f: ^Settings_File) {
	f.dead = true
	settings_file_release(f)
}

@(private = "file")
settings_file_release :: proc(f: ^Settings_File) {
	f.refs -= 1
	if f.refs > 0 do return
	platform.configuration_model_parser_destroy(&f.parser)
	base.uri_destroy(f.resource, sh_heap())
	if uri, ok := f.folder.?; ok do base.uri_destroy(uri, sh_heap())
	sh_drop(f.name)
	free(f, sh_heap())
}

@(private = "file")
read :: proc(f: ^Settings_File, first: bool) {
	f.generation += 1
	f.refs += 1
	if first do f.info.pending += 1
	r := sh_new(Settings_Read)
	r^ = {f, f.generation, first}
	p := platform.file_service_read_file(f.info.w.services.files, f.resource, {atomic = true, size_limit = 10 * platform.MB})
	defer base.promise_release(p)
	_ = sh_then(p, r, proc(data: rawptr, content: platform.File_Content, err: base.Error) {
		r := (^Settings_Read)(data)
		f := r.file
		if f.dead do return
		if r.generation == f.generation {
			// A missing file has no settings. Any other error too, but says so
			if err != nil && platform.to_file_operation_result(err) != .File_Not_Found do sh_report(f.info.w, err)
			text := string(content.value) if err == nil else "{}"
			if f.is_workspace_file do parse_workspace_file(f, text)
			else do platform.configuration_model_parser_parse(&f.parser, text, parse_options(f))
			apply(f)
		}
		if r.first {
			f.info.pending -= 1
			if f.info.pending == 0 do base.promise_resolve(f.info.ready, struct{}{})
		}
	}, proc(data: rawptr) {
		settings_file_release((^Settings_Read)(data).file)
		free(data, sh_heap())
	})
}

// A folder must never set what belongs to the machine, and before it is trusted nothing that decides which program runs.
@(private = "file")
parse_options :: proc(f: ^Settings_File) -> platform.Configuration_Parse_Options {
	scopes := bit_set[platform.Configuration_Scope;u8]{.Resource, .Language_Overridable, .Machine_Overridable}
	if f.folder == nil do scopes += {.Window}
	return {scopes = scopes, skip_restricted = !workspace_is_trusted(f.info.w)}
}

@(private = "file")
apply :: proc(f: ^Settings_File) {
	c := f.info.w.services.configuration
	if folder, ok := f.folder.?; ok do platform.configuration_service_update_folder_configuration(c, folder, f.parser.model)
	else do platform.configuration_service_update_workspace_configuration(c, f.parser.model)
}

// {"folders": [{"path": "..."}, {"uri": "...", "name": "..."}], "settings": {...}}
@(private = "file")
parse_workspace_file :: proc(f: ^Settings_File, text: string) {
	i := f.info
	w := i.w
	a := context.temp_allocator
	errors := make([dynamic]base.Json_Parse_Error, a)
	root, _ := base.json_parse(text, &errors, {allow_trailing_comma = true}, a).(^base.Js_Object)
	if len(errors) > 0 do sh_report(w, base.error_create(joined("The workspace file '", f.name, "' has errors.")))
	settings: ^base.Js_Object
	folders := make([dynamic]platform.Workspace_Folder, a)
	if root != nil {
		settings, _ = base.js_object_get(root, "settings").(^base.Js_Object)
		if list, ok := base.js_object_get(root, "folders").(^base.Js_Array); ok do for v in list.items {
			uri := workspace_folder_uri(f.resource, v) or_continue
			o := v.(^base.Js_Object)
			path, uri_text, name := sh_text(base.js_object_get(o, "path")), sh_text(base.js_object_get(o, "uri")), sh_text(base.js_object_get(o, "name"))
			folder := platform.to_workspace_folder(uri, a)
			folder.index = len(folders)
			folder.raw = {path, uri_text, name}
			if name != "" do folder.name = name
			append(&folders, folder)
		}
	}
	empty := base.js_object_create(sh_heap())
	raw := empty
	if settings != nil {
		if copy, ok := base.js_value_clone(settings, sh_heap()).(^base.Js_Object); ok {
			base.js_value_destroy(empty, sh_heap())
			raw = copy
		}
	}
	platform.configuration_model_parser_parse_raw(&f.parser, raw, parse_options(f))
	set_folders(i, folders[:])
}

// The folder that an entry of "folders" means, in the temp allocator.
@(private)
workspace_folder_uri :: proc(file: base.Uri, entry: base.Js_Value) -> (uri: base.Uri, ok: bool) {
	o := entry.(^base.Js_Object) or_return
	a := context.temp_allocator
	if path := sh_text(base.js_object_get(o, "path")); path != "" do return base.resources_resolve_path(base.resources_dirname(file, a), path, a), true
	text := sh_text(base.js_object_get(o, "uri"))
	if text == "" do return
	uri = base.uri_parse(text, allocator = a) or_return
	return uri, uri.scheme == base.SCHEMAS_FILE
}

// Adds and removes folders of an open workspace: writes the file and takes the result over at once. `trust` are paths to trust when
// that worked. Edits run one after the other. A failure is reported and resolves with false.
@(private)
workspace_info_edit_folders :: proc(i: ^Workspace_Info, add, remove: []string, index: int, trust: []string) -> ^base.Promise(bool) {
	Edit :: struct {
		window:             int,
		add, remove, trust: []string,
		index:              int,
		text:               string, // the new content
		out:                ^base.Promise(bool),
	}
	owned :: proc(list: []string) -> []string {
		out := make([]string, len(list), sh_heap())
		for s, i in list do out[i] = sh_clone(s)
		return out
	}
	drop :: proc(list: []string) {
		for s in list do sh_drop(s)
		delete(list, sh_heap())
	}
	end :: proc(data: rawptr) {
		e := (^Edit)(data)
		drop(e.add)
		drop(e.remove)
		drop(e.trust)
		sh_drop(e.text)
		base.promise_resolve(e.out, false) // unless it worked
		base.promise_release(e.out)
		free(e, sh_heap())
	}
	e := sh_new(Edit)
	e^ = {window = i.w.id, add = owned(add), remove = owned(remove), trust = owned(trust), index = index}
	return base.sequencer_queue(&i.edits, base.Task(bool){e, proc(data: rawptr) -> ^base.Promise(bool) {
		e := (^Edit)(data)
		e.out = base.promise_create(bool)
		out := base.promise_retain(e.out)
		w := application_get_window(e.window)
		if w == nil || w.workspace_info == nil {
			end(e)
			return out
		}
		read := platform.file_service_read_file(w.services.files, w.workspace_info.files[0].resource, {atomic = true})
		defer base.promise_release(read)
		Write :: struct {edit: ^Edit}
		link := sh_new(Write)
		link.edit = e
		_ = sh_then(read, link, proc(data: rawptr, content: platform.File_Content, err: base.Error) {
			link := (^Write)(data)
			e := link.edit
			w := application_get_window(e.window)
			if w == nil || w.workspace_info == nil do return
			if err != nil {
				sh_report(w, err)
				return
			}
			file := w.workspace_info.files[0].resource
			text, ok := edited_folders(w, file, string(content.value), e.add, e.remove, e.index)
			if !ok {
				sh_report(w, base.error_create("Unable to write into the workspace file. Correct the errors in it and try again."))
				return
			}
			e.text = sh_clone(text)
			link.edit = nil // the next step has it
			write := platform.file_service_write_file(w.services.files, file, transmute([]u8)e.text)
			defer base.promise_release(write)
			_ = sh_then(write, e, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {
				e := (^Edit)(data)
				w := application_get_window(e.window)
				if w == nil || w.workspace_info == nil do return
				if err != nil {
					sh_report(w, err)
					return
				}
				if len(e.trust) > 0 do trust_add(w.app, e.trust)
				f := w.workspace_info.files[0]
				f.generation += 1 // a read that is on its way has the old text
				parse_workspace_file(f, e.text)
				apply(f)
				base.promise_resolve(e.out, true)
			}, end)
		}, proc(data: rawptr) {
			link := (^Write)(data)
			if link.edit != nil do end(link.edit)
			free(link, sh_heap())
		})
		return out
	}})
}

// The workspace file with other folders. `index` counts the folders that the window shows; -1 = the end. In the temp allocator.
@(private = "file")
edited_folders :: proc(w: ^Workbench, file: base.Uri, text: string, add, remove: []string, index: int) -> (string, bool) {
	a := context.temp_allocator
	errors := make([dynamic]base.Json_Parse_Error, a)
	source := text if strings.trim_space(text) != "" else "{}"
	root, is_object := base.json_parse(source, &errors, {allow_trailing_comma = true}, a).(^base.Js_Object)
	if !is_object || len(errors) > 0 do return "", false
	folders := base.js_array_create(a)
	at := -1
	shown := 0
	if list, ok := base.js_object_get(root, "folders").(^base.Js_Array); ok do for v in list.items {
		uri, valid := workspace_folder_uri(file, v)
		if valid {
			if shown == index do at = len(folders.items)
			shown += 1
			gone := false
			for path in remove do if base.resources_is_equal(uri, base.uri_file(path, allocator = a)) do gone = true
			if gone do continue
		}
		append(&folders.items, v)
	}
	if at < 0 do at = len(folders.items)
	// Like the entries that are there; an untitled workspace moves when it is saved
	relative := !workspace_is_untitled(w)
	for path in add {
		o := base.js_object_create(a)
		base.js_object_set(o, "path", workspace_folder_text(file, base.uri_file(path, allocator = a), relative))
		inject_at(&folders.items, at, base.Js_Value(o))
		at += 1
	}
	return workspace_text_set(source, "folders", folders)
}

@(private = "file")
set_folders :: proc(i: ^Workspace_Info, folders: []platform.Workspace_Folder) {
	w := i.w
	old := w.workspace.folders
	same := len(old) == len(folders)
	if same do for f, n in folders do if !base.resources_is_equal(f.uri, old[n].uri) || f.name != old[n].name do same = false
	if same do return
	a := context.temp_allocator
	// Copies: the old ones end with the update
	before := make([]platform.Workspace_Folder, len(old), a)
	for f, n in old do before[n] = {uri = base.uri_clone(f.uri, a), name = strings.clone(f.name, a), index = f.index}
	platform.workspace_set_folders(w.workspace, folders)
	e: platform.Workspace_Folders_Change_Event
	added, removed, changed := make([dynamic]^platform.Workspace_Folder, a), make([dynamic]^platform.Workspace_Folder, a), make([dynamic]^platform.Workspace_Folder, a)
	for f in w.workspace.folders {
		known := false
		for b in before do if base.resources_is_equal(b.uri, f.uri) {
			known = true
			if b.name != f.name || b.index != f.index do append(&changed, f)
		}
		if !known do append(&added, f)
	}
	for &b in before {
		kept := false
		for f in w.workspace.folders do if base.resources_is_equal(b.uri, f.uri) do kept = true
		if !kept do append(&removed, &b)
	}
	e.added, e.removed, e.changed = added[:], removed[:], changed[:]
	// The new folders count for the trust before their settings are read
	trust_update(w)
	for n := len(i.files) - 1; n >= 1; n -= 1 {
		f := i.files[n]
		uri := f.folder.? or_continue
		gone := true
		for x in w.workspace.folders do if base.resources_is_equal(x.uri, uri) do gone = false
		if !gone do continue
		platform.configuration_service_update_folder_configuration(w.services.configuration, uri, nil)
		ordered_remove(&i.files, n)
		settings_file_end(f)
	}
	for f in added do add_folder(i, f.uri, true)
	platform.context_key_set(i.count_key, f64(len(w.workspace.folders)))
	base.fire(&i.service.on_did_change_workspace_folders, e)
}

// The trust has changed: the settings that were left out count now, or no longer.
@(private)
workspace_info_reparse :: proc(i: ^Workspace_Info) {
	for f in i.files {
		platform.configuration_model_parser_reparse(&f.parser, parse_options(f))
		apply(f)
	}
}

// The settings in the folders that are ignored because the folder is not trusted. Borrowed names.
workspace_restricted_settings :: proc(w: ^Workbench, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	for f in w.workspace_info.files do for key in f.parser.restricted_configurations do append(&out, key)
	return out[:]
}

// Writes a setting to the settings of a folder, or of the workspace file; nil removes it. User settings are written with
// platform.configuration_service_update_value.
workspace_update_setting :: proc(w: ^Workbench, key: string, value: base.Js_Value, folder: Maybe(base.Uri) = nil) -> ^base.Promise(struct{}) {
	Edit :: struct {
		file:  ^Settings_File,
		key:   string,
		value: base.Js_Value,
		out:   ^base.Promise(struct{}),
	}
	target: ^Settings_File
	for f in w.workspace_info.files {
		if uri, ok := folder.?; ok && f.folder != nil && base.resources_is_equal(f.folder.?, uri) do target = f
	}
	if target == nil && len(w.workspace_info.files) > 0 do target = w.workspace_info.files[0]
	if target == nil do return base.promise_rejected(struct{}, base.error_create("Open a folder first: this window has no folder settings."))
	e := sh_new(Edit)
	target.refs += 1
	e^ = {target, sh_clone(key), base.js_value_clone(value, sh_heap()), base.promise_create(struct{})}
	out := base.promise_retain(e.out)
	free_edit :: proc(data: rawptr) {
		e := (^Edit)(data)
		settings_file_release(e.file)
		sh_drop(e.key)
		base.js_value_destroy(e.value, sh_heap())
		base.promise_release(e.out)
		free(e, sh_heap())
	}
	p := platform.file_service_read_file(w.services.files, target.resource)
	defer base.promise_release(p)
	_ = sh_then(p, e, proc(data: rawptr, content: platform.File_Content, err: base.Error) {
		e := (^Edit)(data)
		if e.file.dead {
			base.promise_reject(e.out, base.cancellation_error())
			return
		}
		if err != nil && platform.to_file_operation_result(err) != .File_Not_Found {
			base.promise_reject(e.out, err)
			return
		}
		text := base.string_to_utf16(string(content.value) if err == nil else "{}", context.temp_allocator)
		segments := [2]base.Json_Segment{"settings", e.key}
		path := segments[:] if e.file.is_workspace_file else segments[1:]
		edits, ok := base.json_set_property(text, path, e.value, {insert_spaces = false, tab_size = 4, eol = "\n"}, allocator = context.temp_allocator)
		result: string16
		if ok do result, ok = base.json_apply_edits(text, edits, context.temp_allocator)
		if !ok {
			base.promise_reject(e.out, base.error_create("Unable to write into the settings of the folder. Correct the errors in the file and try again."))
			return
		}
		bytes := base.utf16_to_string(result, context.temp_allocator)
		write := platform.file_service_write_file(e.file.info.w.services.files, e.file.resource, transmute([]u8)bytes)
		defer base.promise_release(write)
		e.file.refs += 1
		_ = sh_then(write, e.file, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {
			f := (^Settings_File)(data)
			if err == nil && !f.dead do read(f, false)
		}, proc(data: rawptr) {settings_file_release((^Settings_File)(data))})
		done := base.promise_map(write, nil, proc(_: rawptr, _: platform.File_Stat) -> (struct{}, base.Error) {return {}, nil})
		base.promise_follow(e.out, done)
		base.promise_release(done)
	}, free_edit)
	return out
}
