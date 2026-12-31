// Workspaces with several folders: adding and removing folders, workspaces without a name, saving them, and the way of a window from one
// folder or workspace to another. Behaviour follows
// vscode/src/vs/workbench/services/workspaces/{browser/abstractWorkspaceEditingService,electron-browser/workspaceEditingService}.ts (MIT).
//
// A workspace without a name is <user data>/untitled-workspaces/<id>/workspace.json. It comes back at every start until it is saved
// or discarded.
package workbench

import "core:os"
import "core:strings"
import "hc:base"
import "hc:platform"

// What a window becomes. Everything is borrowed.
@(private)
Change_Options :: struct {
	target:     Workspace_Target,
	files:      []Open_Path,
	// The same workspace again, or this one under another name: its layout, editors and unsaved files come along.
	keeps:      bool,
	content:    string, // with `keeps`: to write into target.file; "" = the file is there
	trust:      []string, // paths to trust once nobody objects
	asked:      bool, // the user has just decided about the trust: do not ask again
	restricted: bool,
}

@(private)
Change :: struct {
	window:  int,
	options: Change_Options, // owned
	place:   Window_Place,
	out:     ^base.Promise(bool),
	going:   bool, // the new window is on its way
}

@(private = "file")
change_free :: proc(c: ^Change) {
	o := &c.options
	sh_drop(o.target.folder)
	sh_drop(o.target.file)
	sh_drop(o.target.empty_id)
	free_paths(o.files)
	sh_drop(o.content)
	for path in o.trust do sh_drop(path)
	delete(o.trust, sh_heap())
	base.promise_release(c.out)
	free(c, sh_heap())
}

// The window goes on with another folder or workspace: a new Workbench takes its place. Every close participant is asked first, as if
// the window closed. If one objects, or the workspace file cannot be written, nothing has changed and the result is false.
@(private)
workbench_change :: proc(w: ^Workbench, options: Change_Options) -> ^base.Promise(bool) {
	// Closing or changing already. A window that is still opening has no workspace yet that could move
	if w.closing || w.close_state.running != nil || (options.keeps && w.phase < .Ready) do return base.promise_resolved(false)
	c := sh_new(Change)
	c.window, c.options, c.out = w.id, options, base.promise_create(bool)
	o := &c.options
	o.target = {folder = sh_clone(options.target.folder), file = sh_clone(options.target.file), empty_id = sh_clone(options.target.empty_id)}
	o.files, o.content = clone_paths(options.files), sh_clone(options.content)
	o.trust = make([]string, len(options.trust), sh_heap())
	for path, i in options.trust do o.trust[i] = sh_clone(path)
	out := base.promise_retain(c.out)
	w.close_state.change = c
	p := workbench_close(w, .Change_Folder)
	defer base.promise_release(p)
	_ = sh_then(p, c, proc(data: rawptr, closed: bool, err: base.Error) {
		c := (^Change)(data)
		app := the_application
		if app == nil do return
		for x in app.windows do if x.id == c.window {
			c.place = window_place(x)
			x.close_state.change = nil
		}
		if !closed || err != nil {
			base.promise_resolve(c.out, false)
			return
		}
		c.going = true
		// After the old window has ended, because both may use the same storage; its timer is older
		base.set_timeout(0, c, proc(data: rawptr) {
			c := (^Change)(data)
			defer change_free(c)
			app := the_application
			if app == nil do return
			o := &c.options
			if len(o.trust) > 0 do trust_add(app, o.trust)
			// While the application quits, the workspace stays for the next start
			if !app.quitting && !app.quit_approved {
				_ = application_open_window({target = o.target, files = o.files, place = c.place, restricted = o.restricted})
				if o.target.folder != "" do recents_add(app.recents, .Folder, o.target.folder)
				else if o.target.file != "" && !path_is_untitled_workspace(app, o.target.file) do recents_add(app.recents, .Workspace, o.target.file)
			}
			base.promise_resolve(c.out, true)
		})
	}, proc(data: rawptr) {
		if c := (^Change)(data); !c.going do change_free(c)
	})
	return out
}

