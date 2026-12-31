// Ported from vscode/src/vs/workbench/api/browser/mainThreadWorkspace.ts and
// vscode/src/vs/workbench/services/search/common/queryBuilder.ts (file searches) (MIT)
package wb_ext_host

import "core:fmt"
import "core:strings"
import "hc:base"
import ec "hc:editor_common"
import x "hc:ext_host"
import "hc:platform"
import wb "hc:workbench"
import "hc:wb_files"

@(private, rodata)
workspace_methods := [?]x.Method {
	{"$getWorkspaceFolderLocations", proc(_: rawptr, _: ^x.Call) {}}, // other places of a folder: only remotes have them
	{"$startFileSearch", start_file_search},
	{"$checkExists", check_exists},
	{"$save", save},
	{"$saveAll", proc(data: rawptr, call: ^x.Call) {
		w := (^Service)(data).w
		answer(call, w.editors.save_all(w.editors.data, x.call_bool(call, 0)), from_bool)
	}},
	{"$updateWorkspaceFolders", update_workspace_folders},
	// The host asks these for requests of extensions. There is no proxy support in the editor, and macOS certificates are read by Node itself
	{"$resolveProxy", proc(_: rawptr, _: ^x.Call) {}},
	{"$lookupAuthorization", proc(_: rawptr, _: ^x.Call) {}},
	{"$lookupKerberosAuthorization", proc(_: rawptr, _: ^x.Call) {}},
	{"$loadCertificates", proc(_: rawptr, call: ^x.Call) {x.call_reply(call, x.rpc_json(x.js_array()))}},
	{"$requestWorkspaceTrust", proc(data: rawptr, call: ^x.Call) {
		answer(call, wb.workspace_request_trust((^Service)(data).w, x.js_text(x.call_json(call, 0), "message")), from_bool)
	}},
	{"$requestResourceTrust", proc(data: rawptr, call: ^x.Call) {answer(call, wb.workspace_request_trust((^Service)(data).w), from_bool)}},
	{"$isResourceTrusted", proc(data: rawptr, call: ^x.Call) {
		w := (^Service)(data).w
		uri, ok := x.uri_of(x.call_json(call, 0))
		inside := false
		if ok do for f in w.workspace.folders do if base.resources_is_equal_or_parent(uri, f.uri) do inside = true
		x.call_reply(call, x.rpc_json(inside && wb.workspace_is_trusted(w)))
	}},
	{"$resolveDecoding", resolve_decoding},
	{"$validateDetectedEncoding", proc(_: rawptr, call: ^x.Call) {x.call_reply(call, x.call_arg(call, 1))}},
	{"$resolveEncoding", resolve_encoding},
	{"$registerEditSessionIdentityProvider", proc(_: rawptr, _: ^x.Call) {}}, // nothing syncs
	{"$unregisterEditSessionIdentityProvider", proc(_: rawptr, _: ^x.Call) {}},
	{"$registerCanonicalUriProvider", proc(_: rawptr, _: ^x.Call) {}},
	{"$unregisterCanonicalUriProvider", proc(_: rawptr, _: ^x.Call) {}},
}

@(private = "file")
EDITOR_MODE :: 1

// null without a folder.
@(private = "file")
workspace_data :: proc(w: ^wb.Workbench, with_folders: bool) -> base.Js_Value {
	configuration: base.Js_Value
	if uri, ok := w.workspace.configuration.?; ok do configuration = x.js_uri(uri)
	if configuration == nil && len(w.workspace.folders) == 0 do return NULL
	v := x.js_object(
		{"id", w.workspace.id}, {"name", wb.workspace_label(w, context.temp_allocator)}, {"transient", w.workspace.transient},
		{"isUntitled", wb.workspace_is_untitled(w)}, {"configuration", configuration},
	)
	if with_folders {
		folders := x.js_array()
		for f, i in w.workspace.folders do append(&folders.(^base.Js_Array).items, x.js_object({"uri", x.js_uri(f.uri)}, {"name", f.name}, {"index", num(i)}))
		base.js_object_set(v.(^base.Js_Object), "folders", folders)
	}
	return v
}

// Part of the data that the host starts with.
@(private)
workspace_static :: proc(data: rawptr) -> base.Js_Value {return workspace_data((^Service)(data).w, false)}