// The last question before a window closes, when no participant objected: nothing can be vetoed after it. Resolves with true to stay.
@(private)
workspace_before_close :: proc(w: ^Workbench) -> ^base.Promise(bool) {
	c := &w.close_state
	untitled := workspace_is_untitled(w)
	if c.change != nil && c.change.options.keeps {
		o := &c.change.options
		if o.target.file == w.workspace_info.target.file && o.target.folder == w.workspace_info.target.folder do return nil // a reload
		return commit_file(w, o.target.file, o.content, untitled, asked = o.asked)
	}
	if !untitled || c.reason == .Quit do return nil
	if c.reason == .Close && !base.IS_MACINTOSH && len(w.app.windows) == 1 do return nil // that ends the application
	// Hot exit has kept files that were never saved: they come back with the workspace, so it has to stay
	if w.editors.dirty_count != nil && w.editors.dirty_count(w.editors.data) > 0 do return nil
	if !sh_bool(w, "window.confirmSaveUntitledWorkspace", true) {
		c.discard = true
		return nil
	}
	return offer_saving(w)
}

// Writes the workspace file and notes that the state of the window moves to it. Rejects if that fails.
@(private = "file")
commit_file :: proc(w: ^Workbench, file, content: string, discard_old: bool, trust: []string = nil, asked := false, remember := false) -> ^base.Promise(bool) {
	Commit :: struct {
		window:         int,
		file:           string,
		trust:          []string, // to trust once the file is there
		remember:       bool, // among the recent ones
		discard, asked: bool,
		out:            ^base.Promise(bool),
	}
	m := sh_new(Commit)
	m^ = {w.id, sh_clone(file), make([]string, len(trust), sh_heap()), remember, discard_old, asked, base.promise_create(bool)}
	for path, i in trust do m.trust[i] = sh_clone(path)
	out := base.promise_retain(m.out)
	p := platform.file_service_write_file(w.services.files, base.uri_file(file, allocator = context.temp_allocator), transmute([]u8)content)
	defer base.promise_release(p)
	_ = sh_then(p, m, proc(data: rawptr, _: platform.File_Stat, err: base.Error) {
		m := (^Commit)(data)
		if err != nil {
			base.promise_reject(m.out, err)
			return
		}
		if w := application_get_window(m.window); w != nil {
			c := &w.close_state
			sh_assign(&c.moved_to, m.file)
			c.discard, c.trust_asked = m.discard, m.asked
			if len(m.trust) > 0 do trust_add(w.app, m.trust)
			if m.remember do recents_add(w.app.recents, .Workspace, m.file)
		}
		base.promise_resolve(m.out, false)
	}, proc(data: rawptr) {
		m := (^Commit)(data)
		base.promise_release(m.out)
		sh_drop(m.file)
		for path in m.trust do sh_drop(path)
		delete(m.trust, sh_heap())
		free(m, sh_heap())
	})
	return out
}

@(private = "file")
Window_Promise :: struct {
	window: int,
	out:    ^base.Promise(bool),
}

@(private = "file")
window_promise :: proc(w: ^Workbench) -> (data: ^Window_Promise, out: ^base.Promise(bool)) {
	data = sh_new(Window_Promise)
	data^ = {w.id, base.promise_create(bool)}
	return data, base.promise_retain(data.out)
}

// Answers false if nothing else did.
@(private = "file")
window_promise_end :: proc(data: rawptr) {
	d := (^Window_Promise)(data)
	base.promise_resolve(d.out, false)
	base.promise_release(d.out)
	free(d, sh_heap())
}