@(private)
workspace_connect :: proc(s: ^Service) {
	w := s.w
	notify(s, .Ext_Workspace, "$initializeWorkspace", workspace_data(w, true), num(EDITOR_MODE), wb.workspace_is_trusted(w))
	send :: proc(s: ^Service) {notify(s, .Ext_Workspace, "$acceptWorkspaceData", workspace_data(s.w, true), num(EDITOR_MODE))}
	service := w.services.workspace
	listen(s, &service.on_did_change_workspace_folders, proc(data: rawptr, _: platform.Workspace_Folders_Change_Event) {
		s := (^Service)(data)
		send(s)
		start_if_needed(s) // "workspaceContains:"
	})
	listen(s, &service.on_did_change_workbench_state, proc(data: rawptr, _: platform.Workbench_State) {send((^Service)(data))})
	listen(s, &service.on_did_change_workspace_name, proc(data: rawptr, _: struct{}) {send((^Service)(data))})
	listen(s, &w.trust.management.on_did_change_trusted_folders, proc(data: rawptr, _: struct{}) {notify((^Service)(data), .Ext_Workspace, "$onDidChangeWorkspaceTrustedFolders")})
}

@(private)
workspace_trust_granted :: proc(s: ^Service) {notify(s, .Ext_Workspace, "$onDidGrantWorkspaceTrust")}

// ---- Files

@(private = "file")
save :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	uri, ok := x.uri_of(x.call_json(call, 0))
	f := wb.text_files_get(wb.editors_of(s.w).files, uri) if ok else nil
	if f == nil do return
	if x.js_bool(x.call_json(call, 1), "saveAs") || f.kind == .Untitled {
		answer(call, wb.text_file_save_as(f), proc(target: Maybe(base.Uri)) -> x.Rpc_Value {
			uri, ok := target.?
			return x.rpc_json(x.js_uri(uri)) if ok else {}
		})
		return
	}
	Saving :: struct {
		file:  ^wb.Text_File, // a reference
		reply: x.Reply,
	}
	saving := wb.sh_new(Saving)
	saving^ = {wb.text_file_retain(f), x.call_defer(call)}
	p := wb.text_file_save(f, {force = true})
	defer base.promise_release(p)
	_ = wb.sh_then(p, saving, proc(data: rawptr, saved: bool, err: base.Error) {
		saving := (^Saving)(data)
		x.reply_value(saving.reply, x.rpc_json(x.js_uri(saving.file.resource)) if err == nil && saved else {})
	}, proc(data: rawptr) {
		saving := (^Saving)(data)
		x.reply_value(saving.reply, {})
		wb.text_file_release(saving.file)
		free(saving, heap())
	})
}

@(private = "file")
encoding_for :: proc(s: ^Service, call: ^x.Call) -> string {
	if e := x.js_text(x.call_json(call, 1), "encoding"); e != "" do return e
	uri, ok := x.uri_of(x.call_json(call, 0))
	if ok do if f := wb.text_files_get(wb.editors_of(s.w).files, uri); f != nil do return ec.TEXT_FILE_ENCODING_IDS[f.encoding]
	return platform.configuration_service_get_string(s.w.services.configuration, "files.encoding", "utf8", {resource = uri if ok else nil})
}

@(private = "file")
resolve_decoding :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	guess := platform.configuration_service_get_bool(s.w.services.configuration, "files.autoGuessEncoding")
	x.call_reply(call, x.rpc_json(x.js_object({"preferredEncoding", encoding_for(s, call)}, {"guessEncoding", guess}, {"candidateGuessEncodings", x.js_array()})))
}

@(private = "file")
resolve_encoding :: proc(data: rawptr, call: ^x.Call) {
	encoding := encoding_for((^Service)(data), call)
	bom := encoding == "utf8bom" || encoding == "utf16le" || encoding == "utf16be"
	x.call_reply(call, x.rpc_json(x.js_object({"encoding", "utf8" if encoding == "utf8bom" else encoding}, {"addBOM", bom})))
}

// ---- Folders