@(private = "file")
offer_saving :: proc(w: ^Workbench) -> ^base.Promise(bool) {
	Offer :: struct {
		window: int,
		out:    ^base.Promise(bool), // true = stay
	}
	end :: proc(data: rawptr) {
		o := (^Offer)(data)
		base.promise_resolve(o.out, true)
		base.promise_release(o.out)
		free(o, sh_heap())
	}
	o := sh_new(Offer)
	o^ = {w.id, base.promise_create(bool)}
	out := base.promise_retain(o.out)
	p := ask_choice(w, .Warning, "Do you want to save your workspace configuration as a file?", "Save your workspace if you plan to open it again.", {"&&Save", "Do&&n't Save"}, "Always discard untitled workspaces without asking")
	defer base.promise_release(p)
	_ = sh_then(p, o, proc(data: rawptr, choice: Choice, err: base.Error) {
		o := (^Offer)(data)
		w := application_get_window(o.window)
		if w == nil || err != nil || choice.button < 0 do return
		if choice.checked do setting_update(w, "window.confirmSaveUntitledWorkspace", false)
		if choice.button == 1 {
			w.close_state.discard = true
			base.promise_resolve(o.out, false)
			return
		}
		next := sh_new(Offer)
		next^ = {o.window, base.promise_retain(o.out)}
		picked := pick_new_file(w)
		defer base.promise_release(picked)
		_ = sh_then(picked, next, proc(data: rawptr, copy: Workspace_Copy, err: base.Error) {
			o := (^Offer)(data)
			w := application_get_window(o.window)
			if w == nil do return
			sh_report(w, err)
			if err != nil || copy.file == "" do return
			written := commit_file(w, copy.file, copy.content, true, trust = copy.trust, remember = true)
			defer base.promise_release(written)
			base.promise_follow(o.out, written)
			base.promise_release(o.out)
			o.out = nil // the answer is on its way
		}, proc(data: rawptr) {
			if o := (^Offer)(data); o.out != nil do end(o)
			else do free(o, sh_heap())
		})
		// `next` answers
		base.promise_release(o.out)
		o.out = nil
	}, proc(data: rawptr) {
		if o := (^Offer)(data); o.out != nil do end(o)
		else do free(o, sh_heap())
	})
	return out
}

// The window has ended and its storage is written: its state moves to the new workspace, and what nobody needs any more goes away.
@(private)
workspace_after_close :: proc(app: ^Application, old: Workspace_Target, moved_to: string, discard, trust_asked: bool) {
	a := context.temp_allocator
	from := workspace_id_of(old, a)
	storage_path :: proc(app: ^Application, id: string) -> string {return joined(app.paths.workspaces, "/", id, ".json")}
	backups_path :: proc(app: ^Application, id: string) -> string {return joined(app.paths.backups, "/", id)}
	if moved_to != "" {
		to := workspace_id_of({file = moved_to}, a)
		if to == from do return
		source, dest := platform.storage_service_create(storage_path(app, from)), platform.storage_service_create(storage_path(app, to))
		platform.storage_service_switch_workspace(source, from)
		platform.storage_service_switch_workspace(dest, to)
		skip :: proc(key: string) -> bool {return key == platform.STORAGE_TARGET_KEY || key == platform.STORAGE_IS_NEW_KEY}
		// A file that was replaced may have had another state
		for key in platform.storage_service_keys(dest, .Workspace, allocator = a) do if !skip(key) do platform.storage_service_remove(dest, key, .Workspace)
		for key in platform.storage_service_keys(source, .Workspace, allocator = a) do if !skip(key) {
			if value, ok := platform.storage_service_get(source, key, .Workspace); ok do platform.storage_service_store(dest, key, value, .Workspace, .Machine)
		}
		if trust_asked do trust_mark_asked(dest)
		if err := platform.storage_service_save_now(dest); err != nil do base.on_unexpected_error(err)
		platform.storage_service_destroy(source)
		platform.storage_service_destroy(dest)
		// Unsaved files belong to one workspace only, so they move
		if source_folder, dest_folder := backups_path(app, from), backups_path(app, to); os.exists(source_folder) {
			if !os.exists(dest_folder) {
				if err := os.rename(source_folder, dest_folder); err != nil do report_file("move", source_folder, err)
			} else do for file in sys_list_files(source_folder, "", a) {
				if err := os.rename(file, joined(dest_folder, "/", base.path_basename(file))); err != nil do report_file("move", file, err)
			}
		}
	}
	if discard && path_is_untitled_workspace(app, old.file) {
		folder := base.path_dirname(old.file)
		os.remove(old.file)
		os.remove(folder) // only when it is empty
		os.remove(storage_path(app, from))
		os.remove(backups_path(app, from))
	}
}