@(private = "file")
update_workspace_folders :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	name, index, count := x.call_text(call, 0), x.call_int(call, 1), x.call_int(call, 2)
	add := make([dynamic]string, context.temp_allocator)
	remove := make([dynamic]string, context.temp_allocator)
	for f in x.js_items(x.call_json(call, 3)) {
		uri := x.uri_of(x.js_get(f, "uri")) or_continue
		if uri.scheme != base.SCHEMAS_FILE {
			x.call_error(call, "Hypercode can only add folders of this computer to a window.")
			return
		}
		append(&add, base.uri_fs_path(uri, context.temp_allocator))
	}
	folders := s.w.workspace.folders
	for i in max(index, 0) ..< min(index + count, len(folders)) do append(&remove, base.uri_fs_path(folders[i].uri, context.temp_allocator))
	if len(add) == 0 && len(remove) == 0 do return
	what := "changed folders of the workspace"
	if len(remove) == 0 do what = "added 1 folder to the workspace" if len(add) == 1 else fmt.tprintf("added %d folders to the workspace", len(add))
	else if len(add) == 0 do what = "removed 1 folder from the workspace" if len(remove) == 1 else fmt.tprintf("removed %d folders from the workspace", len(remove))
	if service := s.w.services.notification; service != nil do service.status(service.data, fmt.tprintf("Extension '%s' %s", name, what), {hide_after = 10_000})

	if len(remove) == 0 {
		answer(call, wb.workspace_add_folders(s.w, add[:], index))
		return
	}
	if len(add) == 0 {
		answer(call, wb.workspace_remove_folders(s.w, remove[:]))
		return
	}
	// The new ones first, or the window may lose its last folder in between
	Change :: struct {
		window: int,
		remove: []string, // owned
		reply:  x.Reply,
	}
	c := wb.sh_new(Change)
	c^ = {s.w.id, make([]string, len(remove), heap()), x.call_defer(call)}
	for path, i in remove do c.remove[i] = wb.sh_clone(path)
	p := wb.workspace_add_folders(s.w, add[:], index)
	defer base.promise_release(p)
	_ = wb.sh_then(p, c, proc(data: rawptr, added: bool, err: base.Error) {
		c := (^Change)(data)
		if s := service_in(c.window); s != nil && added && err == nil do base.promise_release(wb.workspace_remove_folders(s.w, c.remove))
		if err != nil do x.reply_failure(c.reply, err)
		else do x.reply_value(c.reply, {})
	}, proc(data: rawptr) {
		c := (^Change)(data)
		for path in c.remove do wb.sh_drop(path)
		delete(c.remove, heap())
		free(c, heap())
	})
}

// ---------------------------------------------------------------------------------------------------------------------
// workspace.findFiles

@(private = "file")
File_Search :: struct {
	reply:     x.Reply,
	roots:     []string, // owned, as in the walk
	includes:  [dynamic]base.Parsed_Pattern, // empty: everything
	max:       int, // 0 = no limit
	found:     [dynamic]string, // owned paths
	exists:    bool, // answers with a bool: is there one?
	walk:      ^wb_files.File_Walk,
	cancelled: base.Disposable,
}

@(private = "file")
search_finish :: proc(q: ^File_Search) {
	if q.exists do x.reply_value(q.reply, x.rpc_json(len(q.found) > 0))
	else {
		list := x.js_array()
		for path in q.found do append(&list.(^base.Js_Array).items, x.js_uri(base.uri_file(path, context.temp_allocator)))
		x.reply_value(q.reply, x.rpc_json(list))
	}
	base.dispose(&q.cancelled)
	for r in q.roots do wb.sh_drop(r)
	delete(q.roots, heap())
	for &p in q.includes do base.parsed_pattern_destroy(&p)
	delete(q.includes)
	for path in q.found do wb.sh_drop(path)
	delete(q.found)
	free(q, heap())
}

@(private = "file")
search_batch :: proc(data: rawptr, batch: ^wb_files.File_Batch) {
	q := (^File_Search)(data)
	defer wb_files.file_batch_destroy(batch)
	for i in 0 ..< len(batch.files) {
		if q.max > 0 && len(q.found) >= q.max {
			wb_files.file_walk_cancel(q.walk)
			return
		}
		path := wb_files.file_batch_path(batch, i)
		matched := len(q.includes) == 0
		for p in q.includes do if !matched && base.parsed_pattern_matches(p, path) do matched = true
		if matched do append(&q.found, strings.concatenate({q.roots[batch.root], "/", path}, heap()))
	}
}