@(private = "file")
report_file :: proc(what, path: string, err: os.Error) {
	base.on_unexpected_error(base.error_format(.Error, "Cannot %s '%s' (%v)", what, path, err, allocator = context.temp_allocator))
}

// ---------------------------------------------------------------------------------------------------------------------
// Workspaces without a name

@(private)
path_is_untitled_workspace :: proc(app: ^Application, file: string) -> bool {
	home := app.paths.untitled
	return len(file) > len(home) && strings.has_prefix(file, home) && file[len(home)] == '/'
}

// Whether the window shows a workspace that was never saved.
workspace_is_untitled :: proc(w: ^Workbench) -> bool {
	return w.workspace_info != nil && path_is_untitled_workspace(w.app, w.workspace_info.target.file)
}

// Those of the last sessions. In the temp allocator.
@(private)
untitled_workspaces :: proc(app: ^Application) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for folder in sys_list_files(app.paths.untitled, "", context.temp_allocator) {
		file := joined(folder, "/", platform.UNTITLED_WORKSPACE_NAME)
		if os.exists(file) do append(&out, file)
	}
	return out[:]
}

// ---------------------------------------------------------------------------------------------------------------------
// The text of workspace files

@(private = "file")
FORMAT :: base.Json_Formatting_Options{insert_spaces = false, tab_size = 4, eol = "\n"}

// How a folder is written into a workspace file: relative to the file, so that both can move together. In the temp allocator.
@(private)
workspace_folder_text :: proc(file: base.Uri, folder: base.Uri, relative: bool) -> string {
	if relative {
		parent := base.resources_dirname(file, context.temp_allocator)
		if path, ok := base.resources_relative_path(parent, folder, context.temp_allocator).?; ok do return path if path != "" else "."
	}
	return base.uri_fs_path(folder, allocator = context.temp_allocator)
}

// Sets one property. In the temp allocator.
@(private)
workspace_text_set :: proc(text, key: string, value: base.Js_Value) -> (string, bool) {
	a := context.temp_allocator
	wide := base.string_to_utf16(text, a)
	edits, ok := base.json_set_property(wide, {key}, value, FORMAT, allocator = a)
	if !ok do return "", false
	result, applied := base.json_apply_edits(wide, edits, a)
	return base.utf16_to_string(result, a), applied
}

// A new workspace file for a window with one folder or none. In the temp allocator.
@(private = "file")
new_content :: proc(w: ^Workbench, file: base.Uri, relative: bool, added: []string, index: int) -> string {
	a := context.temp_allocator
	folders := base.js_array_create(a)
	add :: proc(list: ^base.Js_Array, file, folder: base.Uri, relative: bool) {
		o := base.js_object_create(context.temp_allocator)
		base.js_object_set(o, "path", workspace_folder_text(file, folder, relative))
		append(&list.items, o)
	}
	for f in w.workspace.folders do add(folders, file, f.uri, relative)
	at := index if index >= 0 && index <= len(folders.items) else len(folders.items)
	extra := base.js_array_create(a)
	for path in added do add(extra, file, base.uri_file(path, allocator = a), relative)
	inject_at(&folders.items, at, ..extra.items[:])

	// The settings that count for a whole window lose their effect in the folder: the workspace takes them over
	settings := base.js_object_create(a)
	if workbench_state(w) == .Folder && len(w.workspace_info.files) > 0 {
		model := w.workspace_info.files[0].parser.model
		known := platform.configuration_registry_get_configuration_properties(platform.get_configuration_registry())
		cursor: base.Js_Map_Cursor
		for key in base.js_set_next(&model.keys, &cursor) {
			schema := base.js_map_get(known, key) or_continue
			if (schema.scope.? or_else .Window) == .Window do base.js_object_set(settings, key, platform.configuration_model_get_value(model, key))
		}
	}
	text, _ := workspace_text_set("{}", "folders", folders)
	text, _ = workspace_text_set(text, "settings", settings)
	return joined(text, "\n")
}