@(private = "file")
run_search :: proc(s: ^Service, call: ^x.Call, q: ^File_Search, folders: []base.Uri, options: base.Js_Value) {
	w := s.w
	ignore_case := x.js_bool(options, "ignoreGlobCase")
	q.found.allocator = heap()
	q.reply = x.call_defer(call)
	paths := make([dynamic]string, heap())
	roots := make([dynamic]wb_files.File_Walk_Root, context.temp_allocator)
	defer for r in roots do wb_files.exclude_rules_release(r.excludes)
	for folder in folders {
		if folder.scheme != base.SCHEMAS_FILE do continue
		settings := make([dynamic]base.Js_Value, context.temp_allocator)
		if !x.js_bool(options, "disregardExcludeSettings") {
			append(&settings, platform.configuration_service_get_value(w.services.configuration, "files.exclude", {resource = folder}))
			if !x.js_bool(options, "disregardSearchExcludeSettings") do append(&settings, platform.configuration_service_get_value(w.services.configuration, "search.exclude", {resource = folder}))
		}
		own := x.js_object()
		for e in x.js_items(options, "excludePattern") {
			pattern := x.js_get(e, "pattern")
			if pattern == nil do pattern = e
			if at, has := x.uri_of(x.js_get(e, "uri")); has && !base.resources_is_equal(at, folder) do continue
			if text, ok := pattern.(string); ok do base.js_object_set(own.(^base.Js_Object), text, true)
			else do for p in x.js_items(pattern) do base.js_object_set(own.(^base.Js_Object), p.(string) or_else "", true)
		}
		append(&settings, own)
		path := base.uri_fs_path(folder, heap())
		append(&paths, path)
		append(&roots, wb_files.File_Walk_Root{path = path, excludes = wb_files.exclude_rules_create(settings[:], ignore_case)})
	}
	q.roots = paths[:]
	if len(roots) == 0 {
		search_finish(q)
		return
	}
	setting :: proc(s: ^Service, options: base.Js_Value, option, key: string) -> bool {
		if v, ok := x.js_get(options, option).(bool); ok do return !v
		return platform.configuration_service_get_bool(s.w.services.configuration, key)
	}
	global := setting(s, options, "disregardGlobalIgnoreFiles", "search.useGlobalIgnoreFiles")
	q.walk = wb_files.file_walk_start({
		roots                   = roots[:],
		use_ignore_files        = setting(s, options, "disregardIgnoreFiles", "search.useIgnoreFiles"),
		use_parent_ignore_files = setting(s, options, "disregardParentIgnoreFiles", "search.useParentIgnoreFiles"),
		global_ignore_file      = wb_files.file_walk_default_global_ignore_file(context.temp_allocator) if global else "",
		follow_symlinks         = !x.js_bool(options, "ignoreSymlinks"),
	}, {data = q, on_batch = search_batch, done = proc(data: rawptr, _: wb_files.File_Walk_Result) {search_finish((^File_Search)(data))}})
	if call.token != nil do q.cancelled = base.cancellation_token_on_cancellation_requested(call.token, q, proc(data: rawptr, _: struct{}) {wb_files.file_walk_cancel((^File_Search)(data).walk)})
}

@(private = "file")
start_file_search :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	options := x.call_json(call, 1)
	q := wb.sh_new(File_Search)
	q.includes.allocator = heap()
	q.max = x.js_int(options, "maxResults")
	ignore_case: Maybe(bool)
	if x.js_bool(options, "ignoreGlobCase") do ignore_case = true
	for key in ([?]string{"includePattern", "filePattern"}) {
		v := x.js_get(options, key)
		if text, ok := v.(string); ok {
			if text != "" do append(&q.includes, base.glob_parse_pattern(text, {ignore_case = ignore_case}))
		} else do for p in x.js_items(v) do append(&q.includes, base.glob_parse_pattern(p.(string) or_else "", {ignore_case = ignore_case}))
	}
	folders := make([dynamic]base.Uri, context.temp_allocator)
	if folder, ok := x.uri_of(x.call_json(call, 0)); ok do append(&folders, folder)
	else do for f in s.w.workspace.folders do append(&folders, f.uri)
	run_search(s, call, q, folders[:], options)
}

// For activation events "workspaceContains:" with a pattern.
@(private = "file")
check_exists :: proc(data: rawptr, call: ^x.Call) {
	s := (^Service)(data)
	q := wb.sh_new(File_Search)
	q.includes.allocator = heap()
	q.exists, q.max = true, 1
	for p in x.js_items(x.call_json(call, 1)) do append(&q.includes, base.glob_parse_pattern(p.(string) or_else ""))
	folders := make([dynamic]base.Uri, context.temp_allocator)
	for v in x.js_items(x.call_json(call, 0)) do if uri, ok := x.uri_of(v); ok do append(&folders, uri)
	run_search(s, call, q, folders[:], x.js_object({"disregardSearchExcludeSettings", true}))
}