@(private = "file")
Workspace_Copy :: struct {
	file:    string, // "" = the user cancelled
	content: string,
	trust:   []string,
}

@(private = "file")
copy_free :: proc(c: Workspace_Copy) {
	sh_drop(c.file)
	sh_drop(c.content)
	for path in c.trust do sh_drop(path)
	delete(c.trust, sh_heap())
}

// Asks where to save the workspace, and makes the text for that place.
@(private = "file")
pick_new_file :: proc(w: ^Workbench) -> ^base.Promise(Workspace_Copy) {
	Pick :: struct {
		window: int,
		out:    ^base.Promise(Workspace_Copy),
	}
	a := context.temp_allocator
	name := "workspace" + platform.WORKSPACE_SUFFIX
	folder := w.app.paths.home
	target := w.workspace_info.target
	if target.file != "" && !workspace_is_untitled(w) do folder, name = base.path_dirname(target.file), base.path_basename(target.file)
	else if len(w.workspace.folders) > 0 {
		first := base.uri_fs_path(w.workspace.folders[0].uri, allocator = a)
		folder = base.path_dirname(first)
		if base.path_basename(first) != "" do name = joined(base.path_basename(first), platform.WORKSPACE_SUFFIX)
	} else if last, ok := application_last_folder(w.app); ok do folder = last
	extensions := [?]string{platform.WORKSPACE_EXTENSION}
	filters := [?]platform.File_Filter{{name = platform.WORKSPACE_FILTER_NAME, extensions = extensions[:]}}
	k := sh_new(Pick)
	k^ = {w.id, base.promise_create(Workspace_Copy, copy_free)}
	out := base.promise_retain(k.out)
	end :: proc(data: rawptr) {
		k := (^Pick)(data)
		base.promise_release(k.out)
		free(k, sh_heap())
	}
	files := w.services.file_dialog
	p := files.show_save_dialog(files.data, {title = "Save Workspace", save_label = {with_mnemonic = "&&Save"}, default_uri = base.uri_file(joined(folder, "/", name), allocator = a), filters = filters[:]})
	defer base.promise_release(p)
	_ = sh_then(p, k, proc(data: rawptr, chosen: Maybe(base.Uri), err: base.Error) {
		k := (^Pick)(data)
		w := application_get_window(k.window)
		uri, ok := chosen.?
		if w == nil || err != nil || !ok {
			base.promise_resolve(k.out, Workspace_Copy{})
			return
		}
		a := context.temp_allocator
		path := base.uri_fs_path(uri, allocator = a)
		if !strings.has_suffix(path, platform.WORKSPACE_SUFFIX) do path = joined(path, platform.WORKSPACE_SUFFIX)
		for x in w.app.windows do if x != w && !x.closing && x.workspace_info != nil && x.workspace_info.target.file == path {
			base.promise_release(platform.dialog_service_info(w.services.dialog, joined("Unable to save workspace '", base.path_basename(path), "'"), "The workspace is already opened in another window. Please close that window first and then try again."))
			base.promise_resolve(k.out, Workspace_Copy{})
			return
		}
		Make :: struct {
			using pick: Pick,
			path:       string,
		}
		// The user saves it, so it is as trustworthy as the window
		finish :: proc(m: ^Make, w: ^Workbench, text: string) {
			c := Workspace_Copy{file = sh_clone(m.path), content = sh_clone(text)}
			if workspace_is_trusted(w) {
				unknown := trust_unknown(w, {m.path})
				c.trust = make([]string, len(unknown), sh_heap())
				for x, i in unknown do c.trust[i] = sh_clone(x)
			}
			base.promise_resolve(m.out, c)
		}
		m := sh_new(Make)
		m.pick, m.path = {k.window, base.promise_retain(k.out)}, sh_clone(path)
		made :: proc(data: rawptr) {
			m := (^Make)(data)
			sh_drop(m.path)
			base.promise_release(m.out)
			free(m, sh_heap())
		}
		if workbench_state(w) != .Workspace {
			finish(m, w, new_content(w, base.uri_file(path, allocator = a), true, nil, -1))
			made(m)
			return
		}
		read := platform.file_service_read_file(w.services.files, w.workspace_info.files[0].resource)
		defer base.promise_release(read)
		_ = sh_then(read, m, proc(data: rawptr, content: platform.File_Content, err: base.Error) {
			m := (^Make)(data)
			w := application_get_window(m.window)
			if w == nil {
				base.promise_resolve(m.out, Workspace_Copy{})
				return
			}
			if err != nil {
				base.promise_reject(m.out, err)
				return
			}
			text, ok := moved_content(w, string(content.value), base.uri_file(m.path, allocator = context.temp_allocator))
			if ok do finish(m, w, text)
			else do base.promise_reject(m.out, base.error_create("Unable to save the workspace: correct the errors in its file first."))
		}, made)
	}, end)
	return out
}

// The text of the workspace file of the window for another place: paths are relative to the file.
@(private = "file")
moved_content :: proc(w: ^Workbench, text: string, file: base.Uri) -> (string, bool) {
	a := context.temp_allocator
	errors := make([dynamic]base.Json_Parse_Error, a)
	root, valid := base.json_parse(text, &errors, {allow_trailing_comma = true}, a).(^base.Js_Object)
	if !valid || len(errors) > 0 do return "", false
	list, has_list := base.js_object_get(root, "folders").(^base.Js_Array)
	if !has_list do return text, true
	from := w.workspace_info.files[0].resource
	for item in list.items do if uri, ok := workspace_folder_uri(from, item); ok {
		o := item.(^base.Js_Object)
		if base.js_object_has(o, "path") do base.js_object_set(o, "path", workspace_folder_text(file, uri, true))
	}
	return workspace_text_set(text, "folders", list)
}

// ---------------------------------------------------------------------------------------------------------------------
// For everybody

// Adds folders, given as absolute paths of folders. `index` is the place among the folders of the window, -1 the end. A window without a
// workspace becomes an untitled one: a new Workbench with the layout, the editors and the unsaved files of the old one. An open
// workspace takes the folders at once. The user is asked first about folders that a trusted window does not trust.
// Resolves with false when the user cancels, a close participant objects, or it fails (which is reported).
workspace_add_folders :: proc(w: ^Workbench, paths: []string, index := -1) -> ^base.Promise(bool) {
	fresh := make([dynamic]string, context.temp_allocator)
	next: for path in paths {
		clean := trim_slash(path)
		for x in fresh do if x == clean do continue next
		for f in w.workspace.folders do if base.uri_fs_path(f.uri, allocator = context.temp_allocator) == clean do continue next
		append(&fresh, clean)
	}
	if len(fresh) == 0 do return base.promise_resolved(true)
	unknown: []string
	// The next window of an empty one asks about everything by itself
	if workspace_is_trusted(w) && workbench_state(w) != .Empty do unknown = trust_unknown(w, fresh[:])
	if len(unknown) == 0 do return add_folders(w, fresh[:], index, nil, false)

	Add :: struct {
		using answer:   Window_Promise,
		paths, unknown: []string,
		index:          int,
	}
	n := sh_new(Add)
	n^ = {answer = {w.id, base.promise_create(bool)}, paths = make([]string, len(fresh), sh_heap()), unknown = make([]string, len(unknown), sh_heap()), index = index}
	for path, i in fresh do n.paths[i] = sh_clone(path)
	for path, i in unknown do n.unknown[i] = sh_clone(path)
	out := base.promise_retain(n.out)
	many := len(unknown) > 1
	p := ask_choice(w, .Warning, "Do you trust the authors of the files in these folders?" if many else "Do you trust the authors of the files in this folder?",
		joined("You are adding files that are not trusted to a trusted window. Without trust the whole window changes to Restricted Mode.\n\n", strings.join(unknown, "\n", context.temp_allocator)),
		{"&&Yes, I Trust the Authors", "&&No, Restricted Mode"})
	defer base.promise_release(p)
	_ = sh_then(p, n, proc(data: rawptr, choice: Choice, err: base.Error) {
		n := (^Add)(data)
		w := application_get_window(n.window)
		if w == nil || err != nil || choice.button < 0 do return
		p := add_folders(w, n.paths, n.index, n.unknown if choice.button == 0 else nil, true)
		defer base.promise_release(p)
		base.promise_follow(n.out, p)
		base.promise_release(n.out)
		n.out = nil
	}, proc(data: rawptr) {
		n := (^Add)(data)
		if n.out != nil {
			base.promise_resolve(n.out, false)
			base.promise_release(n.out)
		}
		for path in n.paths do sh_drop(path)
		for path in n.unknown do sh_drop(path)
		delete(n.paths, sh_heap())
		delete(n.unknown, sh_heap())
		free(n, sh_heap())
	})
	return out
}

@(private = "file")
add_folders :: proc(w: ^Workbench, paths: []string, index: int, trust: []string, asked: bool) -> ^base.Promise(bool) {
	if workbench_state(w) == .Workspace do return workspace_info_edit_folders(w.workspace_info, paths, nil, index, trust)
	a := context.temp_allocator
	file := joined(w.app.paths.untitled, "/", base.generate_uuid(a), "/", platform.UNTITLED_WORKSPACE_NAME)
	return workbench_change(w, {
		target = {file = file}, keeps = true, content = new_content(w, base.uri_file(file, allocator = a), false, paths, index),
		trust = trust, asked = asked, restricted = w.trust.restricted,
	})
}

// Asks for folders and adds them.
workspace_pick_and_add_folders :: proc(w: ^Workbench) -> ^base.Promise(bool) {
	files := w.services.file_dialog
	p := files.show_open_dialog(files.data, {title = "Add Folder to Workspace", open_label = {with_mnemonic = "&&Add"}, can_select_folders = true, can_select_many = true})
	defer base.promise_release(p)
	d, out := window_promise(w)
	_ = sh_then(p, d, proc(data: rawptr, uris: []base.Uri, err: base.Error) {
		d := (^Window_Promise)(data)
		w := application_get_window(d.window)
		if w == nil || err != nil || len(uris) == 0 do return
		paths := make([]string, len(uris), context.temp_allocator)
		for uri, i in uris do paths[i] = base.uri_fs_path(uri, allocator = context.temp_allocator)
		p := workspace_add_folders(w, paths)
		defer base.promise_release(p)
		follow(d, p)
	}, window_promise_end)
	return out
}

// `d` ends right after this, but the answer comes from `p`.
@(private = "file")
follow :: proc(d: ^Window_Promise, p: ^base.Promise(bool)) {
	base.promise_follow(d.out, p)
	base.promise_release(d.out)
	d.out = base.promise_create(bool) // for window_promise_end
}

// Takes folders out of the window; the files stay on the disk. An open workspace goes on without them. The only folder of a window
// without a workspace closes, as with application_close_folder.
workspace_remove_folders :: proc(w: ^Workbench, paths: []string) -> ^base.Promise(bool) {
	gone := make([dynamic]string, context.temp_allocator)
	for path in paths do for f in w.workspace.folders {
		if base.uri_fs_path(f.uri, allocator = context.temp_allocator) == trim_slash(path) do append(&gone, trim_slash(path))
	}
	if len(gone) == 0 do return base.promise_resolved(true)
	if workbench_state(w) == .Workspace do return workspace_info_edit_folders(w.workspace_info, nil, gone[:], -1, nil)
	return workbench_change(w, {})
}

// Asks for a place, writes the workspace there and goes on with it. The layout, editors and unsaved files come along.
workspace_save_as :: proc(w: ^Workbench) -> ^base.Promise(bool) {
	p := pick_new_file(w)
	defer base.promise_release(p)
	d, out := window_promise(w)
	_ = sh_then(p, d, proc(data: rawptr, copy: Workspace_Copy, err: base.Error) {
		d := (^Window_Promise)(data)
		w := application_get_window(d.window)
		if w == nil do return
		sh_report(w, err)
		if err != nil || copy.file == "" do return
		if copy.file == w.workspace_info.target.file {
			base.promise_resolve(d.out, true) // it is there already
			return
		}
		p := workbench_change(w, {target = {file = copy.file}, keeps = true, content = copy.content, trust = copy.trust, restricted = w.trust.restricted})
		defer base.promise_release(p)
		follow(d, p)
	}, window_promise_end)
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Questions with several answers

@(private)
Choice :: struct {
	button:  int, // -1 = cancelled
	checked: bool,
}

// A dialog with up to four buttons and Cancel.
@(private)
ask_choice :: proc(w: ^Workbench, type: platform.Dialog_Type, message, detail: string, labels: []string, checkbox := "") -> ^base.Promise(Choice) {
	Button :: struct {
		out:   ^base.Promise(Choice),
		index: int,
	}
	Buttons :: struct {
		out:  ^base.Promise(Choice),
		list: [4]Button,
	}
	assert(len(labels) <= 4)
	b := sh_new(Buttons)
	b.out = base.promise_create(Choice)
	out := base.promise_retain(b.out)
	buttons := make([]platform.Prompt_Button, len(labels), context.temp_allocator)
	for label, i in labels {
		b.list[i] = {b.out, i}
		buttons[i] = {label = label, data = &b.list[i], run = proc(data: rawptr, c: platform.Checkbox_Result) -> ^base.Promise(base.Js_Value) {
			x := (^Button)(data)
			base.promise_resolve(x.out, Choice{x.index, c.checkbox_checked.? or_else false})
			return nil
		}}
	}
	box: Maybe(platform.Dialog_Checkbox)
	if checkbox != "" do box = platform.Dialog_Checkbox{label = checkbox}
	p := w.services.dialog.prompt(w.services.dialog.data, {type = type, message = message, detail = detail, checkbox = box, buttons = buttons, cancel_button = true})
	defer base.promise_release(p)
	_ = sh_finally(p, b, proc(data: rawptr) {}, proc(data: rawptr) {
		b := (^Buttons)(data)
		base.promise_resolve(b.out, Choice{button = -1}) // unless a button answered
		base.promise_release(b.out)
		free(b, sh_heap())
	})
	return out
}

// ---------------------------------------------------------------------------------------------------------------------
// Commands

@(private)
register_workspace_commands :: proc() {
	file := platform.MENU_MENUBAR_FILE_MENU
	settle :: proc(p: ^base.Promise(bool)) -> ^base.Promise(base.Js_Value) {
		base.promise_release(p) // failures were reported
		return nil
	}
	menu :: proc(id: platform.Menu_Id, group: string, order: f64, when_: ^platform.Context_Key_Expression = nil) -> platform.Action2_Menu {return {id = id, group = group, order = order, when_ = when_}}
	register_command({
		id = "workbench.action.addRootFolder", title = "Add Folder to Workspace...", mnemonic_title = "A&&dd Folder to Workspace...", category = "Workspaces", palette = true,
		menus = {menu(file, "3_workspace", 1)},
		run = proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {return settle(workspace_pick_and_add_folders(w))},
	})
	register_command({
		id = "workbench.action.removeRootFolder", title = "Remove Folder from Workspace...", category = "Workspaces", palette = true,
		precondition = platform.context_key_expr_not_equals("workspaceFolderCount", "0"),
		run = proc(_: rawptr, w: ^Workbench, args: []any) -> ^base.Promise(base.Js_Value) {
			if path := sh_arg_string(args, 0); path != "" do return settle(workspace_remove_folders(w, {path}))
			pick_folder_to_remove(w)
			return nil
		},
	})
	register_command({
		id = "workbench.action.saveWorkspaceAs", title = "Save Workspace As...", category = "Workspaces", palette = true,
		menus = {menu(file, "3_workspace", 2)},
		run = proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {return settle(workspace_save_as(w))},
	})
	register_command({
		id = "workbench.action.openWorkspace", title = "Open Workspace from File...", mnemonic_title = "Open Wor&&kspace from File...", category = "File", palette = true,
		menus = {menu(file, "2_open", 3)},
		run = proc(_: rawptr, w: ^Workbench, _: []any) -> ^base.Promise(base.Js_Value) {
			base.promise_release(w.services.file_dialog.pick_workspace_and_open(w.services.file_dialog.data, {}))
			return nil
		},
	})
}
